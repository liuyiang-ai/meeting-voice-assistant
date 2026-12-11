import Combine
import Foundation
import MeetingCore
import SwiftUI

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
    private var nameTask: Task<Void, Never>?
    private var nameEvidenceTask: Task<Void, Never>?
    private var isSettlingForExit = false
    private var nameAttempts: [String: Int] = [:]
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
        persistence = $candidates.dropFirst().sink { [weak self] rows in
            guard let self, let directory = self.subtitles?.meetingArchive?.directory,
                  directory.lastPathComponent == self.meetingID.uuidString else { return }
            Self.candidateStorage.async {
                if let data = try? JSONEncoder().encode(rows) {
                    try? data.write(to: directory.appending(path: "research-candidates.json"), options: .atomic)
                }
            }
        }
        agent?.research = self
    }

    func restoreCandidates(in directory: URL) async {
        let id = meetingID
        let file = directory.appending(path: "research-candidates.json")
        let restored = await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: file), data.count <= 9_000_000 else { return [Candidate]() }
            return (try? JSONDecoder().decode([Candidate].self, from: data)) ?? []
        }.value
        guard subtitles?.meetingArchive?.directory == directory, meetingID == id, candidates.isEmpty else { return }
        candidates = restored.map { row in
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
        queueMissingTopicLabels()
    }

    var visibleCandidates: [Candidate] {
        ordered(candidates.filter {
            !$0.dismissed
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
        nameAttempts.removeAll()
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
        guard captureGenerations.contains(request.identity.generation),
              let rows = subtitles?.state.committedSubtitles,
              let subtitle = rows.first(where: {
                  $0.identity == request.identity && $0.originalVersion == request.sourceOriginalVersion
              }),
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
        reconcile(mentions, for: subtitle, revised: revised)
    }

    func add(topic: String, kind requestedKind: String = "手动添加", from subtitle: CommittedSubtitle? = nil) -> UUID? {
        let topic = String(topic.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        guard !topic.isEmpty else { return nil }
        let kinds = ["手动添加", "公司", "组织", "人物", "事件", "术语"]
        let kind = kinds.contains(requestedKind) ? requestedKind : "手动添加"
        let source = subtitle.flatMap { captureGenerations.contains($0.identity.generation) ? $0 : nil }
        let key = Self.key(topic)
        if let index = candidates.firstIndex(where: {
            !$0.dismissed && (key.isEmpty ? $0.topic == topic : Self.key($0.topic) == key)
        }) {
            if candidates[index].requiresNameVerification, candidates[index].nameCheckSource == nil,
               !candidates[index].edited {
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
        cancel(id)
        update(id) { $0.dismissed = true }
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
            + [nameTask, nameEvidenceTask, topicLabelTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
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
        guard let item = candidates.first(where: { $0.id == id }),
              !item.needsReview, !item.publicPending, !item.localPending else { return }
        if let agent {
            if agent.startCandidate(id: id, title: item.topic, kind: item.kind, note: item.note,
                                    original: item.original, direction: direction,
                                    verifiedNameSource: item.nameCheckSource?.source, origin: item.origin,
                                    clues: item.nameClues + [item.actor, item.counterparty, item.stage, item.reason].compactMap { $0 },
                                    sourceQuotes: item.captionEvidence?.map(\.quote) ?? []) {
                update(id) {
                    $0.confirmed = true
                    $0.piTaskCreated = true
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
            $0.originalMention = $0.originalMention ?? priorName
            $0.topic = match.name
            $0.nameCheckSource = match
            $0.verifiedMentions[priorName] = match
            $0.needsReview = false
        }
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
                if !existing.confirmed && !existing.dismissed {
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
                        if !mention.nameClues.isEmpty { $0.nameClues = mention.nameClues }
                    }
                    if let item = candidates.first(where: { $0.id == existing.id }),
                       item.requiresNameVerification, item.nameCheckSource == nil { queueNameCheck(item) }
                }
            } else {
                var item = Candidate(topic: mention.topic, kind: mention.kind,
                                     origin: subtitle.identity, original: subtitle.originalText,
                                     subjectOptions: mention.subjectOptions)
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
                    && ["人物", "公司", "组织"].contains(item.kind)
                candidates.append(item)
                if item.requiresNameVerification { queueNameCheck(item) }
            }
        }
        if candidates.count > 100, let index = candidates.firstIndex(where: {
            !$0.dismissed && !$0.confirmed && !$0.edited && $0.kind != "手动添加"
        }) {
            candidates.remove(at: index)
        }
        queueMissingTopicLabels(for: subtitle.identity)
    }

    private static func matches(_ item: Candidate, _ mention: Mention, origin: SubtitleSegmentIdentity) -> Bool {
        guard item.kind == mention.kind,
              !mention.topic.hasSuffix(" · 待补充主体")
                || (item.origin == origin && item.subjectOptions == mention.subjectOptions) else { return false }
        let observed = key(mention.topic)
        let namedEntity = ["人物", "公司", "组织"].contains(item.kind)
        let conflicts = namedEntity && !item.nameClues.isEmpty && !mention.nameClues.isEmpty
            && Set(item.nameClues.map(key)).isDisjoint(with: mention.nameClues.map(key))
        if conflicts { return false }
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

    private func queueNameCheck(_ item: Candidate) {
        guard !isSettlingForExit, !item.nameCheckPending else { return }
        let key = Self.nameCheckKey(item)
        if let match = verifiedSpellings[key] {
            applyVerifiedName(match, to: item)
            return
        }
        guard nameQueue.count < 12, nameAttempts[key, default: 0] < 2 else { return }
        update(item.id) { $0.nameCheckPending = true }
        nameQueue.append(item.id)
        startNameChecks()
    }

    private func startNameChecks() {
        guard nameTask == nil, !nameQueue.isEmpty else { return }
        let meeting = meetingID
        nameTask = Task(priority: .utility) {
            defer { if meetingID == meeting { nameTask = nil } }
            while meetingID == meeting && !Task.isCancelled && !nameQueue.isEmpty {
                let id = nameQueue.removeFirst()
                guard let candidate = candidates.first(where: { $0.id == id && !$0.dismissed && !$0.edited }) else { continue }
                let key = Self.nameCheckKey(candidate)
                nameAttempts[key, default: 0] += 1
                let result: Result<MeetingResearchClient.NameMatch?, Error>
                do {
                    result = .success(try await client.verifyName(mention: candidate.topic, kind: candidate.kind,
                                                                 alternate: candidate.alternateSpelling, clues: candidate.nameClues))
                } catch {
                    result = .failure(error)
                }
                guard !Task.isCancelled, meetingID == meeting else { return }
                // Retry an inconclusive lookup only when subsequent subtitles add clues.
                if case .success = result { nameAttempts[key] = 2 }
                let match = (try? result.get()) ?? nil
                let lookupStatus: String
                switch result {
                case .success(.some): lookupStatus = "matched"
                case .success(.none): lookupStatus = "noMatch"
                case .failure(let error as URLError) where error.code == .timedOut: lookupStatus = "timeout"
                case .failure: lookupStatus = "failed"
                }
                subtitles?.meetingArchive?.record("candidateNameLookup", [
                    "candidateID": id.uuidString, "status": lookupStatus
                ])
                if let match {
                    verifiedSpellings[key] = match
                    checkNameEvidenceInBackground(match, candidate: candidate)
                }
                update(id) { $0.nameCheckPending = false }
                if let match { applyVerifiedName(match, to: candidate) }
                if let updated = candidates.first(where: { $0.id == id && !$0.edited && !$0.dismissed }),
                   updated.nameCheckSource == nil, Self.nameCheckKey(updated) != key { queueNameCheck(updated) }
            }
        }
    }

    private func applyVerifiedName(_ match: MeetingResearchClient.NameMatch, to checked: Candidate) {
        guard let current = candidates.first(where: { $0.id == checked.id }),
              !current.edited, !current.dismissed, !current.confirmed,
              Self.nameCheckKey(current) == Self.nameCheckKey(checked) else { return }
        update(current.id) {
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
        guard appliesCorrections || mode["MEETING_JEV_NAME_SHADOW"] == "1",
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
        ([item.kind, key(observed ?? item.topic)] + item.nameClues.map(key).sorted()).joined(separator: "|")
    }

    private static func key(_ value: String) -> String {
        String(value.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
