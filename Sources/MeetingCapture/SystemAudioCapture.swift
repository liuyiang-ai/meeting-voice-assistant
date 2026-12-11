import AVFoundation
import CoreAudio
import Darwin
import Foundation
import OSLog
import Synchronization

public struct SystemAudioFrame: Sendable {
    public let generation: UInt64
    public let sequence: UInt64
    public let sampleOffset: UInt64
    public let sampleRate: Int
    public let hostTimestamp: Double?
    public let samples: [Float]
    public let dualTracks: DualAudioTracks?

    public init(
        generation: UInt64,
        sequence: UInt64,
        sampleOffset: UInt64,
        hostTimestamp: Double?,
        samples: [Float],
        dualTracks: DualAudioTracks? = nil
    ) {
        self.generation = generation
        self.sequence = sequence
        self.sampleOffset = sampleOffset
        self.sampleRate = 16_000
        self.hostTimestamp = hostTimestamp
        self.samples = samples
        self.dualTracks = dualTracks
    }
}

/// Captures one scoped stream of owned 16 kHz mono Float32 system audio.
public enum SystemAudioCapture {
    @MainActor
    public static func withFrames<T>(
        generation: UInt64,
        onFinishAvailable: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
        onDiagnostics: @Sendable ([String: Int]) -> Void = { _ in },
        consume: (AsyncThrowingStream<SystemAudioFrame, Error>) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let (session, format) = try AudioCaptureProbe.prepareCoreAudioTap()
        let worker = PCMConversionWorker(generation: generation, source: .systemAudio)
        worker.attach(session: session)
        let stream = worker.makeStream()

        let outcome: Result<T, Error>
        do {
            let value = try await withTaskCancellationHandler {
                try worker.prepare(sourceFormat: format)
                try session.createIOProc(format: format) { buffers, callbackFormat, inputTime in
                    worker.receive(
                        buffers: buffers,
                        format: callbackFormat,
                        hostTimestamp: AudioCaptureProbe.hostTimestamp(inputTime)
                    )
                }
                try Task.checkCancellation()
                try session.start()
                try Task.checkCancellation()
                onFinishAvailable? { worker.finishGracefully() }
                let value = try await consume(stream)
                try Task.checkCancellation()
                return value
            } onCancel: {
                worker.cancel()
            }
            outcome = .success(value)
        } catch {
            outcome = .failure(error)
        }

        worker.stopAccepting()
        let cleanupError: Error?
        do {
            try session.cleanup()
            cleanupError = nil
        } catch {
            cleanupError = error
        }
        let interruption = worker.shutdown()
        onDiagnostics(worker.diagnostics())

        if let cleanupError {
            if case let .failure(operationError) = outcome,
               let captureFailure = cleanupError as? AudioCaptureProbe.Failure {
                throw captureFailure.including(operationError)
            }
            throw cleanupError
        }
        if case .success = outcome, let interruption { throw interruption }
        return try outcome.get()
    }
}

public enum SystemAudioCaptureError: LocalizedError, Sendable {
    case invalidInputBuffers
    case inputQueueOverflow
    case consumerQueueOverflow
    case invalidConversionFormat
    case conversionFailed(String)
    case nativeStopFailed(interruption: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidInputBuffers:
            "Core Audio Tap 返回了无效的输入缓冲区。"
        case .inputQueueOverflow, .consumerQueueOverflow:
            "音频采集队列已溢出，采集已中断。"
        case .invalidConversionFormat:
            "Core Audio Tap PCM 格式无法转换为 16 kHz 单声道 Float32。"
        case let .conversionFailed(reason):
            "系统音频 PCM 转换失败：\(reason)"
        case let .nativeStopFailed(interruption, reason):
            "系统音频采集中断（\(interruption)），停止 Core Audio Tap 失败：\(reason)"
        }
    }
}

enum PCMConversionSource: String, Sendable {
    case systemAudio = "系统音频"
    case microphone = "麦克风"
}

struct PCMConversionOverflowError: LocalizedError, Sendable {
    enum Kind: Equatable, Sendable {
        case input
        case output
    }

    let source: PCMConversionSource
    let kind: Kind

    var errorDescription: String? {
        switch kind {
        case .input:
            "\(source.rawValue) PCM 输入队列已溢出。"
        case .output:
            "\(source.rawValue) 消费者处理速度不足，PCM 输出队列已溢出。"
        }
    }
}

struct OwnedAudioBuffer: Sendable {
    let channelCount: Int
    let bytes: Data
}

fileprivate final class ReusablePCMInputBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

fileprivate final class PCMInputBufferPool: @unchecked Sendable {
    private let available: Mutex<[ReusablePCMInputBuffer]>

    init(_ buffers: [ReusablePCMInputBuffer]) {
        available = Mutex(buffers)
    }

    func take() -> PCMInputBufferLease? {
        available.withLock { buffers in
            guard let buffer = buffers.popLast() else { return nil }
            return PCMInputBufferLease(buffer: buffer, pool: self)
        }
    }

    func putBack(_ buffer: ReusablePCMInputBuffer) {
        available.withLock { $0.append(buffer) }
    }
}

final class PCMInputBufferLease: @unchecked Sendable {
    private let storage: ReusablePCMInputBuffer
    private let pool: PCMInputBufferPool
    var buffer: AVAudioPCMBuffer { storage.buffer }

    fileprivate init(buffer: ReusablePCMInputBuffer, pool: PCMInputBufferPool) {
        storage = buffer
        self.pool = pool
    }

    deinit { pool.putBack(storage) }
}

final class OwnedPCMChunk: @unchecked Sendable {
    var frameCount: Int
    let hostTimestamp: Double?
    let buffers: [OwnedAudioBuffer]
    let inputLease: PCMInputBufferLease?
    var sourceByteCount: Int
    let enqueuedAt = DispatchTime.now().uptimeNanoseconds

    init(frameCount: Int, hostTimestamp: Double?, buffers: [OwnedAudioBuffer],
         inputLease: PCMInputBufferLease? = nil, sourceByteCount: Int? = nil) {
        self.frameCount = frameCount
        self.hostTimestamp = hostTimestamp
        self.buffers = buffers
        self.inputLease = inputLease
        self.sourceByteCount = sourceByteCount ?? buffers.reduce(0) { $0 + $1.bytes.count }
    }
}

/// Input is bounded by source duration and bytes; output remains bounded by converted frames.
/// Small callbacks share preallocated input slots.
final class PCMConversionWorker: @unchecked Sendable {
    static let maximumInputFramesPerChunk = 4_096
    static let maximumInputBytesPerChunk = 256 * 1_024
    static let maximumBufferedInputBytes = 4 * 1_024 * 1_024
    static let targetInputDurationSeconds = 1.0
    static let maximumOutputFramesPerChunk = 16_384
    // At the native 48 kHz / 512-frame callback size this holds over two seconds.
    // The packet limit also bounds memory when a device delivers larger chunks.
    private static let maximumBufferedOutputFrames = 224
    private static let stalledConsumerSampleLimit = 16_000
    private static let logger = Logger(subsystem: "com.yiang.meeting-voice-assistant", category: "capture")

    private struct State: Sendable {
        var pending: [OwnedPCMChunk?] = []
        var pendingHead = 0
        var pendingCount = 0
        var pendingFrames = 0
        var pendingBytes = 0
        var inputFrameCapacity = 0
        var inputByteCapacity = 0
        var inputAllocatedByteCapacity = 0
        var inputBufferCount = 0
        var inputSlotFrameCapacity = 0
        var inputSampleRate = 0.0
        var inputHighWater = 0
        var maxCallbackNs: UInt64 = 0
        var discardedSourceFrames = 0
        var discardedSourceBytes = 0
        var discardedSourceChunks = 0
        var firstDiscardedSourceTimeUs: Int?
        var lastDiscardedSourceTimeUs: Int?
        var continuation: AsyncThrowingStream<SystemAudioFrame, Error>.Continuation?
        var terminalError: Error?
        var isAccepting = true
        var finishWhenDrained = false
        var drainScheduled = false
        var failureDelivered = false
        var nativeStopRequested = false
        var streamFinished = false

        var pendingTail: Int { (pendingHead + pendingCount - 1) % pending.count }

        mutating func append(_ chunk: OwnedPCMChunk) {
            pending[(pendingHead + pendingCount) % pending.count] = chunk
            pendingCount += 1
            pendingFrames += chunk.frameCount
            pendingBytes += chunk.sourceByteCount
            inputHighWater = max(inputHighWater, pendingCount)
        }

        mutating func pop() -> OwnedPCMChunk? {
            guard pendingCount > 0, let chunk = pending[pendingHead] else { return nil }
            pending[pendingHead] = nil
            pendingHead = (pendingHead + 1) % pending.count
            pendingCount -= 1
            pendingFrames -= chunk.frameCount
            pendingBytes -= chunk.sourceByteCount
            return chunk
        }

        mutating func clearPending(keepingCapacity: Bool) {
            while pop() != nil {}
            if !keepingCapacity { pending.removeAll() }
            pendingHead = 0
        }

        mutating func noteDiscarded(_ chunk: OwnedPCMChunk) {
            discardedSourceFrames += chunk.frameCount
            discardedSourceBytes += chunk.sourceByteCount
            discardedSourceChunks += 1
            noteSourceRange(start: chunk.hostTimestamp, frameCount: chunk.frameCount)
        }

        mutating func noteDiscardedSource(frameCount: Int, byteCount: Int, hostTimestamp: Double?) {
            discardedSourceFrames += frameCount
            discardedSourceBytes += byteCount
            discardedSourceChunks += 1
            noteSourceRange(start: hostTimestamp, frameCount: frameCount)
        }

        mutating func discardPending() {
            while let chunk = pop() { noteDiscarded(chunk) }
        }

        private mutating func noteSourceRange(start: Double?, frameCount: Int) {
            guard let start, start.isFinite, inputSampleRate.isFinite, inputSampleRate > 0 else { return }
            let end = start + Double(frameCount) / inputSampleRate
            if firstDiscardedSourceTimeUs == nil { firstDiscardedSourceTimeUs = Self.microseconds(start) }
            lastDiscardedSourceTimeUs = Self.microseconds(end)
        }

        private static func microseconds(_ seconds: Double) -> Int? {
            let value = seconds * 1_000_000
            guard value.isFinite, value >= Double(Int.min), value < Double(Int.max) else { return nil }
            return Int(value.rounded())
        }
    }

    private let generation: UInt64
    private let source: PCMConversionSource?
    private let workerQueue = DispatchQueue(label: "meeting-voice-assistant.system-audio-converter", qos: .userInitiated)
    private let state = Mutex(State())
    private var converter: AudioFrameConverter?
    private var stopNativeSession: (@Sendable () throws -> Void)?
    private var outputHighWater = 0
    private var maxQueueNs: UInt64 = 0
    private var maxConversionNs: UInt64 = 0
    private var discardedConvertedSamples = 0
    private var consecutiveDiscardedSamples = 0
    private var firstDiscardedOutputSample: Int?
    private var lastDiscardedOutputEnd: Int?
    private var nextSequence: UInt64 = 0
    private var nextSampleOffset: UInt64 = 0

    init(generation: UInt64, source: PCMConversionSource? = nil) {
        self.generation = generation
        self.source = source
    }

    private func queueOverflowError(_ kind: PCMConversionOverflowError.Kind) -> Error {
        guard let source else {
            switch kind {
            case .input: return SystemAudioCaptureError.inputQueueOverflow
            case .output: return SystemAudioCaptureError.consumerQueueOverflow
            }
        }
        return PCMConversionOverflowError(source: source, kind: kind)
    }

    func attach(session: AudioCaptureProbe.CoreAudioTapSession) {
        attach(stopNativeSession: { [weak session] in
            guard let session else { return }
            try session.stop()
        })
    }

    func attach(stopNativeSession: @escaping @Sendable () throws -> Void) {
        self.stopNativeSession = stopNativeSession
    }

    func makeStream() -> AsyncThrowingStream<SystemAudioFrame, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(Self.maximumBufferedOutputFrames)) { continuation in
            state.withLock { $0.continuation = continuation }
        }
    }

    func prepare(sourceFormat: AudioStreamBasicDescription) throws {
        try workerQueue.sync {
            let prepared = try AudioFrameConverter(sourceDescription: sourceFormat)
            converter = prepared
            state.withLock {
                $0.inputFrameCapacity = prepared.inputFrameCapacity
                $0.inputByteCapacity = prepared.inputQueuedByteCapacity
                $0.inputAllocatedByteCapacity = prepared.inputByteCapacity
                $0.inputBufferCount = prepared.inputBufferCount
                $0.inputSlotFrameCapacity = prepared.inputSlotFrameCapacity
                $0.inputSampleRate = sourceFormat.mSampleRate
                $0.pending = Array(repeating: nil, count: prepared.inputBufferCount)
            }
        }
    }

    func receive(
        buffers: UnsafeMutableAudioBufferListPointer,
        format: AudioStreamBasicDescription,
        hostTimestamp: Double?,
        frameCount validatedFrameCount: Int? = nil
    ) {
        let callbackStart = DispatchTime.now().uptimeNanoseconds
        defer {
            let elapsed = DispatchTime.now().uptimeNanoseconds - callbackStart
            state.withLock { $0.maxCallbackNs = max($0.maxCallbackNs, elapsed) }
        }
        guard let availableFrameCount = AudioCaptureProbe.frameCount(in: buffers, format: format) else {
            recordFailure(SystemAudioCaptureError.invalidInputBuffers)
            return
        }
        let frameCount: Int
        if let validatedFrameCount {
            guard validatedFrameCount >= 0, validatedFrameCount <= availableFrameCount else {
                recordFailure(SystemAudioCaptureError.invalidInputBuffers)
                return
            }
            frameCount = validatedFrameCount
        } else {
            frameCount = availableFrameCount
        }
        guard frameCount > 0 else { return }

        guard let converter, converter.accepts(format) else {
            recordFailure(SystemAudioCaptureError.invalidConversionFormat)
            return
        }
        let bytesPerSourceFrame = converter.sourceBytesPerFrame
        guard bytesPerSourceFrame > 0 else {
            recordFailure(SystemAudioCaptureError.invalidInputBuffers)
            return
        }
        let chunkFrameLimit = min(
            Self.maximumInputFramesPerChunk,
            min(converter.inputSlotFrameCapacity, Self.maximumInputBytesPerChunk / bytesPerSourceFrame)
        )
        guard chunkFrameLimit > 0 else {
            recordFailure(SystemAudioCaptureError.invalidInputBuffers)
            return
        }

        var frameStart = 0
        while frameStart < frameCount {
            let frames = min(chunkFrameLimit, frameCount - frameStart)
            let timestamp = hostTimestamp.map { $0 + Double(frameStart) / format.mSampleRate }
            switch appendCallbackInputIfPossible(
                buffers: buffers, converter: converter, frameOffset: frameStart,
                frameCount: frames, hostTimestamp: timestamp
            ) {
            case .appended:
                frameStart += frames
                continue
            case .invalid:
                recordFailure(SystemAudioCaptureError.invalidInputBuffers)
                return
            case .unavailable:
                break
            }
            guard let lease = converter.takeInputBuffer() else {
                let remainingFrames = frameCount - frameStart
                let (byteCount, overflow) = remainingFrames.multipliedReportingOverflow(by: bytesPerSourceFrame)
                guard !overflow else {
                    recordFailure(SystemAudioCaptureError.invalidInputBuffers)
                    return
                }
                recordInputOverflow(frameCount: remainingFrames, byteCount: byteCount, hostTimestamp: timestamp)
                return
            }
            guard converter.copyCallbackInput(
                buffers: buffers, frameOffset: frameStart, frameCount: frames, into: lease
            ) else {
                recordFailure(SystemAudioCaptureError.invalidInputBuffers)
                return
            }
            submitOwned(OwnedPCMChunk(
                frameCount: frames,
                hostTimestamp: timestamp,
                buffers: [],
                inputLease: lease,
                sourceByteCount: frames * bytesPerSourceFrame
            ))
            frameStart += frames
        }
    }

    func cancel() {
        recordFailure(CancellationError())
    }

    func interrupt(_ error: Error) {
        recordFailure(error)
    }

    func submitOwned(_ chunk: OwnedPCMChunk) {
        enqueue(chunk)
    }

    func stopAccepting() {
        state.withLock {
            $0.isAccepting = false
            $0.clearPending(keepingCapacity: false)
        }
    }

    func finishGracefully() {
        let shouldSchedule = state.withLock { state -> Bool in
            guard state.isAccepting, state.terminalError == nil else { return false }
            state.isAccepting = false
            state.finishWhenDrained = true
            guard !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
        if shouldSchedule { workerQueue.async { self.drain() } }
    }

    @discardableResult
    func shutdown() -> Error? {
        workerQueue.sync {
            let continuation = state.withLock { state -> AsyncThrowingStream<SystemAudioFrame, Error>.Continuation? in
                state.isAccepting = false
                state.clearPending(keepingCapacity: false)
                guard !state.streamFinished else { return nil }
                state.streamFinished = true
                return state.continuation
            }
            continuation?.finish()
            return state.withLock { $0.terminalError }
        }
    }

    func diagnostics() -> [String: Int] {
        workerQueue.sync {
            state.withLock {
                var metrics = [
                    "inputHighWater": $0.inputHighWater, "outputHighWater": outputHighWater,
                    "inputFrameCapacity": $0.inputFrameCapacity,
                    "inputByteCapacity": $0.inputByteCapacity,
                    "inputAllocatedByteCapacity": $0.inputAllocatedByteCapacity,
                    "inputBufferCount": $0.inputBufferCount,
                    "inputSlotFrameCapacity": $0.inputSlotFrameCapacity,
                    "maxCallbackUs": Int($0.maxCallbackNs / 1_000),
                    "maxQueueUs": Int(maxQueueNs / 1_000),
                    "maxConversionUs": Int(maxConversionNs / 1_000),
                    "discardedSourceFrames": $0.discardedSourceFrames,
                    "discardedSourceBytes": $0.discardedSourceBytes,
                    "discardedSourceChunks": $0.discardedSourceChunks,
                    "discardedConvertedSamples": discardedConvertedSamples,
                    "outputBufferCount": Self.maximumBufferedOutputFrames
                ]
                if let firstDiscardedOutputSample { metrics["firstDiscardedOutputSample"] = firstDiscardedOutputSample }
                if let lastDiscardedOutputEnd { metrics["lastDiscardedOutputEnd"] = lastDiscardedOutputEnd }
                if let first = $0.firstDiscardedSourceTimeUs { metrics["firstDiscardedSourceTimeUs"] = first }
                if let last = $0.lastDiscardedSourceTimeUs { metrics["lastDiscardedSourceTimeUs"] = last }
                return metrics
            }
        }
    }

    private func enqueue(_ chunk: OwnedPCMChunk) {
        let shouldSchedule = state.withLock { state -> Bool in
            guard state.isAccepting, state.terminalError == nil else { return false }
            let (nextFrames, frameOverflow) = state.pendingFrames.addingReportingOverflow(chunk.frameCount)
            let (nextBytes, byteOverflow) = state.pendingBytes.addingReportingOverflow(chunk.sourceByteCount)
            guard !frameOverflow, !byteOverflow,
                  chunk.frameCount > 0, chunk.sourceByteCount > 0,
                  state.pendingCount < state.pending.count,
                  nextFrames <= state.inputFrameCapacity,
                  nextBytes <= state.inputByteCapacity else {
                state.discardPending()
                state.noteDiscarded(chunk)
                state.terminalError = queueOverflowError(.input)
                state.isAccepting = false
                guard !state.drainScheduled else { return false }
                state.drainScheduled = true
                return true
            }
            state.append(chunk)
            guard !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
        if shouldSchedule { workerQueue.async { self.drain() } }
    }

    private func appendCallbackInputIfPossible(
        buffers: UnsafeMutableAudioBufferListPointer, converter: AudioFrameConverter,
        frameOffset: Int, frameCount: Int, hostTimestamp: Double?
    ) -> CallbackAppendResult {
        // Pack contiguous small callbacks into one preallocated slot so capacity stays time based.
        state.withLock { state in
            guard state.isAccepting, state.terminalError == nil,
                  state.pendingCount > 0,
                  let last = state.pending[state.pendingTail],
                  let lease = last.inputLease,
                  last.frameCount + frameCount <= converter.inputSlotFrameCapacity else { return .unavailable }
            if let previous = last.hostTimestamp, let hostTimestamp {
                let expected = previous + Double(last.frameCount) / state.inputSampleRate
                guard abs(hostTimestamp - expected) <= 0.002 else { return .unavailable }
            } else if last.hostTimestamp != nil || hostTimestamp != nil {
                return .unavailable
            }
            let (newFrames, frameOverflow) = state.pendingFrames.addingReportingOverflow(frameCount)
            let byteCount = frameCount * converter.sourceBytesPerFrame
            let (newBytes, byteOverflow) = state.pendingBytes.addingReportingOverflow(byteCount)
            guard !frameOverflow, !byteOverflow,
                  newFrames <= state.inputFrameCapacity, newBytes <= state.inputByteCapacity else {
                return .unavailable
            }
            guard converter.copyCallbackInput(
                buffers: buffers, frameOffset: frameOffset, frameCount: frameCount,
                destinationFrameOffset: last.frameCount, into: lease
            ) else { return .invalid }
            last.frameCount += frameCount
            last.sourceByteCount += byteCount
            state.pendingFrames = newFrames
            state.pendingBytes = newBytes
            return .appended
        }
    }

    private func recordInputOverflow(frameCount: Int, byteCount: Int, hostTimestamp: Double?) {
        let shouldSchedule = state.withLock { state -> Bool in
            guard state.terminalError == nil,
                  !state.streamFinished,
                  state.isAccepting || state.finishWhenDrained else { return false }
            state.discardPending()
            state.noteDiscardedSource(frameCount: frameCount, byteCount: byteCount, hostTimestamp: hostTimestamp)
            state.terminalError = queueOverflowError(.input)
            state.isAccepting = false
            guard !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
        if shouldSchedule { workerQueue.async { self.drain() } }
    }

    private func recordFailure(_ error: Error) {
        let shouldSchedule = state.withLock { state -> Bool in
            guard state.terminalError == nil,
                  !state.streamFinished,
                  state.isAccepting || state.finishWhenDrained else { return false }
            state.terminalError = error
            state.discardPending()
            state.isAccepting = false
            guard !state.drainScheduled else { return false }
            state.drainScheduled = true
            return true
        }
        if shouldSchedule { workerQueue.async { self.drain() } }
    }

    private func drain() {
        while true {
            let next = state.withLock { state -> DrainItem in
                if let error = state.terminalError {
                    state.clearPending(keepingCapacity: false)
                    state.drainScheduled = false
                    return .failure(error)
                }
                guard state.pendingCount > 0 else {
                    state.drainScheduled = false
                    if state.finishWhenDrained, state.terminalError == nil, !state.streamFinished {
                        state.nativeStopRequested = true
                        return .finishNative
                    }
                    return .empty
                }
                return state.pop().map(DrainItem.chunk) ?? .empty
            }

            switch next {
            case .empty:
                return
            case .finishNative:
                finishNativeAndStream()
                return
            case let .failure(error):
                deliverFailure(error)
                return
            case let .chunk(chunk):
                do {
                    guard let converter else {
                        recordFailure(SystemAudioCaptureError.invalidConversionFormat)
                        continue
                    }
                    let start = DispatchTime.now().uptimeNanoseconds
                    maxQueueNs = max(maxQueueNs, start - chunk.enqueuedAt)
                    let converted = try converter.convert(chunk)
                    maxConversionNs = max(maxConversionNs, DispatchTime.now().uptimeNanoseconds - start)
                    guard !converted.isEmpty else { continue }
                    let frame = SystemAudioFrame(
                        generation: generation,
                        sequence: nextSequence,
                        sampleOffset: nextSampleOffset,
                        hostTimestamp: chunk.hostTimestamp,
                        samples: converted
                    )
                    nextSequence += 1
                    nextSampleOffset += UInt64(converted.count)
                    let continuation = state.withLock { state -> AsyncThrowingStream<SystemAudioFrame, Error>.Continuation? in
                        guard state.terminalError == nil,
                              !state.streamFinished,
                              state.isAccepting || state.finishWhenDrained else { return nil }
                        return state.continuation
                    }
                    guard let continuation else {
                        state.withLock { state in
                            if state.terminalError != nil || state.streamFinished { state.noteDiscarded(chunk) }
                        }
                        continue
                    }
                    switch continuation.yield(frame) {
                    case let .enqueued(remainingCapacity):
                        outputHighWater = max(outputHighWater, Self.maximumBufferedOutputFrames - remainingCapacity)
                        consecutiveDiscardedSamples = 0
                    case let .dropped(frame):
                        discardedConvertedSamples += frame.samples.count
                        consecutiveDiscardedSamples += frame.samples.count
                        let offset = Int(frame.sampleOffset)
                        firstDiscardedOutputSample = firstDiscardedOutputSample ?? offset
                        lastDiscardedOutputEnd = offset + frame.samples.count
                        if consecutiveDiscardedSamples >= Self.stalledConsumerSampleLimit {
                            let sourceLabel = self.source?.rawValue ?? "unknown"
                            Self.logger.error("PCM output consumer stalled · source \(sourceLabel) · discarded \(self.consecutiveDiscardedSamples) consecutive samples")
                            recordFailure(queueOverflowError(.output))
                        }
                    case .terminated:
                        state.withLock { $0.noteDiscarded(chunk) }
                        recordFailure(CancellationError())
                    @unknown default:
                        state.withLock { $0.noteDiscarded(chunk) }
                        recordFailure(queueOverflowError(.output))
                    }
                } catch {
                    state.withLock { $0.noteDiscarded(chunk) }
                    recordFailure(error)
                }
            }
        }
    }

    private func finishNativeAndStream() {
        do {
            try stopNativeSession?()
        } catch {
            recordFailure(error)
            return
        }

        let continuation = state.withLock { state -> AsyncThrowingStream<SystemAudioFrame, Error>.Continuation? in
            guard state.terminalError == nil,
                  state.finishWhenDrained,
                  !state.streamFinished else { return nil }
            state.streamFinished = true
            return state.continuation
        }
        continuation?.finish()
    }

    private func deliverFailure(_ error: Error) {
        let inputOverflowSource: String?
        if let overflow = error as? PCMConversionOverflowError, overflow.kind == .input {
            inputOverflowSource = overflow.source.rawValue
        } else if let captureError = error as? SystemAudioCaptureError,
                  case .inputQueueOverflow = captureError {
            inputOverflowSource = "unknown"
        } else {
            inputOverflowSource = nil
        }
        if let inputOverflowSource {
            let details = state.withLock {
                ($0.inputFrameCapacity, $0.inputByteCapacity, $0.discardedSourceFrames,
                 $0.discardedSourceBytes, $0.firstDiscardedSourceTimeUs, $0.lastDiscardedSourceTimeUs)
            }
            Self.logger.error("PCM input overflow · source \(inputOverflowSource) · capacity \(details.0) frames / \(details.1) bytes · discarded \(details.2) frames / \(details.3) bytes · source gap \(String(describing: details.4))–\(String(describing: details.5)) us")
        }
        let shouldStop = state.withLock { state -> Bool in
            guard !state.failureDelivered else { return false }
            state.failureDelivered = true
            guard !state.nativeStopRequested else { return false }
            state.nativeStopRequested = true
            return true
        }
        var deliveredError = error
        if shouldStop, let stopNativeSession {
            do {
                try stopNativeSession()
            } catch {
                deliveredError = SystemAudioCaptureError.nativeStopFailed(
                    interruption: deliveredError.localizedDescription,
                    reason: error.localizedDescription
                )
            }
        }
        let continuation = state.withLock { state -> AsyncThrowingStream<SystemAudioFrame, Error>.Continuation? in
            guard !state.streamFinished else { return nil }
            state.streamFinished = true
            return state.continuation
        }
        continuation?.finish(throwing: deliveredError)
    }

    private enum DrainItem {
        case empty
        case finishNative
        case chunk(OwnedPCMChunk)
        case failure(Error)
    }

    private enum CallbackAppendResult {
        case appended
        case unavailable
        case invalid
    }
}

private final class AudioFrameConverter {
    private static let callbackSlotFrameLimit = 512
    private let sourceFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let inputPool: PCMInputBufferPool
    private let ownedInput: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    let sourceBytesPerFrame: Int
    let inputSlotFrameCapacity: Int
    let inputFrameCapacity: Int
    let inputQueuedByteCapacity: Int
    let inputByteCapacity: Int
    let inputBufferCount: Int

    init(sourceDescription: AudioStreamBasicDescription) throws {
        guard AudioCaptureProbe.isValidTapFormat(sourceDescription) else {
            throw SystemAudioCaptureError.invalidConversionFormat
        }
        var sourceDescription = sourceDescription
        guard let sourceFormat = AVAudioFormat(streamDescription: &sourceDescription),
              let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
              ),
              let converter = AVAudioConverter(from: sourceFormat, to: outputFormat) else {
            throw SystemAudioCaptureError.invalidConversionFormat
        }
        let channels = Int(sourceDescription.mChannelsPerFrame)
        let nonInterleaved = sourceDescription.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bytesPerFrame = Int(sourceDescription.mBytesPerFrame)
        let sourceBytesPerFrame: Int
        if nonInterleaved {
            let (bytes, overflow) = bytesPerFrame.multipliedReportingOverflow(by: channels)
            guard !overflow else { throw SystemAudioCaptureError.invalidConversionFormat }
            sourceBytesPerFrame = bytes
        } else {
            sourceBytesPerFrame = bytesPerFrame
        }
        guard sourceBytesPerFrame > 0 else {
            throw SystemAudioCaptureError.invalidConversionFormat
        }
        let maxChunkFramesByBytes = PCMConversionWorker.maximumInputBytesPerChunk / sourceBytesPerFrame
        guard maxChunkFramesByBytes > 0 else {
            throw SystemAudioCaptureError.invalidConversionFormat
        }
        let scratchFrameCapacity = min(PCMConversionWorker.maximumInputFramesPerChunk, maxChunkFramesByBytes)
        let (scratchBytes, scratchOverflow) = scratchFrameCapacity.multipliedReportingOverflow(by: sourceBytesPerFrame)
        guard !scratchOverflow, scratchBytes < PCMConversionWorker.maximumBufferedInputBytes,
              let ownedInput = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(scratchFrameCapacity)),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat,
                                            frameCapacity: AVAudioFrameCount(PCMConversionWorker.maximumOutputFramesPerChunk)) else {
            throw SystemAudioCaptureError.invalidConversionFormat
        }
        let poolByteBudget = PCMConversionWorker.maximumBufferedInputBytes - scratchBytes
        let maxFramesByBytes = poolByteBudget / sourceBytesPerFrame
        let durationFrameBudget = sourceDescription.mSampleRate * PCMConversionWorker.targetInputDurationSeconds
        let durationFrames = max(1, Int(ceil(min(durationFrameBudget, Double(maxFramesByBytes)))))
        let slotFrameCapacity = max(1, min(Self.callbackSlotFrameLimit, maxChunkFramesByBytes, durationFrames))
        let inputBufferCount = max(1, durationFrames / slotFrameCapacity)
        let inputFrameCapacity = inputBufferCount * slotFrameCapacity
        let (queuedBytes, queuedOverflow) = inputFrameCapacity.multipliedReportingOverflow(by: sourceBytesPerFrame)
        guard !queuedOverflow, queuedBytes <= poolByteBudget else {
            throw SystemAudioCaptureError.invalidConversionFormat
        }
        var inputBuffers: [ReusablePCMInputBuffer] = []
        inputBuffers.reserveCapacity(inputBufferCount)
        for _ in 0..<inputBufferCount {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat,
                                                frameCapacity: AVAudioFrameCount(slotFrameCapacity)) else {
                throw SystemAudioCaptureError.invalidConversionFormat
            }
            inputBuffers.append(ReusablePCMInputBuffer(buffer))
        }
        converter.downmix = true
        self.sourceFormat = sourceFormat
        self.outputFormat = outputFormat
        self.converter = converter
        inputPool = PCMInputBufferPool(inputBuffers)
        self.ownedInput = ownedInput
        self.output = output
        self.sourceBytesPerFrame = sourceBytesPerFrame
        self.inputSlotFrameCapacity = slotFrameCapacity
        self.inputFrameCapacity = inputFrameCapacity
        inputQueuedByteCapacity = queuedBytes
        inputByteCapacity = queuedBytes + scratchBytes
        self.inputBufferCount = inputBufferCount
    }

    func accepts(_ description: AudioStreamBasicDescription) -> Bool {
        let source = sourceFormat.streamDescription.pointee
        return description.mFormatID == source.mFormatID
            && description.mFormatFlags == source.mFormatFlags
            && description.mSampleRate == source.mSampleRate
            && description.mBytesPerPacket == source.mBytesPerPacket
            && description.mFramesPerPacket == source.mFramesPerPacket
            && description.mBytesPerFrame == source.mBytesPerFrame
            && description.mChannelsPerFrame == source.mChannelsPerFrame
            && description.mBitsPerChannel == source.mBitsPerChannel
    }

    func takeInputBuffer() -> PCMInputBufferLease? {
        inputPool.take()
    }

    func copyCallbackInput(
        buffers: UnsafeMutableAudioBufferListPointer, frameOffset: Int, frameCount: Int,
        destinationFrameOffset: Int = 0, into lease: PCMInputBufferLease
    ) -> Bool {
        guard frameOffset >= 0, destinationFrameOffset >= 0, frameCount > 0,
              frameCount <= inputSlotFrameCapacity,
              destinationFrameOffset <= Int(lease.buffer.frameCapacity) - frameCount else { return false }
        let sourceBuffers = buffers
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(lease.buffer.mutableAudioBufferList)
        guard sourceBuffers.count == destinationBuffers.count else { return false }
        let bytesPerBufferFrame = Int(sourceFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerBufferFrame > 0 else { return false }
        let (byteOffset, offsetOverflow) = frameOffset.multipliedReportingOverflow(by: bytesPerBufferFrame)
        let (destinationByteOffset, destinationOffsetOverflow) =
            destinationFrameOffset.multipliedReportingOverflow(by: bytesPerBufferFrame)
        let (byteCount, countOverflow) = frameCount.multipliedReportingOverflow(by: bytesPerBufferFrame)
        guard !offsetOverflow, !destinationOffsetOverflow, !countOverflow, byteCount > 0 else { return false }
        for index in sourceBuffers.indices {
            let source = sourceBuffers[index]
            let destination = destinationBuffers[index]
            let sourceBytes = Int(source.mDataByteSize)
            guard source.mNumberChannels == destination.mNumberChannels,
                  byteOffset <= sourceBytes, byteCount <= sourceBytes - byteOffset,
                  let sourceData = source.mData, let destinationData = destination.mData else { return false }
            memcpy(destinationData.advanced(by: destinationByteOffset),
                   UnsafeRawPointer(sourceData).advanced(by: byteOffset), byteCount)
        }
        lease.buffer.frameLength = AVAudioFrameCount(destinationFrameOffset + frameCount)
        return true
    }

    func convert(_ chunk: OwnedPCMChunk) throws -> [Float] {
        guard chunk.frameCount > 0,
              chunk.frameCount <= PCMConversionWorker.maximumInputFramesPerChunk,
              chunk.frameCount <= Int((chunk.inputLease?.buffer ?? ownedInput).frameCapacity) else {
            throw SystemAudioCaptureError.invalidInputBuffers
        }

        let input = chunk.inputLease?.buffer ?? ownedInput
        if chunk.inputLease == nil {
            let destinationBuffers = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
            guard destinationBuffers.count == chunk.buffers.count else {
                throw SystemAudioCaptureError.invalidInputBuffers
            }
            let bytesPerBufferFrame = Int(sourceFormat.streamDescription.pointee.mBytesPerFrame)
            let (expectedBytes, overflow) = chunk.frameCount.multipliedReportingOverflow(by: bytesPerBufferFrame)
            guard !overflow, expectedBytes > 0 else { throw SystemAudioCaptureError.invalidInputBuffers }
            for index in destinationBuffers.indices {
                let source = chunk.buffers[index]
                let destination = destinationBuffers[index]
                guard Int(destination.mNumberChannels) == source.channelCount,
                      source.bytes.count == expectedBytes,
                      let destinationData = destination.mData else {
                    throw SystemAudioCaptureError.invalidInputBuffers
                }
                source.bytes.withUnsafeBytes { rawBytes in
                    if let baseAddress = rawBytes.baseAddress { memcpy(destinationData, baseAddress, expectedBytes) }
                }
            }
            input.frameLength = AVAudioFrameCount(chunk.frameCount)
        }
        let estimatedFrames = ceil(
            Double(chunk.frameCount) * outputFormat.sampleRate / sourceFormat.sampleRate
        ) + 64
        guard estimatedFrames.isFinite,
              estimatedFrames > 0,
              estimatedFrames <= Double(PCMConversionWorker.maximumOutputFramesPerChunk) else {
            throw SystemAudioCaptureError.invalidConversionFormat
        }

        output.frameLength = 0
        let source = ConverterInput(input)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            guard let buffer = source.take() else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, conversionError == nil,
              status == .haveData || status == .inputRanDry else {
            throw SystemAudioCaptureError.conversionFailed(
                conversionError?.localizedDescription ?? "AVAudioConverter 状态 \(status.rawValue)"
            )
        }
        guard output.frameLength > 0,
              let channelData = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channelData, count: Int(output.frameLength)))
    }

    // AVAudioConverter borrows the buffer during the synchronous convert call.
    // The worker serializes conversion and retains the input lease until it returns.
    private final class ConverterInput: @unchecked Sendable {
        private let buffer: AVAudioPCMBuffer
        private let provided = Mutex(false)

        init(_ input: AVAudioPCMBuffer) {
            buffer = input
        }

        func take() -> AVAudioPCMBuffer? {
            provided.withLock { value in
                guard !value else { return nil }
                value = true
                return buffer
            }
        }
    }
}
