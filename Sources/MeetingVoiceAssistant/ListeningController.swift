import Combine
import Foundation
import MeetingCapture
import MeetingCore
import Synchronization

@MainActor
private final class QwenSessionState {
    var useFallback = false
    var triedRecovery = false
    var activeFinals = 0
}

struct ListeningTelemetry: Equatable, Sendable {
    var generation: UInt64
    var lastFrameAt: TimeInterval? = nil
    var lastSignalAt: TimeInterval? = nil
    var latestPeak: Float? = nil
    var lastTranscriptAt: TimeInterval? = nil
}

@MainActor
final class ListeningController: ObservableObject {
    private struct Request: Equatable, Sendable {
        let source: SubtitleAudioSource?
        let generation: UInt64
        let fallbackSource: SubtitleAudioSource?
        let recoveryFailure: String?
    }

    private enum CaptureCompletion: Sendable {
        case cancelled
        case finished
        case failed(opened: Bool, allowSourceFallback: Bool, message: String)
    }

    @Published private(set) var recognitionMode = MeetingRecognitionMode(
        rawValue: UserDefaults.standard.string(forKey: "meetingRecognitionMode") ?? ""
    ) ?? .chinese
    @Published private(set) var recognitionModel: MeetingRecognitionModel = .automatic
    var selectedRecognitionEngine: MeetingRecognitionModel { recognitionModel.resolved(for: recognitionMode) }
    @Published private(set) var activeRecognition = ""
    @Published private(set) var requestedSource: SubtitleAudioSource = .both
    @Published private(set) var isMeetingOpen = false
    @Published private(set) var isListening = false
    @Published private(set) var isStarting = false
    @Published private(set) var isStopping = false
    @Published private(set) var isReconnectingCaptions = false
    @Published private(set) var hasReceivedSamples = false
    @Published private(set) var failureMessage: String?
    @Published private(set) var meetingEndReminder: Date?
    private var lifecycle: MeetingLifecycle?
    private var lifecycleTask: Task<Void, Never>?
    private var requestedEnd: (date: Date, reason: String)?
    private(set) var telemetry: ListeningTelemetry
    nonisolated private let whisperInputEnabled = Mutex(false)
    @Published var enableWhisperCorrection = false {
        didSet {
            whisperInputEnabled.withLock { $0 = enableWhisperCorrection }
            if !enableWhisperCorrection { whisperCorrection.end() }
        }
    }
    let whisperCorrection: WhisperCorrectionController

    var isBusy: Bool {
        isListening || isStarting || isStopping || activeCaptureTask != nil
    }

    var statusText: String {
        if isStopping && isStarting {
            return "正在切换音源…"
        }
        if isStopping {
            return "正在停止监听…"
        }
        if isStarting {
            return "正在启动\(requestedSource.displayName)…"
        }
        if isListening {
            return "正在监听\(requestedSource.displayName) · \(hasReceivedSamples ? "已收到音频样本" : "等待音频样本")"
        }
        if isMeetingOpen { return "会议中 · 已暂停监听" }
        return "监听已停止 · 音源：\(requestedSource.displayName)\(hasReceivedSamples ? " · 本次已收到音频样本" : "")"
    }

    private let subtitleStore: SubtitleStore
    private let recognizer = NemotronSpeechRecognizer()
    private var desiredRequest: Request
    private var activeCaptureRequest: Request?
    private var activeCaptureTask: Task<CaptureCompletion, Never>?
    private var activeFinishRequest: Request?
    private var activeFinishAction: (@Sendable () -> Void)?
    private var gracefulStopRequest: Request?
    private var reconcilerTask: Task<Void, Never>?
    private var lastRunningSource: SubtitleAudioSource?
    private var qwenDraftTask: Task<Void, Never>?
    private var qwenDraftRequestID: UUID?
    private var qwenDraftGeneration: UInt64?
    private var qwenDraftWindowStart: Int?
    private var qwenDraftText: String?
    private var qwenDraftStableText = ""
    private var qwenDraftsDisabledGeneration: UInt64?
    private var activeCaptionFeed: CaptionFeed?
    private var pendingCaptionFrames: CaptionFeed.Stream?
    private var recordingToReattach: RecordingSession?
    var canReconnectCaptions: Bool { isListening && !isStopping && activeCaptionFeed?.ended == false }

    func reconnectCaptions() {
        guard canReconnectCaptions else { return }
        rotateCaptionFeed()
    }

    private func rotateCaptionFeed() {
        guard !isStopping, let feed = activeCaptionFeed, !feed.ended, pendingCaptionFrames == nil else { return }
        pendingCaptionFrames = feed.start()
        if failureMessage?.hasPrefix("Qwen MLX") == true { failureMessage = nil }
        isReconnectingCaptions = true
        subtitleStore.meetingArchive?.record("captionHandoffRequested", ["engine": selectedRecognitionEngine.rawValue])
    }

    init(subtitleStore: SubtitleStore) {
        self.subtitleStore = subtitleStore
        whisperCorrection = WhisperCorrectionController(store: subtitleStore)
        telemetry = ListeningTelemetry(generation: subtitleStore.state.generation)
        desiredRequest = Request(
            source: nil,
            generation: subtitleStore.state.generation,
            fallbackSource: nil,
            recoveryFailure: nil
        )
    }

    func selectRecognitionMode(_ mode: MeetingRecognitionMode) {
        guard !isStopping, recognitionMode != mode else { return }
        let previous = selectedRecognitionEngine
        recognitionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "meetingRecognitionMode")
        if previous != selectedRecognitionEngine { rotateCaptionFeed() }
    }

    func selectRecognitionModel(_ model: MeetingRecognitionModel) {
        guard !isStopping, recognitionModel != model else { return }
        let previous = selectedRecognitionEngine
        recognitionModel = model
        saveRecognitionModel()
        if previous != selectedRecognitionEngine { rotateCaptionFeed() }
    }

    func selectEnglishRealtime() {
        guard !isStopping else { return }
        let previous = selectedRecognitionEngine
        recognitionMode = .english
        recognitionModel = .automatic
        UserDefaults.standard.set(MeetingRecognitionMode.english.rawValue, forKey: "meetingRecognitionMode")
        saveRecognitionModel()
        if previous != selectedRecognitionEngine { rotateCaptionFeed() }
    }

    private func saveRecognitionModel() {
        guard isMeetingOpen else { return }
        UserDefaults.standard.set(["meeting": subtitleStore.meetingID.uuidString, "model": recognitionModel.rawValue],
                                  forKey: "meetingRecognitionOverride")
    }

    func start(source: SubtitleAudioSource? = nil) {
        guard !isBusy else { return }
        if !isMeetingOpen {
            subtitleStore.beginMeeting(saveLocally: true, independentRecording: true)
            isMeetingOpen = true
            saveRecognitionModel()
            startLifecycle()
        } else {
            subtitleStore.meetingArchive?.record("captureResumed", ["source": (source ?? requestedSource).rawValue])
        }
        accept(
            source: source ?? requestedSource,
            fallbackSource: nil,
            recoveryFailure: nil,
            preserveFailure: false
        )
    }

    func restoreRecording(_ session: RecordingSession?) {
        guard let archive = subtitleStore.meetingArchive else { return }
        isMeetingOpen = true
        if let saved = UserDefaults.standard.dictionary(forKey: "meetingRecognitionOverride"),
           saved["meeting"] as? String == subtitleStore.meetingID.uuidString,
           let value = saved["model"] as? String, let model = MeetingRecognitionModel(rawValue: value) {
            recognitionModel = model
        }
        if let source = session.flatMap({ SubtitleAudioSource(rawValue: $0.source) }) { requestedSource = source }
        let now = Date()
        let saved = MeetingLifecycle.read(in: archive.directory)
        if let started = subtitleStore.meetingStartedAt,
           now.timeIntervalSince(started) >= MeetingLifecycle.initialDuration {
            let expiry = started.addingTimeInterval(MeetingLifecycle.initialDuration)
            let expected = saved?.deadline ?? expiry
            if let session, session.isRunning(in: archive.directory) {
                RecordingConnection(directory: archive.directory, session: session).requestStop()
            }
            endMeeting(reason: "interrupted_timeout", at: min(expiry, expected))
            return
        }
        startLifecycle()
        guard let session else { return }
        let startedRecently = session.workerPID(in: archive.directory) == nil
            && !FileManager.default.fileExists(atPath: session.file("result", in: archive.directory).path)
            && Date().timeIntervalSince(session.startedAt) < 15
        guard session.isRunning(in: archive.directory) || startedRecently else { return }
        recordingToReattach = session
        archive.record("recorderReattached", ["run": session.run.uuidString])
        accept(source: requestedSource, fallbackSource: nil, recoveryFailure: nil, preserveFailure: false)
    }

    private func startLifecycle() {
        lifecycleTask?.cancel()
        meetingEndReminder = nil
        guard let start = subtitleStore.meetingStartedAt, let archive = subtitleStore.meetingArchive else { return }
        lifecycle = MeetingLifecycle.read(in: archive.directory) ?? MeetingLifecycle(started: start, now: .now)
        lifecycleTask = Task { [weak self, archive] in
            await archive.settle()
            guard !Task.isCancelled else { return }
            var lastHeartbeat = Date.distantPast
            while !Task.isCancelled {
                let now = Date()
                guard let end = self?.lifecycleTick(at: now, heartbeat: now.timeIntervalSince(lastHeartbeat) >= 15) else { return }
                if end { lastHeartbeat = now }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private func lifecycleTick(at now: Date, heartbeat: Bool) -> Bool? {
        guard isMeetingOpen, var lifecycle, let archive = subtitleStore.meetingArchive else { return nil }
        if now >= lifecycle.deadline {
            endMeeting(reason: "unanswered_timeout", at: lifecycle.deadline)
            return nil
        }
        if now >= lifecycle.reminderAt && meetingEndReminder == nil { meetingEndReminder = lifecycle.deadline }
        if heartbeat {
            lifecycle.heartbeat(at: now)
            self.lifecycle = lifecycle
            try? lifecycle.save(in: archive.directory)
        }
        return heartbeat
    }

    func deferMeetingEnd() {
        guard var lifecycle, let archive = subtitleStore.meetingArchive, meetingEndReminder != nil else { return }
        lifecycle.deferReminder(at: .now)
        self.lifecycle = lifecycle
        meetingEndReminder = nil
        try? lifecycle.save(in: archive.directory)
    }

    func endMeeting(reason: String = "manual", at date: Date = .now) {
        guard isMeetingOpen else { return }
        isMeetingOpen = false
        lifecycleTask?.cancel()
        lifecycleTask = nil
        meetingEndReminder = nil
        requestedEnd = (date, reason)
        stop()
    }

    private func finalizeMeeting() {
        guard !isMeetingOpen else { return }
        recognitionModel = .automatic
        if let end = requestedEnd {
            requestedEnd = nil
            subtitleStore.finishMeeting(at: end.date, reason: end.reason)
        } else {
            subtitleStore.finishMeeting()
        }
    }

    func stop() {
        guard gracefulStopRequest == nil else { return }
        if isMeetingOpen, isBusy {
            subtitleStore.meetingArchive?.record("capturePaused", ["source": requestedSource.rawValue])
        }
        if let request = activeCaptureRequest,
           request == desiredRequest,
           activeFinishRequest == request,
           let finish = activeFinishAction {
            gracefulStopRequest = request
            isListening = false
            isStarting = false
            isStopping = true
            failureMessage = nil
            finish()
            return
        }
        if let saved = recordingToReattach, let directory = subtitleStore.meetingArchive?.directory {
            RecordingConnection(directory: directory, session: saved).requestStop()
            recordingToReattach = nil
        }

        guard desiredRequest.source != nil || isStarting || isListening || activeCaptureTask != nil else {
            finalizeMeeting()
            return
        }
        finalizeMeeting()
        subtitleStore.send(.changeSource(nil))
        let generation = subtitleStore.state.generation
        resetTelemetry(generation: generation)
        desiredRequest = Request(
            source: nil,
            generation: generation,
            fallbackSource: nil,
            recoveryFailure: nil
        )
        isListening = false
        isStarting = false
        isStopping = activeCaptureTask != nil
        failureMessage = nil
        clearFinishAction()
        gracefulStopRequest = nil
        activeCaptureTask?.cancel()
        ensureReconciler()
    }

    func selectSource(_ source: SubtitleAudioSource) {
        guard gracefulStopRequest == nil else { return }
        guard source != requestedSource else { return }
        requestedSource = source

        let hasListeningIntent = isListening || isStarting || desiredRequest.source != nil
        guard hasListeningIntent else { return }

        let fallback = isListening ? lastRunningSource : desiredRequest.fallbackSource
        accept(
            source: source,
            fallbackSource: fallback == source ? nil : fallback,
            recoveryFailure: nil,
            preserveFailure: false
        )
    }

    func stopAndSettle() async {
        stop()
        while let task = reconcilerTask {
            await task.value
        }
        await subtitleStore.meetingArchive?.settle()
    }

    private func accept(
        source: SubtitleAudioSource,
        fallbackSource: SubtitleAudioSource?,
        recoveryFailure: String?,
        preserveFailure: Bool
    ) {
        clearFinishAction()
        gracefulStopRequest = nil
        activeRecognition = ""
        isReconnectingCaptions = false
        whisperCorrection.end()
        subtitleStore.send(.changeSource(source))
        let generation = subtitleStore.state.generation
        resetTelemetry(generation: generation)
        desiredRequest = Request(
            source: source,
            generation: generation,
            fallbackSource: fallbackSource,
            recoveryFailure: recoveryFailure
        )
        requestedSource = source
        isListening = false
        isStarting = true
        isStopping = activeCaptureTask != nil
        hasReceivedSamples = false
        if !preserveFailure {
            failureMessage = nil
        }
        activeCaptureTask?.cancel()
        ensureReconciler()
    }

    private func ensureReconciler() {
        guard reconcilerTask == nil else { return }
        reconcilerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.reconcile()
        }
    }

    private func reconcile() async {
        defer { reconcilerTask = nil }

        while !Task.isCancelled {
            if let task = activeCaptureTask, let request = activeCaptureRequest {
                let completion = await task.value
                if activeCaptureRequest == request {
                    activeCaptureTask = nil
                    activeCaptureRequest = nil
                    clearFinishAction(for: request)
                }
                guard isCurrent(request) else { continue }
                handle(completion, for: request)
                continue
            }

            guard desiredRequest.source != nil else {
                isListening = false
                isStarting = false
                isStopping = false
                break
            }

            let request = desiredRequest
            isStarting = true
            isStopping = false
            activeCaptureRequest = request
            activeCaptureTask = Task { @MainActor [weak self] in
                guard let self else { return .cancelled }
                return await self.capture(request)
            }
        }
    }

    private func capture(_ request: Request) async -> CaptureCompletion {
        guard let source = request.source, let archive = subtitleStore.meetingArchive else { return .cancelled }
        await archive.settle()
        guard isCurrent(request), !Task.isCancelled else { return .cancelled }
        let saved = recordingToReattach
        recordingToReattach = nil
        let connection: RecordingConnection
        do {
            if let saved, saved.source == source.rawValue {
                connection = RecordingConnection(directory: archive.directory, session: saved)
            } else {
                if let saved {
                    let old = RecordingConnection(directory: archive.directory, session: saved)
                    old.requestStop()
                    await old.waitForStop()
                    guard isCurrent(request), !Task.isCancelled else { return .cancelled }
                }
                connection = try RecordingConnection.start(in: archive.directory, meeting: subtitleStore.meetingID,
                                                           source: source, generation: request.generation)
            }
        } catch {
            return .failed(opened: false, allowSourceFallback: true, message: error.localizedDescription)
        }
        registerFinishAction({ connection.requestStop() }, for: request)
        let (frames, output) = AsyncThrowingStream<SystemAudioFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(24))
        let reader = Task.detached(priority: .userInitiated) { [weak self] in
            await connection.readFrames(generation: request.generation, reattaching: saved?.run == connection.session.run,
                                        observe: { archive.observeRecordingFrame(offset: $0.offset, count: $0.count, time: $0.time) },
                                        laneFailure: { [weak self] detail in
                                            archive.record("audioLaneEnded", ["reason": detail])
                                            Task { @MainActor in
                                                guard let self, self.isCurrent(request) else { return }
                                                self.failureMessage = "一路音频不可用，继续录制可用音源。\(detail)"
                                            }
                                        },
                                        diagnostics: { archive.record("audioIndexSubscriber", $0) },
                                        into: output)
        }
        var failure: (any Error)?
        do {
            try await runCapture(frames, for: request)
        } catch {
            failure = error
        }
        connection.requestStop()
        reader.cancel()
        await reader.value
        await Task.detached(priority: .utility) { await connection.waitForStop() }.value
        if Task.isCancelled || !isCurrent(request) { return .cancelled }
        if gracefulStopRequest == request && failure == nil { return .finished }
        return .failed(opened: isListening, allowSourceFallback: gracefulStopRequest != request,
                       message: failure?.localizedDescription ?? "音频采集已结束。")
    }

    final class CaptionFeed: Sendable {
        typealias Stream = AsyncThrowingStream<SystemAudioFrame, Error>
        private struct State: Sendable {
            var latestEnd: UInt64 = 0
            var continuation: Stream.Continuation?
            var ended = false
            var error: (any Error)?
        }

        private let state = Mutex(State())
        var ended: Bool { state.withLock { $0.ended } }
        var error: (any Error)? { state.withLock { $0.error } }

        func start() -> Stream {
            let (stream, continuation) = Stream.makeStream(bufferingPolicy: .bufferingNewest(3_200))
            state.withLock {
                $0.continuation?.finish()
                $0.continuation = continuation
                if $0.ended { continuation.finish(throwing: $0.error) }
            }
            return stream
        }

        @discardableResult
        func append(_ frame: SystemAudioFrame) -> SystemAudioFrame? {
            state.withLock {
                $0.latestEnd = frame.sampleOffset + UInt64(frame.samples.count)
                if case let .dropped(discarded) = $0.continuation?.yield(frame) { return discarded }
                return nil
            }
        }

        func backlog(after frame: SystemAudioFrame) -> TimeInterval {
            let end = frame.sampleOffset + UInt64(frame.samples.count)
            return state.withLock { Double(max(end, $0.latestEnd) - end) / 16_000 }
        }

        func finish(_ error: (any Error)? = nil) {
            state.withLock {
                $0.ended = true
                $0.error = error
                $0.continuation?.finish(throwing: error)
            }
        }
    }

    private func runCapture(_ frames: AsyncThrowingStream<SystemAudioFrame, Error>, for request: Request) async throws {
        guard let source = request.source, isCurrent(request) else { throw CancellationError() }
        if qwenDraftsDisabledGeneration != request.generation {
            qwenDraftsDisabledGeneration = nil
        }
        subtitleStore.recordSource(source)
        let feed = CaptionFeed()
        let captionFrames = feed.start()
        activeCaptionFeed = feed
        defer {
            activeCaptionFeed = nil
            pendingCaptionFrames = nil
        }
        let archive = subtitleStore.meetingArchive
        let ingress = Task.detached(priority: .userInitiated) {
            var dropped = 0
            var dropBatch = 0
            var firstDrop: UInt64?
            var lastReport = ProcessInfo.processInfo.systemUptime
            defer {
                if dropped > 0 { archive?.record("captionFramesDropped", ["count": dropped]) }
            }
            do {
                for try await frame in frames {
                    try Task.checkCancellation()
                    if let lost = feed.append(frame) {
                        dropped += 1
                        dropBatch += 1
                        if firstDrop == nil { firstDrop = lost.sampleOffset }
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - lastReport >= 5 {
                            archive?.record("captionQueueDrops", ["count": UInt64(dropBatch),
                                "firstSample": firstDrop ?? lost.sampleOffset,
                                "lastSample": lost.sampleOffset + UInt64(lost.samples.count)])
                            firstDrop = nil
                            dropBatch = 0
                            lastReport = now
                        }
                    }
                }
                feed.finish()
            } catch {
                feed.finish(error)
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await runCaptionFeed(feed, frames: captionFrames, archive: archive, for: request)
            } onCancel: {
                ingress.cancel()
            }
        } catch {
            ingress.cancel()
            await ingress.value
            throw error
        }
        ingress.cancel()
        await ingress.value
    }

    private func runCaptionFeed(
        _ feed: CaptionFeed, frames initialFrames: CaptionFeed.Stream,
        archive: MeetingArchive?, for request: Request
    ) async throws {
        var captionFrames = initialFrames
        var retryDelay = 1
        while true {
            try Task.checkCancellation()
            var failure: (any Error)?
            do {
                try await runCaptionEngine(selectedRecognitionEngine, frames: captionFrames, archive: archive, for: request)
            } catch {
                try Task.checkCancellation()
                guard isCurrent(request) else { throw CancellationError() }
                failure = error
            }
            if let captureError = feed.error { throw captureError }
            if let next = pendingCaptionFrames {
                if let draft = subtitleStore.state.temporarySubtitle, draft.identity.generation == request.generation {
                    subtitleStore.send(.clearTemporary(generation: request.generation, segmentID: draft.identity.segmentID))
                }
                pendingCaptionFrames = nil
                captionFrames = next
                retryDelay = 1
                if let failure { archive?.record("captionHandoffTailError", ["reason": failure.localizedDescription]) }
                continue
            }
            if feed.ended || gracefulStopRequest == request {
                if let failure, gracefulStopRequest != request { throw failure }
                return
            }

            isReconnectingCaptions = true
            archive?.record("captionReconnect", ["reason": failure?.localizedDescription ?? "caption_stream_ended"])
            captionFrames = feed.start()
            try await Task.sleep(for: .seconds(retryDelay))
            retryDelay = min(retryDelay * 2, 5)
        }
    }

    private func runCaptionEngine(_ engine: MeetingRecognitionModel, frames: CaptionFeed.Stream,
                                  archive: MeetingArchive?, for request: Request) async throws {
        if engine == .qwen {
            let backend: QwenCaptionRecognizer.Backend?
            do {
                backend = try await QwenCaptionRecognizer.Backend.start()
            } catch {
                try Task.checkCancellation()
                backend = nil
                failureMessage = "Qwen MLX 暂不可用，已切至 Nemotron 3.5。"
                archive?.record("qwenStartupFallback", ["reason": error.localizedDescription])
            }
            if let backend {
                defer { backend.close() }
                try await drainQwen(frames, backend: backend, for: request)
                return
            }
        }

        let connection = try await recognizer.connect(language: nil, speechContexts: [], wordTimestamps: true)
        defer { connection.cancel() }
        try await drain(frames, using: connection, for: request)
    }

    private func registerFinishAction(
        _ action: @escaping @Sendable () -> Void,
        for request: Request
    ) {
        guard activeCaptureRequest == request, isCurrent(request) else { return }
        activeFinishRequest = request
        activeFinishAction = action
    }

    private func clearFinishAction(for request: Request? = nil) {
        guard request == nil || activeFinishRequest == request else { return }
        activeFinishRequest = nil
        activeFinishAction = nil
    }

    private func drain(
        _ frames: AsyncThrowingStream<SystemAudioFrame, Error>,
        using connection: NemotronRecognitionSession,
        for request: Request
    ) async throws {
        guard isCurrent(request), let source = request.source else {
            throw CancellationError()
        }
        let correction = whisperCorrection
        defer { correction.end() }
        let connectionPrefix = UUID().uuidString + ":"
        do {
            try await recognizer.transcribe(
                frames: frames,
                generation: request.generation,
                session: connection,
                onReady: { [weak self] in
                    guard let self, self.isCurrent(request) else { throw CancellationError() }
                    self.captionReady(source: source, engine: "Nemotron 3.5", for: request)
                    self.subtitleStore.meetingArchive?.record("recognitionHandshake", connection.recognitionDetails)
                },
                onFirstSamples: { [weak self] in
                    guard let self, self.isCurrent(request) else { throw CancellationError() }
                    self.hasReceivedSamples = true
                },
                onFrameTelemetry: { [weak self] frameAt, peak, signalAt in
                    guard let self,
                          self.isCurrent(request),
                          self.telemetry.generation == request.generation
                    else { throw CancellationError() }
                    self.telemetry.lastFrameAt = frameAt
                    self.telemetry.latestPeak = peak
                    if let signalAt {
                        self.telemetry.lastSignalAt = signalAt
                    }
                },
                onPCM: { [weak self] samples, sampleOffset in
                    guard let self, self.whisperInputEnabled.withLock({ $0 }) else { return }
                    await self.receiveWhisperAudio(samples, sampleOffset: sampleOffset, for: request)
                },
                onTranscript: { [weak self] event in
                    guard let self, self.isCurrent(request) else { throw CancellationError() }
                    self.publish(event, for: request, source: source, prefix: connectionPrefix)
                }
            )
        } catch {
            if gracefulStopRequest == request, correction.isEnabled, !Task.isCancelled {
                await correction.finish(language: nil)
            }
            throw error
        }
        if enableWhisperCorrection && correction.isEnabled && !Task.isCancelled { await correction.finish(language: nil) }
    }

    private func captionReady(source: SubtitleAudioSource, engine: String, for request: Request) {
        activeRecognition = engine
        isStarting = false
        isStopping = false
        isListening = true
        isReconnectingCaptions = pendingCaptionFrames != nil
        lastRunningSource = source
        if failureMessage == nil || request.recoveryFailure != nil {
            failureMessage = request.recoveryFailure.map { "\($0) 已恢复到\(source.displayName)。" }
        }
    }

    private func publish(_ event: NemotronTranscriptEvent, for request: Request, source: SubtitleAudioSource, prefix: String) {
        switch event {
        case let .partial(segmentID, text):
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                recordTranscript(generation: request.generation)
            }
            subtitleStore.send(.partial(
                generation: request.generation,
                segmentID: prefix + segmentID,
                text: text
            ))
        case let .completed(segmentID, transcript, audioRange, audioHostRange, speaker):
            if !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                recordTranscript(generation: request.generation)
            }
            let id = prefix + segmentID
            subtitleStore.send(.commit(
                generation: request.generation, segmentID: id, text: transcript,
                timing: subtitleStore.subtitleTiming(audioHostRange: audioHostRange),
                speaker: source == .systemAudio ? "远端" : speaker
            ))
            if enableWhisperCorrection && whisperCorrection.isEnabled {
                whisperCorrection.submit(identity: .init(generation: request.generation, segmentID: id),
                                  audioRange: audioRange, language: nil)
            }
        case let .clearTemporary(segmentID):
            subtitleStore.send(.clearTemporary(
                generation: request.generation,
                segmentID: prefix + segmentID
            ))
        }
    }

    private func scheduleQwenDraft(
        _ delta: QwenCaptionRecognizer.DraftDelta,
        backend: QwenCaptionRecognizer.Backend,
        terms: [String],
        for request: Request,
        source: SubtitleAudioSource,
        prefix: String
    ) {
        guard qwenDraftsDisabledGeneration != request.generation,
              qwenDraftTask == nil,
              qwenDraftRequestID == nil,
              isCurrent(request)
        else { return }
        if let qwenDraftWindowStart, qwenDraftWindowStart != delta.windowStart { return }

        let requestID = UUID()
        qwenDraftGeneration = request.generation
        qwenDraftWindowStart = delta.windowStart
        qwenDraftRequestID = requestID
        qwenDraftTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.qwenDraftRequestID == requestID {
                    self.qwenDraftRequestID = nil
                    self.qwenDraftTask = nil
                }
            }
            do {
                let result = try await backend.transcribeDraft(delta, terms: terms)
                guard !Task.isCancelled,
                      self.isCurrent(request),
                      self.qwenDraftRequestID == requestID,
                      self.qwenDraftGeneration == request.generation,
                      self.qwenDraftWindowStart == delta.windowStart
                else { return }
                self.updateQwenDraft(result, start: delta.windowStart, for: request,
                                     source: source, prefix: prefix)
            } catch {
                guard !Task.isCancelled,
                      self.isCurrent(request),
                      self.qwenDraftRequestID == requestID,
                      self.qwenDraftGeneration == request.generation,
                      self.qwenDraftWindowStart == delta.windowStart
                else { return }
                self.qwenDraftsDisabledGeneration = request.generation
                self.clearQwenDraftDisplay(start: delta.windowStart, for: request, prefix: prefix)
            }
        }
    }

    private func updateQwenDraft(
        _ result: QwenCaptionRecognizer.DraftResult,
        start: Int,
        for request: Request,
        source: SubtitleAudioSource,
        prefix: String
    ) {
        let provisionalEnding = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "。！？；，、.!?;,"))
        let raw = result.text.trimmingCharacters(in: provisionalEnding)
        let stable = result.stableText.trimmingCharacters(in: provisionalEnding)
        if stable.hasPrefix(qwenDraftStableText) {
            qwenDraftStableText = stable
        }
        let candidate = raw.hasPrefix(qwenDraftStableText) ? raw : qwenDraftStableText
        guard !candidate.isEmpty, candidate != qwenDraftText else { return }
        publish(.partial(segmentID: String(start), text: candidate), for: request,
                source: source, prefix: prefix)
        qwenDraftText = candidate
    }

    private func clearQwenDraftDisplay(start: Int, for request: Request, prefix: String) {
        guard qwenDraftGeneration == request.generation,
              qwenDraftWindowStart == start
        else { return }
        if qwenDraftText != nil {
            subtitleStore.send(.clearTemporary(generation: request.generation,
                                               segmentID: prefix + String(start)))
        }
        qwenDraftText = nil
        qwenDraftStableText = ""
    }

    private func finishQwenDraftWindow(start: Int, for request: Request, prefix: String,
                                       keepVisible: Bool = false) async {
        guard qwenDraftGeneration == request.generation,
              qwenDraftWindowStart == start
        else { return }
        let pending = qwenDraftTask
        qwenDraftRequestID = nil
        qwenDraftWindowStart = nil
        if !keepVisible, qwenDraftText != nil {
            subtitleStore.send(.clearTemporary(generation: request.generation,
                                               segmentID: prefix + String(start)))
        }
        qwenDraftText = nil
        qwenDraftStableText = ""
        await pending?.value
        if qwenDraftGeneration == request.generation,
           qwenDraftRequestID == nil,
           qwenDraftWindowStart == nil {
            qwenDraftTask = nil
            qwenDraftGeneration = nil
        }
    }

    private func cancelQwenDrafts(for request: Request, prefix: String) {
        guard qwenDraftGeneration == request.generation else { return }
        if qwenDraftText != nil, let start = qwenDraftWindowStart {
            subtitleStore.send(.clearTemporary(generation: request.generation,
                                               segmentID: prefix + String(start)))
        }
        qwenDraftRequestID = nil
        qwenDraftTask?.cancel()
        qwenDraftTask = nil
        qwenDraftGeneration = nil
        qwenDraftWindowStart = nil
        qwenDraftText = nil
        qwenDraftStableText = ""
    }

    private func drainQwen(_ frames: CaptionFeed.Stream, backend: QwenCaptionRecognizer.Backend, for request: Request) async throws {
        guard let source = request.source, isCurrent(request) else { throw CancellationError() }
        captionReady(source: source, engine: "Qwen3-ASR 1.7B · MLX", for: request)
        let archive = subtitleStore.meetingArchive
        archive?.record("recognitionHandshake", ["model": "qwen3-asr-1.7b-8bit", "language": "auto"])
        let prefix = UUID().uuidString + ":"
        let fallbackSession = QwenCaptionRecognizer.localSession()
        let correction = whisperCorrection
        defer {
            cancelQwenDrafts(for: request, prefix: prefix)
            fallbackSession.invalidateAndCancel()
            correction.end()
        }
        var segmenter = QwenCaptionRecognizer.Segmenter()
        var lastTelemetry = -Double.infinity
        var lastOffset: Int?
        let session = QwenSessionState()
        let pressureFeed = activeCaptionFeed
        var lastPressureReport = -Double.infinity
        defer { if activeCaptionFeed === pressureFeed { subtitleStore.recognitionUnderPressure = false } }
        var pendingFinals: [Task<Void, any Error>] = []
        var lastFinalBackpressure = -Double.infinity
        defer { for task in pendingFinals { task.cancel() } }

        @MainActor func commit(_ window: QwenCaptionRecognizer.Window) async throws {
            try Task.checkCancellation()
            guard isCurrent(request) else { throw CancellationError() }
            let segmentID = String(window.range.lowerBound)
            var didCommit = false
            defer {
                if !didCommit, isCurrent(request) {
                    publish(.clearTemporary(segmentID: segmentID), for: request, source: source, prefix: prefix)
                }
            }
            await finishQwenDraftWindow(start: window.range.lowerBound, for: request, prefix: prefix,
                                        keepVisible: true)
            try Task.checkCancellation()
            guard isCurrent(request) else { throw CancellationError() }
            let result: QwenCaptionRecognizer.Result?
            if !session.useFallback {
                do {
                    var seen = Set<String>()
                    let terms = subtitleStore.meetingTerms.reversed().map(\.after).filter {
                        !$0.isEmpty && $0.count <= 80 && $0.rangeOfCharacter(from: .controlCharacters) == nil
                            && seen.insert($0.lowercased()).inserted
                    }.prefix(12)
                    result = try await backend.transcribe(window.samples, terms: Array(terms))
                    if session.triedRecovery && qwenDraftsDisabledGeneration == request.generation && isCurrent(request) {
                        qwenDraftsDisabledGeneration = nil
                        archive?.record("qwenRecovered", ["start": window.range.lowerBound])
                    }
                } catch {
                    try Task.checkCancellation()
                    let retryNextWindow = (error as? URLError)?.code == .timedOut && !session.triedRecovery
                    session.useFallback = !retryNextWindow
                    session.triedRecovery = true
                    qwenDraftsDisabledGeneration = request.generation
                    if session.useFallback {
                        backend.close()
                        activeRecognition = "Nemotron 3.5 · 回退"
                        failureMessage = "Qwen MLX 推理中断，已切至 Nemotron 3.5，录音继续。"
                    } else {
                        archive?.record("qwenRetryNextWindow", ["start": window.range.lowerBound])
                    }
                    archive?.record("qwenInferenceFallback", ["reason": error.localizedDescription])
                    result = try? await QwenCaptionRecognizer.fallback(window.samples, using: fallbackSession)
                }
            } else {
                result = try? await QwenCaptionRecognizer.fallback(window.samples, using: fallbackSession)
            }
            try Task.checkCancellation()
            guard isCurrent(request) else { throw CancellationError() }
            guard let result else {
                failureMessage = "这段音频暂未转写，已保留录音。"
                archive?.record("qwenWindowUntranscribed", ["start": window.range.lowerBound, "end": window.range.upperBound])
                return
            }
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            publish(.completed(segmentID: segmentID, transcript: result.text,
                               audioRange: window.range, audioHostRange: window.host, speaker: window.speaker),
                    for: request, source: source, prefix: prefix)
            didCommit = true
        }

        @MainActor func enqueueFinal(_ window: QwenCaptionRecognizer.Window) async throws {
            if pendingFinals.count >= 3 {
                let now = ProcessInfo.processInfo.systemUptime
                if session.activeFinals >= 3, now - lastFinalBackpressure >= 2 {
                    lastFinalBackpressure = now
                    archive?.record("qwenFinalQueueBackpressure", ["windows": session.activeFinals, "sampleOffset": window.range.lowerBound])
                }
                try await pendingFinals.removeFirst().value
            }
            let previous = pendingFinals.last
            session.activeFinals += 1
            pendingFinals.append(Task { @MainActor in
                defer { session.activeFinals -= 1 }
                try await previous?.value
                try await commit(window)
            })
        }

        @MainActor func flushFinals() async throws {
            while !pendingFinals.isEmpty { try await pendingFinals.removeFirst().value }
        }

        for try await frame in frames {
            try Task.checkCancellation()
            guard frame.generation == request.generation, frame.sampleRate == 16_000, !frame.samples.isEmpty else { continue }
            if !hasReceivedSamples { hasReceivedSamples = true }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastTelemetry >= 0.25 {
                let peak = frame.samples.reduce(Float.zero) { $1.isFinite ? max($0, abs($1)) : $0 }
                telemetry.lastFrameAt = now
                telemetry.latestPeak = peak
                if peak >= 0.01 { telemetry.lastSignalAt = now }
                lastTelemetry = now
            }
            let lag = pressureFeed?.backlog(after: frame) ?? 0
            let pressure = lag >= (subtitleStore.recognitionUnderPressure ? 1 : 3) || session.activeFinals >= 3
            if pressure != subtitleStore.recognitionUnderPressure || now - lastPressureReport >= 30 {
                archive?.record("recognitionPressure", ["backlogMs": Int(lag * 1000), "finals": session.activeFinals,
                                                        "throttled": pressure ? 1 : 0])
                lastPressureReport = now
                subtitleStore.recognitionUnderPressure = pressure
            }
            let offset = Int(frame.sampleOffset)
            let previousWindowStart = segmenter.currentWindowStart
            let ready = segmenter.append(frame)
            if let previousWindowStart,
               previousWindowStart != segmenter.currentWindowStart,
               !ready.contains(where: { $0.range.lowerBound == previousWindowStart }) {
                await finishQwenDraftWindow(start: previousWindowStart, for: request, prefix: prefix)
            }
            if let lastOffset, lastOffset != offset {
                if offset > lastOffset {
                    archive?.record("qwenWindowUntranscribed", ["start": lastOffset, "end": offset])
                }
                for window in ready where window.range.upperBound <= offset { try await enqueueFinal(window) }
                try await flushFinals()
                if correction.isEnabled {
                    await correction.finish(language: nil)
                    correction.end()
                }
            }
            if enableWhisperCorrection { receiveWhisperAudio(frame.samples, sampleOffset: offset, for: request) }
            for window in ready where lastOffset == nil || lastOffset == offset || window.range.upperBound > offset {
                try await enqueueFinal(window)
            }
            if session.activeFinals == 0, !pressure,
               qwenDraftTask == nil,
               qwenDraftRequestID == nil,
               qwenDraftsDisabledGeneration != request.generation,
               (qwenDraftWindowStart == nil || qwenDraftWindowStart == segmenter.currentWindowStart),
               let delta = segmenter.takeDraftDeltaIfReady() {
                var seen = Set<String>()
                let terms = subtitleStore.meetingTerms.reversed().map(\.after).filter {
                    !$0.isEmpty && $0.count <= 80 && $0.rangeOfCharacter(from: .controlCharacters) == nil
                        && seen.insert($0.lowercased()).inserted
                }.prefix(12)
                scheduleQwenDraft(delta, backend: backend, terms: Array(terms), for: request,
                                  source: source, prefix: prefix)
            }
            lastOffset = offset + frame.samples.count
        }
        let unfinishedStart = segmenter.currentWindowStart
        if let remaining = segmenter.finish() {
            try await enqueueFinal(remaining)
        } else if let unfinishedStart {
            await finishQwenDraftWindow(start: unfinishedStart, for: request, prefix: prefix)
        }
        try await flushFinals()
        if correction.isEnabled, !Task.isCancelled { await correction.finish(language: nil) }
    }

    private func receiveWhisperAudio(_ samples: [Float], sampleOffset: Int, for request: Request) {
        guard enableWhisperCorrection, isCurrent(request) else { return }
        if !whisperCorrection.isEnabled {
            whisperCorrection.begin(generation: request.generation, startSample: sampleOffset)
            subtitleStore.meetingArchive?.record("whisperStarted", [
                "generation": String(request.generation), "sample": String(sampleOffset)
            ])
        }
        whisperCorrection.append(samples, generation: request.generation)
    }

    private func handle(_ completion: CaptureCompletion, for request: Request) {
        guard isCurrent(request) else { return }
        let wasGracefulStop = gracefulStopRequest == request
        gracefulStopRequest = nil
        isListening = false

        switch completion {
        case .cancelled:
            failureMessage = "\(request.source?.displayName ?? "音频")采集已取消。"
            enterIdle()

        case .finished:
            enterIdle(completedCapture: wasGracefulStop)

        case let .failed(opened, allowSourceFallback, message):
            subtitleStore.meetingArchive?.record("captureFailure", ["reason": message, "generation": String(request.generation)])
            isStarting = false
            isStopping = false
            let sourceName = request.source?.displayName ?? "音频"

            if !opened, allowSourceFallback,
               let fallback = request.fallbackSource, fallback != request.source {
                let originalFailure = "\(sourceName)启动失败：\(message)"
                failureMessage = "\(originalFailure) 正在尝试恢复\(fallback.displayName)。"
                accept(
                    source: fallback,
                    fallbackSource: nil,
                    recoveryFailure: originalFailure,
                    preserveFailure: true
                )
            } else if opened, allowSourceFallback, request.recoveryFailure == nil,
                      let source = request.source {
                failureMessage = "\(sourceName)采集异常，正在恢复。"
                subtitleStore.meetingArchive?.record("captureReconnect", ["reason": message])
                accept(source: source, fallbackSource: nil, recoveryFailure: message,
                       preserveFailure: true)
            } else {
                if let recoveryFailure = request.recoveryFailure {
                    failureMessage = "\(recoveryFailure)\n恢复\(sourceName)失败：\(message)"
                } else {
                    failureMessage = "\(sourceName)采集失败：\(message)"
                }
                enterIdle()
            }
        }
    }

    private func enterIdle(completedCapture: Bool = false) {
        isReconnectingCaptions = false
        if isMeetingOpen, let directory = subtitleStore.meetingArchive?.directory,
           let text = try? String(contentsOf: directory.appending(path: "recording-lifecycle-timeout"), encoding: .utf8),
           let seconds = TimeInterval(text) {
            isMeetingOpen = false
            lifecycleTask?.cancel()
            meetingEndReminder = nil
            requestedEnd = (Date(timeIntervalSince1970: seconds), "recording_timeout")
        }
        finalizeMeeting()
        subtitleStore.send(completedCapture ? .finishCapture : .changeSource(nil))
        let generation = subtitleStore.state.generation
        resetTelemetry(generation: generation)
        desiredRequest = Request(
            source: nil,
            generation: generation,
            fallbackSource: nil,
            recoveryFailure: nil
        )
        isListening = false
        isStarting = false
        isStopping = false
        clearFinishAction()
        gracefulStopRequest = nil
    }

    private func isCurrent(_ request: Request) -> Bool {
        desiredRequest.source == request.source
            && desiredRequest.generation == request.generation
            && subtitleStore.state.generation == request.generation
    }

    private func resetTelemetry(generation: UInt64) {
        telemetry = ListeningTelemetry(generation: generation)
    }

    private func recordTranscript(generation: UInt64) {
        guard telemetry.generation == generation else { return }
        telemetry.lastTranscriptAt = ProcessInfo.processInfo.systemUptime
    }
}

extension SubtitleAudioSource {
    var displayName: String {
        switch self {
        case .systemAudio: "系统音频"
        case .microphone: "麦克风"
        case .both: "系统音频与麦克风"
        }
    }
}

extension SubtitleLanguage {
    var displayName: String {
        switch self {
        case .english: "English"
        case .mandarinChinese: "普通话"
        }
    }
}
