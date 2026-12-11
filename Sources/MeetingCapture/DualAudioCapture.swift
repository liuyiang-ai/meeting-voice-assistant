import Foundation

public enum DualAudioLane: String, CaseIterable, Sendable {
    case systemAudio, microphone
}

public struct DualAudioTracks: Sendable {
    public let systemAudio: [Float]
    public let microphone: [Float]

    public init(systemAudio: [Float], microphone: [Float]) {
        self.systemAudio = systemAudio
        self.microphone = microphone
    }
}

@MainActor
public enum DualAudioCapture {
    public static func withFrames<T>(
        generation: UInt64,
        onFinishAvailable: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
        onLaneRecovery: @escaping @MainActor @Sendable (DualAudioLane, String) -> Void = { _, _ in },
        onDiagnostics: @escaping @Sendable (String, [String: Int]) -> Void = { _, _ in },
        onLaneEnded: @escaping @MainActor @Sendable (DualAudioLane, String?) -> Void,
        consume: (AsyncThrowingStream<SystemAudioFrame, Error>) async throws -> T
    ) async throws -> T {
        let (stream, output) = AsyncThrowingStream<SystemAudioFrame, Error>.makeStream(bufferingPolicy: .bufferingOldest(40))
        let mixer = DualAudioMixer(generation: generation, output: output, onDiagnostics: onDiagnostics)
        let stop = StopActions()
        onFinishAvailable? { Task { @MainActor in stop.request() } }
        let tasks = DualAudioLane.allCases.map { lane in
            Task {
                let acceptFinish: @MainActor @Sendable (@escaping @Sendable () -> Void) -> Void = {
                    stop.set(lane, $0)
                }
                let consumeLane: (AsyncThrowingStream<SystemAudioFrame, Error>) async throws -> Void = { frames in
                    try await forward(frames, to: mixer, from: lane)
                }
                for attempt in 0..<2 {
                    do {
                        if stop.requested || Task.isCancelled {
                            await mixer.end(lane, failure: nil)
                            return
                        }
                        switch lane {
                        case .systemAudio:
                            try await SystemAudioCapture.withFrames(generation: generation,
                                onFinishAvailable: acceptFinish,
                                onDiagnostics: { onDiagnostics("pcm." + lane.rawValue, $0) }, consume: consumeLane)
                        case .microphone:
                            try await MicrophoneCapture.withFrames(generation: generation,
                                onFinishAvailable: acceptFinish,
                                onDiagnostics: { onDiagnostics("pcm." + lane.rawValue, $0) }, consume: consumeLane)
                        }
                        await mixer.end(lane, failure: nil)
                        return
                    } catch {
                        guard !Task.isCancelled, !stop.requested else {
                            await mixer.end(lane, failure: nil)
                            return
                        }
                        if attempt == 0, await mixer.hasReceived(lane) {
                            await mixer.beginRecovery(lane)
                            onLaneRecovery(lane, error.localizedDescription)
                            try? await Task.sleep(for: .milliseconds(350))
                            continue
                        }
                        onLaneEnded(lane, error.localizedDescription)
                        await mixer.end(lane, failure: error.localizedDescription)
                        return
                    }
                }
            }
        }
        let result: Result<T, Error>
        do {
            result = .success(try await withTaskCancellationHandler {
                try await consume(stream)
            } onCancel: {
                tasks.forEach { $0.cancel() }
                output.finish()
            })
        } catch {
            result = .failure(error)
        }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
        await mixer.reportDiagnostics()
        return try result.get()
    }

    nonisolated private static func forward(
        _ frames: AsyncThrowingStream<SystemAudioFrame, Error>, to mixer: DualAudioMixer, from lane: DualAudioLane
    ) async throws {
        for try await frame in frames {
            try Task.checkCancellation()
            await mixer.receive(frame, from: lane, arrival: DispatchTime.now().uptimeNanoseconds)
        }
    }

    @MainActor
    private final class StopActions {
        private var actions: [DualAudioLane: @Sendable () -> Void] = [:]
        private(set) var requested = false

        func set(_ lane: DualAudioLane, _ action: @escaping @Sendable () -> Void) {
            if requested { action() }
            else { actions[lane] = action }
        }

        func request() {
            requested = true
            actions.values.forEach { $0() }
            actions.removeAll()
        }
    }
}

actor DualAudioMixer {
    typealias Output = AsyncThrowingStream<SystemAudioFrame, Error>.Continuation
    private static let blockSize = 1_600
    private static let maximumStagger = 4_800
    private struct Block {
        var samples = Array(repeating: Float.zero, count: blockSize)
        var covered = 0
    }
    private struct Lane {
        var end = 0
        var blocks: [Int: Block] = [:]
        var paddedSamples = 0
        var lateSamples = 0
        var recoveryStarted: UInt64?
        var stopped = false
    }

    private let generation: UInt64
    private let output: Output
    private let onDiagnostics: @Sendable (String, [String: Int]) -> Void
    private var lastReportAt = 0
    private var outputHighWater = 0
    private var maxDispatchNs: UInt64 = 0
    private var maxMixerNs: UInt64 = 0
    private var lanes: [DualAudioLane: Lane] = [.systemAudio: Lane(), .microphone: Lane()]
    private var origin: Double?
    private var written = 0
    private var sequence: UInt64 = 0
    private var hasSamples = false
    private var failures: [String] = []
    private var finished = false
    private let reduceEcho = ProcessInfo.processInfo.environment["MEETING_EXPERIMENTAL_ECHO_REDUCTION"] == "1"
    private var previousPlayback: [Float] = []

    init(generation: UInt64, output: Output,
         onDiagnostics: @escaping @Sendable (String, [String: Int]) -> Void = { _, _ in }) {
        self.generation = generation
        self.output = output
        self.onDiagnostics = onDiagnostics
    }

    func receive(_ frame: SystemAudioFrame, from id: DualAudioLane, arrival: UInt64? = nil) {
        let started = DispatchTime.now().uptimeNanoseconds
        if let arrival { maxDispatchNs = max(maxDispatchNs, started - arrival) }
        defer { maxMixerNs = max(maxMixerNs, DispatchTime.now().uptimeNanoseconds - started) }
        guard !finished, !frame.samples.isEmpty, var lane = lanes[id], !lane.stopped else { return }
        if origin == nil { origin = frame.hostTimestamp }
        let position: Int
        if let origin, let timestamp = frame.hostTimestamp {
            let offset = (timestamp - origin) * 16_000
            guard offset.isFinite, abs(offset) < Double(Int32.max) else { return }
            position = Int(offset.rounded())
        } else {
            position = max(written, lane.end)
        }
        let upper = position + frame.samples.count
        lane.lateSamples += max(0, min(upper, written) - max(0, position))
        // Do not synthesize an unbounded stretch of silence after device sleep.
        guard upper > written, position <= written + 32_000 else {
            lanes[id] = lane
            if position > written + 32_000 {
                finished = true
                output.finish(throwing: MixerError(reason: "音源时间戳跳变，请重连采集。"))
            }
            return
        }
        var at = max(position, written, lane.end)
        while at < upper {
            let block = at / Self.blockSize * Self.blockSize
            let count = min(upper - at, block + Self.blockSize - at)
            var audio = lane.blocks.removeValue(forKey: block) ?? Block()
            audio.samples.replaceSubrange((at - block)..<(at - block + count),
                                    with: frame.samples[(at - position)..<(at - position + count)])
            audio.covered += count
            lane.blocks[block] = audio
            at += count
        }
        if let recoveryStarted = lane.recoveryStarted {
            onDiagnostics("recovery." + id.rawValue, ["recoveryMs": Int((started - recoveryStarted) / 1_000_000)])
            lane.recoveryStarted = nil
        }
        lane.end = max(lane.end, upper)
        lanes[id] = lane
        hasSamples = true
        drain()
    }

    func beginRecovery(_ id: DualAudioLane) {
        lanes[id]?.recoveryStarted = DispatchTime.now().uptimeNanoseconds
    }

    func reportDiagnostics() {
        var values = [
            "outputHighWater": outputHighWater,
            "maxDispatchUs": Int(maxDispatchNs / 1_000),
            "maxMixerUs": Int(maxMixerNs / 1_000)
        ]
        for (id, lane) in lanes {
            values[id.rawValue + "LateSamples"] = lane.lateSamples
            values[id.rawValue + "PaddedSamples"] = lane.paddedSamples
        }
        onDiagnostics("mixer", values)
    }

    func hasReceived(_ id: DualAudioLane) -> Bool { (lanes[id]?.end ?? 0) > 0 }

    func end(_ id: DualAudioLane, failure: String?) {
        lanes[id]?.stopped = true
        if let failure { failures.append(failure) }
        drain()
    }

    private func drain() {
        guard !finished else { return }
        let final = lanes.values.allSatisfy(\.stopped)
        let latest = lanes.values.map(\.end).max() ?? 0
        while written < latest {
            let next = written + Self.blockSize
            guard final || (latest >= next && (lanes.values.allSatisfy { $0.stopped || $0.end >= next }
                || latest - written >= Self.maximumStagger)) else { break }
            let count = min(Self.blockSize, latest - written)
            let system = takeBlock(.systemAudio, count: count)
            let mic = takeBlock(.microphone, count: count)
            let tracks = DualAudioTracks(systemAudio: system, microphone: mic)
            let cleanMic = reduceEcho ? Self.suppressEcho(system: system, microphone: mic, previous: previousPlayback) : mic
            if reduceEcho { previousPlayback = Array((previousPlayback + system).suffix(2_048)) }
            let mixed = zip(system, cleanMic).map { max(-1, min(1, $0 + $1)) }
            let frame = SystemAudioFrame(generation: generation, sequence: sequence, sampleOffset: UInt64(written),
                                         hostTimestamp: origin.map { $0 + Double(written) / 16_000 },
                                         samples: mixed, dualTracks: tracks)
            switch output.yield(frame) {
            case let .enqueued(remaining):
                if remaining <= 40 { outputHighWater = max(outputHighWater, 40 - remaining) }
            case .dropped:
                finished = true
                output.finish(throwing: SystemAudioCaptureError.consumerQueueOverflow)
                return
            case .terminated:
                finished = true
                return
            @unknown default: break
            }
            written += count
            sequence += 1
        }
        if written - lastReportAt >= 480_000 {
            lastReportAt = written
            reportDiagnostics()
        }
        if final {
            finished = true
            if !hasSamples, !failures.isEmpty {
                output.finish(throwing: MixerError(reason: failures.joined(separator: "；")))
            } else {
                output.finish()
            }
        }
    }

    nonisolated static func suppressEcho(system: [Float], microphone: [Float], previous: [Float]) -> [Float] {
        guard system.count == microphone.count, system.count >= 320 else { return microphone }
        let reference = previous + system
        var bestCorrelation = 0.0
        var gain = 0.0
        var bestOffset = previous.count
        for delay in stride(from: 0, through: previous.count, by: 8) {
            let start = previous.count - delay
            var cross = 0.0
            var playbackPower = 0.0
            var micPower = 0.0
            for index in stride(from: 0, to: system.count, by: 8) {
                let a = Double(reference[start + index])
                let b = Double(microphone[index])
                cross += a * b
                playbackPower += a * a
                micPower += b * b
            }
            guard playbackPower > 0.001, micPower > 0.001 else { continue }
            let correlation = cross / sqrt(playbackPower * micPower)
            let candidateGain = cross / playbackPower
            if correlation > bestCorrelation, candidateGain > 0, candidateGain <= 1.5 {
                bestCorrelation = correlation
                gain = candidateGain
                bestOffset = start
            }
        }
        guard bestCorrelation >= 0.93 else { return microphone }
        return microphone.enumerated().map { index, sample in
            sample - Float(gain) * reference[bestOffset + index]
        }
    }

    private func takeBlock(_ id: DualAudioLane, count: Int) -> [Float] {
        let block = lanes[id]?.blocks.removeValue(forKey: written)
        lanes[id]?.paddedSamples += max(0, count - (block?.covered ?? 0))
        guard let block else { return Array(repeating: 0, count: count) }
        return count == Self.blockSize ? block.samples : Array(block.samples.prefix(count))
    }

    private struct MixerError: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}
