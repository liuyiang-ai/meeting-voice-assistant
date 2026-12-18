import Combine
import Foundation
import MeetingCore
import SwiftUI
import OSLog

@MainActor
final class MeetingResearchStore: ObservableObject {
    struct Candidate: Identifiable, Codable, Sendable {
        var id = UUID()
        var topic: String
        var topicZH: String? = nil
        var kind: String
        var actor: String? = nil
        var counterparty: String? = nil
        var stage: String? = nil
        var reason: String? = nil
        var importance: Int? = nil
        var origin: SubtitleSegmentIdentity?
        var original: String
        var firstMention: SubtitleSegmentIdentity?
        var recentMentions: [SubtitleSegmentIdentity]?
        var captionEvidence: [SubtitleTranslationClient.ResearchHint.CaptionEvidence]? = nil
        var subjectOptions: [String] = []
        var observedAt = Date()
        var note = ""
        var confirmed = false
        var piTaskCreated: Bool? = nil
        var dismissed = false
        var edited = false
        var needsReview = false
        var nameCheckPending = false
        var requiresNameVerification = false
        var nameCheckSource: MeetingResearchClient.NameMatch?
        var originalMention: String?
        var suggestedName: String?
        var suggestedAliases: [String]?
        var suggestedSources: [String]?
        var lastNameOutcome: String?
        var lastLookupKey: String?
        var relatedMentions: [String]?
        var verifiedMentions: [String: MeetingResearchClient.NameMatch] = [:]
        var alternateSpelling: String?
        var nameClues: [String] = []
        var publicPending = false
        var publicDirection: String?
        var publicQueuePosition: Int?
        var localQueuePosition: Int?
        var localPending = false
        var background: MeetingResearchReport?
        var deepReport: MeetingResearchReport?
        var deepReportDirection: String?
        var local: [MeetingResearchClient.LocalMatch]?
        var publicError: String?
        var localError: String?

        mutating func recordMention(_ identity: SubtitleSegmentIdentity) {
            firstMention = firstMention ?? origin ?? identity
            var recent = recentMentions ?? []
            guard recent.last != identity else { return }
            recent.removeAll { $0 == identity }
            recent.append(identity)
            recentMentions = Array(recent.suffix(12))
        }
    }

    private struct Mention: Hashable {
        let topic: String
        let kind: String
        var subjectOptions: [String] = []
        var alternateSpelling: String?
        var nameClues: [String] = []
        var topicZH: String? = nil
        var actor: String? = nil
        var counterparty: String? = nil
        var stage: String? = nil
        var reason: String? = nil
        var importance: Int? = nil
        var captionEvidence: [SubtitleTranslationClient.ResearchHint.CaptionEvidence]? = nil
    }

    private struct SavedResearch<Result: Encodable & Sendable>: Encodable, Sendable {
        let candidateID: UUID
        let topic: String
        let note: String
        let direction: String?
        let result: Result
    }

    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var meetingID: UUID
    private var captureGenerations: Set<UInt64> = []
    private let client = MeetingResearchClient()
    private let topicLabelTranslator = SubtitleTranslationClient()
    private weak var subtitles: SubtitleStore?
    private weak var agent: MeetingAgentStore?
    private var publicTasks: [UUID: Task<Void, Never>] = [:]
    private var localTasks: [UUID: Task<Void, Never>] = [:]
    private var publicQueue: [(item: Candidate, direction: String?)] = []
    private var localQueue: [Candidate] = []
    private var versions: [SubtitleSegmentIdentity: UInt64] = [:]
    private var observations: AnyCancellable?
    private var meetings: AnyCancellable?
    private var suggestions: AnyCancellable?
    private var persistence: AnyCancellable?
    private static let candidateStorage = DispatchQueue(label: "meeting.research.candidates", qos: .utility)
    private var nameQueue: [UUID] = []
    private var saveTask: Task<Void, Never>?
    private var pendingSave: URL?
    private var meetingEnd: AnyCancellable?
    private var budget = LookupBudget()
    private var waitingNames: [Candidate] = []
    private var batchTask: Task<Void, Never>?
    @Published private(set) var filteredAddresses = 0
    @Published private(set) var lookupCacheHits = 0
    private nonisolated static let log = Logger(subsystem: "MeetingVoiceAssistant", category: "Research")
    static let nameKinds = ["人物", "公司", "组织", "产品", "模型", "作品", "术语"]
    private var nameTask: Task<Void, Never>?
    private var nameEvidenceTask: Task<Void, Never>?
    private var isSettlingForExit = false
    private var completedSearches = Set<String>()
    private var verifiedSpellings: [String: MeetingResearchClient.NameMatch] = [:]
    private var topicLabelQueue: [UUID] = []
    private var topicLabelAttempts: [UUID: String] = [:]
    private var topicLabelTask: Task<Void, Never>?
    private var topicLabelTaskID: UUID?

    struct TermChange {
        let id: UUID
        let before: String
        let after: String
    }

    func verifiedAliases(for canonicalName: String) -> [String] {
        let name = Self.key(canonicalName)
        var seen = Set<String>()
        let matching = candidates.filter {
            !$0.dismissed && $0.nameCheckSource.map { Self.key($0.name) == name } == true
        }
        guard matching.count == 1, let candidate = matching.first else { return [] }
        return Array(candidate.verifiedMentions.keys.sorted().filter {
            $0.count >= 2 && Self.key($0) != name && seen.insert(Self.key($0)).inserted
        }.prefix(5))
    }

    func applyTermCorrection(spellings: [String], after: String) -> [TermChange] {
        let changes = candidates.compactMap { candidate -> TermChange? in
            guard !candidate.dismissed, !candidate.confirmed, !candidate.publicPending, !candidate.localPending else { return nil }
            let topic = SubtitleStore.applyingSpellings(spellings, after: after, in: candidate.topic)
            guard topic != candidate.topic else { return nil }
            return .init(id: candidate.id, before: candidate.topic, after: topic)
        }
        for change in changes {
            guard let candidate = candidates.first(where: { $0.id == change.id }) else { continue }
            edit(change.id, topic: change.after, note: candidate.note)
        }
        return changes
    }

    func undoTermCorrection(_ changes: [TermChange]) {
        for change in changes {
            guard let candidate = candidates.first(where: {
                $0.id == change.id && $0.topic == change.after && !$0.confirmed && !$0.publicPending && !$0.localPending
            }) else { continue }
            edit(change.id, topic: change.before, note: candidate.note)
        }
    }

    init(subtitles: SubtitleStore, agent: MeetingAgentStore? = nil) {
        self.subtitles = subtitles
        self.agent = agent
        meetingID = subtitles.meetingID
        observations = subtitles.$state.sink { [weak self] state in self?.observe(state) }
        suggestions = subtitles.researchHints.sink { [weak self] request, hints in
            self?.observeHints(hints, request: request)
        }
        meetings = subtitles.$meetingID.dropFirst().sink { [weak self] id in
            self?.reset(for: id)
        }
        persistence = $candidates.dropFirst().sink { [weak self] _ in
            guard let self, let directory = self.subtitles?.meetingArchive?.directory,
                  directory.lastPathComponent == self.meetingID.uuidString else { return }
            self.pendingSave = directory
            guard self.saveTask == nil else { return }
            self.saveTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                self?.flushSave()
            }
        }
        meetingEnd = subtitles.$meetingEndedAt.sink { [weak self] end in
            if end != nil { self?.flushSave() }
        }
        agent?.research = self
    }

    private func flushSave(completion: (@Sendable (Bool) -> Void)? = nil) {
        saveTask?.cancel()
        saveTask = nil
        guard let directory = pendingSave else { completion?(false); return }
        let rows = candidates
        pendingSave = nil
        let archive = subtitles?.meetingArchive
        Self.candidateStorage.async {
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let data = try JSONEncoder().encode(rows)
                try data.write(to: directory.appending(path: "research-candidates.json"), options: .atomic)
                if archive?.directory == directory {
                    archive?.record("candidateSave", ["rows": rows.count, "bytes": data.count,
                        "writeMs": Int((ProcessInfo.processInfo.systemUptime - started) * 1000)])
                }
                completion?(true)
            } catch {
                completion?(false)
                Self.log.error("候选写入失败：\(error.localizedDescription)")
            }
        }
    }

    func restoreCandidates(in directory: URL) async {
        let id = meetingID
        let file = directory.appending(path: "research-candidates.json")
        let restored = await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: file.path) else { return [Candidate]() }
            do {
                let data = try Data(contentsOf: file, options: .mappedIfSafe)
                return try JSONDecoder().decode([Candidate].self, from: data)
            } catch {
                Self.log.error("候选读取失败：\(error.localizedDescription)")
                return []
            }
        }.value
        guard subtitles?.meetingArchive?.directory == directory, meetingID == id, candidates.isEmpty else { return }
        candidates = restored.filter { row in
            let keep = row.dismissed || Self.keepOnRestore(row) || hasLegacyQuickLookupState(row)
                || agent?.cards.contains(where: { $0.candidateID == row.id }) == true
            if !keep { filteredAddresses += 1 }
            return keep
        }.map { row in
            var row = row
            row.importance = Self.validImportance(row.importance)
            row.reason = Self.validReason(row.reason)
            if row.publicPending { row.publicError = "应用重开，任务已中断。" }
            if row.localPending { row.localError = "应用重开，任务已中断。" }
            row.publicPending = false
            row.localPending = false
            row.nameCheckPending = false
            row.publicQueuePosition = nil
            row.localQueuePosition = nil
            return row
        }
        for candidate in candidates where !candidate.dismissed && !candidate.edited {
            guard let match = candidate.nameCheckSource else { continue }
            verifiedSpellings[Self.nameCheckKey(candidate)] = match
            for (observed, source) in candidate.verifiedMentions {
                verifiedSpellings[Self.nameCheckKey(candidate, observed: observed)] = source
            }
        }
        for row in candidates where row.requiresNameVerification && row.nameCheckSource == nil {
            queueNameCheck(row)
        }
        queueMissingTopicLabels()
    }

    var visibleCandidates: [Candidate] {
        ordered(candidates.filter {
            !$0.dismissed && Self.keepOnRestore($0)
                && !$0.needsReview
                && !hasPiTask($0)
        })
    }

    func recommendationReason(for candidate: Candidate) -> String {
        if let reason = Self.validReason(candidate.reason) { return reason }
        if candidate.kind == "手动添加" { return "手动添加" }
        if candidate.kind == "事件" { return "涉及明确事件" }
        if Self.effectiveImportance(candidate) == 3 { return "讨论价值较高" }
        return "会议相关候选"
    }

    private func ordered(_ items: [Candidate]) -> [Candidate] {
        items.enumerated().sorted { left, right in
            if left.element.observedAt != right.element.observedAt {
                return left.element.observedAt > right.element.observedAt
            }
            return left.offset > right.offset
        }.map(\.element)
    }

    private func hasLegacyQuickLookupState(_ candidate: Candidate) -> Bool {
        candidate.publicPending || candidate.localPending
            || candidate.publicQueuePosition != nil || candidate.localQueuePosition != nil
            || candidate.background != nil || candidate.deepReport != nil || candidate.local != nil
            || candidate.publicError != nil || candidate.localError != nil
    }

    private func hasPiTask(_ candidate: Candidate) -> Bool {
        candidate.piTaskCreated == true || (candidate.confirmed && !hasLegacyQuickLookupState(candidate))
    }

    private static func effectiveImportance(_ candidate: Candidate) -> Int {
        validImportance(candidate.importance) ?? (candidate.kind == "事件" ? 2 : 1)
    }

    private static func validImportance(_ value: Int?) -> Int? {
        guard let value, (1...3).contains(value) else { return nil }
        return value
    }

    private static func validReason(_ value: String?) -> String? {
        guard let value else { return nil }
        let reason = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...48).contains(reason.count), reason.rangeOfCharacter(from: .controlCharacters) == nil,
              reason.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) else { return nil }
        return reason
    }

    private func reset(for id: UUID) {
        flushSave()
        budget = LookupBudget()
        batchTask?.cancel()
        batchTask = nil
        waitingNames.removeAll()
        filteredAddresses = 0
        lookupCacheHits = 0
        for task in publicTasks.values { task.cancel() }
        for task in localTasks.values { task.cancel() }
        publicQueue.removeAll()
        localQueue.removeAll()
        nameQueue.removeAll()
        nameTask?.cancel()
        nameTask = nil
        nameEvidenceTask?.cancel()
        nameEvidenceTask = nil
        topicLabelTask?.cancel()
        topicLabelTask = nil
        topicLabelTaskID = nil
        topicLabelQueue.removeAll()
        topicLabelAttempts.removeAll()
        completedSearches.removeAll()
        verifiedSpellings.removeAll()
        meetingID = id
        candidates.removeAll()
        captureGenerations.removeAll()
        versions.removeAll()
    }

    func observe(_ state: SubtitleState) {
        guard state.source != nil else { return }
        captureGenerations.insert(state.generation)
    }

    private func observeHints(_ hints: [SubtitleTranslationClient.ResearchHint], request: TranslationRequest) {
        guard subtitles?.meetingID == meetingID,
              captureGenerations.contains(request.identity.generation) || subtitles?.isArchivedDiscovery(request) == true,
              let rows = subtitles?.state.committedSubtitles,
              let subtitle = subtitles?.discoveryRow(request.identity),
              subtitle.originalVersion == request.sourceOriginalVersion,
              versions[request.identity] != request.sourceOriginalVersion else { return }
        let currentIDs = Set(rows.map(\.identity))
        versions = versions.filter { currentIDs.contains($0.key) }
        let revised = versions.updateValue(subtitle.originalVersion, forKey: subtitle.identity) != nil
        if revised {
            candidates.removeAll { item in
                !item.edited && !item.dismissed && !item.confirmed && item.origin != subtitle.identity
                    && item.captionEvidence?.contains {
                        $0.identity == subtitle.identity && !subtitle.originalText.contains($0.quote)
                    } == true
            }
        }
        let context = request.recentContext + [subtitle.originalText]
        let mentions = hints.filter { hint in
            if hint.kind == "事件" {
                guard hint.topic.count >= 6, hint.mention.count >= 5 else { return false }
                if let actor = hint.actor {
                    guard actor.count >= 2, !["公司", "客户", "他们", "我们", "团队", "渠道"].contains(actor),
                          context.contains(where: { $0.contains(actor) }), hint.topic.contains(actor) else { return false }
                }
                if let counterparty = hint.counterparty {
                    guard counterparty.count >= 2,
                          !["公司", "客户", "他们", "我们", "团队", "渠道"].contains(counterparty),
                          context.contains(where: { $0.contains(counterparty) }) else { return false }
                }
                if let stage = hint.stage,
                   !context.contains(where: { $0.range(of: stage, options: .caseInsensitive) != nil }) { return false }
                return true
            }
            if ["人物", "公司", "组织"].contains(hint.kind) {
                return !hint.mention.isEmpty
            }
            let common = ["老板", "公司", "平台", "渠道", "客户", "网吧", "领导", "团队", "集团", "董事长"]
            return hint.mention.count > 1 && !common.contains(hint.mention)
        }.map { hint in
            let topic = subtitles?.correctTermSpellings(in: hint.kind == "事件" ? hint.topic : hint.mention)
                ?? (hint.kind == "事件" ? hint.topic : hint.mention)
            return Mention(topic: topic, kind: hint.kind,
                           alternateSpelling: hint.kind != "事件" && hint.topic != hint.mention && hint.topic.count <= 60
                               ? hint.topic : nil,
                           nameClues: Array((hint.clues ?? []).filter { clue in
                               (2...32).contains(clue.count) && context.contains { $0.contains(clue) }
                           }.prefix(3)),
                           topicZH: SubtitleTranslationClient.validatedTopicZH(
                               hint.topicZH, kind: hint.kind, source: subtitle.originalText, topic: topic
                           ),
                           actor: hint.kind == "事件" ? hint.actor : nil,
                           counterparty: hint.kind == "事件" ? hint.counterparty : nil,
                           stage: hint.kind == "事件" ? hint.stage : nil,
                           reason: Self.validReason(hint.reason),
                           importance: Self.validImportance(hint.importance),
                           captionEvidence: hint.captionEvidence)
        }
        let visible = mentions.filter { !ResearchAddress.skip(topic: $0.topic, kind: $0.kind) }
        let skipped = mentions.count - visible.count
        if skipped > 0 {
            filteredAddresses += skipped
            subtitles?.meetingArchive?.record("nameAddressSkipped", ["count": skipped])
        }
        reconcile(visible, for: subtitle, revised: revised)
        let entities = visible.filter { Self.nameKinds.contains($0.kind) }
        if entities.count > 1 {
            for index in candidates.indices where candidates[index].origin == subtitle.identity && !candidates[index].dismissed {
                let item = candidates[index]
                guard Self.nameKinds.contains(item.kind), !item.edited, !item.confirmed else { continue }
                let related = entities.map(\.topic).filter { $0 != item.topic && $0 != item.originalMention }
                guard !related.isEmpty else { continue }
                let names = Self.mergedClues(item.relatedMentions ?? [], related)
                if item.relatedMentions != names { candidates[index].relatedMentions = names }
            }
        }
    }

    func add(topic: String, kind requestedKind: String = "手动添加", from subtitle: CommittedSubtitle? = nil) -> UUID? {
        defer { flushSave() }
        let topic = String(topic.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        guard !topic.isEmpty else { return nil }
        let kinds = ["手动添加", "事件"] + Self.nameKinds
        let kind = kinds.contains(requestedKind) ? requestedKind : "手动添加"
        let source = subtitle.flatMap { captureGenerations.contains($0.identity.generation) ? $0 : nil }
        let key = Self.key(topic)
        if let index = candidates.firstIndex(where: {
            !$0.dismissed && (key.isEmpty ? $0.topic == topic : Self.key($0.topic) == key)
        }) {
            if candidates[index].requiresNameVerification, candidates[index].nameCheckSource == nil,
               !candidates[index].edited {
                candidates[index].suggestedSources = nil
                candidates[index].suggestedAliases = nil
                candidates[index].lastNameOutcome = nil
                candidates[index].suggestedName = nil
                candidates[index].edited = true
                candidates[index].nameCheckPending = false
                if candidates[index].topic != topic { candidates[index].topicZH = nil }
                candidates[index].topic = topic
                if let source {
                    candidates[index].origin = source.identity
                    candidates[index].original = source.originalText
                }
            }
            if candidates[index].kind == "手动添加", kind != "手动添加" {
                candidates[index].kind = kind
                candidates[index].suggestedSources = nil
                candidates[index].suggestedAliases = nil
                candidates[index].lastNameOutcome = nil
                candidates[index].suggestedName = nil
                candidates[index].edited = true
            }
            queueMissingTopicLabels()
            return candidates[index].id
        }
        var candidate = Candidate(topic: topic, kind: kind,
                                  origin: source?.identity, original: source?.originalText ?? "")
        candidate.edited = kind != "手动添加"
        candidates.append(candidate)
        queueMissingTopicLabels()
        return candidate.id
    }

    func edit(_ id: UUID, topic: String, note: String) {
        defer { flushSave() }
        let title = String(topic.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        guard !title.isEmpty, !title.hasSuffix(" · 待补充主体"),
              let index = candidates.firstIndex(where: { $0.id == id }) else { return }
        let trimmedNote = String(note.prefix(600))
        let topicChanged = candidates[index].topic != title || candidates[index].needsReview
        if topicChanged || candidates[index].note != trimmedNote {
            cancel(id)
            candidates[index].background = nil
            candidates[index].deepReport = nil
            candidates[index].deepReportDirection = nil
            candidates[index].publicDirection = nil
            candidates[index].local = nil
            candidates[index].publicError = nil
            candidates[index].localError = nil
            candidates[index].confirmed = false
            candidates[index].piTaskCreated = nil
            if topicChanged {
                candidates[index].suggestedSources = nil
                candidates[index].suggestedAliases = nil
                candidates[index].lastNameOutcome = nil
                candidates[index].suggestedName = nil
                candidates[index].edited = true
                candidates[index].nameCheckPending = false
                candidates[index].nameCheckSource = nil
                candidates[index].originalMention = nil
                candidates[index].verifiedMentions.removeAll()
                candidates[index].topicZH = nil
            }
            candidates[index].needsReview = false
            candidates[index].subjectOptions = []
        }
        candidates[index].topic = title
        candidates[index].note = trimmedNote
        queueMissingTopicLabels()
    }

    func dismiss(_ id: UUID) {
        defer { flushSave() }
        cancel(id)
        update(id) { $0.dismissed = true; $0.nameCheckPending = false }
    }

    func cancel(_ id: UUID) {
        if let item = candidates.first(where: { $0.id == id }) {
            if item.publicPending { recordStatus(id, source: "public", status: "cancelled") }
            if item.localPending { recordStatus(id, source: "local", status: "cancelled") }
        }
        publicQueue.removeAll { $0.item.id == id }
        localQueue.removeAll { $0.id == id }
        publicTasks[id]?.cancel()
        localTasks[id]?.cancel()
        update(id) {
            $0.publicPending = false
            $0.localPending = false
            $0.publicQueuePosition = nil
            $0.localQueuePosition = nil
        }
        drainResearchQueues()
    }

    func settleForExit() async {
        isSettlingForExit = true
        publicQueue.removeAll()
        localQueue.removeAll()
        nameQueue.removeAll()
        topicLabelQueue.removeAll()
        topicLabelTask?.cancel()
        let tasks = Array(publicTasks.values) + Array(localTasks.values)
            + [nameTask, batchTask, nameEvidenceTask, topicLabelTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
        flushSave()
        await withCheckedContinuation { continuation in
            Self.candidateStorage.async { continuation.resume() }
        }
    }

    private func drainResearchQueues() {
        guard !isSettlingForExit else { return }
        while publicTasks.count < 2, let first = publicQueue.first, publicTasks[first.item.id] == nil {
            publicQueue.removeFirst()
            startPublic(first.item, direction: first.direction)
        }
        while localTasks.count < 2, let first = localQueue.first, localTasks[first.id] == nil {
            localQueue.removeFirst()
            startLocal(first)
        }
        for (index, job) in publicQueue.enumerated() {
            update(job.item.id) { $0.publicQueuePosition = index + 1 }
        }
        for (index, job) in localQueue.enumerated() {
            update(job.id) { $0.localQueuePosition = index + 1 }
        }
    }

    func lookup(_ id: UUID, direction: String? = nil) {
        defer { flushSave() }
        guard let item = candidates.first(where: { $0.id == id }),
              !item.needsReview, !item.publicPending, !item.localPending else { return }
        if let agent {
            let nameHints = (item.suggestedAliases ?? []).map { "别名线索（未核实）：\($0)" }
                + (item.suggestedSources ?? []).map { "待查名称来源（未核实）：\($0)" }
            if agent.startCandidate(id: id, title: item.topic, kind: item.kind, note: item.note,
                                    original: item.original, direction: direction,
                                    verifiedNameSource: item.nameCheckSource?.source, origin: item.origin,
                                    clues: item.nameClues + nameHints + (item.relatedMentions ?? []).map { "同段提及（关系待核对）：\($0)" } + [item.suggestedName.map { "名称建议（未核实）：\($0)" }, item.actor, item.counterparty, item.stage, item.reason].compactMap { $0 },
                                    sourceQuotes: item.captionEvidence?.map(\.quote) ?? []) {
                update(id) {
                    $0.confirmed = true
                    $0.piTaskCreated = true
                    $0.nameCheckPending = false
                }
            }
            return
        }
        runPublic(item, direction: direction)
        runLocal(item)
        update(id) { $0.confirmed = true }
    }

    func candidateForSubjectCorrection(_ id: UUID) -> Candidate? {
        candidates.first {
            $0.id == id && $0.confirmed && !$0.edited && !$0.dismissed
                && ["人物", "公司", "组织"].contains($0.kind) && !$0.nameClues.isEmpty
        }
    }

    func applyResearchSubjectCorrection(_ id: UUID, from priorName: String,
                                        match: MeetingResearchClient.NameMatch) -> Bool {
        guard let item = candidateForSubjectCorrection(id), item.topic == priorName else { return false }
        update(id) {
            $0.suggestedSources = nil
            $0.suggestedAliases = nil
            $0.suggestedName = nil
            $0.originalMention = $0.originalMention ?? priorName
            $0.topic = match.name
            $0.nameCheckSource = match
            $0.verifiedMentions[priorName] = match
            $0.needsReview = false
        }
        flushSave()
        return true
    }

    func retryPublic(_ id: UUID) {
        guard let item = candidates.first(where: { $0.id == id }),
              item.confirmed, !item.needsReview, !item.publicPending, item.publicError != nil else { return }
        runPublic(item, direction: item.publicDirection)
    }

    func lookupLocally(_ id: UUID) {
        guard let item = candidates.first(where: { $0.id == id }),
              item.confirmed, !item.needsReview, !item.localPending else { return }
        runLocal(item)
    }

    private func runLocal(_ item: Candidate) {
        guard !isSettlingForExit else { return }
        recordStatus(item.id, source: "local", status: "queued")
        update(item.id) { $0.localPending = true; $0.localError = nil }
        localQueue.append(item)
        drainResearchQueues()
    }

    private func startLocal(_ item: Candidate) {
        let id = item.id
        update(id) { $0.localQueuePosition = nil }
        let archive = subtitles?.meetingArchive
        recordStatus(id, source: "local", status: "running", in: archive)
        localTasks[id] = Task {
            defer {
                localTasks[id] = nil
                if !Task.isCancelled { update(id) { $0.localPending = false } }
                drainResearchQueues()
            }
            do {
                let result = try await client.localResearch(topic: item.topic, note: item.note)
                guard !Task.isCancelled else { return }
                update(id) { $0.local = result }
                recordStatus(id, source: "local", status: "completed", in: archive)
                archive?.record("localResearch", SavedResearch(candidateID: id, topic: item.topic,
                                                               note: item.note, direction: nil, result: result))
            } catch {
                guard !Task.isCancelled else { return }
                update(id) { $0.localError = error.localizedDescription }
                recordFailure(id, source: "local", error: error, in: archive)
            }
        }
    }

    func deepen(_ id: UUID, direction: String) {
        guard let item = candidates.first(where: { $0.id == id }),
              item.confirmed, !item.needsReview, !item.publicPending else { return }
        runPublic(item, direction: String(direction.prefix(180)))
    }

    private func runPublic(_ item: Candidate, direction: String?) {
        update(item.id) {
            $0.publicDirection = direction
            $0.publicPending = true
            $0.publicError = nil
        }
        publicQueue.append((item, direction))
        drainResearchQueues()
    }

    private func startPublic(_ item: Candidate, direction: String?) {
        let id = item.id
        update(id) { $0.publicQueuePosition = nil }
        let archive = subtitles?.meetingArchive
        recordStatus(id, source: "public", status: "running", in: archive)
        publicTasks[id] = Task {
            defer {
                publicTasks[id] = nil
                if !Task.isCancelled { update(id) { $0.publicPending = false } }
                drainResearchQueues()
            }
            do {
                let result = try await client.publicResearch(
                    topic: item.topic, note: item.note, direction: direction
                )
                guard !Task.isCancelled else { return }
                recordStatus(id, source: "public", status: "completed", in: archive)
                archive?.record("publicResearch", SavedResearch(candidateID: id, topic: item.topic,
                                                                note: item.note, direction: direction, result: result))
                update(id) {
                    if let direction {
                        $0.deepReport = result
                        $0.deepReportDirection = direction
                    } else {
                        $0.background = result
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                update(id) { $0.publicError = error.localizedDescription }
                recordFailure(id, source: "public", error: error, in: archive)
            }
        }
    }

    private func recordStatus(_ id: UUID, source: String, status: String, in archive: MeetingArchive? = nil) {
        (archive ?? subtitles?.meetingArchive)?.record("researchStatus", [
            "candidateID": id.uuidString, "source": source, "status": status
        ])
    }

    private func recordFailure(_ id: UUID, source: String, error: Error, in archive: MeetingArchive?) {
        let status: String
        if case .timeout? = error as? MeetingResearchClient.ResearchError { status = "timeout" }
        else { status = "failed" }
        recordStatus(id, source: source, status: status, in: archive)
    }

    private func update(_ id: UUID, _ transform: (inout Candidate) -> Void) {
        guard let index = candidates.firstIndex(where: { $0.id == id }) else { return }
        transform(&candidates[index])
    }

    private func queueMissingTopicLabels(for origin: SubtitleSegmentIdentity? = nil) {
        guard !isSettlingForExit else { return }
        for candidate in candidates where origin == nil || candidate.origin == origin {
            guard !candidate.dismissed, candidate.topicZH == nil,
                  SubtitleTranslationClient.needsChineseTopicLabel(topic: candidate.topic, kind: candidate.kind),
                  topicLabelAttempts[candidate.id] != candidate.topic,
                  !topicLabelQueue.contains(candidate.id) else { continue }
            topicLabelQueue.append(candidate.id)
        }
        drainTopicLabels()
    }

    private func drainTopicLabels() {
        guard !isSettlingForExit, topicLabelTask == nil, !topicLabelQueue.isEmpty else { return }
        let ids = Array(topicLabelQueue.prefix(3))
        topicLabelQueue.removeFirst(ids.count)
        let batch = ids.compactMap { id in candidates.first { $0.id == id && !$0.dismissed && $0.topicZH == nil } }
            .filter { SubtitleTranslationClient.needsChineseTopicLabel(topic: $0.topic, kind: $0.kind) }
        guard !batch.isEmpty else { drainTopicLabels(); return }

        for candidate in batch { topicLabelAttempts[candidate.id] = candidate.topic }
        let session = meetingID
        let taskID = UUID()
        let translator = topicLabelTranslator
        topicLabelTaskID = taskID
        topicLabelTask = Task { [weak self, translator] in
            let labels = await translator.translateTopicLabelsLocally(batch.map(\.topic), sessionID: session)
            guard let self, self.topicLabelTaskID == taskID else { return }
            self.topicLabelTask = nil
            self.topicLabelTaskID = nil
            guard !Task.isCancelled else { return }
            if self.meetingID == session, let labels, labels.count == batch.count {
                for (candidate, label) in zip(batch, labels) {
                    guard let current = self.candidates.first(where: {
                        $0.id == candidate.id && $0.topic == candidate.topic && $0.topicZH == nil && !$0.dismissed
                    }),
                    let validated = SubtitleTranslationClient.validatedTopicZH(
                        label, kind: current.kind, source: current.original, topic: current.topic
                    ) else { continue }
                    self.update(candidate.id) { $0.topicZH = validated }
                }
            }
            if self.meetingID == session { self.drainTopicLabels() }
        }
    }

    private func reconcile(_ mentions: [Mention], for subtitle: CommittedSubtitle, revised: Bool) {
        if revised {
            for item in candidates where item.origin == subtitle.identity && item.kind != "手动添加" && !item.dismissed && !item.edited {
                let matches = mentions.contains { Self.matches(item, $0, origin: subtitle.identity) }
                if !matches && item.confirmed {
                    cancel(item.id)
                    update(item.id) {
                        $0.needsReview = true
                        $0.original = subtitle.originalText
                        $0.topicZH = nil
                    }
                } else if !matches {
                    candidates.removeAll { $0.id == item.id }
                } else if let mention = mentions.first(where: { Self.matches(item, $0, origin: subtitle.identity) }) {
                    update(item.id) {
                        $0.original = subtitle.originalText
                        $0.topicZH = mention.topicZH
                        $0.actor = mention.actor
                        $0.counterparty = mention.counterparty
                        $0.stage = mention.stage
                        $0.reason = mention.reason
                        $0.importance = mention.importance
                        $0.captionEvidence = mention.captionEvidence
                    }
                }
            }
        }
        for mention in mentions {
            if let stage = mention.stage, let actor = mention.actor, let counterparty = mention.counterparty,
               let evidence = mention.captionEvidence, !evidence.isEmpty,
               mention.kind == "事件",
               let existing = candidates.first(where: {
                   $0.kind == "事件" && $0.confirmed && !$0.dismissed && hasPiTask($0)
                       && Self.key($0.topic) == Self.key(mention.topic)
                       && Self.key($0.actor ?? "") == Self.key(actor)
                       && Self.key($0.counterparty ?? "") == Self.key(counterparty)
               }),
               Self.key(existing.stage ?? "") != Self.key(stage),
               agent?.appendCandidateUpdate(
                   "\(stage) · \(evidence.map(\.quote).joined(separator: "／"))",
                   candidateID: existing.id
               ) == true {
                update(existing.id) {
                    $0.stage = stage
                    $0.captionEvidence = evidence
                }
                continue
            }
            if let existing = candidates.first(where: {
                Self.matches($0, mention, origin: subtitle.identity)
            }) {
                if !existing.dismissed && !existing.edited && Self.nameKinds.contains(existing.kind) {
                    update(existing.id) { $0.recordMention(subtitle.identity) }
                }
                if existing.confirmed && !existing.dismissed && Self.nameKinds.contains(existing.kind) {
                    let additions = mention.nameClues.filter { !existing.nameClues.contains($0) }
                    if !additions.isEmpty {
                        update(existing.id) { $0.nameClues = Self.mergedClues($0.nameClues, additions) }
                        agent?.appendCandidateUpdate("新增身份线索（待核对）：" + additions.joined(separator: "、"), candidateID: existing.id)
                    }
                } else if !existing.dismissed && !existing.confirmed {
                    update(existing.id) {
                        $0.origin = subtitle.identity
                        $0.original = subtitle.originalText
                        $0.topicZH = mention.topicZH
                        if $0.actor == nil { $0.actor = mention.actor }
                        if $0.counterparty == nil { $0.counterparty = mention.counterparty }
                        if $0.stage == nil { $0.stage = mention.stage }
                        if mention.reason != nil { $0.reason = mention.reason }
                        if mention.importance != nil { $0.importance = mention.importance }
                        if let evidence = mention.captionEvidence { $0.captionEvidence = evidence }
                        $0.nameClues = Self.mergedClues($0.nameClues, mention.nameClues)
                        if let alternate = mention.alternateSpelling { $0.alternateSpelling = alternate }
                    }
                    if let item = candidates.first(where: { $0.id == existing.id }),
                       item.requiresNameVerification, item.nameCheckSource == nil { queueNameCheck(item) }
                }
            } else {
                var item = Candidate(topic: mention.topic, kind: mention.kind,
                                     origin: subtitle.identity, original: subtitle.originalText,
                                     subjectOptions: mention.subjectOptions)
                item.recordMention(subtitle.identity)
                item.topicZH = mention.topicZH
                item.actor = mention.actor
                item.counterparty = mention.counterparty
                item.stage = mention.stage
                item.reason = mention.reason
                item.importance = mention.importance
                item.captionEvidence = mention.captionEvidence
                item.alternateSpelling = mention.alternateSpelling
                item.nameClues = mention.nameClues
                item.needsReview = mention.topic.hasSuffix(" · 待补充主体")
                item.requiresNameVerification = subtitles?.meetingArchive != nil
                    && Self.nameKinds.contains(item.kind)
                candidates.append(item)
                if let start = subtitles?.meetingStartedAt, let timing = subtitle.timing {
                    let delay = Date().timeIntervalSince(start) - timing.elapsedSeconds
                    if delay.isFinite && (0...86400).contains(delay) {
                        subtitles?.meetingArchive?.record("candidateAdded", ["elapsedMs": Int(delay * 1000),
                            "approximate": timing.isApproximate ? 1 : 0, "afterMeeting": subtitles?.meetingEndedAt == nil ? 0 : 1])
                    }
                }
                if item.requiresNameVerification { queueNameCheck(item) }
            }
        }
        queueMissingTopicLabels(for: subtitle.identity)
    }

    static func mergedClues(_ old: [String], _ new: [String]) -> [String] {
        var seen = Set<String>()
        return Array((old + new).reversed().filter { seen.insert(key($0)).inserted }.prefix(6).reversed())
    }

    private static func matches(_ item: Candidate, _ mention: Mention, origin: SubtitleSegmentIdentity) -> Bool {
        guard item.kind == mention.kind,
              !mention.topic.hasSuffix(" · 待补充主体")
                || (item.origin == origin && item.subjectOptions == mention.subjectOptions) else { return false }
        let observed = key(mention.topic)
        if nameKinds.contains(item.kind) {
            let old = Set(item.nameClues.map(key))
            let new = Set(mention.nameClues.map(key))
            if !old.isEmpty && !new.isEmpty && old.isDisjoint(with: new) {
                // Keep ambiguous people separate. For other names, incompatible explicit identity anchors win.
                if item.kind == "人物" { return false }
                for label in ["创始人", "法定代表人", "统一社会信用代码", "股票代码", "官网"] {
                    let prior = old.filter { $0.hasPrefix(label) && $0.count > label.count }
                    let current = new.filter { $0.hasPrefix(label) && $0.count > label.count }
                    if !prior.isEmpty && !current.isEmpty && prior.isDisjoint(with: current) { return false }
                }
            }
        }
        if key(item.topic) == observed {
            if item.kind == "事件" {
                for (stored, incoming) in [(item.actor, mention.actor), (item.counterparty, mention.counterparty),
                                           (item.stage, mention.stage)] {
                    if let stored, let incoming, key(stored) != key(incoming) { return false }
                }
            }
            return true
        }
        if item.kind == "事件" { return false }
        return item.originalMention.map { key($0) == observed } == true
            || item.verifiedMentions.keys.contains { key($0) == observed }
    }

    struct LookupBudget {
        enum Provider { case search, doubao, codex }
        private var calls: [Date] = []
        private var failures: [Provider: Int] = [:]
        private var resume: [Provider: Date] = [:]

        mutating func pauseDoubao(seconds: Double, now: Date = Date()) {
            resume[.doubao] = now.addingTimeInterval(max(1, seconds))
        }

        mutating func reserve(_ provider: Provider, now: Date = Date(), keeping slots: Int = 0) -> Bool {
            calls.removeAll { now.timeIntervalSince($0) >= 60 }
            guard calls.count + slots < 16, resume[provider, default: .distantPast] <= now else { return false }
            calls.append(now)
            return true
        }

        mutating func record(_ provider: Provider, failed: Bool, now: Date = Date()) {
            failures[provider] = failed ? failures[provider, default: 0] + 1 : 0
            if failures[provider] == 3 {
                resume[provider] = now.addingTimeInterval(60)
                failures[provider] = 0
            }
        }
    }

    static func keepOnRestore(_ item: Candidate) -> Bool {
        item.confirmed || item.edited || item.piTaskCreated == true ||
            !item.note.isEmpty || !ResearchAddress.skip(topic: item.topic, kind: item.kind)
    }

    static func eligibleForDoubao(_ item: Candidate) -> Bool {
        guard !item.edited, !item.confirmed, !item.dismissed, item.piTaskCreated != true,
              nameKinds.contains(item.kind), effectiveImportance(item) == 3,
              !ResearchAddress.skip(topic: item.topic, kind: item.kind),
              item.nameClues.contains(where: { key($0).count >= 3 && key($0) != key(item.topic) }),
              let alternate = item.alternateSpelling, !key(alternate).isEmpty,
              key(alternate) != key(item.topic), !ResearchAddress.skip(topic: alternate, kind: item.kind)
        else { return false }
        return true
    }

    private func queueNameCheck(_ item: Candidate) {
        guard !ResearchAddress.skip(topic: item.topic, kind: item.kind), !hasPiTask(item) else { return }
        guard !isSettlingForExit, !item.nameCheckPending, !item.edited, !item.dismissed, !item.confirmed,
              (2...100).contains(item.topic.count), Self.nameKinds.contains(item.kind) else { return }
        let key = Self.nameCheckKey(item)
        if let match = verifiedSpellings[key] {
            lookupCacheHits += 1
            subtitles?.meetingArchive?.record("nameLookupCacheHit", ["count": 1])
            applyVerifiedName(match, to: item)
            return
        }
        guard item.lastLookupKey != key else { return }
        update(item.id) {
            $0.suggestedAliases = nil
            $0.suggestedSources = nil
            $0.suggestedName = nil
            $0.nameCheckPending = true
        }
        nameQueue.append(item.id)
        startNameChecks()
    }

    private func currentLookup(_ checked: Candidate) -> Candidate? {
        candidates.first {
            $0.id == checked.id && !hasPiTask($0) && !$0.dismissed && !$0.edited && !$0.confirmed &&
                Self.nameCheckKey($0) == Self.nameCheckKey(checked)
        }
    }

    nonisolated static func lookupError(_ error: Error) -> String {
        if case .timeout? = error as? MeetingResearchClient.ResearchError { return "timeout" }
        if (error as? URLError)?.code == .timedOut { return "timeout" }
        return "failed"
    }

    private func startNameChecks() {
        guard nameTask == nil, !nameQueue.isEmpty else { return }
        let meeting = meetingID
        nameTask = Task(priority: .utility) {
            defer { if meetingID == meeting { nameTask = nil } }
            while meetingID == meeting && !Task.isCancelled && !nameQueue.isEmpty {
                if nameQueue.count < 6 || subtitles?.recognitionUnderPressure == true {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                }
                guard meetingID == meeting, !Task.isCancelled else { return }
                if subtitles?.recognitionUnderPressure == true { continue }
                let ids = Set(nameQueue)
                let batch = Array(candidates.filter {
                    ids.contains($0.id) && !$0.dismissed && !$0.edited && !$0.confirmed
                }.sorted {
                    let l = Self.effectiveImportance($0), r = Self.effectiveImportance($1)
                    return l == r ? $0.observedAt < $1.observedAt : l > r
                }.prefix(6))
                let processing = Set(batch.map(\.id))
                let eligible = Set(candidates.filter { $0.nameCheckPending && !$0.confirmed && !$0.dismissed && !$0.edited }.map(\.id))
                nameQueue.removeAll { processing.contains($0) || !eligible.contains($0) }
                if batch.isEmpty { continue }
                await checkBatch(batch, meeting: meeting)
            }
        }
    }

    nonisolated static func diagnosticCode(_ value: String) -> String {
        guard value.count <= 48, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "_") }) else { return "other" }
        return value
    }

    private func collectForDoubao(_ item: Candidate, meeting: UUID) {
        waitingNames.append(item)
        guard batchTask == nil else { return }
        batchTask = Task(priority: .utility) {
            defer { if meetingID == meeting { batchTask = nil } }
            while !waitingNames.isEmpty {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard meetingID == meeting, !Task.isCancelled else { return }
                let ready = waitingNames
                waitingNames.removeAll()
                var keys = Set<String>()
                var unique: [Candidate] = []
                for row in ready {
                    guard let live = currentLookup(row), Self.eligibleForDoubao(live),
                          keys.insert(Self.nameCheckKey(live)).inserted else {
                        update(row.id) { $0.nameCheckPending = false }
                        if let changed = candidates.first(where: { $0.id == row.id }),
                           Self.nameCheckKey(changed) != Self.nameCheckKey(row) { queueNameCheck(changed) }
                        continue
                    }
                    unique.append(live)
                }
                if !unique.isEmpty { await checkBatch(unique, meeting: meeting, collected: true) }
            }
        }
    }

    private func checkBatch(_ batch: [Candidate], meeting: UUID, collected: Bool = false) async {
        var matches: [UUID: MeetingResearchClient.NameMatch] = [:]
        var suggestions: [UUID: String] = [:]
        var aliases: [UUID: [String]] = [:]
        var sourceHints: [UUID: [String]] = [:]
        var outcomes: [UUID: String] = [:]
        var errors: [UUID: String] = [:]
        // Limit the number of simultaneous MCP processes, independently from the batch size.
        for start in stride(from: 0, to: collected ? 0 : batch.count, by: 2) {
            guard !Task.isCancelled, meetingID == meeting else { return }
            if subtitles?.recognitionUnderPressure == true { break }
            await withTaskGroup(of: (UUID, MeetingResearchClient.NameMatch?, String?).self) { group in
                for item in batch.dropFirst(start).prefix(2) where currentLookup(item) != nil {
                    guard !completedSearches.contains(Self.nameCheckKey(item)),
                          item.nameClues.contains(where: { $0.count >= 3 }),
                          budget.reserve(.search, keeping: 1) else { continue }
                    group.addTask { [client] in
                        do {
                            return (item.id, try await client.searchPublicName(mention: item.topic, kind: item.kind, clues: item.nameClues), nil)
                        } catch { return (item.id, nil, Self.lookupError(error)) }
                    }
                }
                for await (id, match, error) in group where meetingID == meeting {
                    budget.record(.search, failed: error != nil)
                    if error == nil, let checked = batch.first(where: { $0.id == id }) {
                        completedSearches.insert(Self.nameCheckKey(checked))
                    }
                    matches[id] = match
                    errors[id] = error
                }
            }
        }
        guard !Task.isCancelled, meetingID == meeting else { return }
        var unresolved = batch.filter { matches[$0.id] == nil && currentLookup($0) != nil &&
            Self.eligibleForDoubao($0) && completedSearches.contains(Self.nameCheckKey($0)) }
        let ledger = DoubaoBudget.shared
        if !collected && ledger.blocked(meeting: meeting, research: nil) == nil {
            for item in unresolved { collectForDoubao(item, meeting: meeting) }
        }
        let waiting = collected ? Set<UUID>() : Set(waitingNames.map(\.id))
        var ticket: UUID?
        repeat {
            guard collected, !unresolved.isEmpty, subtitles?.recognitionUnderPressure != true,
                  agent?.cards.contains(where: { $0.isActive && $0.tools.contains(.doubao) }) != true,
                  ledger.blocked(meeting: meeting, research: nil) == nil else { break }
            let began = ProcessInfo.processInfo.systemUptime
            do {
                let policy = try await client.doubaoPolicy(preset: "batch")
                guard !Task.isCancelled, meetingID == meeting else { return }
                guard subtitles?.recognitionUnderPressure != true else { break }
                unresolved = Array(unresolved.filter { currentLookup($0) != nil }.prefix(policy.batchSize))
                guard !unresolved.isEmpty else { break }

                let inputs = unresolved.map { item in
                    MeetingResearchClient.BatchName(id: item.id, mention: item.topic, kind: item.kind,
                        alternate: item.alternateSpelling ?? "")
                }
                // Mark the in-flight lookup before a process interruption can trigger a blind replay.
                for item in unresolved {
                    update(item.id) {
                        $0.lastLookupKey = Self.nameCheckKey(item)
                        $0.lastNameOutcome = "delivery_unknown"
                    }
                }
                let saved: Bool = await withCheckedContinuation { continuation in
                    flushSave { continuation.resume(returning: $0) }
                }
                guard !Task.isCancelled, meetingID == meeting else { return }
                guard saved else {
                    for item in unresolved { outcomes[item.id] = "storage_failed" }
                    break
                }
                let live = Set(unresolved.filter { currentLookup($0) != nil }.map(\.id))
                let submitted = inputs.filter { live.contains($0.id) }
                guard !submitted.isEmpty, subtitles?.recognitionUnderPressure != true,
                      agent?.cards.contains(where: { $0.isActive && $0.tools.contains(.doubao) }) != true,
                      let reservation = ledger.reserve(meeting: meeting, items: submitted.count) else {
                    for item in submitted { outcomes[item.id] = "budget_skipped" }
                    break
                }
                ticket = reservation
                let response = try await client.suggestNames(submitted, policy: policy, startedAt: began)
                var accepted = 0
                defer { ledger.finish(reservation, failure: response.failure, retry: response.retry_after, accepted: accepted) }
                guard !Task.isCancelled, meetingID == meeting else { return }
                let diagnostics = response.diagnostics
                let failed = !response.failure.isEmpty
                subtitles?.meetingArchive?.record("nameBatch", [
                    "items": String(submitted.count), "queueMs": String(diagnostics.queue_ms),
                    "chatMs": String(diagnostics.chat_ms), "delivery": diagnostics.delivery_state,
                    "failure": Self.diagnosticCode(response.failure),
                    "cleanup": Self.diagnosticCode(response.conversation_cleanup), "turn": "1"
                ])
                for reply in response.results {
                    guard let item = unresolved.first(where: { $0.id == reply.id }) else { continue }
                    if reply.status != "success" {
                        let reason = failed ? response.failure : reply.failure
                        outcomes[item.id] = Self.diagnosticCode(reason)
                        continue
                    }
                    let spoken = Self.key(item.topic)
                    let name = Self.key(reply.name)
                    let anchored = item.nameClues.contains { $0.count >= 2 && reply.answer.contains($0) }
                    if name == spoken || anchored || name == Self.key(item.alternateSpelling ?? "") ||
                        Self.exactNameCorrectionRange(before: item.topic, after: reply.name, in: item.topic) != nil {
                        accepted += 1
                        suggestions[item.id] = reply.name
                        outcomes[item.id] = "accepted"
                        sourceHints[item.id] = Array(reply.sources.filter {
                            $0.count <= 400 && reply.answer.contains($0) &&
                                MeetingAgentStore.publicSources(in: $0) == [$0]
                        }.prefix(3))
                        aliases[item.id] = Array(reply.aliases.filter {
                            (2...100).contains($0.count) && $0 != reply.name && reply.answer.contains($0)
                        }.prefix(5))
                    } else {
                        outcomes[item.id] = "identity_rejected"
                    }
                }
            } catch {
                if let ticket { ledger.finish(ticket, failure: Self.lookupError(error)) }
                guard !Task.isCancelled, meetingID == meeting else { return }
                for item in unresolved { outcomes[item.id] = ticket == nil ? "policy_failed" : "delivery_unknown" }
            }
        } while false
        for item in batch where !waiting.contains(item.id) {
            guard !Task.isCancelled, meetingID == meeting else { return }
            if subtitles?.recognitionUnderPressure != true, matches[item.id] == nil, suggestions[item.id] == nil,
               currentLookup(item) != nil, item.importance == 3,
               !item.nameClues.isEmpty, budget.reserve(.codex) {
                do {
                    matches[item.id] = try await client.detailedName(mention: item.topic, kind: item.kind,
                        alternate: item.alternateSpelling, clues: item.nameClues)
                    guard meetingID == meeting, !Task.isCancelled else { return }
                    budget.record(.codex, failed: false)
                } catch {
                    guard meetingID == meeting, !Task.isCancelled else { return }
                    budget.record(.codex, failed: true)
                    errors[item.id] = Self.lookupError(error)
                }
            }
            let key = Self.nameCheckKey(item)
            let match = matches[item.id]
            let suggestion = suggestions[item.id]
            if let live = candidates.first(where: { $0.id == item.id && !$0.edited && !$0.dismissed && $0.confirmed }),
               Self.nameCheckKey(live) == key, let name = match?.name ?? suggestion {
                agent?.appendCandidateUpdate("补充名称线索（待核对）：\(name) \(match?.url ?? "")", candidateID: live.id)
            }
            update(item.id) { $0.nameCheckPending = false }
            guard currentLookup(item) != nil else {
                if let live = candidates.first(where: { $0.id == item.id }) { queueNameCheck(live) }
                continue
            }
            let status = match != nil ? "matched" : suggestion != nil ? "suggested" : outcomes[item.id] ?? errors[item.id] ?? "noMatch"
            update(item.id) {
                $0.lastNameOutcome = status
                $0.suggestedAliases = aliases[item.id]
                $0.suggestedSources = sourceHints[item.id]
            }
            subtitles?.meetingArchive?.record("candidateNameLookup", ["candidateID": item.id.uuidString, "status": status,
                "doubao": outcomes[item.id] ?? "not_called", "otherError": errors[item.id] ?? ""])
            if let match {
                verifiedSpellings[key] = match
                applyVerifiedName(match, to: item)
                checkNameEvidenceInBackground(match, candidate: item)
            } else {
                update(item.id) {
                    $0.lastLookupKey = key
                    $0.suggestedName = suggestion
                }
            }
        }
    }

    private func applyVerifiedName(_ match: MeetingResearchClient.NameMatch, to checked: Candidate) {
        guard let current = candidates.first(where: { $0.id == checked.id }),
              !current.edited, !current.dismissed, !current.confirmed,
              Self.nameCheckKey(current) == Self.nameCheckKey(checked) else { return }
        update(current.id) {
            $0.suggestedSources = nil
            $0.suggestedAliases = nil
            $0.suggestedName = nil
            $0.originalMention = checked.topic
            $0.topic = match.name
            $0.nameCheckSource = match
            if $0.verifiedMentions.count < 12 || $0.verifiedMentions[checked.topic] != nil {
                $0.verifiedMentions[checked.topic] = match
            }
        }
    }

    private func checkNameEvidenceInBackground(_ match: MeetingResearchClient.NameMatch, candidate: Candidate) {
        let mode = ProcessInfo.processInfo.environment
        let appliesCorrections = mode["MEETING_JEV_NAME_AUTOCORRECT"] == "1"
        guard ["公司", "组织", "人物"].contains(candidate.kind),
              appliesCorrections || mode["MEETING_JEV_NAME_SHADOW"] == "1",
              nameEvidenceTask == nil, !candidate.nameClues.isEmpty,
              let archive = subtitles?.meetingArchive else { return }
        let row = subtitles?.state.committedSubtitles.first { $0.identity == candidate.origin }
        let meeting = meetingID
        nameEvidenceTask = Task(priority: .background) { [weak self, client] in
            defer { if self?.meetingID == meeting { self?.nameEvidenceTask = nil } }
            do {
                guard let result = try await client.checkNameEvidence(match, clues: candidate.nameClues),
                      !Task.isCancelled else { return }
                archive.record("nameEvidenceShadow", ["source": match.url, "verdict": result.verdict,
                               "action": result.action, "confidence": String(result.confidence)])
                if appliesCorrections, result.verdict == "verified", result.action == "auto",
                   let self, meetingID == meeting, let row, row.originalVersion == 1,
                   let current = candidates.first(where: { $0.id == candidate.id }),
                   !current.dismissed, !current.edited, current.origin == row.identity,
                   current.nameCheckSource?.url == match.url,
                   let range = Self.exactNameCorrectionRange(before: candidate.topic, after: match.name, in: row.originalText),
                   subtitles?.correctTermSpellings(in: match.name) == match.name,
                   agent?.correctSelectedTerm(before: candidate.topic, after: match.name, meeting: meeting,
                                              selection: .committed(row, range), wholeMeeting: false) == true {
                    archive.record("verifiedNameCorrection", ["source": match.url,
                                   "segmentID": row.identity.segmentID, "before": candidate.topic, "after": match.name])
                }
            } catch {
                if !Task.isCancelled {
                    archive.record("nameEvidenceShadow", ["source": match.url, "verdict": "unavailable"])
                }
            }
        }
    }

    static func exactNameCorrectionRange(before: String, after: String, in source: String) -> NSRange? {
        func pronunciation(_ value: String) -> String? {
            guard let latin = value.applyingTransform(.toLatin, reverse: false) else { return nil }
            return key(latin.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil))
        }
        guard (2...60).contains(before.count), before.count == after.count, before != after,
              after.allSatisfy({ $0.isLetter || $0.isNumber }),
              let sound = pronunciation(before), !sound.isEmpty, sound == pronunciation(after),
              let first = source.range(of: before, options: .literal),
              source.range(of: before, options: .literal, range: first.upperBound..<source.endIndex) == nil,
              SubtitleStore.replacingTerm(before, with: after, in: source) ==
                source.replacingCharacters(in: first, with: after) else { return nil }
        return NSRange(first, in: source)
    }

    private static func nameCheckKey(_ item: Candidate, observed: String? = nil) -> String {
        ([item.kind, key(observed ?? item.topic), key(item.alternateSpelling ?? "")] + item.nameClues.map(key).sorted()).joined(separator: "|")
    }

    private static func key(_ value: String) -> String {
        String(value.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
