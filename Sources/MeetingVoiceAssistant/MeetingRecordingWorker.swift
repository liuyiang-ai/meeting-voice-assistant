import Darwin
import Foundation
import MeetingCapture
import MeetingCore

struct RecordingSession: Codable, Sendable {
    let meeting: UUID
    let run: UUID
    let source: String
    let generation: UInt64
    let startedAt: Date

    static func load(in directory: URL) -> RecordingSession? {
        guard let data = try? Data(contentsOf: directory.appending(path: "recording-session.json")),
              let session = try? JSONDecoder().decode(Self.self, from: data),
              directory.lastPathComponent == session.meeting.uuidString,
              SubtitleAudioSource(rawValue: session.source) != nil else { return nil }
        return session
    }

    func file(_ suffix: String, in directory: URL) -> URL {
        directory.appending(path: "recording-\(run.uuidString).\(suffix)")
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appending(path: "recording-session.json"), options: .atomic)
    }

    func workerPID(in directory: URL) -> pid_t? {
        guard let text = try? String(contentsOf: file("pid", in: directory), encoding: .utf8),
              let pid = pid_t(text), pid > 1 else { return nil }
        return pid
    }

    func isRunning(in directory: URL) -> Bool {
        guard !FileManager.default.fileExists(atPath: file("result", in: directory).path),
              let pid = workerPID(in: directory) else { return false }
        return kill(pid, 0) == 0
    }

    static func latestOpenMeeting(root: URL = MeetingArchive.root) -> (RecordingSession?, MeetingArchive.Header)? {
        let fm = FileManager.default
        guard let directories = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles]) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return directories.compactMap { directory -> (RecordingSession?, MeetingArchive.Header)? in
            guard let bytes = try? Data(contentsOf: directory.appending(path: "meeting.json")),
                  let header = try? decoder.decode(MeetingArchive.Header.self, from: bytes),
                  header.id.uuidString == directory.lastPathComponent, header.endedAt == nil, header.recoveredAt == nil
            else { return nil }
            return (load(in: directory), header)
        }.max { $0.1.startedAt < $1.1.startedAt }
    }
}

enum MeetingRecordingWorker {
    static let audioBatchFlushSampleTarget = 1_200

    struct Frame: Codable, Sendable {
        let offset: Int
        let count: Int
        let time: Double?
    }

    struct Result: Codable {
        let error: String?
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @MainActor
    static func run(directory: URL, run: UUID) async throws {
        guard let session = RecordingSession.load(in: directory), session.run == run,
              let source = SubtitleAudioSource(rawValue: session.source) else {
            throw Failure(message: "找不到本次录音会话。")
        }
        let result = session.file("result", in: directory)
        let index = session.file("frames", in: directory)
        let descriptor = open(index.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw Failure(message: "录音索引已存在或不可写。") }
        let sink = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let failures = RecordingFailure()
        var captureError: String?
        do {
            let archive = MeetingArchive(id: session.meeting, root: directory.deletingLastPathComponent(),
                                         ownership: .audio) { failures.record($0) }
            archive.source(generation: session.generation, name: session.source)
            archive.record("audioRun", ["run": run.uuidString, "source": session.source,
                                       "generation": String(session.generation)])
            await archive.settle()
            if let message = failures.message { throw Failure(message: message) }
            try String(getpid()).write(to: session.file("pid", in: directory), atomically: true, encoding: .utf8)
            let stop = session.file("stop", in: directory)
            let timeoutMarker = directory.appending(path: "recording-lifecycle-timeout")
            let firstDeadline = MeetingArchive.readHeader(in: directory)?.startedAt
                .addingTimeInterval(MeetingLifecycle.initialDuration)
            let startedAt = firstDeadline ?? session.startedAt.addingTimeInterval(MeetingLifecycle.initialDuration)
            let finishWhenRequested: @MainActor @Sendable (@escaping @Sendable () -> Void) -> Void = { finish in
                Task.detached {
                    var nextCheck = startedAt
                    while !FileManager.default.fileExists(atPath: stop.path), failures.message == nil,
                          !FileManager.default.fileExists(atPath: result.path) {
                        let now = Date()
                        if now >= nextCheck {
                            if let lifecycle = MeetingLifecycle.read(in: directory),
                               now >= lifecycle.workerDeadline(at: now) {
                                try? lifecycle.workerDeadline(at: now).timeIntervalSince1970.description
                                    .write(to: timeoutMarker, atomically: true, encoding: .utf8)
                                break
                            }
                            nextCheck = now.addingTimeInterval(1)
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    if !FileManager.default.fileExists(atPath: result.path) { finish() }
                }
            }
            let consume: (AsyncThrowingStream<SystemAudioFrame, Error>) async throws -> Void = { frames in
                var batch: [SystemAudioFrame] = []
                var batchSamples = 0
                var expectedSampleOffset: UInt64 = 0
                var lastFrameReceivedAt: UInt64?
                var longestFrameInterval: UInt64 = 0
                func flushBatch() {
                    guard !batch.isEmpty else { return }
                    appendBatch(batch, to: archive, index: sink)
                    batch.removeAll(keepingCapacity: true)
                    batchSamples = 0
                }
                defer {
                    flushBatch()
                    archive.record("audioConsumer", [
                        "run": run.uuidString,
                        "maxFrameIntervalUs": String(longestFrameInterval / 1_000)
                    ])
                }
                for try await frame in frames {
                    let now = DispatchTime.now().uptimeNanoseconds
                    if let lastFrameReceivedAt {
                        longestFrameInterval = max(longestFrameInterval, now - lastFrameReceivedAt)
                    }
                    lastFrameReceivedAt = now
                    if frame.sampleOffset > expectedSampleOffset {
                        flushBatch()
                        archive.record("audioCaptureGap", [
                            "run": run.uuidString,
                            "firstSample": String(expectedSampleOffset),
                            "endSample": String(frame.sampleOffset)
                        ])
                    }
                    expectedSampleOffset = frame.sampleOffset + UInt64(frame.samples.count)
                    if let previous = batch.last {
                        let discontinuous: Bool
                        if let start = previous.hostTimestamp, let next = frame.hostTimestamp {
                            discontinuous = abs(next - start - Double(previous.samples.count) / 16_000) > 0.002
                        } else {
                            discontinuous = previous.hostTimestamp != nil || frame.hostTimestamp != nil
                        }
                        if discontinuous || (previous.dualTracks == nil) != (frame.dualTracks == nil) {
                            flushBatch()
                        }
                    }
                    batch.append(frame)
                    batchSamples += frame.samples.count
                    let shouldFlush = frame.dualTracks == nil
                        ? shouldFlushAudioBatch(afterSampleCount: batchSamples)
                        : batch.count == 2
                    if shouldFlush { flushBatch() }
                }
            }
            do {
                switch source {
                case .both:
                    try await DualAudioCapture.withFrames(generation: session.generation, onFinishAvailable: finishWhenRequested,
                        onLaneRecovery: { lane, reason in
                            archive.record("audioLaneRestart", ["lane": lane.rawValue, "reason": reason])
                        }, onDiagnostics: { stage, metrics in
                            archive.record("audio." + stage, metrics)
                        }, onLaneEnded: { lane, reason in
                            archive.record("audioLaneEnded", ["lane": lane.rawValue, "reason": reason ?? "采集停止"])
                            let url = session.file("lane", in: directory)
                            try? "\(lane.rawValue)：\(reason ?? "采集停止")".write(to: url, atomically: true, encoding: .utf8)
                        }, consume: consume)
                case .systemAudio:
                    try await SystemAudioCapture.withFrames(generation: session.generation, onFinishAvailable: finishWhenRequested,
                        onDiagnostics: { archive.record("audio.pcm.systemAudio", $0) }, consume: consume)
                case .microphone:
                    try await MicrophoneCapture.withFrames(generation: session.generation, onFinishAvailable: finishWhenRequested,
                        onDiagnostics: { archive.record("audio.pcm.microphone", $0) }, consume: consume)
                }
                if !FileManager.default.fileExists(atPath: stop.path),
                   !FileManager.default.fileExists(atPath: timeoutMarker.path) {
                    captureError = "音频采集意外结束。"
                }
            } catch {
                captureError = error.localizedDescription
            }
            archive.finish()
            await archive.settle()
            try sink.close()
        } catch {
            captureError = error.localizedDescription
        }
        try JSONEncoder().encode(Result(error: failures.message ?? captureError)).write(to: result, options: .atomic)
    }

    private static func appendBatch(_ batch: [SystemAudioFrame], to archive: MeetingArchive, index: FileHandle) {
        guard let first = batch.first else { return }
        let samples = batch.flatMap(\.samples)
        let tracks = first.dualTracks.map { _ in
            DualAudioTracks(systemAudio: batch.flatMap { $0.dualTracks?.systemAudio ?? [] },
                            microphone: batch.flatMap { $0.dualTracks?.microphone ?? [] })
        }
        archive.append(samples, dualTracks: tracks, hostTimestamp: first.hostTimestamp) { offset in
            let encoder = JSONEncoder()
            var position = offset
            var data = Data()
            for frame in batch {
                let item = Frame(offset: position, count: frame.samples.count, time: frame.hostTimestamp)
                data.append(try encoder.encode(item))
                data.append(10)
                position += frame.samples.count
            }
            try index.write(contentsOf: data)
        }
    }

    static func shouldFlushAudioBatch(afterSampleCount count: Int) -> Bool {
        count >= audioBatchFlushSampleTarget
    }

    private final class RecordingFailure: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        var message: String? { lock.withLock { value } }
        func record(_ message: String) { lock.withLock { value = message } }
    }
}

struct RecordingConnection: Sendable {
    let directory: URL
    let session: RecordingSession

    @MainActor
    static func start(in directory: URL, meeting: UUID, source: SubtitleAudioSource, generation: UInt64) throws -> Self {
        if let old = RecordingSession.load(in: directory),
           old.isRunning(in: directory) || (old.workerPID(in: directory) == nil
            && !FileManager.default.fileExists(atPath: old.file("result", in: directory).path)
            && Date().timeIntervalSince(old.startedAt) < 15) {
            throw MeetingRecordingWorker.Failure(message: "上一条录音进程仍在运行。")
        }
        let session = RecordingSession(meeting: meeting, run: UUID(), source: source.rawValue,
                                       generation: generation, startedAt: Date())
        let connection = Self(directory: directory, session: session)
        guard let executable = Bundle.main.executableURL else {
            throw MeetingRecordingWorker.Failure(message: "找不到录音程序。")
        }
        try session.save(in: directory)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--recording-worker", directory.path, session.run.uuidString]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? JSONEncoder().encode(MeetingRecordingWorker.Result(error: error.localizedDescription))
                .write(to: session.file("result", in: directory), options: .atomic)
            throw error
        }
        return connection
    }

    func requestStop() {
        try? Data().write(to: session.file("stop", in: directory), options: .atomic)
    }

    func waitForStop() async {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if result() != nil || (session.workerPID(in: directory) != nil && !session.isRunning(in: directory)) { return }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
        }
    }

    private func result() -> MeetingRecordingWorker.Result? {
        guard let data = try? Data(contentsOf: session.file("result", in: directory)) else { return nil }
        return try? JSONDecoder().decode(MeetingRecordingWorker.Result.self, from: data)
    }

    func readFrames(generation: UInt64, reattaching: Bool,
                    observe: @Sendable (MeetingRecordingWorker.Frame) -> Void = { _ in },
                    laneFailure: @Sendable (String) -> Void = { _ in },
                    diagnostics: @Sendable ([String: Int]) -> Void = { _ in },
                    into output: AsyncThrowingStream<SystemAudioFrame, Error>.Continuation) async {
        do {
            try await read(generation: generation, reattaching: reattaching, observe: observe,
                           laneFailure: laneFailure, diagnostics: diagnostics, into: output)
            output.finish()
        } catch {
            output.finish(throwing: error)
        }
    }

    private func read(generation: UInt64, reattaching: Bool,
                      observe: @Sendable (MeetingRecordingWorker.Frame) -> Void,
                      laneFailure: @Sendable (String) -> Void,
                      diagnostics: @Sendable ([String: Int]) -> Void,
                      into output: AsyncThrowingStream<SystemAudioFrame, Error>.Continuation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        let indexURL = session.file("frames", in: directory)
        while !session.isRunning(in: directory) {
            if let result = result() {
                if let error = result.error { throw MeetingRecordingWorker.Failure(message: error) }
                return
            }
            guard ContinuousClock.now < deadline else {
                throw MeetingRecordingWorker.Failure(message: "录音进程启动超时。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let index = try FileHandle(forReadingFrom: indexURL)
        let mixed = try FileHandle(forReadingFrom: directory.appending(path: "audio.wav"))
        defer { try? index.close(); try? mixed.close() }
        let dual = session.source == SubtitleAudioSource.both.rawValue
        var system: FileHandle?
        var mic: FileHandle?
        defer { try? system?.close(); try? mic?.close() }
        if reattaching { _ = try index.seekToEnd() }
        let decoder = JSONDecoder()
        var buffer = Data()
        var sequence: UInt64 = 0
        var mayStartInPartialLine = reattaching
        let laneStatus = session.file("lane", in: directory)
        var reportedLaneFailure = false
        var maxReadNs: UInt64 = 0
        var maxIndexReadNs: UInt64 = 0
        var discardedSamples = 0
        var discardedFrames = 0
        var firstDiscardedOffset: UInt64?
        var lastDiscardedEnd: UInt64?
        var highWater = 0
        var bufferedCounts: [Int] = []
        var peakBufferedSamples = 0
        var lastReport = DispatchTime.now().uptimeNanoseconds
        func report() {
            diagnostics(["frames": Int(sequence), "maxReadUs": Int(maxReadNs / 1_000),
                         "maxIndexReadUs": Int(maxIndexReadNs / 1_000), "discardedSamples": discardedSamples,
                         "discardedFrames": discardedFrames,
                         "firstDiscardedOffset": firstDiscardedOffset.map(Int.init) ?? -1,
                         "lastDiscardedEnd": lastDiscardedEnd.map(Int.init) ?? -1,
                         "peakBufferedMs": peakBufferedSamples / 16, "outputHighWater": highWater])
        }
        defer { report() }
        while !Task.isCancelled {
            if !reportedLaneFailure, dual,
               let message = try? String(contentsOf: laneStatus, encoding: .utf8) {
                reportedLaneFailure = true
                laneFailure(message)
            }
            let indexStarted = DispatchTime.now().uptimeNanoseconds
            let data = try index.read(upToCount: 16_384) ?? Data()
            maxIndexReadNs = max(maxIndexReadNs, DispatchTime.now().uptimeNanoseconds - indexStarted)
            if data.isEmpty {
                if let result = result() {
                    if let error = result.error { throw MeetingRecordingWorker.Failure(message: error) }
                    return
                }
                guard session.isRunning(in: directory) else {
                    throw MeetingRecordingWorker.Failure(message: "录音进程已退出。")
                }
                try await Task.sleep(for: .milliseconds(80))
                continue
            }
            buffer.append(data)
            var cursor = buffer.startIndex
            while let end = buffer[cursor...].firstIndex(of: 10) {
                let item = try? decoder.decode(MeetingRecordingWorker.Frame.self, from: buffer[cursor..<end])
                cursor = buffer.index(after: end)
                if item == nil && mayStartInPartialLine { mayStartInPartialLine = false; continue }
                mayStartInPartialLine = false
                guard let item, item.offset >= 0, item.offset < Int(UInt32.max / 4),
                      (1...16_000).contains(item.count) else {
                    throw MeetingRecordingWorker.Failure(message: "录音采样索引无效。")
                }
                let readStarted = DispatchTime.now().uptimeNanoseconds
                let samples = try Self.samples(from: mixed, frame: item)
                var tracks: DualAudioTracks?
                if dual {
                    if system == nil { system = try FileHandle(forReadingFrom: directory.appending(path: "system.wav")) }
                    if mic == nil { mic = try FileHandle(forReadingFrom: directory.appending(path: "microphone.wav")) }
                    if let system, let mic {
                        tracks = DualAudioTracks(systemAudio: try Self.samples(from: system, frame: item),
                                                microphone: try Self.samples(from: mic, frame: item))
                    }
                }
                observe(item)
                let frame = SystemAudioFrame(generation: generation, sequence: sequence, sampleOffset: UInt64(item.offset),
                                             hostTimestamp: item.time, samples: samples, dualTracks: tracks)
                sequence += 1
                switch output.yield(frame) {
                case let .enqueued(remaining):
                    if remaining <= 24 {
                        let buffered = 24 - remaining
                        highWater = max(highWater, buffered)
                        bufferedCounts.append(item.count)
                        if bufferedCounts.count > buffered { bufferedCounts.removeFirst(bufferedCounts.count - buffered) }
                        peakBufferedSamples = max(peakBufferedSamples, bufferedCounts.reduce(0, +))
                    }
                case let .dropped(discarded):
                    if !bufferedCounts.isEmpty { bufferedCounts.removeFirst() }
                    bufferedCounts.append(item.count)
                    peakBufferedSamples = max(peakBufferedSamples, bufferedCounts.reduce(0, +))
                    discardedSamples += discarded.samples.count
                    discardedFrames += 1
                    if firstDiscardedOffset == nil { firstDiscardedOffset = discarded.sampleOffset }
                    lastDiscardedEnd = discarded.sampleOffset + UInt64(discarded.samples.count)
                case .terminated: return
                @unknown default: break
                }
                let end = DispatchTime.now().uptimeNanoseconds
                maxReadNs = max(maxReadNs, end - readStarted)
                if end - lastReport >= 30_000_000_000 {
                    report()
                    lastReport = end
                }
            }
            if cursor != buffer.startIndex { buffer = Data(buffer[cursor...]) }
            guard buffer.count < 1024 else { throw MeetingRecordingWorker.Failure(message: "录音采样索引不完整。") }
        }
        try Task.checkCancellation()
    }

    private static func samples(from file: FileHandle, frame: MeetingRecordingWorker.Frame) throws -> [Float] {
        try file.seek(toOffset: 44 + UInt64(frame.offset) * 4)
        let count = frame.count * MemoryLayout<Float>.size
        guard let data = try file.read(upToCount: count), data.count == count else {
            throw MeetingRecordingWorker.Failure(message: "录音文件短于采样索引。")
        }
        var samples = [Float](repeating: 0, count: frame.count)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }
}
