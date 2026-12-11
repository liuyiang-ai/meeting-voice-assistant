import Foundation
import MeetingCapture
import MeetingCore
import Synchronization

enum NemotronTranscriptEvent: Sendable {
    case partial(segmentID: String, text: String)
    case completed(segmentID: String, transcript: String, audioRange: Range<Int>?, audioHostRange: Range<TimeInterval>?, speaker: String?)
    case clearTemporary(segmentID: String)
}

// Connection-relative ASR samples map to the original capture clock even after a dropped frame.
final class RecognitionAudioClock: Sendable {
    private struct Span: Sendable {
        let start: Int
        var end: Int
        let hostTime: TimeInterval
    }

    private struct State: Sendable {
        var nextSample = 0
        var spans: [Span] = []
        var levels: [SpeakerLevel] = []
    }
    private struct SpeakerLevel: Sendable {
        let range: Range<Int>
        let local: Double
        let remote: Double
    }

    private let state = Mutex(State())
    private static let rate = 16_000.0

    func record(sampleCount: Int, hostTimestamp: TimeInterval?, tracks: DualAudioTracks? = nil, archiveOffset: Int? = nil) {
        let powers = tracks.map { (Self.power($0.microphone), Self.power($0.systemAudio)) }
        state.withLock { state in
            let start = archiveOffset ?? state.nextSample
            state.nextSample = start + sampleCount
            if let powers {
                state.levels.append(SpeakerLevel(range: start..<state.nextSample, local: powers.0, remote: powers.1))
                if state.levels.count > 2_000 { state.levels.removeFirst(500) }
            }
            guard let hostTimestamp, hostTimestamp.isFinite else { return }
            if let last = state.spans.last, last.end == start,
               abs(last.hostTime + Double(start - last.start) / Self.rate - hostTimestamp) <= 0.04 {
                state.spans[state.spans.count - 1].end = state.nextSample
            } else {
                state.spans.append(Span(start: start, end: state.nextSample, hostTime: hostTimestamp))
                if state.spans.count > 512 { state.spans.removeFirst() }
            }
        }
    }

    func hostTime(for sample: Int) -> TimeInterval? {
        state.withLock { state in
            guard let span = state.spans.last(where: { $0.start <= sample && sample < $0.end }) else { return nil }
            return span.hostTime + Double(sample - span.start) / Self.rate
        }
    }

    func hostRange(for samples: Range<Int>) -> Range<TimeInterval>? {
        guard !samples.isEmpty,
              let start = hostTime(for: samples.lowerBound),
              let last = hostTime(for: samples.upperBound - 1), start <= last else { return nil }
        return start..<(last + 1 / Self.rate)
    }

    func recordedSample(at hostTime: TimeInterval) -> Int? {
        state.withLock { state in
            for span in state.spans.reversed() {
                let delta = (hostTime - span.hostTime) * Self.rate
                guard delta.isFinite, delta >= -1, delta <= Double(span.end - span.start) + 1 else { continue }
                return max(span.start, min(span.end, span.start + Int(delta.rounded())))
            }
            return nil
        }
    }

    func speaker(in range: Range<Int>) -> String? {
        state.withLock { state in
            var local = 0.0
            var remote = 0.0
            var samples = 0
            for item in state.levels.reversed() {
                if item.range.upperBound <= range.lowerBound { break }
                let overlap = min(range.upperBound, item.range.upperBound) - max(range.lowerBound, item.range.lowerBound)
                guard overlap > 0 else { continue }
                samples += overlap
                local += item.local * Double(overlap)
                remote += item.remote * Double(overlap)
            }
            guard samples > 0, samples >= range.count / 2,
                  max(local, remote) / Double(samples) >= 0.000_01 else { return nil }
            if local >= remote * 5 { return "本地" }
            if remote >= local * 5 { return "远端" }
            return "未确定"
        }
    }

    private static func power(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(0.0) { total, value in
            let signal = value.isFinite ? Double(value) : 0
            return total + signal * signal
        } / Double(samples.count)
    }
}

struct NemotronSpeechContext: Decodable, Sendable {
    let phrases: [String]
    let boost: Double
}

struct NemotronSpeechRecognizer: Sendable {
    fileprivate static let handshakeTimeout: Duration = .seconds(8)
    private static let eofDrainTimeout: Duration = .seconds(8)
    private static let telemetryInterval: TimeInterval = 0.25
    private static let signalThreshold: Float = 0.01

    func connectForReplay(
        language: SubtitleLanguage?,
        speechContexts: [NemotronSpeechContext]
    ) async throws -> NemotronRecognitionSession {
        try await connect(language: language, speechContexts: speechContexts)
    }

    func connect(
        language: SubtitleLanguage?,
        speechContexts: [NemotronSpeechContext] = [],
        wordTimestamps: Bool = false
    ) async throws -> NemotronRecognitionSession {
        try Task.checkCancellation()
        let socket = LocalNemotronWebSocket()
        do {
            try await withTaskCancellationHandler {
                try await socket.open(language: language, speechContexts: speechContexts, wordTimestamps: wordTimestamps)
            } onCancel: {
                socket.cancel()
            }
            return NemotronRecognitionSession(socket: socket)
        } catch {
            let status = socket.responseStatusCode
            socket.cancel()
            if socket.rejectedRedirect {
                throw NemotronSpeechError.redirectRejected
            }
            if error is NemotronSpeechError {
                throw error
            }
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            if let status, status != 101 {
                throw NemotronSpeechError.incompatibleServer(
                    "WebSocket 升级返回 HTTP \(status)，应连接 realtime transcription 服务。"
                )
            }
            throw NemotronSpeechError.serviceUnavailable(error.localizedDescription)
        }
    }

    func transcribe(
        frames: AsyncThrowingStream<SystemAudioFrame, Error>,
        generation: UInt64,
        session: NemotronRecognitionSession,
        onReady: @MainActor @Sendable () async throws -> Void,
        onFirstSamples: @escaping @MainActor @Sendable () async throws -> Void,
        onFrameTelemetry: @escaping @MainActor @Sendable (TimeInterval, Float, TimeInterval?) async throws -> Void,
        onPCM: (@Sendable ([Float], Int) async -> Void)? = nil,
        onTranscript: @escaping @MainActor @Sendable (NemotronTranscriptEvent) async throws -> Void
    ) async throws {
        let socket = session.socket
        defer { socket.finish() }

        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await onReady()
                try await Self.run(
                    frames: frames,
                    generation: generation,
                    socket: socket,
                    onFirstSamples: onFirstSamples,
                    onFrameTelemetry: onFrameTelemetry,
                    onPCM: onPCM,
                    onTranscript: onTranscript
                )
            } onCancel: {
                socket.cancel()
            }
        } catch {
            socket.cancel()
            if socket.rejectedRedirect {
                throw NemotronSpeechError.redirectRejected
            }
            if error is NemotronSpeechError {
                throw error
            }
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            if let networkError = error as? URLError {
                throw NemotronSpeechError.serviceUnavailable(networkError.localizedDescription)
            }
            throw error
        }
    }

    private static func run(
        frames: AsyncThrowingStream<SystemAudioFrame, Error>,
        generation: UInt64,
        socket: LocalNemotronWebSocket,
        onFirstSamples: @escaping @MainActor @Sendable () async throws -> Void,
        onFrameTelemetry: @escaping @MainActor @Sendable (TimeInterval, Float, TimeInterval?) async throws -> Void,
        onPCM: (@Sendable ([Float], Int) async -> Void)?,
        onTranscript: @escaping @MainActor @Sendable (NemotronTranscriptEvent) async throws -> Void
    ) async throws {
        let finalCommit = FinalCommit()
        let clock = RecognitionAudioClock()
        try await withThrowingTaskGroup(of: WorkerCompletion.self) { group in
            group.addTask {
                try await sendAudio(
                    frames,
                    generation: generation,
                    over: socket,
                    finalCommit: finalCommit,
                    clock: clock,
                    onFirstSamples: onFirstSamples,
                    onFrameTelemetry: onFrameTelemetry,
                    onPCM: onPCM
                )
                return .senderFinished
            }
            group.addTask {
                try await receiveTranscripts(from: socket, finalCommit: finalCommit, clock: clock, onTranscript: onTranscript)
                return .receiverFinished
            }

            var senderFinished = false
            var receiverFinished = false
            do {
                while !senderFinished || !receiverFinished {
                    guard let completion = try await group.next() else { break }
                    switch completion {
                    case .senderFinished:
                        senderFinished = true
                        if !receiverFinished {
                            group.addTask {
                                try await Task.sleep(for: Self.eofDrainTimeout)
                                return .eofDrainExpired
                            }
                        }
                    case .receiverFinished:
                        receiverFinished = true
                    case .eofDrainExpired:
                        throw NemotronSpeechError.eofDrainTimedOut
                    }
                }
                group.cancelAll()
            } catch {
                group.cancelAll()
                socket.cancel()
                throw error
            }
        }
    }

    private static func sendAudio(
        _ frames: AsyncThrowingStream<SystemAudioFrame, Error>,
        generation: UInt64,
        over socket: LocalNemotronWebSocket,
        finalCommit: FinalCommit,
        clock: RecognitionAudioClock,
        onFirstSamples: @MainActor @Sendable () async throws -> Void,
        onFrameTelemetry: @MainActor @Sendable (TimeInterval, Float, TimeInterval?) async throws -> Void,
        onPCM: (@Sendable ([Float], Int) async -> Void)?
    ) async throws {
        var sampleOffset = 0
        var didPublishSamples = false
        var lastTelemetryPublication: TimeInterval?
        var intervalPeak: Float = 0
        var intervalLastSignalAt: TimeInterval?
        for try await frame in frames {
            try Task.checkCancellation()
            guard frame.generation == generation else { continue }
            guard frame.sampleRate == 16_000 else {
                throw NemotronSpeechError.incompatibleCaptureFormat(frame.sampleRate)
            }
            guard !frame.samples.isEmpty else { continue }
            if !didPublishSamples {
                try await onFirstSamples()
                didPublishSamples = true
            }
            let frameAt = ProcessInfo.processInfo.systemUptime
            let peak = finiteAbsolutePeak(in: frame.samples)
            intervalPeak = max(intervalPeak, peak)
            if peak >= signalThreshold {
                intervalLastSignalAt = frameAt
            }
            if lastTelemetryPublication.map({ frameAt - $0 >= telemetryInterval }) ?? true {
                try await onFrameTelemetry(frameAt, intervalPeak, intervalLastSignalAt)
                lastTelemetryPublication = frameAt
                intervalPeak = 0
                intervalLastSignalAt = nil
            }
            if let onPCM {
                await onPCM(frame.samples, sampleOffset)
                sampleOffset += frame.samples.count
            }
            clock.record(sampleCount: frame.samples.count, hostTimestamp: frame.hostTimestamp, tracks: frame.dualTracks)
            try await socket.sendAudio(pcm16LittleEndian(frame.samples))
        }

        try Task.checkCancellation()
        finalCommit.number.withLock { $0 = 1 }
        try await socket.sendInputCommit()
    }

    private static func finiteAbsolutePeak(in samples: [Float]) -> Float {
        var peak: Float = 0
        for sample in samples where sample.isFinite {
            peak = max(peak, abs(sample))
        }
        return peak
    }

    private static func receiveTranscripts(
        from socket: LocalNemotronWebSocket,
        finalCommit: FinalCommit,
        clock: RecognitionAudioClock,
        onTranscript: @escaping @MainActor @Sendable (NemotronTranscriptEvent) async throws -> Void
    ) async throws {
        var segmentNumber: UInt64 = 0
        var accumulatedText = ""
        var acknowledgements: UInt64 = 0
        let partialUpdates = PartialTranscriptCoalescer(
            onTranscript: onTranscript,
            cancelConnection: { socket.cancel() }
        )

        do {
            while true {
                try Task.checkCancellation()
                let event = try await socket.receiveEvent()
                switch event.type {
                case "conversation.item.input_audio_transcription.delta":
                    guard event.object["delta"] is String else {
                        throw NemotronSpeechError.incompatibleServer("识别增量事件缺少字符串 delta。")
                    }
                    guard socket.supportsFullPartialTranscript else { continue }
                    guard let snapshot = event.object["transcript"] as? String else {
                        if event.object["transcript"] == nil || event.object["transcript"] is NSNull {
                            continue
                        }
                        throw NemotronSpeechError.incompatibleServer(
                            "支持 full_partial_transcript 的增量事件中 transcript 必须是字符串。"
                        )
                    }
                    accumulatedText = snapshot
                    let segmentID = "segment-\(segmentNumber)"
                    try await partialUpdates.submit(segmentID: segmentID, text: snapshot)

                case "conversation.item.input_audio_transcription.completed":
                    guard let transcript = event.object["transcript"] as? String else {
                        throw NemotronSpeechError.incompatibleServer("最终识别事件缺少字符串 transcript。")
                    }
                    let segmentID = "segment-\(segmentNumber)"
                    await partialUpdates.finishSegment()
                    if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            try await onTranscript(.clearTemporary(segmentID: segmentID))
                        } else {
                            try await onTranscript(.partial(segmentID: segmentID, text: accumulatedText))
                        }
                    } else {
                        let audioRange = wordAudioRange(event.object)
                        try await onTranscript(.completed(
                            segmentID: segmentID, transcript: transcript, audioRange: audioRange,
                            audioHostRange: audioRange.flatMap { clock.hostRange(for: $0) },
                            speaker: audioRange.flatMap { clock.speaker(in: $0) }
                        ))
                    }
                    segmentNumber += 1
                    accumulatedText = ""

                case "input_audio_buffer.committed":
                    acknowledgements += 1
                    if finalCommit.number.withLock({ $0 }) == acknowledgements {
                        await partialUpdates.cancel()
                        return
                    }

                case "error":
                    let error = event.object["error"] as? [String: Any] ?? event.object
                    let code = error["code"] as? String ?? error["type"] as? String
                    let message = error["message"] as? String ?? "未提供错误详情"
                    throw NemotronSpeechError.server(code: code, message: message)

                default:
                    continue
                }
            }
        } catch {
            await partialUpdates.cancel()
            throw error
        }
    }

    private static func wordAudioRange(_ event: [String: Any]) -> Range<Int>? {
        guard let words = event["words"] as? [[String: Any]], !words.isEmpty,
              let processed = event["audio_processed"] as? Double, processed.isFinite else { return nil }
        var earliest = Double.infinity
        var latest = 0.0
        for word in words {
            guard let start = word["start"] as? Double, let end = word["end"] as? Double,
                  start.isFinite, end.isFinite, start >= 0, end >= start,
                  end <= min(processed + 0.08, 86_400) else { return nil }
            earliest = min(start, earliest)
            latest = max(end, latest)
        }
        let lower = Int((earliest * 16_000).rounded(.down))
        let upper = Int((latest * 16_000).rounded(.up))
        return lower < upper ? lower..<upper : nil
    }

    private static func pcm16LittleEndian(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * MemoryLayout<Int16>.size)
        for sample in samples {
            let finiteSample = sample.isFinite ? sample : 0
            let clipped = min(max(finiteSample, -1), 1)
            let value = clipped < 0
                ? Int16(clipped * 32_768)
                : Int16(clipped * 32_767)
            let bits = UInt16(bitPattern: value)
            data.append(UInt8(truncatingIfNeeded: bits))
            data.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        return data
    }

    private enum WorkerCompletion: Sendable {
        case senderFinished
        case receiverFinished
        case eofDrainExpired
    }

    private final class FinalCommit: Sendable {
        let number = Mutex<UInt64?>(nil)
    }
}

private actor PartialTranscriptCoalescer {
    private struct Pending: Sendable {
        let segmentID: String
        let text: String
    }

    private let interval: Duration = .milliseconds(120)
    private let clock = ContinuousClock()
    private let onTranscript: @MainActor @Sendable (NemotronTranscriptEvent) async throws -> Void
    private let cancelConnection: @Sendable () -> Void

    private var lastPublication: ContinuousClock.Instant?
    private var pending: Pending?
    private var timerTask: Task<Void, Never>?
    private var timerRevision: UInt64 = 0

    init(
        onTranscript: @escaping @MainActor @Sendable (NemotronTranscriptEvent) async throws -> Void,
        cancelConnection: @escaping @Sendable () -> Void
    ) {
        self.onTranscript = onTranscript
        self.cancelConnection = cancelConnection
    }

    func submit(segmentID: String, text: String) async throws {
        let now = clock.now
        if let lastPublication {
            let elapsed = lastPublication.duration(to: now)
            if elapsed < interval {
                pending = Pending(segmentID: segmentID, text: text)
                scheduleFlush(after: interval - elapsed)
                return
            }
        }

        invalidateTimer()
        lastPublication = now
        try await onTranscript(.partial(segmentID: segmentID, text: text))
    }

    func finishSegment() {
        invalidateTimer()
        lastPublication = nil
    }

    func cancel() {
        invalidateTimer()
        lastPublication = nil
    }

    private func scheduleFlush(after delay: Duration) {
        guard timerTask == nil else { return }
        timerRevision &+= 1
        let revision = timerRevision
        timerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.flush(revision: revision)
        }
    }

    private func flush(revision: UInt64) async {
        guard revision == timerRevision, let pending else { return }
        timerTask = nil
        self.pending = nil
        lastPublication = clock.now
        do {
            try await onTranscript(.partial(segmentID: pending.segmentID, text: pending.text))
        } catch {
            cancelConnection()
        }
    }

    private func invalidateTimer() {
        timerRevision &+= 1
        timerTask?.cancel()
        timerTask = nil
        pending = nil
    }
}

final class NemotronRecognitionSession: @unchecked Sendable {
    fileprivate let socket: LocalNemotronWebSocket

    fileprivate init(socket: LocalNemotronWebSocket) {
        self.socket = socket
    }

    var recognitionDetails: [String: String] { socket.recognitionDetails }

    func cancel() {
        socket.cancel()
    }
}

private struct NemotronEvent {
    let type: String
    let object: [String: Any]
}

enum NemotronSpeechError: LocalizedError, Sendable {
    case serviceUnavailable(String)
    case redirectRejected
    case incompatibleServer(String)
    case server(code: String?, message: String)
    case handshakeTimedOut
    case eofDrainTimedOut
    case incompatibleCaptureFormat(Int)

    private static let startupInstruction =
        "请在这台 Mac 上启动 NeMo-Speech.cpp v0.3.0 并加载 Nemotron 3.5 流式模型。" +
        "服务声明 full_partial_transcript 时显示实时草稿；未声明时仍可显示最终字幕，但不显示增量草稿。"

    var errorDescription: String? {
        switch self {
        case let .serviceUnavailable(detail):
            "无法连接本机 Nemotron 识别服务（\(detail)）。\(Self.startupInstruction)"
        case .redirectRejected:
            "本机识别服务试图重定向 WebSocket 连接，已拒绝；请确认 127.0.0.1:8080 运行的是 NeMo-Speech.cpp v0.3.0。"
        case let .incompatibleServer(reason):
            "127.0.0.1:8080 上的服务与 NeMo-Speech.cpp v0.3.0 Nemotron 流式识别协议不兼容：\(reason)"
        case let .server(code, message):
            "本机 Nemotron 识别服务返回错误\(code.map { "（\($0)）" } ?? "")：\(message)。"
        case .handshakeTimedOut:
            "等待本机 Nemotron 服务完成 WebSocket 握手超时。\(Self.startupInstruction)"
        case .eofDrainTimedOut:
            "本机 Nemotron 服务未在时限内完成最后一段识别；请检查服务状态，必要时按以下方式重新启动：\(Self.startupInstruction)"
        case let .incompatibleCaptureFormat(sampleRate):
            "音频采集返回了 \(sampleRate) Hz 数据；Nemotron 实时输入要求 16 kHz。"
        }
    }
}

final class LocalNemotronWebSocket: @unchecked Sendable {
    private static let endpoint = URL(
        string: "ws://127.0.0.1:8080/v1/audio/transcriptions/realtime"
    )!
    private static let expectedModel = ".nemotron-3.5-asr-streaming-0.6b.q8_0.gguf"

    private let redirectDelegate = RedirectRejectingDelegate()
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private(set) var supportsFullPartialTranscript = false
    private(set) var recognitionDetails: [String: String] = [:]

    var rejectedRedirect: Bool { redirectDelegate.didRejectRedirect }
    var responseStatusCode: Int? { (task.response as? HTTPURLResponse)?.statusCode }

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        session = URLSession(
            configuration: configuration,
            delegate: redirectDelegate,
            delegateQueue: nil
        )
        task = session.webSocketTask(with: Self.endpoint)
        task.resume()
    }

    func open(
        language: SubtitleLanguage?,
        speechContexts: [NemotronSpeechContext],
        wordTimestamps: Bool
    ) async throws {
        let created = try await receiveHandshakeEvent()
        if created.type == "error" {
            throw serverFailure(created.object)
        }
        guard created.type == "session.created" else {
            throw NemotronSpeechError.incompatibleServer(
                "首个事件应为 session.created，实际收到 \(created.type)。"
            )
        }
        let session = created.object["session"] as? [String: Any]
        let format = session?["input_audio_format"] as? String
        let sampleRate = (session?["sample_rate"] as? NSNumber)?.intValue
        let model = session?["model"] as? String
        supportsFullPartialTranscript = session?["full_partial_transcript"] as? Bool ?? false
        guard format == "pcm16", sampleRate == 16_000, model == Self.expectedModel else {
            throw NemotronSpeechError.incompatibleServer(
                "session.created 必须声明 pcm16、16000 Hz 和模型 \(Self.expectedModel)。"
            )
        }

        try await sendJSON([
            "type": "session.update",
            "session": [
                "sample_rate": 16_000,
                "language": language?.nemotronCode ?? "auto",
                "endpointing_ms": 800,
                "word_timestamps": wordTimestamps,
                "speech_contexts": speechContexts.map { context in
                    ["phrases": context.phrases, "boost": context.boost] as [String: Any]
                },
            ],
        ])
        let updated = try await receiveHandshakeEvent()
        if updated.type == "error" {
            throw serverFailure(updated.object)
        }
        guard updated.type == "session.updated" else {
            throw NemotronSpeechError.incompatibleServer(
                "session.update 后应收到 session.updated，实际收到 \(updated.type)。"
            )
        }
        let applied = updated.object["session"] as? [String: Any]
        recognitionDetails = [
            "model": model ?? Self.expectedModel,
            "requestedLanguage": language?.nemotronCode ?? "auto",
            "backendLanguage": applied?["language"] as? String ?? "unreported",
            "requestedEndpointingMs": "800",
            "requestedWordTimestamps": String(wordTimestamps),
            "fullPartialTranscript": String(supportsFullPartialTranscript)
        ]
    }

    func sendAudio(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func sendInputCommit() async throws {
        try await sendJSON(["type": "input_audio_buffer.commit"])
    }

    fileprivate func receiveEvent() async throws -> NemotronEvent {
        try parseEvent(try await receiveText())
    }

    func finish() {
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }

    func cancel() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    private func receiveHandshakeEvent() async throws -> NemotronEvent {
        do {
            let text = try await withThrowingTaskGroup(of: HandshakeResult.self) { group in
                group.addTask { .message(try await self.receiveText()) }
                group.addTask {
                    try await Task.sleep(for: NemotronSpeechRecognizer.handshakeTimeout)
                    return .timedOut
                }
                do {
                    guard let result = try await group.next() else {
                        throw NemotronSpeechError.handshakeTimedOut
                    }
                    switch result {
                    case let .message(text):
                        group.cancelAll()
                        return text
                    case .timedOut:
                        self.cancel()
                        group.cancelAll()
                        throw NemotronSpeechError.handshakeTimedOut
                    }
                } catch {
                    self.cancel()
                    group.cancelAll()
                    throw error
                }
            }
            return try parseEvent(text)
        } catch {
            if rejectedRedirect {
                throw NemotronSpeechError.redirectRejected
            }
            throw error
        }
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else {
            throw NemotronSpeechError.incompatibleServer("无法编码 JSON 请求。")
        }
        try await task.send(.string(text))
    }

    private func receiveText() async throws -> String {
        switch try await task.receive() {
        case let .string(text):
            return text
        case let .data(data):
            guard let text = String(data: data, encoding: .utf8) else {
                throw NemotronSpeechError.incompatibleServer("服务返回了非 UTF-8 JSON 消息。")
            }
            return text
        @unknown default:
            throw NemotronSpeechError.incompatibleServer("服务返回了未知 WebSocket 消息类型。")
        }
    }

    private func parseEvent(_ text: String) throws -> NemotronEvent {
        guard let data = text.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            throw NemotronSpeechError.incompatibleServer("服务返回了无法识别的 JSON 事件。")
        }
        return NemotronEvent(type: type, object: object)
    }

    private enum HandshakeResult: Sendable {
        case message(String)
        case timedOut
    }
}

private func serverFailure(_ object: [String: Any]) -> NemotronSpeechError {
    let error = object["error"] as? [String: Any] ?? object
    let code = error["code"] as? String ?? error["type"] as? String
    let message = error["message"] as? String ?? "未提供错误详情"
    return .server(code: code, message: message)
}

private final class RedirectRejectingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var rejected = false

    var didRejectRedirect: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rejected
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        rejected = true
        lock.unlock()
        completionHandler(nil)
    }
}

private extension SubtitleLanguage {
    var nemotronCode: String {
        switch self {
        case .english: "en"
        case .mandarinChinese: "zh"
        }
    }
}
