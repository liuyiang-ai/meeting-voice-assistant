import Combine
import CoreAudio
import Foundation
import MeetingCore

@MainActor
final class SubtitleStore: ObservableObject {
    struct DraftTranslation {
        let requestVersion: UInt64
        let text: String
    }

    struct LiveTranslation: Equatable, Sendable {
        let identity: SubtitleSegmentIdentity
        let sourceIndex: Int
        let source: String
        let sourceSnapshot: String
        let sessionID: UUID
        let sourceVersion: UInt64
        let text: String
        let stablePrefix: String?
        let completedText: String?
        let completedSource: String?
        let completedSnapshot: String?
        let completedSourceVersion: UInt64?
    }

    struct LiveTranslationKey: Hashable, Sendable {
        let identity: SubtitleSegmentIdentity
        let index: Int
    }

    private struct LivePreviewRequest: Sendable {
        let identity: SubtitleSegmentIdentity
        let index: Int
        let source: String
        let sourceSnapshot: String
        let sourceVersion: UInt64
        let sessionID: UUID
        let target: SubtitleLanguage
        let recentContext: [String]
        let preferredSpellings: [String]
        let closing: Bool
    }

    private enum LivePreviewLane: Equatable, Sendable {
        case draft
        case closing
    }

    @Published private(set) var state = SubtitleState()
    @Published private(set) var olderSubtitles: [CommittedSubtitle] = []
    @Published private(set) var hasEarlierSubtitles = true
    private var loadingHistory = false
    @Published private(set) var meetingID = UUID()
    @Published private(set) var meetingTitle: String?
    @Published private(set) var archiveError: String?
    private(set) var meetingArchive: MeetingArchive?
    @Published private(set) var meetingStartedAt: Date?
    @Published private(set) var meetingEndedAt: Date?
    private var meetingStartHostTime: TimeInterval?
    @Published private(set) var speakerStatus: String?
    @Published private(set) var liveSpeakersEnabled = ProcessInfo.processInfo.environment["MEETING_LIVE_SPEAKERS"]
        .map { $0 == "1" } ?? MeetingSpeakerSeparation.fluidAudioHelperIsAvailable
    private var liveSpeakerTask: Task<Void, Never>?
    @Published private(set) var isSeparatingSpeakers = false
    private var separatingMeetingIDs = Set<UUID>()
    private var queuedAutomaticSpeakerMeetingIDs = Set<UUID>()
    private var archiveGenerations: [UInt64: MeetingArchive] = [:]
    private var calendarTask: Task<Void, Never>?
    private var manuallyNamed = false
    struct DraftTermEdit {
        let id: UUID
        let identity: SubtitleSegmentIdentity
        let range: NSRange
        let before: String
        let after: String
    }

    private struct OriginalTermCommit {
        let text: String
        let version: UInt64
    }

    private struct DiscoveryAttemptKey: Hashable {
        let meeting: UUID
        let identity: SubtitleSegmentIdentity
        let version: UInt64
    }

    private struct QueuedResearchDiscovery {
        let subtitle: CommittedSubtitle
        let queuedAt = Date()
        var uncoveredTexts: [String]
        var retainedHints: [SubtitleTranslationClient.ResearchHint]
        var recentContext: [String]
    }

    struct CompletedResearchSelectionCache {
        struct SourceSnapshot {
            let sourceVersion: UInt64
            let sourceText: String
        }

        private struct Key: Hashable {
            let meetingID: UUID
            let identity: SubtitleSegmentIdentity
        }

        private struct Entry {
            let sourceVersion: UInt64
            let normalizedSource: String
            let hints: [SubtitleTranslationClient.ResearchHint]
            let evidenceSources: [SubtitleSegmentIdentity: SourceSnapshot]
        }

        private var entries: [Key: Entry] = [:]

        mutating func recordCompleted(meetingID: UUID, identity: SubtitleSegmentIdentity,
                                      sourceVersion: UInt64, sourceText: String,
                                      hints: [SubtitleTranslationClient.ResearchHint],
                                      evidenceSources: [SubtitleSegmentIdentity: SourceSnapshot] = [:]) {
            let normalizedSource = Self.normalizedSource(sourceText)
            guard !normalizedSource.isEmpty else { return }
            var snapshots = evidenceSources
            snapshots[identity] = SourceSnapshot(sourceVersion: sourceVersion, sourceText: sourceText)
            let references = Set(hints.flatMap { $0.captionEvidence?.map(\.identity) ?? [] })
            guard references.isSubset(of: Set(snapshots.keys)),
                  hints.allSatisfy({ hint in
                      (hint.captionEvidence ?? []).allSatisfy { evidence in
                          snapshots[evidence.identity]?.sourceVersion == evidence.originalVersion
                              && snapshots[evidence.identity]?.sourceText.contains(evidence.quote) == true
                      }
                  }) else { return }
            let retainedHints = hints.map { hint in
                var retained = hint
                retained.evidence = nil
                return retained
            }
            entries[Key(meetingID: meetingID, identity: identity)] = Entry(
                sourceVersion: sourceVersion, normalizedSource: normalizedSource,
                hints: retainedHints, evidenceSources: snapshots
            )
        }

        mutating func reuseCompleted(meetingID: UUID, identity: SubtitleSegmentIdentity,
                                     sourceVersion: UInt64, sourceText: String,
                                     currentEvidenceSources: [SubtitleSegmentIdentity: SourceSnapshot] = [:])
            -> [SubtitleTranslationClient.ResearchHint]? {
            let key = Key(meetingID: meetingID, identity: identity)
            guard let entry = entries[key], entry.sourceVersion != sourceVersion else { return nil }
            let normalizedSource = Self.normalizedSource(sourceText)
            var currentSources = currentEvidenceSources
            currentSources[identity] = SourceSnapshot(sourceVersion: sourceVersion, sourceText: sourceText)
            guard !normalizedSource.isEmpty, normalizedSource == entry.normalizedSource,
                  entry.evidenceSources.allSatisfy({ dependency, previous in
                      guard let current = currentSources[dependency] else { return false }
                      return Self.normalizedSource(previous.sourceText) == Self.normalizedSource(current.sourceText)
                  }),
                  let hints = Self.refreshedHints(entry.hints, identity: identity,
                    previousSources: entry.evidenceSources, currentSources: currentSources) else {
                return nil
            }
            entries[key] = Entry(sourceVersion: sourceVersion, normalizedSource: normalizedSource, hints: hints,
                                 evidenceSources: currentSources.filter { entry.evidenceSources[$0.key] != nil })
            return hints
        }

        mutating func retain(identities: Set<SubtitleSegmentIdentity>) {
            entries = entries.filter { identities.contains($0.key.identity) }
        }

        mutating func removeAll() {
            entries.removeAll()
        }

        static func normalizedSource(_ source: String) -> String {
            let sentences = CaptionReadingRows.sentenceParts(in: source)
            let parts = sentences.isEmpty ? [source] : sentences
            let normalizedSentences = parts.enumerated().map { index, sentence in
                normalizedSentence(sentence, allowsLooseFinalPunctuation: index == parts.count - 1)
            }
            guard normalizedSentences.contains(where: { !$0.isEmpty }) else { return "" }
            return normalizedSentences.map { "\($0.count):\($0)" }.joined()
        }

        private static func normalizedSentence(_ source: String, allowsLooseFinalPunctuation: Bool) -> String {
            var characters = Array(source.precomposedStringWithCanonicalMapping)
            var closers: [Character] = []
            while true {
                while characters.last?.isWhitespace == true { characters.removeLast() }
                if let last = characters.last, isClosingSymbol(last) {
                    closers.append(characters.removeLast())
                } else if let last = characters.last,
                          isSentenceEndingPunctuation(last)
                            || (allowsLooseFinalPunctuation && isLooseFinalPunctuation(last)) {
                    if last == ".", isASCIIDottedInitialPeriod(characters) { break }
                    characters.removeLast()
                } else {
                    break
                }
            }

            var result = ""
            var pendingSpace = false
            for character in characters {
                if character.isWhitespace {
                    if !result.isEmpty { pendingSpace = true }
                    continue
                }
                if isFormattingPunctuation(character) {
                    pendingSpace = false
                    result.append(character)
                } else {
                    if pendingSpace, result.last.map(isASCIITokenCharacter) == true,
                       isASCIITokenCharacter(character) { result.append(" ") }
                    result.append(character)
                    pendingSpace = false
                }
            }
            result.append(contentsOf: closers.reversed())
            return result
        }

        private static func refreshedHints(_ hints: [SubtitleTranslationClient.ResearchHint],
                                           identity: SubtitleSegmentIdentity,
                                           previousSources: [SubtitleSegmentIdentity: SourceSnapshot],
                                           currentSources: [SubtitleSegmentIdentity: SourceSnapshot])
            -> [SubtitleTranslationClient.ResearchHint]? {
            var refreshed = hints
            for index in refreshed.indices {
                refreshed[index].evidence = nil
                guard let evidence = refreshed[index].captionEvidence else { continue }
                var updated: [SubtitleTranslationClient.ResearchHint.CaptionEvidence] = []
                for item in evidence {
                    guard let previous = previousSources[item.identity],
                          let current = currentSources[item.identity] else { return nil }
                    guard item.identity == identity || previous.sourceVersion != current.sourceVersion else {
                        updated.append(item)
                        continue
                    }
                    guard let quote = refreshedQuote(item.quote, in: current.sourceText) else { return nil }
                    updated.append(.init(identity: item.identity, originalVersion: current.sourceVersion, quote: quote))
                }
                refreshed[index].captionEvidence = updated
            }
            return refreshed
        }

        private static func refreshedQuote(_ quote: String, in source: String) -> String? {
            if source.range(of: quote) != nil { return quote }
            guard let exactMatch = matchingQuote(quote, in: source, ignoringFinalPunctuation: false) else {
                return matchingQuote(quote, in: source, ignoringFinalPunctuation: true)
            }
            return exactMatch
        }

        private static func matchingQuote(_ quote: String, in source: String,
                                          ignoringFinalPunctuation: Bool) -> String? {
            let sourceCharacters = Array(source)
            let indexedSource = sourceCharacters.enumerated().filter { !$0.element.isWhitespace }
            var target = Array(quote).filter { !$0.isWhitespace }
            var sourceEnd = indexedSource.count
            if ignoringFinalPunctuation {
                while target.last.map(isAnyFinalPunctuation) == true { target.removeLast() }
                while sourceEnd > 0, isAnyFinalPunctuation(indexedSource[sourceEnd - 1].element) {
                    sourceEnd -= 1
                }
            }
            guard !target.isEmpty, target.count <= sourceEnd else { return nil }
            for start in 0...(sourceEnd - target.count) {
                guard indexedSource[start..<(start + target.count)].map({ $0.element }) == target else { continue }
                let first = indexedSource[start].offset
                let last = indexedSource[start + target.count - 1].offset
                return String(sourceCharacters[first...last])
            }
            return nil
        }

        private static func isSentenceEndingPunctuation(_ character: Character) -> Bool {
            ".!…。！⋯".contains(character)
        }

        private static func isLooseFinalPunctuation(_ character: Character) -> Bool {
            ",，、;；:：".contains(character)
        }

        private static func isAnyFinalPunctuation(_ character: Character) -> Bool {
            isSentenceEndingPunctuation(character) || isLooseFinalPunctuation(character)
        }

        private static func isFormattingPunctuation(_ character: Character) -> Bool {
            ".,!?。！？…⋯，、;；:：".contains(character)
        }

        private static func isASCIITokenCharacter(_ character: Character) -> Bool {
            character.unicodeScalars.allSatisfy(\.isASCII) && (character.isLetter || character.isNumber)
        }

        private static func isASCIIDottedInitialPeriod(_ characters: [Character]) -> Bool {
            guard characters.last == "." else { return false }
            var start = characters.count - 1
            while start > 0 {
                let previous = characters[start - 1]
                guard previous == "." || (previous.unicodeScalars.allSatisfy(\.isASCII) && previous.isLetter) else {
                    break
                }
                start -= 1
            }
            let token = characters[start..<(characters.count - 1)]
            let initials = String(token).split(separator: ".")
            return initials.count > 1 && initials.allSatisfy {
                $0.count == 1 && $0.first.map { $0.isASCII && $0.isLetter } == true
            }
        }

        private static func isClosingSymbol(_ character: Character) -> Bool {
            "\"'”’」』】）》〉〕｝）]}»".contains(character)
        }
    }

    private var originalTermCommits: [SubtitleSegmentIdentity: OriginalTermCommit] = [:]
    private var rawDraft: TemporarySubtitle?
    private var draftTermEdits: [DraftTermEdit] = []
    private var committedDraftUndo: [UUID: (identity: SubtitleSegmentIdentity, original: String, version: UInt64)] = [:]
    private(set) var meetingTerms: [(before: String, after: String)] = []
    var hasOpenMeeting: Bool { meetingStartedAt != nil && meetingEndedAt == nil }
    @Published private(set) var translationError: String?
    let researchHints = PassthroughSubject<(TranslationRequest, [SubtitleTranslationClient.ResearchHint]), Never>()
    @Published private(set) var latestTranslation: SubtitleTranslationClient.Translation?
    @Published private(set) var translationDrafts: [SubtitleSegmentIdentity: DraftTranslation] = [:]
    @Published private(set) var liveTranslations: [LiveTranslationKey: LiveTranslation] = [:]

    private(set) var translationConfiguration: SubtitleTranslationConfiguration?
    private let translator = SubtitleTranslationClient()
    private enum TranslationWork { case live, history, revision, review }
    private var queued: [(request: TranslationRequest, sessionID: UUID, work: TranslationWork)] = []
    private var translationSessionID = UUID()
    private var active: [UInt64: Task<Void, Never>] = [:]
    private var activeBackground = Set<UInt64>()
    private var latestReportedVersion: UInt64 = 0
    private var liveTranslationTask: Task<Void, Never>?
    private var liveTranslationTaskID: UUID?
    private var liveTranslationInFlight: LivePreviewRequest?
    private var closingPreviewTask: Task<Void, Never>?
    private var closingPreviewTaskID: UUID?
    private var closingPreviewInFlight: LivePreviewRequest?
    private var finishingPreviews: [SubtitleSegmentIdentity: [UUID: Task<Void, Never>]] = [:]
    private var liveTranslationIdentity: SubtitleSegmentIdentity?
    private var liveDraftVersion: UInt64 = 0
    private var liveDraftSnapshot: (identity: SubtitleSegmentIdentity, text: String)?
    var recognitionUnderPressure = false
    private var discoveryReceipt: [SubtitleSegmentIdentity: UInt64] = [:]
    private var deferredDiscovery = Set<SubtitleSegmentIdentity>()
    private var discoveryTask: Task<Void, Never>?
    private var discoveryQueue: [SubtitleSegmentIdentity: QueuedResearchDiscovery] = [:]
    private var discoveryAttempts: [DiscoveryAttemptKey: Int] = [:]
    private var discoveryRetryAt: [DiscoveryAttemptKey: Date] = [:]
    private var translationDiscovery: [SubtitleSegmentIdentity: (version: UInt64, request: UInt64)] = [:]
    private var discovered: [SubtitleSegmentIdentity: UInt64] = [:]
    private var completedResearchSelections = CompletedResearchSelectionCache()
    private var discoveryContextItemLimit = 4
    private var researchConfiguration: SubtitleTranslationConfiguration?
    private var attemptedLiveSources: [LiveTranslationKey: String] = [:]

    func beginTranslationSession() {
        translationSessionID = UUID()
        latestTranslation = nil
        translationDrafts.removeAll()
        for task in finishingPreviews.values.flatMap({ $0.values }) { task.cancel() }
        finishingPreviews.removeAll()
        resetLiveTranslation()
    }

    func settleForExit() async {
        stoppingDiscovery = true
        queued.removeAll()
        translationDiscovery.removeAll()
        let tasks = Array(active.values) + Array(finishingPreviews.values.flatMap({ $0.values }))
            + [liveTranslationTask, closingPreviewTask, discoveryTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        let speakerTask = liveSpeakerTask
        liveSpeakersEnabled = false
        speakerTask?.cancel()
        discoveryQueue.removeAll()
        discoveryAttempts.removeAll()
        discoveryRetryAt.removeAll()
        completedResearchSelections.removeAll()
        for task in tasks { await task.value }
        await speakerTask?.value
    }

    func beginMeeting(saveLocally: Bool = false, archiveRoot: URL = MeetingArchive.root,
                      independentRecording: Bool = false) {
        discoveryTask?.cancel()
        discoveryTask = nil
        recognitionUnderPressure = false
        replayRunning = false
        discoveryReceipt.removeAll()
        deferredDiscovery.removeAll()
        discoveryQueue.removeAll()
        discoveryAttempts.removeAll()
        discoveryRetryAt.removeAll()
        translationDiscovery.removeAll()
        discovered.removeAll()
        completedResearchSelections.removeAll()
        discoveryContextItemLimit = 4
        meetingTerms.removeAll()
        olderSubtitles.removeAll()
        hasEarlierSubtitles = true
        rawDraft = nil
        originalTermCommits.removeAll()
        draftTermEdits.removeAll()
        committedDraftUndo.removeAll()
        researchConfiguration = saveLocally ? SubtitleTranslationConfiguration.openCodeGoFromPi() : nil
        meetingID = UUID()
        isSeparatingSpeakers = separatingMeetingIDs.contains(meetingID)
            || queuedAutomaticSpeakerMeetingIDs.contains(meetingID)
        beginTranslationSession()
        send(.beginMeeting)
        archiveGenerations.removeAll(keepingCapacity: true)
        meetingEndedAt = nil
        meetingStartedAt = nil
        meetingStartHostTime = nil
        speakerStatus = nil
        guard saveLocally else { return }
        let now = Date()
        meetingStartHostTime = Self.currentHostTime
        meetingStartedAt = now
        manuallyNamed = false
        meetingTitle = "会议 \(now.formatted(date: .numeric, time: .shortened))"
        archiveError = nil
        let id = meetingID
        let archive = MeetingArchive(id: id, start: now, startedHostTime: meetingStartHostTime, root: archiveRoot,
                                     ownership: independentRecording ? .journal : .all) { [weak self] error in
            Task { @MainActor in
                if self?.meetingID == id { self?.archiveError = error }
            }
        }
        meetingArchive = archive
        resolveCalendar(archive, from: now, to: now.addingTimeInterval(1))
    }

    func restoreMeeting(_ header: MeetingArchive.Header, recordingGeneration: UInt64) {
        meetingID = header.id
        meetingTitle = header.title
        meetingStartedAt = header.startedAt
        let estimatedHostStart = Self.currentHostTime - max(0, Date().timeIntervalSince(header.startedAt))
        meetingStartHostTime = header.startedHostTime.flatMap {
            abs($0 - estimatedHostStart) < 60 ? $0 : nil
        } ?? estimatedHostStart
        manuallyNamed = header.preservesUserTitle
        researchConfiguration = SubtitleTranslationConfiguration.openCodeGoFromPi()
        let id = header.id
        meetingArchive = MeetingArchive(id: id, ownership: .resumedJournal(header)) { [weak self] error in
            Task { @MainActor in
                if self?.meetingID == id { self?.archiveError = error }
            }
        }
        if let archive = meetingArchive {
            let rows = MeetingArchive.recentSubtitles(in: archive.directory)
            meetingTerms = MeetingArchive.restoredTerms(in: archive.directory)
            state.restoreMeetingHistory(rows, generation: recordingGeneration)
            for row in rows { archiveGenerations[row.identity.generation] = archive }
        }
    }

    func loadEarlierSubtitles() async {
        guard !loadingHistory, hasEarlierSubtitles, let directory = meetingArchive?.directory,
              let first = (olderSubtitles.first ?? state.committedSubtitles.first)?.identity else { return }
        let id = meetingID
        loadingHistory = true
        let rows = await Task.detached(priority: .utility) {
            MeetingArchive.recentSubtitles(in: directory, complete: true)
        }.value
        loadingHistory = false
        guard meetingID == id else { return }
        guard let boundary = rows.firstIndex(where: { $0.identity == first }), boundary > 0 else {
            hasEarlierSubtitles = false
            return
        }
        let lower = max(0, boundary - 60)
        olderSubtitles.insert(contentsOf: rows[lower..<boundary], at: 0)
        hasEarlierSubtitles = lower > 0
    }

    func recordSource(_ source: SubtitleAudioSource) {
        guard let meetingArchive else { return }
        archiveGenerations[state.generation] = meetingArchive
        meetingArchive.source(generation: state.generation, name: source.rawValue)
        startLiveSpeakers(in: meetingArchive.directory)
    }

    func renameMeeting(_ value: String) {
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let meetingArchive, !title.isEmpty else { return }
        manuallyNamed = true
        meetingTitle = title
        meetingArchive.rename(title)
    }

    func finishMeeting(at end: Date = Date(), reason: String = "manual") {
        guard let archive = meetingArchive, let start = meetingStartedAt, meetingEndedAt == nil else { return }
        let meeting = meetingID
        let activeLiveSpeakerTask = liveSpeakerTask
        meetingEndedAt = end
        recognitionUnderPressure = false
        if researchConfiguration != nil {
            for row in state.committedSubtitles where discoveryReceipt[row.identity] != row.originalVersion {
                if discoveryQueue[row.identity] == nil { deferredDiscovery.insert(row.identity) }
            }
            replayUncovered(audit: true)
        }
        liveSpeakerTask?.cancel()
        let shouldBackfillSpeakers = MeetingSpeakerSeparation.fluidAudioHelperIsAvailable
        if shouldBackfillSpeakers {
            queuedAutomaticSpeakerMeetingIDs.insert(meeting)
            isSeparatingSpeakers = true
            speakerStatus = "等待结束后的说话人回填…"
        }
        archive.finish(at: end, reason: reason)
        Task.detached(priority: .utility) { await QwenCaptionRecognizer.backfill(archive) }
        calendarTask?.cancel()
        calendarTask = nil
        Task {
            guard let match = await MeetingArchive.lookupCalendar(from: start, to: end) else { return }
            archive.calendar(match)
        }
        Task { [weak self] in
            await archive.settle()
            let title = await Task.detached(priority: .utility) {
                Self.transcriptTitle(MeetingArchive.recentSubtitles(in: archive.directory, complete: true))
            }.value
            guard let title else { return }
            archive.setGeneratedTitle(title)
            if let self, self.meetingArchive === archive, !self.manuallyNamed {
                self.meetingTitle = title
            }
        }
        if shouldBackfillSpeakers {
            Task(priority: .utility) { [weak self] in
                await activeLiveSpeakerTask?.value
                await self?.separateSpeakers(in: archive, meeting: meeting)
            }
        }
    }

    func setLiveSpeakersEnabled(_ enabled: Bool) {
        guard liveSpeakersEnabled != enabled else { return }
        liveSpeakersEnabled = enabled
        if enabled, let archive = meetingArchive, hasOpenMeeting {
            startLiveSpeakers(in: archive.directory)
        } else if !enabled {
            liveSpeakerTask?.cancel()
            speakerStatus = nil
        }
    }

    private func startLiveSpeakers(in directory: URL) {
        guard liveSpeakersEnabled, liveSpeakerTask == nil else { return }
        let meeting = meetingID
        speakerStatus = "会中分声正在后台运行"
        liveSpeakerTask = Task(priority: .utility) { [weak self] in
            defer {
                self?.liveSpeakerTask = nil
                if let self, (Task.isCancelled || self.meetingID != meeting), self.liveSpeakersEnabled,
                   self.hasOpenMeeting, let archive = self.meetingArchive {
                    self.startLiveSpeakers(in: archive.directory)
                }
            }
            let stream = MeetingSpeakerSeparation.fluidAudioHelperIsAvailable
                ? MeetingSpeakerSeparation.LiveStream(in: directory) : nil
            var previous: MeetingSpeakerSeparation.LiveWindow?
            do {
                try await stream?.start()
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(5))
                    guard self?.meetingID == meeting, self?.hasOpenMeeting == true else { break }
                    let snapshot: MeetingSpeakerSeparation.LiveWindow?
                    if let stream {
                        snapshot = try await stream.window()
                    } else {
                        snapshot = try await MeetingSpeakerSeparation.liveWindow(in: directory, after: previous)
                    }
                    guard let window = snapshot else { continue }
                    guard !Task.isCancelled, let self, meetingID == meeting, hasOpenMeeting else { break }
                    previous = window
                    guard window.hasSpeech else { continue }
                    var updated = state
                    var labeled = 0
                    for row in state.committedSubtitles
                    where row.speaker == nil || ["本地", "远端", "未确定"].contains(row.speaker ?? "") {
                        guard let samples = row.timing?.recordedSamples else { continue }
                        let start = Double(samples.lowerBound) / 16_000
                        let end = Double(samples.upperBound) / 16_000
                        guard start >= window.interval.lowerBound, end <= window.interval.upperBound,
                              let name = MeetingSpeakerSeparation.dominantSpeaker(start: start, end: end, turns: window.turns)
                        else { continue }
                        updated.apply(.labelSpeaker(row.identity, name))
                        labeled += 1
                        meetingArchive?.record("liveSpeaker", ["generation": String(row.identity.generation),
                                              "segmentID": row.identity.segmentID, "speaker": name])
                    }
                    if updated != state {
                        state = updated
                        speakerStatus = "已为 \(labeled) 条字幕补充发言人"
                    }
                }
            } catch {
                if !Task.isCancelled, self?.meetingID == meeting {
                    self?.speakerStatus = "会中分声已停止。字幕继续更新，可在会议结束后补齐标签。"
                }
            }
            await stream?.close()
        }
    }

    func subtitleTiming(audioHostRange: Range<TimeInterval>?) -> SubtitleTiming? {
        guard let start = meetingStartHostTime else { return nil }
        let now = Self.currentHostTime
        if let audioHostRange, case let audioStartHostTime = audioHostRange.lowerBound,
           audioStartHostTime.isFinite, audioStartHostTime <= now,
           audioStartHostTime >= start - 0.25 {
            let recordedSamples: Range<Int>?
            if let archive = meetingArchive,
               let first = archive.recordedSample(at: audioStartHostTime),
               let last = archive.recordedSample(at: audioHostRange.upperBound),
               first < last {
                recordedSamples = first..<last
            } else {
                recordedSamples = nil
            }
            return SubtitleTiming(elapsedSeconds: max(0, audioStartHostTime - start),
                                  isApproximate: false, recordedSamples: recordedSamples)
        }
        return SubtitleTiming(elapsedSeconds: max(0, now - start), isApproximate: true)
    }

    func separateSpeakers() async {
        guard meetingEndedAt != nil, let archive = meetingArchive, !isSeparatingSpeakers,
              !queuedAutomaticSpeakerMeetingIDs.contains(meetingID) else { return }
        await separateSpeakers(in: archive, meeting: meetingID)
    }

    private func separateSpeakers(in archive: MeetingArchive, meeting: UUID) async {
        queuedAutomaticSpeakerMeetingIDs.remove(meeting)
        guard separatingMeetingIDs.insert(meeting).inserted else { return }
        if meetingID == meeting {
            isSeparatingSpeakers = true
            speakerStatus = "正在本机区分说话人…"
        }
        defer {
            separatingMeetingIDs.remove(meeting)
            if meetingID == meeting {
                isSeparatingSpeakers = separatingMeetingIDs.contains(meeting)
                    || queuedAutomaticSpeakerMeetingIDs.contains(meeting)
            }
        }
        await archive.settle()
        do {
            let labels = try await MeetingSpeakerSeparation.run(in: archive.directory)
            for label in labels {
                archive.record("liveSpeaker", ["generation": String(label.generation),
                                                "segmentID": label.segmentID, "speaker": label.name])
            }
            await archive.settle()
            guard meetingID == meeting else { return }
            var updated = state
            for label in labels {
                updated.apply(.labelSpeaker(label.identity, label.name))
            }
            if updated != state { state = updated }
            if !olderSubtitles.isEmpty {
                let namesBySubtitle = Dictionary(uniqueKeysWithValues: labels.map { ($0.identity, $0.name) })
                let updatedHistory = olderSubtitles.map { row in
                    guard let name = namesBySubtitle[row.identity] else { return row }
                    var labeled = row
                    labeled.speaker = name
                    return labeled
                }
                if updatedHistory != olderSubtitles { olderSubtitles = updatedHistory }
            }
            speakerStatus = labels.isEmpty ? "没有足够证据区分说话人。" : "已为 \(labels.count) 条字幕补充说话人。"
        } catch {
            guard meetingID == meeting else { return }
            speakerStatus = error.localizedDescription
        }
    }

    private static var currentHostTime: TimeInterval {
        Double(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())) / 1_000_000_000
    }

    private func resolveCalendar(_ archive: MeetingArchive, from start: Date, to end: Date) {
        calendarTask?.cancel()
        calendarTask = Task {
            guard let match = await MeetingArchive.lookupCalendar(from: start, to: end), !Task.isCancelled else { return }
            archive.calendar(match)
        }
    }

    nonisolated static func transcriptTitle(_ rows: [CommittedSubtitle]) -> String? {
        for row in rows.prefix(16) {
            let text = row.originalText.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let first = text.split(whereSeparator: { "。！？!?".contains($0) }).first.map(String.init) ?? ""
            guard first.count >= 12 else { continue }
            return String(first.prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    func translationDraft(for identity: SubtitleSegmentIdentity) -> String? {
        translationDrafts[identity]?.text
    }

    func liveTranslation(for row: CaptionReadingRow) -> String? {
        liveTranslationPreview(for: row)?.text
    }

    func liveTranslationPreview(for row: CaptionReadingRow) -> LiveTranslation? {
        let key = LiveTranslationKey(identity: row.id.segment, index: row.id.index)
        guard let translation = liveTranslations[key],
              translation.identity == row.id.segment, translation.sourceIndex == row.id.index,
              row.text.hasPrefix(translation.source),
              let draft = state.temporarySubtitle, draft.identity == row.id.segment,
              Self.liveSourceSnapshot(CaptionReadingRows.sentenceParts(in: draft.text), through: row.id.index)
                .hasPrefix(translation.sourceSnapshot),
              translation.sessionID == translationSessionID else { return nil }
        return translation
    }

    @Published private(set) var preferredTranslationLanguage: SubtitleLanguage?

    func toggleTranslation() {
        if state.translationMode.targetLanguage != nil {
            configureTranslation(.subtitlesOnly, using: translationConfiguration)
        } else {
            let target = preferredTranslationLanguage ?? .english
            enableTranslation(to: target)
        }
    }

    func selectTranslationDirection(_ target: SubtitleLanguage) {
        preferredTranslationLanguage = target
        if state.translationMode.targetLanguage != nil { enableTranslation(to: target) }
    }

    private func enableTranslation(to target: SubtitleLanguage) {
        let config = translationConfiguration ?? SubtitleTranslationConfiguration.openCodeGoFromPi()
        configureTranslation(target == .english ? .translateToEnglish : .translateToMandarinChinese, using: config)
    }

    func configureTranslation(_ mode: SubtitleTranslationMode, using config: SubtitleTranslationConfiguration?) {
        if translationConfiguration != config && state.translationMode == mode {
            send(.setTranslationMode(.subtitlesOnly))
        }
        if translationConfiguration != config || state.translationMode != mode {
            beginTranslationSession()
        }
        translationConfiguration = config
        translationError = nil
        send(.setTranslationMode(mode))
        let generations: Set<UInt64>
        if let meetingArchive {
            generations = Set(archiveGenerations.compactMap { $0.value === meetingArchive ? $0.key : nil })
            meetingArchive.record("translationSettings", [
                "target": state.translationMode.targetLanguage?.rawValue ?? "off",
                "provider": config.map { $0.usesOpenCodeGo ? "OpenCode Go" : "custom" } ?? "Apple Translation"
            ])
        } else {
            generations = [state.generation]
        }
        send(.translateRecent(generations: generations))
        scheduleLiveTranslation()
    }

    @discardableResult
    func send(_ unnormalized: SubtitleEvent) -> [SubtitleEffect] {
        let event = applyMeetingTerms(to: unnormalized)
        let identity: SubtitleSegmentIdentity?
        switch event {
        case let .commit(generation, segmentID, _, _, _):
            identity = SubtitleSegmentIdentity(generation: generation, segmentID: segmentID)
        case let .correction(candidate): identity = candidate.identity
        case let .manualEdit(id, _, _, _): identity = id
        case let .translationSucceeded(request, _): identity = request.identity
        default: identity = nil
        }
        let before = identity.flatMap { id in state.committedSubtitles.first { $0.identity == id } }
        let possibleEviction = state.committedSubtitles.first
        var updatedState = state
        let effects = updatedState.apply(event)
        if updatedState != state { state = updatedState }
        if case .commit = event, let evicted = possibleEviction,
           state.committedSubtitles.first?.identity != evicted.identity {
            if researchConfiguration != nil, discoveryReceipt[evicted.identity] != evicted.originalVersion,
               discoveryQueue[evicted.identity]?.subtitle.originalVersion != evicted.originalVersion {
                discoveryQueue.removeValue(forKey: evicted.identity)
                deferredDiscovery.insert(evicted.identity)
            }
            if olderSubtitles.isEmpty { hasEarlierSubtitles = true }
            else { olderSubtitles.append(evicted) }
        }
        if case let .partial(generation, id, text) = unnormalized,
           state.temporarySubtitle?.identity == .init(generation: generation, segmentID: id) {
            rawDraft = .init(identity: .init(generation: generation, segmentID: id), text: text)
        }
        if case let .partial(generation, id, _) = event,
           let draft = state.temporarySubtitle,
           draft.identity == .init(generation: generation, segmentID: id) {
            if liveDraftSnapshot?.identity != draft.identity || liveDraftSnapshot?.text != draft.text {
                liveDraftVersion &+= 1
                liveDraftSnapshot = (draft.identity, draft.text)
            }
        } else if state.temporarySubtitle == nil {
            liveDraftSnapshot = nil
        }
        if before == nil, case let .commit(generation, segmentID, text, _, _) = unnormalized,
           let row = state.committedSubtitles.last,
           row.identity == .init(generation: generation, segmentID: segmentID) {
            let edits = draftTermEdits.filter { $0.identity == row.identity }
            let normalized = correctTermSpellings(in: text)
            if edits.isEmpty && normalized != text {
                originalTermCommits[row.identity] = .init(text: text, version: row.originalVersion)
            }
            let original = applyDraftEdits(to: normalized, edits: edits.dropLast())
            if let edit = edits.last, row.originalText != original {
                committedDraftUndo[edit.id] = (row.identity, original, row.originalVersion)
            }
            draftTermEdits.removeAll { $0.identity == row.identity }
            if committedDraftUndo.count + originalTermCommits.count > SubtitleState.committedHistoryLimit {
                let active = Set(state.committedSubtitles.map(\.identity))
                committedDraftUndo = committedDraftUndo.filter { active.contains($0.value.identity) }
                originalTermCommits = originalTermCommits.filter { active.contains($0.key) }
            }
        }
        if state.temporarySubtitle?.identity != rawDraft?.identity { rawDraft = nil }
        if let draft = state.temporarySubtitle {
            draftTermEdits.removeAll { $0.identity != draft.identity }
        } else {
            draftTermEdits.removeAll()
        }
        if case .commit = event, let identity,
           let final = state.committedSubtitles.last, final.identity == identity {
            handoffPreviewForCommit(identity: identity, sourceText: final.originalText, lane: .draft)
            handoffPreviewForCommit(identity: identity, sourceText: final.originalText, lane: .closing)
        }
        if let identity, let archive = archiveGenerations[identity.generation],
           let after = state.committedSubtitles.first(where: { $0.identity == identity }),
           before?.originalText != after.originalText || before?.translation != after.translation {
            var payload = [
                "generation": String(identity.generation), "segmentID": identity.segmentID,
                "revision": String(after.originalVersion), "text": after.originalText,
                "translation": after.translation?.text ?? "", "translationLanguage": after.translation?.targetLanguage.rawValue ?? ""
            ]
            if let timing = after.timing {
                payload["elapsedSeconds"] = String(timing.elapsedSeconds)
                payload["timingSource"] = timing.isApproximate ? "approximate" : "audio"
                if let recorded = timing.recordedSamples {
                    payload["recordedSampleStart"] = String(recorded.lowerBound)
                    payload["recordedSampleEnd"] = String(recorded.upperBound)
                }
            }
            if let speaker = after.speaker { payload["speaker"] = speaker }
            archive.record("subtitle", payload)
        }
        if archiveGenerations.count > 16 {
            let retained = Set(state.committedSubtitles.map { $0.identity.generation }).union([state.generation])
            archiveGenerations = archiveGenerations.filter { retained.contains($0.key) }
        }
        if case .changeSource = event { translationDrafts.removeAll() }
        for effect in effects {
            switch effect {
            case let .requestTranslation(request):
                switch event {
                case .commit:
                    carryPreviewIntoCommit(request)
                    queued.append((request, translationSessionID, .live))
                case .correction, .manualEdit: queued.append((request, translationSessionID, .revision))
                case .reviewTranslation: queued.append((request, translationSessionID, .review))
                default: queued.append((request, translationSessionID, .history))
                }
            case let .cancelTranslation(request):
                queued.removeAll { $0.request.requestVersion == request.requestVersion }
                active[request.requestVersion]?.cancel()
                clearDraft(for: request)
            }
        }
        if let identity, let after = state.committedSubtitles.first(where: { $0.identity == identity }),
           before?.translationBasisVersion != after.translationBasisVersion,
           state.translationMode.targetLanguage == nil || translationConfiguration?.usesOpenCodeGo == false {
            enqueueDiscovery(after)
        }
        startQueuedTranslations()
        return effects
    }

    private func carryPreviewIntoCommit(_ request: TranslationRequest) {
        let sentences = CaptionReadingRows.sentenceParts(in: request.sourceText)
        var lines: [String] = []
        for (index, source) in sentences.enumerated() {
            let key = LiveTranslationKey(identity: request.identity, index: index)
            guard let preview = liveTranslations[key], preview.sessionID == translationSessionID,
                  preview.completedSource == source,
                  let snapshot = preview.completedSnapshot,
                  Self.liveSourceSnapshot(sentences, through: index) == snapshot,
                  let text = preview.completedText else { break }
            lines.append(text)
        }
        if !lines.isEmpty {
            publishDraft(lines.joined(separator: "\n"), request: request, sessionID: translationSessionID)
        }
    }

    private func handoffPreviewForCommit(
        identity: SubtitleSegmentIdentity, sourceText: String, lane: LivePreviewLane
    ) {
        let task: Task<Void, Never>?
        let taskID: UUID?
        let preview: LivePreviewRequest?
        switch lane {
        case .draft:
            task = liveTranslationTask
            taskID = liveTranslationTaskID
            preview = liveTranslationInFlight
        case .closing:
            task = closingPreviewTask
            taskID = closingPreviewTaskID
            preview = closingPreviewInFlight
        }
        guard let task, let taskID else { return }
        let belongsToCommit: Bool
        switch lane {
        case .draft:
            belongsToCommit = preview?.identity == identity || (preview == nil && liveTranslationIdentity == identity)
        case .closing:
            belongsToCommit = preview?.identity == identity
        }
        guard belongsToCommit else { return }

        let finalSources = CaptionReadingRows.sentenceParts(in: sourceText)
        let reusable = preview.map {
            $0.identity == identity && $0.sessionID == translationSessionID
                && finalSources.indices.contains($0.index) && finalSources[$0.index] == $0.source
        } ?? false
        if reusable {
            finishingPreviews[identity, default: [:]][taskID] = task
        } else {
            task.cancel()
        }

        switch lane {
        case .draft:
            liveTranslationTask = nil
            liveTranslationTaskID = nil
            liveTranslationInFlight = nil
        case .closing:
            closingPreviewTask = nil
            closingPreviewTaskID = nil
            closingPreviewInFlight = nil
        }
    }

    func setMeetingTerms(
        _ spellings: [String], after: String, selection: (row: CommittedSubtitle, range: NSRange)? = nil
    ) -> [CommittedSubtitle] {
        for before in spellings {
            meetingTerms.removeAll { $0.before == before }
            meetingTerms.append((before, after))
            meetingArchive?.record("userTerm", ["before": before, "after": after])
        }
        var previous: [CommittedSubtitle] = []
        for row in state.committedSubtitles {
            let source: String
            if let selection, selection.row.identity == row.identity,
               let range = Range(selection.range, in: row.originalText) {
                source = row.originalText.replacingCharacters(in: range, with: after)
            } else {
                source = row.originalText
            }
            let replacement = Self.applyingSpellings(spellings, after: after, in: source)
            guard replacement != row.originalText else { continue }
            previous.append(row)
            send(.manualEdit(identity: row.identity, version: row.originalVersion, original: replacement, translation: nil))
        }
        refreshDraft()
        return previous
    }

    nonisolated static func applyingSpellings(_ spellings: [String], after: String, in text: String) -> String {
        replacingTerms(spellings.map { ($0, after) }, in: text)
    }

    nonisolated static func replacingTerm(_ before: String, with after: String, in text: String) -> String {
        replacingTerms([(before, after)], in: text)
    }

    nonisolated static func termMatches(_ term: String, in text: String) -> [Range<String.Index>] {
        guard !term.isEmpty, !text.isEmpty else { return [] }
        func wordCharacter(_ char: Character) -> Bool {
            let folded = String(char).folding(options: .widthInsensitive, locale: nil)
            return folded.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 95
            }
        }
        let leading = term.first.map(wordCharacter) == true
        let trailing = term.last.map(wordCharacter) == true
        var start = text.startIndex
        var matches: [Range<String.Index>] = []
        while let match = text.range(of: term, options: [.caseInsensitive, .widthInsensitive], range: start..<text.endIndex),
              !match.isEmpty {
            start = match.upperBound
            if leading && match.lowerBound > text.startIndex && wordCharacter(text[text.index(before: match.lowerBound)]) { continue }
            if trailing && match.upperBound < text.endIndex && wordCharacter(text[match.upperBound]) { continue }
            matches.append(match)
        }
        return matches
    }

    nonisolated private static func replacingTerms(_ rules: [(before: String, after: String)], in text: String) -> String {
        let matches = rules.enumerated().flatMap { index, rule in
            termMatches(rule.before, in: text).map { (range: $0, after: rule.after, priority: index) }
        }.sorted {
            if $0.range.lowerBound != $1.range.lowerBound { return $0.range.lowerBound < $1.range.lowerBound }
            if $0.range.upperBound != $1.range.upperBound { return $0.range.upperBound > $1.range.upperBound }
            return $0.priority > $1.priority
        }
        guard !matches.isEmpty else { return text }
        var start = text.startIndex
        var result = ""
        for match in matches where match.range.lowerBound >= start {
            result += text[start..<match.range.lowerBound]
            result += match.after
            start = match.range.upperBound
        }
        return result + text[start...]
    }

    func translationTerms(in source: String) -> [String] {
        var seen = Set<String>()
        return Array(meetingTerms.reversed().compactMap { rule in
            !Self.termMatches(rule.after, in: source).isEmpty && seen.insert(rule.after).inserted ? rule.after : nil
        }.prefix(8))
    }

    func undoMeetingTerms(_ rules: [(before: String, previous: String?)], excluding: Set<SubtitleSegmentIdentity>) {
        for rule in rules {
            meetingTerms.removeAll { $0.before == rule.before }
            if let previous = rule.previous { meetingTerms.append((rule.before, previous)) }
            meetingArchive?.record("userTermUndo", ["before": rule.before, "restored": rule.previous ?? ""])
        }
        for row in state.committedSubtitles where !excluding.contains(row.identity) {
            guard let source = originalTermCommits[row.identity], row.originalVersion == source.version else { continue }
            let normalized = correctTermSpellings(in: source.text)
            guard normalized != row.originalText else { continue }
            send(.manualEdit(identity: row.identity, version: row.originalVersion, original: normalized, translation: nil))
            originalTermCommits[row.identity] = normalized == source.text ? nil
                : .init(text: source.text, version: row.originalVersion + 1)
        }
        refreshDraft()
    }

    func applyDraftEdit(_ edit: DraftTermEdit, snapshot: String) -> Bool {
        guard let draft = state.temporarySubtitle, draft.identity == edit.identity, draft.text.hasPrefix(snapshot),
              let range = CaptionReadingRows.characterRange(edit.range, in: draft.text), draft.text[range] == edit.before,
              draftTermEdits.count < 16 else { return false }
        draftTermEdits.append(edit)
        refreshDraft()
        return true
    }

    func undoDraftEdit(_ id: UUID) -> Bool {
        if draftTermEdits.last?.id == id {
            draftTermEdits.removeLast()
            refreshDraft()
            return true
        }
        guard let undo = committedDraftUndo[id],
              state.committedSubtitles.contains(where: { $0.identity == undo.identity && $0.originalVersion == undo.version }) else { return false }
        send(.manualEdit(identity: undo.identity, version: undo.version, original: undo.original, translation: nil))
        committedDraftUndo[id] = nil
        return true
    }

    private func refreshDraft() {
        guard let draft = rawDraft, state.temporarySubtitle?.identity == draft.identity else { return }
        send(.partial(generation: draft.identity.generation, segmentID: draft.identity.segmentID, text: draft.text))
    }

    func correctTermSpellings(in text: String) -> String {
        Self.replacingTerms(meetingTerms, in: text)
    }

    private func applyDraftEdits(to text: String, edits: ArraySlice<DraftTermEdit>) -> String {
        edits.reduce(text) { result, edit in
            guard let range = CaptionReadingRows.characterRange(edit.range, in: result), result[range] == edit.before else { return result }
            return result.replacingCharacters(in: range, with: edit.after)
        }
    }

    private func applyMeetingTerms(to event: SubtitleEvent) -> SubtitleEvent {
        func correct(_ text: String, generation: UInt64, id: String) -> String {
            let edits = draftTermEdits.filter { $0.identity == .init(generation: generation, segmentID: id) }
            return applyDraftEdits(to: correctTermSpellings(in: text), edits: edits[...])
        }
        switch event {
        case let .partial(generation, id, text):
            return .partial(generation: generation, segmentID: id, text: correct(text, generation: generation, id: id))
        case let .commit(generation, id, text, timing, speaker):
            let updated = correct(text, generation: generation, id: id)
            if updated != text, generation == state.generation {
                archiveGenerations[generation]?.record("rawSubtitle", [
                    "generation": String(generation), "segmentID": id, "text": text
                ])
            }
            return .commit(generation: generation, segmentID: id, text: updated, timing: timing, speaker: speaker)
        case let .correction(candidate):
            let revised = correctTermSpellings(in: candidate.correctedText)
            guard let row = state.committedSubtitles.first(where: { $0.identity == candidate.identity }) else { return event }
            let keepsDraftEdit = committedDraftUndo.values.contains {
                $0.identity == candidate.identity && $0.version == candidate.expectedOriginalVersion
            }
            let losesApprovedTerm = translationTerms(in: row.originalText).contains {
                Self.termMatches($0, in: revised).isEmpty
            }
            return .correction(.init(identity: candidate.identity, expectedOriginalVersion: candidate.expectedOriginalVersion,
                                     correctedText: keepsDraftEdit || losesApprovedTerm ? row.originalText : revised))
        default: return event
        }
    }

    private func resetLiveTranslation() {
        liveTranslationTask?.cancel()
        closingPreviewTask?.cancel()
        liveTranslationTask = nil
        liveTranslationTaskID = nil
        liveTranslationInFlight = nil
        closingPreviewTask = nil
        closingPreviewTaskID = nil
        closingPreviewInFlight = nil
        liveTranslationIdentity = nil
        attemptedLiveSources.removeAll()
        liveTranslations.removeAll()
    }

    private func scheduleLiveTranslation() {
        guard let draft = state.temporarySubtitle, draft.identity.generation == state.generation,
              let target = state.translationMode.targetLanguage
        else {
            if liveTranslationIdentity != nil { resetLiveTranslation() }
            return
        }
        if liveTranslationIdentity != draft.identity {
            resetLiveTranslation()
            liveTranslationIdentity = draft.identity
        }
        let rows = CaptionReadingRows.sentenceParts(in: draft.text)
        let identity = draft.identity
        let retained = liveTranslations.filter {
            $0.key.identity == identity && rows.indices.contains($0.key.index)
                && rows[$0.key.index].hasPrefix($0.value.source)
                && Self.liveSourceSnapshot(rows, through: $0.key.index).hasPrefix($0.value.sourceSnapshot)
                && $0.value.sessionID == translationSessionID
        }
        if retained.count != liveTranslations.count { liveTranslations = retained }
        attemptedLiveSources = attemptedLiveSources.filter { key, snapshot in
            key.identity == identity && rows.indices.contains(key.index)
                && Self.liveSourceSnapshot(rows, through: key.index).hasPrefix(snapshot)
        }

        let closed = CaptionReadingRows.sentenceParts(in: draft.text, includeTrailingFragment: false)
        if closingPreviewTask == nil,
           let index = closed.indices.first(where: { index in
               attemptedLiveSources[LiveTranslationKey(identity: identity, index: index)]
                != Self.liveSourceSnapshot(rows, through: index)
           }) {
            let preview = makeLivePreview(draft, target: target, index: index,
                                          source: closed[index], closing: true)
            attemptedLiveSources[LiveTranslationKey(identity: identity, index: index)] = preview.sourceSnapshot
            startClosingPreview(preview)
        }

        guard liveTranslationTask == nil,
              let tail = latestDraftPreview(in: draft.text),
              (5...240).contains(tail.source.count),
              attemptedLiveSources[LiveTranslationKey(identity: identity, index: tail.index)]
                != Self.liveSourceSnapshot(rows, through: tail.index) else { return }

        let taskID = UUID()
        let session = translationSessionID
        liveTranslationTaskID = taskID
        liveTranslationTask = Task { [weak self, translator] in
            guard let self else { return }
            do {
                let previouslyShown = self.liveTranslations[LiveTranslationKey(identity: identity, index: tail.index)] != nil
                try await Task.sleep(for: .milliseconds(previouslyShown ? 750 : 400))
            }
            catch {
                self.finishLivePreviewTask(taskID, identity: identity, sessionID: session, lane: .draft)
                return
            }
            guard !Task.isCancelled, self.translationSessionID == session,
                  let current = self.state.temporarySubtitle, current.identity == identity,
                  let latest = self.latestDraftPreview(in: current.text),
                  (5...240).contains(latest.source.count) else {
                self.finishLivePreviewTask(taskID, identity: identity, sessionID: session, lane: .draft)
                return
            }
            let key = LiveTranslationKey(identity: identity, index: latest.index)
            let preview = self.makeLivePreview(current, target: target, index: latest.index,
                                               source: latest.source, closing: false)
            guard self.attemptedLiveSources[key] != preview.sourceSnapshot else {
                self.finishLivePreviewTask(taskID, identity: identity, sessionID: session, lane: .draft)
                return
            }
            self.attemptedLiveSources[key] = preview.sourceSnapshot
            self.liveTranslationInFlight = preview
            await self.performLivePreview(preview, taskID: taskID, lane: .draft, translator: translator)
        }
    }

    private func latestDraftPreview(in text: String) -> (index: Int, source: String)? {
        let closed = CaptionReadingRows.sentenceParts(in: text, includeTrailingFragment: false)
        let all = CaptionReadingRows.sentenceParts(in: text)
        guard all.count > closed.count, let source = all.last else { return nil }
        return (all.count - 1, source)
    }

    private func makeLivePreview(
        _ draft: TemporarySubtitle, target: SubtitleLanguage, index: Int, source: String, closing: Bool
    ) -> LivePreviewRequest {
        let rows = CaptionReadingRows.sentenceParts(in: draft.text)
        return LivePreviewRequest(
            identity: draft.identity, index: index, source: source,
            sourceSnapshot: Self.liveSourceSnapshot(rows, through: index),
            sourceVersion: liveDraftVersion, sessionID: translationSessionID, target: target,
            recentContext: Array(rows.prefix(index).suffix(2)), preferredSpellings: translationTerms(in: source),
            closing: closing
        )
    }

    static func liveSourceSnapshot(_ sentences: [String], through index: Int) -> String {
        sentences.prefix(index + 1).joined(separator: "\n")
    }

    private func startClosingPreview(_ preview: LivePreviewRequest) {
        guard closingPreviewTask == nil else { return }
        let taskID = UUID()
        let configuration = translationConfiguration
        closingPreviewTaskID = taskID
        closingPreviewInFlight = preview
        closingPreviewTask = Task { [weak self, translator] in
            guard let self else { return }
            await self.performLivePreview(preview, taskID: taskID, lane: .closing,
                                          translator: translator, configuration: configuration)
        }
    }

    private func performLivePreview(
        _ preview: LivePreviewRequest, taskID: UUID, lane: LivePreviewLane,
        translator: SubtitleTranslationClient, configuration: SubtitleTranslationConfiguration? = nil
    ) async {
        let request = TranslationRequest(identity: preview.identity, sourceOriginalVersion: 0,
                                         targetLanguage: preview.target, requestVersion: 0,
                                         sourceText: preview.source, recentContext: preview.recentContext,
                                         preferredSpellings: preview.preferredSpellings)
        do {
            let result = try await translator.translate(
                request, using: preview.closing ? configuration : nil, sessionID: preview.sessionID,
                discover: false, preferLocal: true,
                preferredSpellings: preview.preferredSpellings
            ) { [weak self] text in
                guard !preview.closing, let self else { return }
                guard let text, !text.isEmpty else {
                    await self.clearLiveTranslationDraft(preview)
                    await self.discardLiveTranslationCandidate(preview)
                    return
                }
                await self.publishLiveTranslation(text, preview: preview, completed: false)
            }
            guard !Task.isCancelled else {
                finishLivePreviewTask(taskID, identity: preview.identity, sessionID: preview.sessionID, lane: lane)
                return
            }
            publishLiveTranslation(result.text, preview: preview, completed: true)
        } catch {
            // The committed request and its original fallback chain remain available.
        }
        finishLivePreviewTask(taskID, identity: preview.identity, sessionID: preview.sessionID, lane: lane)
    }

    private func finishLivePreviewTask(
        _ taskID: UUID, identity: SubtitleSegmentIdentity, sessionID: UUID, lane: LivePreviewLane
    ) {
        switch lane {
        case .draft where liveTranslationTaskID == taskID:
            liveTranslationTask = nil
            liveTranslationTaskID = nil
            liveTranslationInFlight = nil
        case .closing where closingPreviewTaskID == taskID:
            closingPreviewTask = nil
            closingPreviewTaskID = nil
            closingPreviewInFlight = nil
        default:
            break
        }
        if var tasks = finishingPreviews[identity], tasks.removeValue(forKey: taskID) != nil {
            finishingPreviews[identity] = tasks.isEmpty ? nil : tasks
        }
        if sessionID == translationSessionID { startQueuedTranslations() }
    }

    static func nextPreview(
        in text: String, attempted: [Int: String], lastWasClosing: Bool
    ) -> (index: Int, source: String, closing: Bool)? {
        let closed = CaptionReadingRows.sentenceParts(in: text, includeTrailingFragment: false)
        let all = CaptionReadingRows.sentenceParts(in: text)
        if lastWasClosing, all.count > closed.count, let tail = all.last,
           (5...240).contains(tail.count), attempted[closed.count] != tail {
            return (closed.count, tail, false)
        }
        if let next = closed.indices.first(where: { attempted[$0] != closed[$0] }) {
            return (next, closed[next], true)
        }
        if all.count > closed.count, let tail = all.last, (5...240).contains(tail.count),
           attempted[closed.count] != tail {
            return (closed.count, tail, false)
        }
        return nil
    }

    static func previewSources(_ text: String) -> [String] {
        latestPreview(in: text).map { [$0.1] } ?? []
    }

    private static func latestPreview(in text: String) -> (Int, String)? {
        let complete = CaptionReadingRows.sentenceParts(in: text, includeTrailingFragment: false)
        let all = CaptionReadingRows.sentenceParts(in: text)
        if all.count > complete.count, let tail = all.last, (5...240).contains(tail.count) {
            return (all.count - 1, tail)
        }
        return complete.indices.reversed().first(where: { (5...240).contains(complete[$0].count) })
            .map { ($0, complete[$0]) }
    }

    static func stableTranslationPrefix(previous: String, current: String) -> String? {
        let old = Array(previous)
        let new = Array(current)
        var shared = 0
        while shared < min(old.count, new.count), old[shared] == new[shared] { shared += 1 }
        guard shared > 0 else { return nil }
        var stableCount = shared
        if shared < old.count, shared < new.count,
           old[shared - 1].isASCII && (old[shared - 1].isLetter || old[shared - 1].isNumber),
           old[shared].isASCII && (old[shared].isLetter || old[shared].isNumber),
           new[shared].isASCII && (new[shared].isLetter || new[shared].isNumber) {
            stableCount = old[..<shared].lastIndex(where: { $0.isWhitespace || $0.isPunctuation }).map { $0 + 1 } ?? 0
        }
        while stableCount > 0, old[stableCount - 1].isWhitespace { stableCount -= 1 }
        guard stableCount >= 2 else { return nil }
        let prefix = String(old[..<stableCount])
        return prefix.contains(where: { $0.isLetter || $0.isNumber }) ? prefix : nil
    }

    static func liveTranslationUpdate(
        previous: LiveTranslation?, identity: SubtitleSegmentIdentity, index: Int,
        source: String, sourceSnapshot: String, sourceVersion: UInt64, sessionID: UUID,
        candidate: String, completed: Bool
    ) -> LiveTranslation? {
        guard !candidate.isEmpty else { return nil }
        if let previous {
            guard previous.identity == identity, previous.sourceIndex == index,
                  previous.sessionID == sessionID, sourceVersion >= previous.sourceVersion,
                  source.hasPrefix(previous.source), sourceSnapshot.hasPrefix(previous.sourceSnapshot)
            else { return nil }
        }

        let stablePrefix: String?
        let completedText: String?
        let completedSource: String?
        let completedSnapshot: String?
        let completedSourceVersion: UInt64?
        if completed {
            if let previous, let priorText = previous.completedText,
               let priorSnapshot = previous.completedSnapshot, priorSnapshot != sourceSnapshot {
                stablePrefix = stableTranslationPrefix(previous: priorText, current: candidate)
            } else if let priorPrefix = previous?.stablePrefix, candidate.hasPrefix(priorPrefix) {
                stablePrefix = priorPrefix
            } else {
                stablePrefix = nil
            }
            completedText = candidate
            completedSource = source
            completedSnapshot = sourceSnapshot
            completedSourceVersion = sourceVersion
        } else {
            if let previous {
                let sameSnapshot = previous.sourceSnapshot == sourceSnapshot
                    && previous.sourceVersion == sourceVersion
                if sameSnapshot {
                    guard candidate.count >= previous.text.count, candidate.hasPrefix(previous.text) else { return nil }
                } else {
                    guard let priorPrefix = previous.stablePrefix,
                          candidate.hasPrefix(priorPrefix), candidate.count >= previous.text.count else { return nil }
                }
            }
            stablePrefix = previous?.stablePrefix
            completedText = previous?.completedText
            completedSource = previous?.completedSource
            completedSnapshot = previous?.completedSnapshot
            completedSourceVersion = previous?.completedSourceVersion
        }

        return LiveTranslation(identity: identity, sourceIndex: index, source: source,
                               sourceSnapshot: sourceSnapshot, sessionID: sessionID,
                               sourceVersion: sourceVersion, text: candidate, stablePrefix: stablePrefix,
                               completedText: completedText, completedSource: completedSource,
                               completedSnapshot: completedSnapshot,
                               completedSourceVersion: completedSourceVersion)
    }

    private func publishLiveTranslation(
        _ text: String, preview: LivePreviewRequest, completed: Bool
    ) {
        guard !Task.isCancelled, preview.sessionID == translationSessionID,
              preview.sourceVersion <= liveDraftVersion else { return }
        if let pending = state.pendingTranslationRequests.first(where: { $0.identity == preview.identity }),
           preview.index == 0, CaptionReadingRows.sentenceParts(in: pending.sourceText).first == preview.source {
            publishDraft(text, request: pending, sessionID: preview.sessionID)
        }
        guard let draft = state.temporarySubtitle, draft.identity == preview.identity else { return }
        let current = CaptionReadingRows.sentenceParts(in: draft.text)
        guard current.indices.contains(preview.index), current[preview.index].hasPrefix(preview.source),
              Self.liveSourceSnapshot(current, through: preview.index).hasPrefix(preview.sourceSnapshot) else { return }
        let key = LiveTranslationKey(identity: preview.identity, index: preview.index)
        if let updated = Self.liveTranslationUpdate(
            previous: liveTranslations[key], identity: preview.identity, index: preview.index,
            source: preview.source, sourceSnapshot: preview.sourceSnapshot,
            sourceVersion: preview.sourceVersion, sessionID: preview.sessionID,
            candidate: text, completed: completed
        ) {
            liveTranslations[key] = updated
        }
    }

    private func clearLiveTranslationDraft(_ preview: LivePreviewRequest) {
        guard let pending = state.pendingTranslationRequests.first(where: { request in
            request.identity == preview.identity && preview.index == 0
                && CaptionReadingRows.sentenceParts(in: request.sourceText).first == preview.source
        }) else { return }
        publishDraft(nil, request: pending, sessionID: preview.sessionID)
    }

    private func discardLiveTranslationCandidate(_ preview: LivePreviewRequest) {
        guard preview.sessionID == translationSessionID else { return }
        let key = LiveTranslationKey(identity: preview.identity, index: preview.index)
        guard let current = liveTranslations[key], current.sourceSnapshot == preview.sourceSnapshot,
              current.sourceVersion == preview.sourceVersion else { return }
        guard let completedText = current.completedText,
              let completedSource = current.completedSource,
              let completedSnapshot = current.completedSnapshot,
              let completedSourceVersion = current.completedSourceVersion else {
            liveTranslations.removeValue(forKey: key)
            return
        }
        liveTranslations[key] = LiveTranslation(
            identity: current.identity, sourceIndex: current.sourceIndex, source: completedSource,
            sourceSnapshot: completedSnapshot, sessionID: current.sessionID,
            sourceVersion: completedSourceVersion, text: completedText, stablePrefix: current.stablePrefix,
            completedText: completedText, completedSource: completedSource,
            completedSnapshot: completedSnapshot, completedSourceVersion: completedSourceVersion
        )
    }

    private func startQueuedTranslations() {
        defer { scheduleLiveTranslation() }
        while !queued.isEmpty {
            let running = active.filter { !$0.value.isCancelled }
            let liveAvailable = !running.keys.contains { !activeBackground.contains($0) }
            let backgroundAvailable = !running.keys.contains { activeBackground.contains($0) }
            let live = liveAvailable ? queued.firstIndex {
                $0.work == .live && translationCanStart($0.request)
            } : nil
            let background = backgroundAvailable ? (
                queued.lastIndex { $0.work == .revision && translationCanStart($0.request) }
                ?? queued.firstIndex { $0.work != .live && translationCanStart($0.request) }
            ) : nil
            guard let index = live ?? background else { return }
            let item = queued.remove(at: index)
            let request = item.request
            let configuration = translationConfiguration
            let reusedResearch = reuseCompletedResearchSelection(for: request)
            let discover = configuration?.usesOpenCodeGo == true
                && !reusedResearch
                && discovered[request.identity] != request.sourceOriginalVersion
                && discoveryQueue[request.identity]?.subtitle.originalVersion != request.sourceOriginalVersion
                && translationDiscovery[request.identity]?.version != request.sourceOriginalVersion
            if discover {
                translationDiscovery[request.identity] = (request.sourceOriginalVersion, request.requestVersion)
            }
            let preferredSpellings = translationTerms(in: request.sourceText)
            let retained: [Int: String]
            if item.work == .review,
               let previous = state.committedSubtitles.first(where: { $0.identity == request.identity })?.translation {
                let priorLines = previous.text.components(separatedBy: .newlines)
                let earlier = CaptionReadingRows.sentenceParts(in: request.sourceText)
                let reviewed = Self.contextualReviewIndices(request, translation: previous.text, spellings: preferredSpellings)
                retained = priorLines.count == earlier.count
                    ? Dictionary(uniqueKeysWithValues: priorLines.enumerated().filter { !reviewed.contains($0.offset) }
                        .map { ($0.offset, $0.element) }) : [:]
            } else {
                retained = [:]
            }
            if item.work != .live { activeBackground.insert(request.requestVersion) }
            active[request.requestVersion] = Task(priority: item.work == .live ? .userInitiated : .utility) { [weak self, translator] in
                let result: Result<SubtitleTranslationClient.Translation, Error>
                do {
                    result = .success(try await translator.translate(request, using: configuration, sessionID: item.sessionID, discover: discover,
                                                                     preferLocal: item.work == .live || item.work == .history || configuration == nil,
                                                                     reuseCompletedSentences: item.work != .review,
                                                                     retainedSentences: retained,
                                                                     preferredSpellings: preferredSpellings) {
                        [weak self] text in
                        await self?.publishDraft(text, request: request, sessionID: item.sessionID)
                    })
                } catch {
                    result = .failure(error)
                }
                guard let self else { return }
                active.removeValue(forKey: request.requestVersion)
                activeBackground.remove(request.requestVersion)
                clearDraft(for: request)
                let ownsDiscovery = translationDiscovery[request.identity]?.request == request.requestVersion
                if ownsDiscovery { translationDiscovery.removeValue(forKey: request.identity) }
                let caption = ownsDiscovery ? state.committedSubtitles.first {
                    $0.identity == request.identity && $0.originalVersion == request.sourceOriginalVersion
                } : nil
                if Task.isCancelled {
                    if let caption, state.translationMode.targetLanguage == nil { enqueueDiscovery(caption) }
                    startQueuedTranslations()
                    return
                }
                switch result {
                case let .success(translation):
                    archiveGenerations[request.identity.generation]?.record("translationRoute", [
                        "segmentID": request.identity.segmentID, "model": translation.model,
                        "reason": translation.fallbackReason ?? "primary", "elapsed": String(describing: translation.elapsed)
                    ])
                    let needsReview = configuration != nil && item.work == .live
                        && ["Apple Translation", HySubtitleTranslator.model].contains(translation.model)
                        && !Self.contextualReviewIndices(request, translation: translation.text, spellings: preferredSpellings).isEmpty
                    if request.requestVersion >= latestReportedVersion {
                        latestReportedVersion = request.requestVersion
                        translationError = nil
                        if item.sessionID == translationSessionID {
                            latestTranslation = translation
                        }
                    }
                    if let caption, ownsDiscovery {
                        if translation.uncoveredResearchTexts.isEmpty {
                            publishResearchHints(translation.researchHints ?? [], request: request)
                        } else {
                            enqueueDiscovery(caption,
                                             uncoveredTexts: translation.uncoveredResearchTexts,
                                             retainedHints: translation.researchHints ?? [],
                                             recentContext: request.recentContext)
                        }
                    }
                    send(.translationSucceeded(request: request, translatedText: translation.text))
                    if needsReview, item.sessionID == translationSessionID {
                        send(.reviewTranslation(request.identity, expectedRequestVersion: request.requestVersion))
                    }
                case let .failure(error):
                    if let caption { enqueueDiscovery(caption) }
                    let detail = SubtitleTranslationClient.failureReason(error)
                    archiveGenerations[request.identity.generation]?.record("translationFailure", [
                        "segmentID": request.identity.segmentID, "reason": detail
                    ])
                    if item.work == .review {
                        send(.translationFailed(request: request))
                    } else {
                        finish(request, error: "翻译失败（\(detail)），原字幕仍可阅读。")
                    }
                    startQueuedTranslations()
                }
            }
        }
    }

    static func contextualReviewIndices(
        _ request: TranslationRequest, translation: String, spellings: [String]
    ) -> Set<Int> {
        let parts = CaptionReadingRows.sentenceParts(in: request.sourceText)
        let lines = translation.components(separatedBy: .newlines)
        let reference = /(?i)^(?:(?:but|and|then)\s+)?(?:it|they|he|she|this|that|the company|the former|the latter)\b|^(?:(?:但|然后|所以)[，, ]*)?(?:该公司|这家公司|前者|后者|它|他们|她们|[他她](?:说|表示|认为|提到|将|已|[，, ]))/
        let impersonal = /(?i)^(?:(?:but|and|then)\s+)?it(?:'s| is| was)\s+(?:likely|possible|important|clear|hard|necessary|raining|snowing)\b/
        return Set(parts.indices.filter { index in
            let source = parts[index]
            let output = lines.count == parts.count ? lines[index] : translation
            let missingTerm = spellings.contains { spelling in
                spelling.unicodeScalars.allSatisfy { $0.isASCII } && spelling.contains(where: \.isLetter)
                    && !termMatches(spelling, in: source).isEmpty && termMatches(spelling, in: output).isEmpty
            }
            let hasContext = index > 0 || request.recentContext.contains {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return missingTerm || (hasContext && source.firstMatch(of: reference) != nil
                                   && source.firstMatch(of: impersonal) == nil)
        })
    }

    private func translationCanStart(_ request: TranslationRequest) -> Bool {
        guard finishingPreviews[request.identity]?.isEmpty != false else { return false }
        guard let claim = translationDiscovery[request.identity],
              claim.version == request.sourceOriginalVersion else { return true }
        return active[claim.request]?.isCancelled != true
    }

    // A live revision always supersedes the queued snapshot, even after an asynchronous lookup.
    func discoveryRow(_ id: SubtitleSegmentIdentity) -> CommittedSubtitle? {
        state.committedSubtitles.first { $0.identity == id } ?? discoveryQueue[id]?.subtitle
    }

    func isArchivedDiscovery(_ request: TranslationRequest) -> Bool {
        guard meetingEndedAt != nil, let row = discoveryQueue[request.identity]?.subtitle else { return false }
        return row.originalVersion == request.sourceOriginalVersion && row.originalText == request.sourceText
    }

    private var replayRunning = false
    private var stoppingDiscovery = false
    nonisolated static func priorityDiscovery(_ text: String) -> Bool {
        ["融资", "收购", "估值", "投资", "发布", "创始人", "股权", "营收", "并购", "上市"].contains { text.contains($0) }
    }

    private func replayUncovered(audit: Bool = false) {
        guard !stoppingDiscovery, meetingEndedAt != nil, !replayRunning,
              audit || (!deferredDiscovery.isEmpty && discoveryQueue.count < 200),
              let archive = meetingArchive else { return }
        let session = meetingID
        replayRunning = true
        Task {
            await archive.settle()
            let rows = await Task.detached(priority: .utility) {
                let uncovered = MeetingArchive.recentSubtitles(in: archive.directory, complete: true, uncoveredOnly: true)
                var important = [CommittedSubtitle](), rest = [CommittedSubtitle]()
                for row in uncovered {
                    if Self.priorityDiscovery(row.originalText) { important.append(row) }
                    else { rest.append(row) }
                }
                return (ordered: important + rest, priorityCount: important.count)
            }.value
            guard meetingID == session, !stoppingDiscovery else { return }
            replayRunning = false
            if audit {
                for row in rows.ordered.prefix(rows.priorityCount) where discoveryReceipt[row.identity] != row.originalVersion &&
                    discoveryQueue[row.identity] == nil {
                    deferredDiscovery.insert(row.identity)
                }
            }
            for row in rows.ordered where deferredDiscovery.contains(row.identity) {
                if discoveryQueue.count >= 300 { break }
                deferredDiscovery.remove(row.identity)
                let latest = discoveryRow(row.identity) ?? row
                guard discoveryReceipt[row.identity] != latest.originalVersion,
                      discoveryQueue[row.identity] == nil else { continue }
                translationDiscovery.removeValue(forKey: row.identity)
                let key = DiscoveryAttemptKey(meeting: session, identity: row.identity, version: latest.originalVersion)
                discoveryAttempts.removeValue(forKey: key)
                enqueueDiscovery(latest)
            }
            archive.record("discoveryReplay", ["pending": discoveryQueue.count, "deferred": deferredDiscovery.count])
        }
    }

    private func publishResearchHints(_ hints: [SubtitleTranslationClient.ResearchHint], request: TranslationRequest,
                                      completed: Bool = true) {
        guard let subtitle = discoveryRow(request.identity),
              subtitle.originalVersion == request.sourceOriginalVersion,
              subtitle.originalText == request.sourceText else { return }
        let wasDiscovered = discovered[request.identity] == request.sourceOriginalVersion
        if completed {
            let evidenceIdentities = Set(hints.flatMap { $0.captionEvidence?.map(\.identity) ?? [] })
            let evidenceSources = Dictionary(uniqueKeysWithValues: state.committedSubtitles
                .filter { evidenceIdentities.contains($0.identity) }
                .map { row in
                    (row.identity, CompletedResearchSelectionCache.SourceSnapshot(
                        sourceVersion: row.originalVersion, sourceText: row.originalText))
                })
            completedResearchSelections.recordCompleted(meetingID: meetingID, identity: request.identity,
                sourceVersion: request.sourceOriginalVersion, sourceText: subtitle.originalText,
                hints: hints, evidenceSources: evidenceSources)
            if discovered.count >= SubtitleState.committedHistoryLimit {
                let retained = Set(state.committedSubtitles.map(\.identity))
                discovered = discovered.filter { retained.contains($0.key) }
                completedResearchSelections.retain(identities: retained)
            }
            if discoveryReceipt[request.identity] != request.sourceOriginalVersion {
                meetingArchive?.record("discoveryReceipt", ["generation": String(request.identity.generation),
                    "segmentID": request.identity.segmentID, "revision": String(request.sourceOriginalVersion)])
            }
            discoveryReceipt[request.identity] = request.sourceOriginalVersion
            deferredDiscovery.remove(request.identity)
            discovered[request.identity] = request.sourceOriginalVersion
        }
        guard !wasDiscovered else { return }
        researchHints.send((request, hints))
    }

    private func reuseCompletedResearchSelection(for request: TranslationRequest) -> Bool {
        guard let subtitle = state.committedSubtitles.first(where: {
                  $0.identity == request.identity && $0.originalVersion == request.sourceOriginalVersion
              }) else { return false }
        let evidenceSources = Dictionary(uniqueKeysWithValues: state.committedSubtitles.map { row in
            (row.identity, CompletedResearchSelectionCache.SourceSnapshot(
                sourceVersion: row.originalVersion, sourceText: row.originalText))
        })
        guard let hints = completedResearchSelections.reuseCompleted(meetingID: meetingID,
            identity: request.identity, sourceVersion: request.sourceOriginalVersion,
            sourceText: subtitle.originalText, currentEvidenceSources: evidenceSources) else { return false }
        discoveryQueue.removeValue(forKey: request.identity)
        let attemptKey = DiscoveryAttemptKey(meeting: meetingID, identity: request.identity,
                                             version: request.sourceOriginalVersion)
        discoveryAttempts.removeValue(forKey: attemptKey)
        discoveryRetryAt.removeValue(forKey: attemptKey)
        publishResearchHints(hints, request: request)
        SubtitleTranslationClient.logResearchBatch(batchID: "reuse-\(UUID().uuidString)",
            applicationReused: 1, modelItems: 0, usage: nil)
        return true
    }

    private func enqueueDiscovery(
        _ subtitle: CommittedSubtitle, uncoveredTexts: [String]? = nil,
        retainedHints: [SubtitleTranslationClient.ResearchHint] = [], recentContext: [String] = []
    ) {
        guard !stoppingDiscovery, let config = researchConfiguration else { return }
        if subtitle.identity.generation == state.generation,
           let current = state.committedSubtitles.first(where: {
               $0.identity == subtitle.identity && $0.originalVersion == subtitle.originalVersion
           }) {
            let preceding = state.committedSubtitles.prefix { $0.identity != subtitle.identity }.suffix(2)
                .map { CaptionReadingRows.recentText($0.originalText) }
            let context = Array(Self.uniqueStrings(recentContext + preceding).suffix(8))
            let request = TranslationRequest(identity: current.identity, sourceOriginalVersion: current.originalVersion,
                targetLanguage: .english, requestVersion: 0, sourceText: current.originalText, recentContext: context)
            if reuseCompletedResearchSelection(for: request) { return }
        }
        guard discovered[subtitle.identity] != subtitle.originalVersion,
              translationDiscovery[subtitle.identity]?.version != subtitle.originalVersion else { return }
        let key = DiscoveryAttemptKey(meeting: meetingID, identity: subtitle.identity,
                                      version: subtitle.originalVersion)
        guard discoveryAttempts[key, default: 0] < 2 else { return }
        let sourceTexts = uncoveredTexts.flatMap { $0.isEmpty ? nil : $0 }
            ?? CaptionReadingRows.sentenceParts(in: subtitle.originalText)
        let texts = Self.uniqueStrings(sourceTexts)
        guard !texts.isEmpty else { return }
        let retained = retainedHints.filter { subtitle.originalText.contains($0.mention) }
        if var existing = discoveryQueue[subtitle.identity], existing.subtitle.originalVersion == subtitle.originalVersion {
            existing.uncoveredTexts = Self.uniqueStrings(existing.uncoveredTexts + texts)
            existing.retainedHints = Self.mergeResearchHints(existing.retainedHints, retained)
            existing.recentContext = Self.uniqueStrings(existing.recentContext + recentContext)
            discoveryQueue[subtitle.identity] = existing
        } else if discoveryQueue.count < 300 || discoveryQueue[subtitle.identity] != nil {
            discoveryQueue[subtitle.identity] = QueuedResearchDiscovery(
                subtitle: subtitle, uncoveredTexts: texts, retainedHints: retained, recentContext: recentContext
            )
        } else {
            deferredDiscovery.insert(subtitle.identity)
            meetingArchive?.record("discoveryDeferred", ["pending": discoveryQueue.count])
            return
        }
        guard discoveryTask == nil, discoveryQueue[subtitle.identity]?.subtitle.originalVersion == subtitle.originalVersion else { return }
        let session = meetingID
        discoveryTask = Task(priority: .utility) { [weak self, translator] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.meetingID == session else { return }

                if self.recognitionUnderPressure { continue }
                let live = self.state.committedSubtitles
                let liveIDs = Set(live.map(\.identity))
                let older = self.discoveryQueue.values.filter { !liveIDs.contains($0.subtitle.identity) }
                    .sorted { $0.queuedAt < $1.queuedAt }.map(\.subtitle)
                let rows = older + live
                let currentVersions = Dictionary(uniqueKeysWithValues: rows.map { ($0.identity, $0.originalVersion) })
                self.discoveryQueue = self.discoveryQueue.filter {
                    currentVersions[$0.key] == $0.value.subtitle.originalVersion
                }
                let now = Date()
                let batch = Array(rows.compactMap { row -> QueuedResearchDiscovery? in
                    guard let work = self.discoveryQueue[row.identity],
                          work.subtitle.originalVersion == row.originalVersion else { return nil }
                    let attemptKey = DiscoveryAttemptKey(meeting: session, identity: row.identity,
                                                         version: row.originalVersion)
                    guard self.discoveryAttempts[attemptKey, default: 0] < 2,
                          self.discoveryRetryAt[attemptKey].map({ $0 <= now }) ?? true else { return nil }
                    return work
                }.prefix(10))
                self.replayUncovered()
                if batch.isEmpty {
                    if self.discoveryQueue.isEmpty {
                        self.discoveryTask = nil
                        return
                    }
                    continue
                }
                if let first = batch.first, self.meetingEndedAt == nil, self.state.source != nil,
                   batch.count < 10, now.timeIntervalSince(first.queuedAt) < 8 {
                    continue
                }
                let startTime = batch.first?.subtitle.timing?.elapsedSeconds
                var window: [QueuedResearchDiscovery] = []
                for item in batch {
                    if let startTime, let time = item.subtitle.timing?.elapsedSeconds, time - startTime > 40 { break }
                    if let previous = window.last?.subtitle, let before = previous.timing?.recordedSamples,
                       let next = item.subtitle.timing?.recordedSamples,
                       next.lowerBound - before.upperBound >= 64_000 { break }
                    window.append(item)
                }

                let contextLimit = self.discoveryContextItemLimit
                let contextByIdentity = Dictionary(uniqueKeysWithValues: window.map { work in
                    (work.subtitle.identity, Self.discoveryContext(for: work, rows: rows, limit: contextLimit))
                })
                let source = window.map { $0.uncoveredTexts.joined(separator: "\n") }
                let context = Array(Self.uniqueStrings(
                    window.flatMap { contextByIdentity[$0.subtitle.identity] ?? [] }
                ).suffix(contextLimit))
                for work in window {
                    let key = DiscoveryAttemptKey(meeting: session, identity: work.subtitle.identity,
                                                  version: work.subtitle.originalVersion)
                    self.discoveryAttempts[key, default: 0] += 1
                }

                let batchID = UUID().uuidString
                let extractionStarted = ProcessInfo.processInfo.systemUptime
                let result: Result<SubtitleTranslationClient.ResearchBatch, Error>
                do {
                    result = .success(try await translator.extractResearchBatch(lines: source, context: context,
                                                                                using: config, sessionID: session))
                } catch {
                    result = .failure(error)
                }
                guard self.meetingID == session, !Task.isCancelled else { return }
                self.meetingArchive?.record("researchDiscovery", [
                    "rows": window.count, "queued": self.discoveryQueue.count, "deferred": self.deferredDiscovery.count,
                    "waitMs": Int(now.timeIntervalSince(window.first?.queuedAt ?? now) * 1000),
                    "computeMs": Int((ProcessInfo.processInfo.systemUptime - extractionStarted) * 1000)])
                switch result {
                case let .success(batchResult):
                    self.discoveryContextItemLimit = SubtitleTranslationClient.contextItemLimit(
                        after: batchResult.usage, current: self.discoveryContextItemLimit)
                    SubtitleTranslationClient.logResearchBatch(batchID: batchID,
                        applicationReused: 0, modelItems: window.count, usage: batchResult.usage)
                case .failure:
                    SubtitleTranslationClient.logResearchBatch(batchID: batchID,
                        applicationReused: 0, modelItems: window.count, usage: nil)
                }

                let liveVersions = Dictionary(uniqueKeysWithValues: window.compactMap { item in
                    self.discoveryRow(item.subtitle.identity).map { ($0.identity, $0.originalVersion) }
                })
                for (index, work) in window.enumerated() {
                    let subtitle = work.subtitle
                    let key = DiscoveryAttemptKey(meeting: session, identity: subtitle.identity,
                                                  version: subtitle.originalVersion)
                    guard liveVersions[subtitle.identity] == subtitle.originalVersion,
                          var latest = self.discoveryQueue[subtitle.identity],
                          latest.subtitle.originalVersion == subtitle.originalVersion else {
                        if self.discoveryQueue[subtitle.identity]?.subtitle.originalVersion == subtitle.originalVersion {
                            self.discoveryQueue.removeValue(forKey: subtitle.identity)
                        }
                        self.discoveryRetryAt.removeValue(forKey: key)
                        continue
                    }
                    let requestContext = Self.uniqueStrings(
                        (contextByIdentity[subtitle.identity] ?? [])
                            + window.filter { $0.subtitle.identity != subtitle.identity }.map { $0.uncoveredTexts.joined(separator: "\n") }
                    )
                    let request = TranslationRequest(identity: subtitle.identity,
                        sourceOriginalVersion: subtitle.originalVersion, targetLanguage: .english,
                        requestVersion: 0, sourceText: subtitle.originalText,
                        recentContext: Array(requestContext.suffix(8)))

                    switch result {
                    case let .success(batchResult):
                        self.discoveryAttempts.removeValue(forKey: key)
                        let hints = batchResult.hints
                        let newHints: [SubtitleTranslationClient.ResearchHint] = hints.compactMap { hint in
                            if let evidence = hint.evidence, !evidence.isEmpty {
                                guard index == evidence.map(\.line).max(), evidence.allSatisfy({ excerpt in
                                    let cited = window[excerpt.line].subtitle
                                    return liveVersions[cited.identity] == cited.originalVersion
                                }) else { return nil }
                                var grounded = hint
                                grounded.captionEvidence = evidence.map { excerpt in
                                    let cited = window[excerpt.line].subtitle
                                    return .init(identity: cited.identity, originalVersion: cited.originalVersion,
                                                 quote: excerpt.quote)
                                }
                                return grounded
                            }
                            return work.uncoveredTexts.contains { $0.contains(hint.mention) } ? hint : nil
                        }
                        let remaining = latest.uncoveredTexts.filter { !work.uncoveredTexts.contains($0) }
                        if !remaining.isEmpty {
                            latest.uncoveredTexts = remaining
                            latest.retainedHints = Self.mergeResearchHints(latest.retainedHints, newHints)
                            self.discoveryQueue[subtitle.identity] = latest
                            self.discoveryRetryAt[key] = Date().addingTimeInterval(3)
                            continue
                        }
                        self.publishResearchHints(Self.mergeResearchHints(latest.retainedHints, newHints), request: request)
                        self.discoveryQueue.removeValue(forKey: subtitle.identity)
                        self.discoveryRetryAt.removeValue(forKey: key)
                    case .failure:
                        if self.discoveryAttempts[key, default: 0] < 2 {
                            self.discoveryRetryAt[key] = Date().addingTimeInterval(3)
                        } else {
                            if self.meetingEndedAt == nil { self.deferredDiscovery.insert(subtitle.identity) }
                            self.meetingArchive?.record("discoveryExhausted", ["segmentID": subtitle.identity.segmentID])
                            self.discoveryRetryAt.removeValue(forKey: key)
                            defer { self.discoveryQueue.removeValue(forKey: subtitle.identity) }
                            let partial = latest.retainedHints.filter { subtitle.originalText.contains($0.mention) }
                            if !partial.isEmpty {
                                self.publishResearchHints(partial, request: request, completed: false)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func discoveryContext(for work: QueuedResearchDiscovery, rows: [CommittedSubtitle],
                                         limit: Int) -> [String] {
        let preceding = rows.prefix { $0.identity != work.subtitle.identity }.suffix(2)
            .map { CaptionReadingRows.recentText($0.originalText) }
        let covered = CaptionReadingRows.sentenceParts(in: work.subtitle.originalText)
            .filter { !work.uncoveredTexts.contains($0) }
        return Array(uniqueStrings(work.recentContext + preceding + covered).suffix(limit))
    }

    private static func uniqueStrings(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func mergeResearchHints(
        _ existing: [SubtitleTranslationClient.ResearchHint],
        _ additions: [SubtitleTranslationClient.ResearchHint]
    ) -> [SubtitleTranslationClient.ResearchHint] {
        func normalized(_ value: String?) -> String? {
            value.map { CompletedResearchSelectionCache.normalizedSource($0).lowercased() }
        }
        var merged = existing
        for addition in additions {
            if let index = merged.firstIndex(where: { current in
                guard current.kind == addition.kind,
                      normalized(current.mention) == normalized(addition.mention),
                      normalized(current.topic) == normalized(addition.topic) else { return false }
                for (left, right) in [(current.actor, addition.actor), (current.counterparty, addition.counterparty),
                                      (current.stage, addition.stage)] {
                    if let left, let right, normalized(left) != normalized(right) { return false }
                }
                return true
            }) {
                var current = merged[index]
                if current.actor == nil { current.actor = addition.actor }
                if current.counterparty == nil { current.counterparty = addition.counterparty }
                if current.stage == nil { current.stage = addition.stage }
                if let evidence = addition.captionEvidence { current.captionEvidence = evidence }
                if current.reason == nil { current.reason = addition.reason }
                if current.topicZH == nil { current.topicZH = addition.topicZH }
                let importance = max(current.importance ?? 0, addition.importance ?? 0)
                current.importance = importance == 0 ? nil : importance
                let clues = Self.uniqueStrings((current.clues ?? []) + (addition.clues ?? []))
                current.clues = clues.isEmpty ? nil : Array(clues.prefix(3))
                merged[index] = current
            } else {
                merged.append(addition)
            }
        }
        return merged
    }

    private func publishDraft(_ text: String?, request: TranslationRequest, sessionID: UUID) {
        guard !Task.isCancelled, sessionID == translationSessionID,
              request.identity.generation == state.generation,
              state.committedSubtitles.contains(where: {
                  $0.identity == request.identity && $0.translationBasisVersion == request.sourceOriginalVersion
              }),
              state.pendingTranslationRequests.contains(request) else { return }
        if let text {
            if let previous = translationDrafts[request.identity], previous.requestVersion == request.requestVersion {
                guard text != previous.text, text.hasPrefix(previous.text) else { return }
            }
            translationDrafts[request.identity] = DraftTranslation(requestVersion: request.requestVersion, text: text)
        } else {
            clearDraft(for: request)
        }
    }

    private func clearDraft(for request: TranslationRequest) {
        guard translationDrafts[request.identity]?.requestVersion == request.requestVersion else { return }
        translationDrafts.removeValue(forKey: request.identity)
    }

    private func finish(_ request: TranslationRequest, error: String) {
        if request.requestVersion >= latestReportedVersion {
            latestReportedVersion = request.requestVersion
            translationError = error
        }
        state.apply(.translationFailed(request: request))
    }
}
