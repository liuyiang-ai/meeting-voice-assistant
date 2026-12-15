import Foundation
import MeetingCore

/// Derived only from this meeting's candidates. Co-occurrence is a retrieval hint, never identity proof.
struct MeetingEntityIndex {
    typealias Candidate = MeetingResearchStore.Candidate
    struct Focus {
        var direct: Set<UUID> = []
        var related: Set<UUID> = []
        var names: Set<String> = []
        var excluded: Set<UUID> = []
    }

    private let rows: [UUID: Candidate]
    private var owners: [String: Set<UUID>] = [:]

    init(_ candidates: [Candidate]) {
        var rows = [UUID: Candidate]()
        for item in candidates where !item.dismissed {
            rows[item.id] = item
            for name in [item.topic] + Array(item.verifiedMentions.keys) {
                let key = Self.normalize(name)
                if key.count >= 2 { owners[key, default: []].insert(item.id) }
            }
        }
        self.rows = rows
    }

    static func normalize(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    func focus(id: UUID?, title: String) -> Focus {
        let key = Self.normalize(title)
        var matches = owners[key] ?? []
        if id == nil, matches.isEmpty, key.isEmpty { return Focus() }
        if id == nil && matches.isEmpty {
            // A free-form question can name a known company. Avoid guessing among several owners.
            let mentioned = owners.keys.filter { key.contains($0) }
            if mentioned.count == 1, let name = mentioned.first { matches = owners[name] ?? [] }
        }
        let subject = id ?? (matches.count == 1 ? matches.first : nil)
        var result = Focus()
        if let subject { result.direct.insert(subject) }
        if key.count >= 2 && (matches.isEmpty || matches == result.direct) { result.names.insert(key) }
        result.excluded = matches.subtracting(result.direct)
        guard let subject, let row = rows[subject],
              id == nil || Self.normalize(row.topic) == key else { return result }
        for raw in [row.topic] + Array(row.verifiedMentions.keys) {
            let name = Self.normalize(raw)
            if owners[name] == [subject] { result.names.insert(name) }
            else { result.excluded.formUnion((owners[name] ?? []).subtracting([subject])) }
        }
        for raw in (row.relatedMentions ?? []) + [row.actor, row.counterparty].compactMap({ $0 }) {
            if let links = owners[Self.normalize(raw)], links.count == 1 {
                result.related.formUnion(links)
            }
        }
        result.related.subtract(result.direct.union(result.excluded))
        return result
    }
}

extension MeetingAgentStore {
    /// Filter stale supports first. Quotas are soft so a sparse category never wastes space.
    nonisolated static func recall(_ active: [Fact], cards: [Card], focus: MeetingEntityIndex.Focus) -> [Fact] {
        var candidates = [UUID: UUID]()
        for card in cards { candidates[card.id] = card.candidateID }
        var groups = [[Fact](), [Fact](), [Fact]()]
        for fact in active.reversed() {
            let ids = Set((fact.supports ?? []).compactMap { candidates[$0.task] })
            if !ids.isDisjoint(with: focus.excluded) && ids.isDisjoint(with: focus.direct) { continue }
            let text = MeetingEntityIndex.normalize(fact.text)
            let direct = !ids.isDisjoint(with: focus.direct) || focus.names.contains { text.contains($0) }
            let group = direct ? 0 : (!ids.isDisjoint(with: focus.related) ? 1 : 2)
            groups[group].append(fact)
        }
        var chosen = [Fact]()
        for (index, count) in [5, 3, 2].enumerated() { chosen += groups[index].prefix(count) }
        for (index, count) in [5, 3, 2].enumerated() {
            chosen += groups[index].dropFirst(count).prefix(10 - chosen.count)
        }
        return chosen
    }

    // Keep meeting testimony and explicitly attributed hypotheses out of verified public memory.
    nonisolated static func testimony(_ row: CommittedSubtitle) -> String {
        let position = row.timing.map { "\($0.elapsedSeconds)秒" } ?? "时间未知"
        return "会议陈述（未核实）[\(row.identity.generation):\(row.identity.segmentID) v\(row.originalVersion)，\(position)，\(row.speaker ?? "发言人未知")] \(row.originalText.prefix(300))"
    }

    nonisolated static func hypotheses(for card: Card, facts: [Fact]) -> [String] {
        let links = Set(facts.flatMap { ($0.supports ?? []).filter { $0.task == card.id }.map(\.source) })
        guard !links.isEmpty, card.status != "partial" else { return [] }
        return Array(card.messages.dropFirst(card.firstCurrentReportIndex ?? 0).reversed()
            .filter { !$0.user }.flatMap { $0.text.components(separatedBy: .newlines) }
            .filter { line in
                guard line.hasPrefix("研究推断："), line.count <= 500, line.contains("依据：") else { return false }
                guard let urls = publicSources(in: line) else { return false }
                return !urls.isEmpty && urls.allSatisfy { links.contains($0) }
            }.prefix(2))
    }
}
