import Combine
import Foundation
import MeetingCore

@MainActor
final class WhisperCorrectionController: ObservableObject {
    @Published private(set) var status: String?
    var isEnabled: Bool { generation != nil }
    var isWorking: Bool { worker != nil || flushTask != nil }
    @Published private(set) var completedWindows = 0
    @Published private(set) var combinedWindows = 0
    @Published private(set) var completedGroups = 0
    @Published private(set) var longestGroupSeconds = 0.0
    @Published private(set) var longestWindowSeconds = 0.0
    @Published private(set) var appliedCorrections = 0
    @Published private(set) var appliedSubtitleIdentities = Set<SubtitleSegmentIdentity>()
    @Published private(set) var failedAttempts = 0
    @Published private(set) var timedOutAttempts = 0
    @Published private(set) var lastIssueSummary: String?

    private struct Frame {
        let start: Int
        let samples: [Float]
        var end: Int { start + samples.count }
    }

    private struct Target: Sendable {
        let identity: SubtitleSegmentIdentity
        let version: UInt64
        let original: String
        let submittedAt: ContinuousClock.Instant
        let audioRange: Range<Int>
    }

    private struct Job: Sendable {
        let targets: [Target]
        let samples: [Float]
        let startSample: Int
        let language: SubtitleLanguage?
        let queuedAt: ContinuousClock.Instant
    }

    private let store: SubtitleStore
    private var generation: UInt64?
    private var frames: [Frame] = []
    private var offset = 0
    private var lastSpeechEnd = 0
    private var lastVoiceSample = 0
    private var pending: [Target] = []
    private var flushTask: Task<Void, Never>?
    private var queued: [Job] = []
    private var worker: Task<Void, Never>?
    private var process: Process?
    private var client: WhisperInferenceClient?
    private var token = UUID()
    private var failed = false
    private var consecutiveFailures = 0
    private var statisticsMeetingID: UUID?
    private let clock = ContinuousClock()
    private static let sampleRate = 16_000
    private static let leadingSamples = sampleRate / 2
    private static let targetWindow = 24 * sampleRate
    private static let earliestBoundary = 45 * sampleRate
    private static let latestBoundary = 90 * sampleRate
    private var groupStart = 0
    private var groupBoundaries: [Range<Int>] = []
    private var staged: [(end: Int, correction: SubtitleCorrectionCandidate, readyAt: ContinuousClock.Instant)] = []
    private var inProgressEnd: Int?
    private var sourceLanguage: SubtitleLanguage?
    private static let minimumWindow = 4 * sampleRate
    private static let retainedSamples = 210 * sampleRate
    // Inputs ending at the backend limit can trigger hallucinated segments beyond the WAV.
    private static let windowLimit = 28 * sampleRate
    private static let windowOverlap = 5 * sampleRate
    private static let maximumQueuedWindows = 2
    nonisolated static let defaultProtectedTerms = ["风控"]

    init(store: SubtitleStore) {
        self.store = store
        statisticsMeetingID = store.meetingID
    }

    func begin(generation: UInt64, startSample: Int = 0) {
        end()
        resetMeetingStatistics(for: store.meetingID)
        self.generation = generation
        offset = startSample
        groupStart = startSample
        lastSpeechEnd = startSample
        lastVoiceSample = startSample
        status = "正在预热本地 Whisper"
        startWorker()
    }

    func end() {
        token = UUID()
        generation = nil
        worker?.cancel()
        worker = nil
        flushTask?.cancel()
        flushTask = nil
        if let process { OwnedChildProcess.stop(process) }
        process = nil
        client = nil
        frames.removeAll()
        queued.removeAll()
        pending.removeAll()
        offset = 0
        lastSpeechEnd = 0
        lastVoiceSample = 0
        failed = false
        consecutiveFailures = 0
        groupStart = 0
        groupBoundaries.removeAll()
        staged.removeAll()
        inProgressEnd = nil
        sourceLanguage = nil
        status = nil
    }

    func resetMeetingStatistics(for meetingID: UUID) {
        guard statisticsMeetingID != meetingID else { return }
        statisticsMeetingID = meetingID
        completedWindows = 0
        combinedWindows = 0
        completedGroups = 0
        longestGroupSeconds = 0
        longestWindowSeconds = 0
        appliedCorrections = 0
        appliedSubtitleIdentities.removeAll()
        failedAttempts = 0
        timedOutAttempts = 0
        lastIssueSummary = nil
    }

    func append(_ samples: [Float], generation: UInt64) {
        guard self.generation == generation, !failed else { return }
        frames.append(Frame(start: offset, samples: samples))
        offset += samples.count
        if samples.contains(where: { abs($0) > 0.008 }) { lastVoiceSample = offset }
        let duration = offset - groupStart
        if lastSpeechEnd > groupStart,
           duration >= Self.latestBoundary || (duration >= Self.earliestBoundary && offset - max(lastVoiceSample, lastSpeechEnd) >= 3 * Self.sampleRate) {
            closeGroup(language: sourceLanguage)
        }
        let cutoff = offset - Self.retainedSamples
        if let oldest = frames.first, oldest.end < cutoff - Self.sampleRate,
           let first = frames.firstIndex(where: { $0.end > cutoff }) {
            frames.removeFirst(first)
        }
    }

    func submit(identity: SubtitleSegmentIdentity, audioRange: Range<Int>?, language: SubtitleLanguage?) {
        guard generation == identity.generation, !failed,
              let audioRange, audioRange.lowerBound >= lastSpeechEnd,
              audioRange.count >= Self.sampleRate / 2,
              let subtitle = store.state.committedSubtitles.last,
              subtitle.identity == identity else { return }
        sourceLanguage = language
        if let first = pending.first,
           audioRange.upperBound - first.audioRange.lowerBound > Self.windowLimit {
            flush(language: language)
        }
        lastSpeechEnd = audioRange.upperBound
        guard audioRange.upperBound <= offset, audioRange.count <= Self.retainedSamples - Self.sampleRate else { return }
        pending.append(Target(identity: identity, version: subtitle.originalVersion,
                              original: subtitle.originalText, submittedAt: clock.now, audioRange: audioRange))
        if let first = pending.first, audioRange.upperBound - first.audioRange.lowerBound >= Self.targetWindow {
            flush(language: language)
        } else if flushTask == nil {
            // The wait is measured from the first queued sentence, so short turns cannot postpone it indefinitely.
            status = worker == nil ? "等待合并校订窗口" : status
            flushTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(24)) }
                catch { return }
                self?.flush(language: language)
            }
        }
    }

    private func flush(language: SubtitleLanguage?, minimumSamples: Int = minimumWindow) {
        flushTask?.cancel()
        flushTask = nil
        let targets = currentTargets(pending)
        pending.removeAll()
        if worker == nil { status = "等待可校订的定稿" }
        guard let first = targets.first, let last = targets.last,
              let bufferedStart = frames.first?.start, bufferedStart <= first.audioRange.lowerBound
        else { return }
        let start = max(bufferedStart, first.audioRange.lowerBound - Self.leadingSamples)
        let end = min(offset, last.audioRange.upperBound + 3_200)
        guard end - start >= minimumSamples else {
            store.meetingArchive?.record("whisperWindowSkipped", ["shortWindowTargets": targets.count])
            return
        }
        var samples: [Float] = []
        samples.reserveCapacity(end - start)
        for frame in frames where frame.end > start && frame.start < end {
            let lower = max(start - frame.start, 0)
            let upper = min(end - frame.start, frame.samples.count)
            samples.append(contentsOf: frame.samples[lower..<upper])
        }
        guard samples.count == end - start else { return }
        queued.append(Job(
            targets: targets, samples: samples, startSample: start,
            language: language, queuedAt: clock.now
        ))
        pruneStaleQueuedJobs()
        if queued.count > Self.maximumQueuedWindows {
            let dropped = queued.removeFirst()
            store.meetingArchive?.record("whisperWindowSkipped", ["supersededTargets": dropped.targets.count])
            applyClosedGroups()
        }
        startWorker()
    }

    private func currentTargets(_ targets: [Target]) -> [Target] {
        targets.filter { target in
            guard let subtitle = store.state.committedSubtitles.first(where: { $0.identity == target.identity }) else {
                return false
            }
            return Self.hasCurrentVersion(target.version, current: subtitle.originalVersion)
        }
    }

    private func pruneStaleQueuedJobs() {
        for index in queued.indices.reversed() {
            let job = queued[index]
            let fresh = currentTargets(job.targets)
            guard !fresh.isEmpty else {
                queued.remove(at: index)
                store.meetingArchive?.record("whisperWindowSkipped", ["staleTargets": job.targets.count])
                continue
            }
            if fresh.count != job.targets.count {
                queued[index] = Job(targets: fresh, samples: job.samples, startSample: job.startSample,
                                    language: job.language, queuedAt: job.queuedAt)
            }
        }
        applyClosedGroups()
    }

    nonisolated static func hasCurrentVersion(_ expected: UInt64, current: UInt64?) -> Bool {
        current == expected
    }

    nonisolated static func newestFirstIndex(in audioEndSamples: [Int]) -> Int? {
        guard var newest = audioEndSamples.indices.first else { return nil }
        for index in audioEndSamples.indices.dropFirst() where audioEndSamples[index] >= audioEndSamples[newest] {
            newest = index
        }
        return newest
    }

    private func startWorker() {
        guard worker == nil else { return }
        let epoch = token
        worker = Task { [weak self] in
            await self?.run(epoch: epoch)
        }
    }

    private var drainingEpoch: UUID?

    func finish(language: SubtitleLanguage?, timeout: Duration? = nil) async {
        let epoch = token
        drainingEpoch = epoch
        defer { if drainingEpoch == epoch { drainingEpoch = nil } }
        await withTaskCancellationHandler {
            closeGroup(language: language)
            guard !queued.isEmpty || inProgressEnd != nil else { return }
            if let timeout {
                let deadline = clock.now.advanced(by: timeout)
                while worker != nil && token == epoch && clock.now < deadline && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(80))
                }
                if token == epoch, worker != nil, !Task.isCancelled {
                    recordTimeout("结束等待超时")
                    store.meetingArchive?.record("whisperFinishTimedOut", ["queued": queued.count])
                    end()
                    return
                }
            } else {
                await worker?.value
            }
            if token == epoch { applyClosedGroups() }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.token == epoch { self?.end() }
            }
        }
    }

    private func closeGroup(language: SubtitleLanguage?) {
        if !pending.isEmpty { flush(language: language, minimumSamples: Self.sampleRate / 2) }
        guard lastSpeechEnd > groupStart else { return }
        groupBoundaries.append(groupStart..<lastSpeechEnd)
        groupStart = lastSpeechEnd
        applyClosedGroups()
    }

    private func applyClosedGroups() {
        while let group = groupBoundaries.first,
              inProgressEnd.map({ $0 > group.upperBound }) ?? true,
              !queued.contains(where: { ($0.targets.first?.audioRange.upperBound ?? Int.max) <= group.upperBound }) {
            groupBoundaries.removeFirst()
            let boundary = group.upperBound
            completedGroups += 1
            longestGroupSeconds = max(longestGroupSeconds, Double(group.count) / Double(Self.sampleRate))
            let corrections = staged.filter { $0.end <= boundary }
            staged.removeAll { $0.end <= boundary }
            let applied = corrections.reduce(0) { $0 + (apply($1.correction, readyAt: $1.readyAt) ? 1 : 0) }
            status = "已处理 \(completedGroups) 段 · 已校订 \(appliedCorrections) 条"
            store.meetingArchive?.record("whisperGroup", ["proposed": corrections.count, "applied": applied])
        }
    }

    private func apply(_ correction: SubtitleCorrectionCandidate, readyAt: ContinuousClock.Instant) -> Bool {
        guard let before = store.state.committedSubtitles.first(where: { $0.identity == correction.identity }),
              before.originalVersion == correction.expectedOriginalVersion else { return false }
        store.send(.correction(correction))
        let changed = store.state.committedSubtitles.contains {
            $0.identity == correction.identity && $0.originalVersion > before.originalVersion
        }
        if changed {
            appliedCorrections += 1
            var identities = appliedSubtitleIdentities
            identities.insert(correction.identity)
            appliedSubtitleIdentities = identities
            store.meetingArchive?.record("whisperApplied", [
                "segmentID": correction.identity.segmentID,
                "readyToApplyMs": Self.milliseconds(readyAt.duration(to: clock.now))
            ])
        }
        return changed
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let value = duration.components
        return String(value.seconds * 1_000 + value.attoseconds / 1_000_000_000_000_000)
    }

    private func recordFailure(_ error: Error) {
        failedAttempts += 1
        if Self.isTimeout(error) {
            timedOutAttempts += 1
            lastIssueSummary = "最近超时：\(error.localizedDescription)"
        } else {
            lastIssueSummary = "最近失败：\(error.localizedDescription)"
        }
    }

    private func recordTimeout(_ summary: String) {
        failedAttempts += 1
        timedOutAttempts += 1
        lastIssueSummary = "最近超时：\(summary)"
    }

    private static func isTimeout(_ error: Error) -> Bool {
        let bridged = error as NSError
        if bridged.domain == NSURLErrorDomain, bridged.code == URLError.Code.timedOut.rawValue {
            return true
        }
        let description = error.localizedDescription.lowercased()
        return description.contains("timeout") || description.contains("timed out")
            || description.contains("(-1001)") || description.contains("（-1001）")
    }

    private func run(epoch: UUID) async {
        defer { if token == epoch { worker = nil } }
        var recordedFailure = false
        do {
            if client == nil {
                status = "正在加载本地 Whisper"
                let warmupStarted = clock.now
                let started = try launch()
                let deadline = clock.now.advanced(by: .seconds(15))
                while true {
                    try Task.checkCancellation()
                    guard token == epoch, process?.isRunning == true else { throw WhisperSetupError.unavailable }
                    do {
                        try await started.checkReady()
                        break
                    } catch {
                        try Task.checkCancellation()
                        guard clock.now < deadline else {
                            recordTimeout("本地 Whisper 启动超时")
                            recordedFailure = true
                            throw WhisperSetupError.unavailable
                        }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                }
                guard token == epoch else { return }
                client = started
                store.meetingArchive?.record("whisperReady", ["warmupMs": Self.milliseconds(warmupStarted.duration(to: clock.now))])
                status = "等待可校订的定稿"
            }
            guard let client else { return }
            while token == epoch {
                if drainingEpoch != epoch && store.recognitionUnderPressure && store.hasOpenMeeting {
                    try await Task.sleep(for: .milliseconds(300))
                    continue
                }
                pruneStaleQueuedJobs()
                let ends = queued.map { $0.targets.last?.audioRange.upperBound ?? Int.min }
                guard let index = Self.newestFirstIndex(in: ends) else { break }
                let scheduled = queued.remove(at: index)
                let current = currentTargets(scheduled.targets)
                guard !current.isEmpty else {
                    store.meetingArchive?.record("whisperWindowSkipped", ["staleTargets": scheduled.targets.count])
                    applyClosedGroups()
                    continue
                }
                let job = Job(targets: current, samples: scheduled.samples, startSample: scheduled.startSample,
                              language: scheduled.language, queuedAt: scheduled.queuedAt)
                let inferenceStarted = clock.now
                inProgressEnd = job.targets.map(\.audioRange.upperBound).max()
                defer {
                    if token == epoch {
                        inProgressEnd = nil
                        applyClosedGroups()
                    }
                }
                status = "正在校订音频窗口"
                let segments: [WhisperInferenceSegment]
                do {
                    segments = try await transcribe(job, using: client, epoch: epoch)
                    consecutiveFailures = 0
                } catch {
                    guard !Task.isCancelled, token == epoch else { return }
                    recordFailure(error)
                    recordedFailure = true
                    consecutiveFailures += 1
                    let detail = error.localizedDescription
                    store.meetingArchive?.record("whisperWindowFailed", ["reason": detail])
                    if consecutiveFailures >= 2 { throw error }
                    status = "跳过一段校订 · \(detail)"
                    continue
                }
                guard !Task.isCancelled, token == epoch else { return }
                let alignmentStarted = clock.now
                let ranges = job.targets.map { target in
                    let start = Double(target.audioRange.lowerBound - job.startSample) / Double(Self.sampleRate)
                    let end = Double(target.audioRange.upperBound - job.startSample) / Double(Self.sampleRate)
                    return start..<end
                }
                let groups = Self.alignedGroups(segments, ranges: ranges)
                var immediate = 0
                var alignmentTime = alignmentStarted.duration(to: clock.now)
                for (index, target) in job.targets.enumerated() {
                    let targetAlignmentStarted = clock.now
                    guard generation == target.identity.generation, let segments = groups[index] else { continue }
                    let corrected = Self.correctedText(segments, range: ranges[index], original: target.original)
                    let readyAt = clock.now
                    alignmentTime += targetAlignmentStarted.duration(to: readyAt)
                    guard let corrected else { continue }
                    let correction = SubtitleCorrectionCandidate(
                        identity: target.identity, expectedOriginalVersion: target.version, correctedText: corrected
                    )
                    // Single aligned segments can be revised immediately. Text stitched across
                    // model segments waits for the existing paragraph boundary.
                    if segments.count == 1, target.audioRange.count <= Self.windowLimit {
                        if apply(correction, readyAt: readyAt) { immediate += 1 }
                    } else {
                        staged.append((target.audioRange.upperBound, correction, readyAt))
                    }
                }
                status = "已完成 \(completedWindows) 个窗口 · 已校订 \(appliedCorrections) 条"
                store.meetingArchive?.record("whisperWindow", [
                    "targets": String(job.targets.count), "aligned": String(groups.count), "immediate": String(immediate),
                    "language": job.language?.rawValue ?? "auto",
                    "submitToQueueMs": job.targets.first.map { Self.milliseconds($0.submittedAt.duration(to: job.queuedAt)) } ?? "0",
                    "queueWaitMs": Self.milliseconds(job.queuedAt.duration(to: inferenceStarted)),
                    "inferenceMs": Self.milliseconds(inferenceStarted.duration(to: alignmentStarted)),
                    "alignmentMs": Self.milliseconds(alignmentTime)
                ])
            }
            if token == epoch && !staged.isEmpty { status = "等待段落回填 · 已校订 \(appliedCorrections) 条" }
            if token == epoch && completedWindows == 0 && staged.isEmpty && consecutiveFailures == 0 {
                status = "等待可校订的定稿"
            }
        } catch {
            guard !Task.isCancelled, token == epoch else { return }
            if !recordedFailure { recordFailure(error) }
            failed = true
            flushTask?.cancel()
            flushTask = nil
            pending.removeAll()
            status = "本地 Whisper 不可用 · \(error.localizedDescription)"
            queued.removeAll()
            frames.removeAll()
            client = nil
            if let process { OwnedChildProcess.stop(process) }
        }
    }

    private func transcribe(
        _ job: Job, using client: WhisperInferenceClient, epoch: UUID
    ) async throws -> [WhisperInferenceSegment] {
        let limit = Self.windowLimit
        if job.samples.count <= limit {
            return try await infer(job.samples, language: job.language, preferredTerms: confirmedTerms(for: job),
                                   using: client, epoch: epoch,
                                   combinesTargets: job.targets.count > 1)
        }

        // Long ASR commits frequently span several sentences. Keep one timestamped correction
        // for the commit and only join Whisper windows when the overlap agrees.
        guard job.targets.count == 1 else {
            return try await transcribeMultiTarget(job, using: client, epoch: epoch)
        }
        var start = 0
        var merged: WhisperInferenceSegment?
        while start < job.samples.count {
            let end = min(start + limit, job.samples.count)
            let result = try await infer(Array(job.samples[start..<end]), language: job.language,
                                         using: client, epoch: epoch, combinesTargets: false)
            guard let first = result.first, let last = result.last else { return [] }
            let time = Double(start) / Double(Self.sampleRate)
            let window = WhisperInferenceSegment(
                text: result.map(\.text).joined(separator: " "),
                start: first.start + time, end: last.end + time
            )
            if let left = merged {
                guard let stitched = Self.stitch(left, window) else { return [] }
                merged = stitched
            } else {
                merged = window
            }
            if end == job.samples.count { break }
            start = end - Self.windowOverlap
        }
        return merged.map { [$0] } ?? []
    }

    private func transcribeMultiTarget(
        _ job: Job, using client: WhisperInferenceClient, epoch: UUID
    ) async throws -> [WhisperInferenceSegment] {
        // The target span fits one window. Extra leading or trailing context can extend the job.
        guard let first = job.targets.first, let last = job.targets.last else { return [] }
        let limit = Self.windowLimit
        let start = max(0, last.audioRange.upperBound - job.startSample - limit)
        guard start <= first.audioRange.lowerBound - job.startSample else { return [] }
        let end = min(start + limit, job.samples.count)
        let shift = Double(start) / Double(Self.sampleRate)
        return try await infer(Array(job.samples[start..<end]), language: job.language, preferredTerms: confirmedTerms(for: job),
                               using: client, epoch: epoch,
                               combinesTargets: true).map {
            WhisperInferenceSegment(text: $0.text, start: $0.start + shift, end: $0.end + shift)
        }
    }

    private func confirmedTerms(for job: Job) -> [String] {
        let terms = store.translationTerms(in: job.targets.map(\.original).joined(separator: "\n"))
        return Array(terms.prefix(6))
    }

    private func infer(_ samples: [Float], language: SubtitleLanguage?, preferredTerms: [String] = [],
                       using client: WhisperInferenceClient, epoch: UUID, combinesTargets: Bool) async throws -> [WhisperInferenceSegment] {
        let result = try await client.transcribe(samples: samples, language: language, preferredTerms: preferredTerms)
        try Task.checkCancellation()
        guard token == epoch else { throw CancellationError() }
        completedWindows += 1
        if combinesTargets { combinedWindows += 1 }
        longestWindowSeconds = max(longestWindowSeconds, Double(samples.count) / Double(Self.sampleRate))
        return result.segments
    }

    nonisolated static func stitch(_ left: WhisperInferenceSegment,
                                   _ right: WhisperInferenceSegment) -> WhisperInferenceSegment? {
        guard right.start >= left.start, right.end > left.end else { return nil }
        if right.start >= left.end {
            return WhisperInferenceSegment(text: left.text + " " + right.text, start: left.start, end: right.end)
        }
        let trailing = Array(left.text.filter { $0.isLetter || $0.isNumber }.suffix(55))
        let leading = Array(right.text.indices.lazy.filter {
            right.text[$0].isLetter || right.text[$0].isNumber
        }.prefix(55))
        let upper = min(trailing.count, leading.count)
        guard upper >= 4,
              let overlap = (4...upper).reversed().first(where: { count in
                  let start = trailing.count - count
                  return zip(trailing[start...], leading.prefix(count)).allSatisfy {
                      $0.lowercased() == right.text[$1].lowercased()
                  }
              }) else { return nil }
        let cut = right.text.index(after: leading[overlap - 1])
        var rest = right.text[cut...]
        if left.text.trimmingCharacters(in: .whitespacesAndNewlines).last?.isPunctuation == true {
            rest = rest.drop(while: { $0.isWhitespace || $0.isPunctuation })
        }
        let latinBoundary = left.text.last?.isASCII == true && rest.first?.isASCII == true
            && left.text.last?.isLetter == true && rest.first?.isLetter == true
        let joined = left.text + (latinBoundary ? " " : "") + rest
        return WhisperInferenceSegment(text: joined, start: left.start, end: right.end)
    }

    private func launch() throws -> WhisperInferenceClient {
        guard process?.isRunning != true else { throw WhisperSetupError.unavailable }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let executable = home.appending(path: ".local/envs/obsidian-heavy/bin/whisper-server")
        let model = home.appending(path: "Models/whisper.cpp/ggml-large-v3.bin")
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.isReadableFile(atPath: model.path) else { throw WhisperSetupError.unavailable }
        let port = UInt16.random(in: 49_152...65_535)
        let namespace = UUID()
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--host", "127.0.0.1", "--port", String(port), "--request-path", "/\(namespace.uuidString)",
                           "--model", model.path, "--threads", "4"]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        process = child
        return WhisperInferenceClient(port: port, namespace: namespace)
    }

    nonisolated static func alignedGroups(
        _ segments: [WhisperInferenceSegment], ranges: [Range<Double>]
    ) -> [Int: [WhisperInferenceSegment]] {
        var groups: [Int: [WhisperInferenceSegment]] = [:]
        var ambiguous = Set<Int>()
        let segments = segments.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.end > $0.start
        }
        for (left, right) in zip(segments, segments.dropFirst()) where right.start < left.end { return [:] }
        for segment in segments {
            let overlaps = ranges.enumerated().compactMap { index, range -> (index: Int, time: Double)? in
                let duration = min(segment.end, range.upperBound) - max(segment.start, range.lowerBound)
                return duration > 0 ? (index, duration) : nil
            }
            guard let best = overlaps.max(by: { $0.time < $1.time }) else { continue }
            let crossesBoundary = overlaps.filter { $0.index != best.index && $0.time > 0.18 }
            if !crossesBoundary.isEmpty {
                ambiguous.insert(best.index)
                for overlap in crossesBoundary { ambiguous.insert(overlap.index) }
            } else {
                groups[best.index, default: []].append(segment)
            }
        }
        for index in ambiguous { groups.removeValue(forKey: index) }
        return groups
    }

    nonisolated private static func correctedText(
        _ segments: [WhisperInferenceSegment], range: Range<Double>, original originalText: String
    ) -> String? {
        guard let first = segments.first, let last = segments.last,
              first.start >= range.lowerBound - 0.55, first.start <= range.lowerBound + 0.55,
              last.end >= range.upperBound - 0.45, last.end <= range.upperBound + 0.35 else { return nil }
        let text = segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != originalText,
              preservesNumericValues(original: originalText, revised: text),
              preservesMeaningMarkers(original: originalText, revised: text) else { return nil }
        let original = comparableCharacters(originalText)
        let revised = comparableCharacters(text)
        if original == revised { return text }
        guard original.count >= 5,
              abs(original.count - revised.count) <= max(1, original.count / 4)
        else { return nil }
        let limit = max(1, original.count / 3)
        var previous = Array(0...revised.count)
        for (i, lhs) in original.enumerated() {
            var row = [i + 1]
            for (j, rhs) in revised.enumerated() {
                row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (lhs == rhs ? 0 : 1)))
            }
            if row.min() ?? 0 > limit { return nil }
            previous = row
        }
        return previous[revised.count] <= limit ? text : nil
    }

    nonisolated private static func comparableCharacters(_ text: String) -> [Character] {
        Array(text.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    nonisolated static func preservesNumericValues(original: String, revised: String) -> Bool {
        func tokens(_ text: String) -> [String] {
            let normalized = text.precomposedStringWithCompatibilityMapping
            return normalized.matches(of: /(?:([负零〇一二两三四五六七八九十百千万亿点]+)\s*(小时|分钟|秒钟|秒))|(?:([+−-]?[0-9]+(?:[.,][0-9]+)*%?)(?:\s*(小时|分钟|秒钟|秒))?)/)
                .map { match in
                    let unit = (match.2 ?? match.4).map(String.init) ?? ""
                    let number = match.1.map { value in
                        chineseShortInteger(String(value)).map(String.init) ?? String(value)
                    } ?? match.3.map(String.init) ?? ""
                    return number + (unit == "秒钟" ? "秒" : unit)
                }
        }
        return tokens(original) == tokens(revised)
    }

    nonisolated private static func chineseShortInteger(_ text: String) -> Int? {
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3,
                                        "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        if text.count == 1, let character = text.first, let value = digits[character] { return value }
        let parts = text.split(separator: "十", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count <= 1, parts[1].count <= 1 else { return nil }
        let tens = parts[0].isEmpty ? 1 : parts[0].first.flatMap { digits[$0] }
        let ones = parts[1].isEmpty ? 0 : parts[1].first.flatMap { digits[$0] }
        guard let tens, tens > 0, let ones else { return nil }
        return 10 * tens + ones
    }

    nonisolated static func preservesMeaningMarkers(original: String, revised: String) -> Bool {
        func signature(_ raw: String) -> [Int] {
            let text = raw.precomposedStringWithCompatibilityMapping.lowercased()
                .replacingOccurrences(of: "’", with: "'")
            return [
                text.matches(of: /如果|假如|假设|倘若|要是|若是|若|\bif\b|\bprovided that\b/).count,
                text.matches(of: /除非|\bunless\b/).count,
                text.matches(of: /并没有|并未|不能|不要|不得|没有|没|不|未曾|尚未|未|禁止|\bnot\b|\bno\b|\bnever\b|\bcannot\b|n't\b/).count,
                text.matches(of: /早上好|下午好|晚上好|你好|\bgood morning\b|\bgood afternoon\b|\bgood evening\b|\bhello\b/).count,
                text.matches(of: /\bplease\b|请/).count
            ]
        }
        return signature(original) == signature(revised)
    }

    nonisolated static func parseProtectedTerms(_ text: String) -> [String] {
        var seen = Set<String>()
        return Array(text.split(whereSeparator: { ",，、;；".contains($0) || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 64 && seen.insert(normalizeTerm($0)).inserted }
            .prefix(24))
    }

    nonisolated static func preservesProtectedTerms(_ terms: [String], original: String, revised: String) -> Bool {
        let original = normalizeTerm(original)
        let revised = normalizeTerm(revised)
        return terms.allSatisfy { term in
            let term = normalizeTerm(term)
            guard !term.isEmpty else { return true }
            var pattern = NSRegularExpression.escapedPattern(for: term)
            if term.first?.isASCII == true && (term.first?.isLetter == true || term.first?.isNumber == true) {
                pattern = "(?<![a-z0-9_])" + pattern
            }
            if term.last?.isASCII == true && (term.last?.isLetter == true || term.last?.isNumber == true) {
                pattern += "(?![a-z0-9_])"
            }
            guard let matcher = try? NSRegularExpression(pattern: pattern) else { return false }
            let before = matcher.numberOfMatches(in: original, range: NSRange(original.startIndex..., in: original))
            guard before > 0 else { return true }
            return matcher.numberOfMatches(in: revised, range: NSRange(revised.startIndex..., in: revised)) == before
        }
    }

    nonisolated private static func normalizeTerm(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

private enum WhisperSetupError: Error {
    case unavailable
}
