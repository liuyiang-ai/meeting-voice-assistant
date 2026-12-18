import Foundation

extension MeetingAgentStore {
    struct Finding: Codable, Equatable, Sendable, Identifiable {
        enum State: String, Codable { case pending, confirmed, lead, disputed }
        var id = UUID()
        let text: String
        var sources: [String]
        var state: State = .pending
        var reason = ""
        var refreshed = false
        var verifiedSources: [String] = []
        var label: String {
            switch state {
            case .pending: "核验中"
            case .confirmed: "已确认"
            case .lead: "研究线索"
            case .disputed: "有争议"
            }
        }
    }

    nonisolated static func candidates(_ fact: String, source: String) -> [Finding] {
        let links = Array(usableLinks(source).prefix(4))
        let parts = ClaimText.split(fact)
        guard parts.count > 1, let first = parts.first else { return [Finding(text: fact, sources: links)] }
        // Preserve the explicit subject and reporting period for dependent clauses.
        let anchor = first.firstMatch(of: /^(.{2,60}?)(?:成立于|创立于|始创于|实现营业收入|实现营收|营业收入|营收|主营|注册资本|发布|是以)/).map { String($0.1) }
        var items = [Finding(text: first, sources: links)]
        for part in parts.dropFirst() {
            if first.firstMatch(of: /^(截至|如果|仅当|若|除非|假设|预计|据称|可能|传闻)/) != nil ||
                first.wholeMatch(of: /\d{4}年(\d{1,2}月(\d{1,2}日)?)?/) != nil {
                return [Finding(text: fact, sources: links)]
            }
            let dependent = part.firstMatch(of: /^(注册资本|主营|法定代表人|由|是|归属|归母|净利润|股权|业务|并|预计|实现|销售|营收|营业收入|研发)/) != nil
            if dependent, let anchor {
                items.append(Finding(text: anchor + part, sources: links))
            } else if part.firstMatch(of: /^.{2,24}(公司|集团|科技|汽车|有限公司)/) != nil && !dependent {
                items.append(Finding(text: part, sources: links))
            } else {
                let previous = items.removeLast()
                items.append(Finding(text: previous.text + "，" + part, sources: links))
            }
        }
        return items
    }

    nonisolated static func partialReport(_ card: Card) -> String? {
        let start = card.steps.lastIndex { $0.name == "pi_startup" } ?? 0
        let active = Set(card.steps.dropFirst(start).map(\.id))
        let notes = evidenceSteps(card).reversed().compactMap { step -> String? in
            guard active.contains(step.id), let text = step.evidence, !text.isEmpty else { return nil }
            if step.name == "codex" { return String(text.prefix(1800)) }
            guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
            if step.name == "doubao", let answer = root["reply"] as? String { return String(answer.prefix(800)) }
            for link in usableLinks(text) {
                if let quote = citation(link, in: text) { return "\(quote) [查看来源](\(link))" }
            }
            return nil
        }
        guard !notes.isEmpty else { return nil }
        return "### 已收集的资料（未完成分析）\n\n以下为工具返回的线索，尚未核实。\n\n" +
            notes.prefix(3).joined(separator: "\n\n")
    }

    nonisolated static func evidenceSteps(_ card: Card) -> [Step] {
        card.steps.filter {
            $0.status == "completed" && card.supersededStepIDs?.contains($0.id) != true &&
            ["searxng", "codex", "research_mcp", "doubao"].contains($0.name)
        }
    }
}

// A meeting owns one cache. Duplicate URLs share a download even across parallel claims.
actor PublicEvidence {
    typealias Agent = MeetingAgentStore
    enum Check: Sendable {
        case supported(Agent.Support), conflict, missing(String)
    }
    struct Result: Sendable {
        var proofs: [Agent.Support] = []
        var conflicts = false
        var reasons: [String] = []
        mutating func record(_ check: Check) {
            switch check {
            case .supported(let proof): proofs.append(proof)
            case .conflict: conflicts = true
            case .missing(let reason): if !reasons.contains(reason) { reasons.append(reason) }
            }
        }
        var state: Agent.Finding.State { conflicts ? .disputed : proofs.isEmpty ? .lead : .confirmed }
        var reason: String {
            if conflicts { return "来源明确反驳该结论，暂不采信" }
            return reasons.joined(separator: "、")
        }
    }

    private let client = MeetingResearchClient()
    private var bodies: [String: Task<String?, Never>] = [:]
    private var order: [String] = []
    private var summaries: [String: Task<String?, Never>] = [:]
    private let offline: Bool
    init(offline: Bool = false) { self.offline = offline }

    func stop() {
        for job in Array(bodies.values) + Array(summaries.values) { job.cancel() }
    }

    private func fetch(_ source: String, summary: Bool) async -> String? {
        if let job = summary ? summaries[source] : bodies[source] { return await job.value }
        if !order.contains(source) {
            if order.count >= 24 {
                let old = order.removeFirst()
                bodies.removeValue(forKey: old)
                summaries.removeValue(forKey: old)
            }
            order.append(source)
        }
        let job = Task(priority: .utility) { [client] in
            if summary { return try? await client.sourceExcerpt(source) }
            return try? await client.publicBody(source)
        }
        if summary { summaries[source] = job } else { bodies[source] = job }
        return await job.value
    }

    // Parse a completed tool response once across the individual clauses of a claim.
    private struct IndexedStep {
        let evidence: String
        let links: Set<String>
        let excerpts: [String: String]
    }
    private var index: [String: IndexedStep] = [:]

    private func indexed(_ step: Agent.Step) -> IndexedStep {
        let evidence = step.evidence ?? ""
        if let existing = index[step.id], existing.evidence == evidence { return existing }
        let links = Set(Agent.usableLinks(evidence))
        var excerpts: [String: String] = [:]
        if ["searxng", "research_mcp"].contains(step.name) {
            if let root = try? JSONSerialization.jsonObject(with: Data(evidence.utf8)) as? [String: Any],
               let records = (root["results"] ?? root["sources"]) as? [[String: Any]] {
                for record in records {
                    guard let raw = record["url"] as? String, let link = Agent.singlePublicSource(in: raw) else { continue }
                    excerpts[link] = Agent.citation(link, in: evidence)
                }
            } else if step.name == "searxng" {
                for link in links { excerpts[link] = Agent.citation(link, in: evidence) }
            }
        }
        let entry = IndexedStep(evidence: evidence, links: links.union(excerpts.keys), excerpts: excerpts)
        if index.count >= 256 { index.removeAll(keepingCapacity: true) }
        index[step.id] = entry
        return entry
    }

    func evaluate(_ item: Agent.Finding, card: Agent.Card) async -> Result {
        var result = Result()
        let steps = Agent.evidenceSteps(card).reversed().map { (step: $0, entry: indexed($0)) }
        for (step, entry) in steps {
            if let link = entry.excerpts.keys.sorted().first(where: { Self.direct(item.text, entry.excerpts[$0] ?? "") }),
               let excerpt = entry.excerpts[link] {
                result.record(.supported(.init(task: card.id, step: step.id, source: link, excerpt: excerpt, independentlyRetrieved: false)))
                break
            }
        }
        if item.sources.isEmpty && result.proofs.isEmpty { result.record(.missing("暂无公开链接")) }
        for source in item.sources {
            if Task.isCancelled { break }
            let matching = steps.filter { $0.entry.links.contains(source) }
            guard let first = matching.first else {
                result.record(.missing("未匹配本任务的公开来源"))
                continue
            }
            // A generated answer with a link is a lead, not independent evidence.
            var seen = Set<String>()
            var resolved = false
            var last = "来源无法访问或未返回摘录"
            var attempts = 0
            for (step, entry) in matching {
                guard let excerpt = entry.excerpts[source], seen.insert(excerpt).inserted else { continue }
                guard attempts < 2 else { break }
                if result.proofs.contains(where: { $0.step == step.id && $0.source == source }) {
                    resolved = true
                    continue
                }
                attempts += 1
                let check = await verify(item.text, proof: .init(task: card.id, step: step.id,
                    source: source, excerpt: excerpt, independentlyRetrieved: false))
                if case .missing(let why) = check { last = why; continue }
                result.record(check)
                resolved = true
            }
            if resolved { continue }
            if offline {
                result.record(.missing(seen.isEmpty ? "缺少离线摘录" : "待语义核验"))
                continue
            }
            if attempts >= 2 { result.record(.missing(last)); continue }
            for summary in [false, true] {
                guard !Task.isCancelled, let text = await fetch(source, summary: summary) else { continue }
                guard let excerpt = summary ? text : ClaimText.excerpt(in: text, for: item.text),
                      !excerpt.isEmpty, seen.insert(excerpt).inserted else { continue }
                attempts += 1
                let check = await verify(item.text, proof: .init(task: card.id, step: first.step.id,
                    source: source, excerpt: excerpt, independentlyRetrieved: true))
                if case .missing(let why) = check {
                    last = why
                    if attempts >= 2 { break }
                    continue
                }
                result.record(check)
                resolved = true
                break
            }
            if !resolved { result.record(.missing(last)) }
        }
        return result
    }

    private func verify(_ claim: String, proof: Agent.Support) async -> Check {
        if Self.direct(claim, proof.excerpt) { return .supported(proof) }
        guard !offline, !Task.isCancelled else { return .missing("待核验") }
        do {
            let verdict = try await client.verifyPublicClaim(claim, excerpt: proof.excerpt)
            if verdict.verdict == "contradicted" { return .conflict }
            if verdict.verdict == "verified", verdict.action == "auto" { return .supported(proof) }
            return .missing("摘录未直接支持结论")
        } catch { return .missing("语义核验未完成") }
    }

    nonisolated static func direct(_ claim: String, _ excerpt: String) -> Bool {
        func normalized(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "。；！")))
        }
        let key = normalized(claim)
        guard key.count >= 3 else { return false }
        guard excerpt.contains(key) else { return false }
        if excerpt.firstMatch(of: /否认|不实|传闻|辟谣|并非|更正|无法确认|尚未|有误|网传|待核实|据称|可能|预计|假设|如果|[?？]/) != nil { return false }
        if normalized(excerpt) == key { return true }
        return excerpt.components(separatedBy: CharacterSet(charactersIn: "。！")).contains { sentence in
            let line = normalized(sentence)
            if line == key { return true }
            // Only accept a self-contained leading clause ending in a complete date.
            return key.wholeMatch(of: /.+(?:成立于|创办于|设立于|挂牌于|上市于|发布于|注册于)\d{4}年\d{1,2}月\d{1,2}日/) != nil &&
                (line.hasPrefix(key + "，") || line.hasPrefix(key + ","))
        }
    }
}
