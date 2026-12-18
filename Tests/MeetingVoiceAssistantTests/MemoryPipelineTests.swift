import Foundation
import Testing
@testable import MeetingVoiceAssistant

@MainActor
struct MemoryPipelineTests {
    typealias Agent = MeetingAgentStore
    let url = "https://example.com/news"
    let claim = "星河公司主营芯片设计"

    func card() -> Agent.Card {
        .init(id: UUID(), title: "星河公司", candidateID: nil, status: "running",
              steps: [.init(id: "one", name: "searxng", status: "completed", began: Date(),
                            evidence: "\(claim)。 \(url)")], tools: [.searxng])
    }

    @Test func partialSourcesConflictAndCancellation() async throws {
        var original = card()
        let items = Agent.candidates(claim + "，注册资本2亿元。", source: "\(url) http://bad.invalid https://example.com/other")
        #expect(items.count == 2)
        let first = try #require(items.first)
        #expect(items.last?.text == "星河公司注册资本2亿元。")
        let engine = PublicEvidence(offline: true)
        var result = await engine.evaluate(first, card: original)
        #expect(result.state == .confirmed)
        #expect(result.proofs.map(\.source) == [url])
        result.record(.conflict)
        #expect(result.state == .disputed)
        let money = await engine.evaluate(try #require(items.last), card: original)
        #expect(money.state == .lead)
        original.findings = items
        var current = original
        current.status = "completed"
        #expect(Agent.canCommit(first, original: original, current: current))
        current.status = "cancelled"
        #expect(!Agent.canCommit(first, original: original, current: current))
        current.status = "running"
        current.supersededStepIDs = ["one"]
        #expect(!Agent.canCommit(first, original: original, current: current))
        let stale = await engine.evaluate(first, card: current)
        #expect(stale.state == .lead)
    }

    @Test func upgradeOnlyWithNewEvidence() async throws {
        var c = card()
        var lead = Agent.Finding(text: claim, sources: [])
        lead.state = .lead
        c.findings = [lead]
        Agent.refreshLeads(&c, evidence: "无关摘要内容 \(url)")
        #expect(c.findings?.first?.state == .lead)
        Agent.refreshLeads(&c, evidence: c.steps[0].evidence!)
        let pending = try #require(c.findings?.first)
        #expect(pending.state == .pending)
        let verified = await PublicEvidence(offline: true).evaluate(pending, card: c)
        #expect(verified.state == .confirmed)
        #expect(!PublicEvidence.direct(claim, "无法确认" + claim))
        #expect(!PublicEvidence.direct("营收10亿元", "营收110亿元"))
    }

    @Test func generatedAnswerCannotCertifyItself() async {
        var c = card()
        c.steps = [.init(id: "generated", name: "doubao", status: "completed", began: Date(), evidence: "\(claim) \(url)")]
        let result = await PublicEvidence(offline: true).evaluate(.init(text: claim, sources: [url]), card: c)
        #expect(result.state == .lead)
        #expect(result.proofs.isEmpty)
    }

    @Test func partialReportOnlyUsesCurrentResearch() {
        var c = card()
        c.steps.append(.init(id: "answer", name: "codex", status: "completed", began: Date(), evidence: claim))
        #expect(Agent.partialReport(c)?.contains(claim) == true)
        c.supersededStepIDs = ["one", "answer"]
        #expect(Agent.partialReport(c) == nil)
        c.supersededStepIDs = []
        c.steps.append(.init(id: "next", name: "pi_startup", status: "completed", began: Date()))
        #expect(Agent.partialReport(c) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETING_FETCH_TEST"] == "1"))
    func publicDocuments() async throws {
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Packaging/meeting-pi-agent.mjs")
        let client = MeetingResearchClient()
        let web = try await client.publicBody("https://example.com", helper: helper)
        #expect(web?.contains("Example Domain") == true)
        let pdf = try await client.publicBody("https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf", helper: helper)
        #expect(pdf?.contains("Dummy PDF file") == true)
        for url in ["http://example.com", "https://127.0.0.1", "https://user@example.com", "https://localhost"] {
            await #expect(throws: (any Error).self) { try await client.publicBody(url, helper: helper) }
        }
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETING_REPLAY_DIR"] != nil))
    func archivedSessions() async throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MEETING_REPLAY_DIR"]))
        let cards = try JSONDecoder().decode([Agent.Card].self, from: Data(contentsOf: dir.appending(path: "tasks.json")))
        let prior = try JSONDecoder().decode(Agent.Context.self, from: Data(contentsOf: dir.appending(path: "memory.json")))
        let history = Agent.activeFacts(prior.facts, cards: cards)
        #expect(history.count == 5)
        print("REPLAY prior=\(history.count)")
        let targets = cards.filter { $0.steps.contains { $0.name == "remember" } }
        #expect(targets.count == 4)
        let subtitles = SubtitleStore()
        var total = 0
        for var c in targets {
            let session = URL(fileURLWithPath: try #require(c.sessionFile)).resolvingSymlinksInPath()
            try #require(session.deletingLastPathComponent().path == dir.appending(path: c.id.uuidString).resolvingSymlinksInPath().path)
            let report = try #require(c.messages.last(where: { !$0.user })?.text)
            try #require(!report.isEmpty)
            c.messages.removeAll { !$0.user }
            c.steps.removeAll { $0.name == "remember" }
            c.status = "running"
            let meeting = UUID()
            let store = Agent(replaying: c, meeting: meeting, subtitles: subtitles)
            var calls = 0
            for line in try String(contentsOf: session, encoding: .utf8).split(separator: "\n") {
                let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                let message = row?["message"] as? [String: Any]
                for block in message?["content"] as? [[String: Any]] ?? [] where block["name"] as? String == "remember" {
                    let args = try #require(block["arguments"] as? [String: String])
                    let event = MeetingPiTransport.Event(kind: "call", id: UUID().uuidString, name: "remember",
                        status: nil, text: nil, sessionFile: nil, parameters: args.mapValues { .text($0) },
                        bridgeSentAtMs: nil, batchMs: nil, characters: nil)
                    let receipt = await store.handleTool(event, id: c.id, meeting: meeting)
                    #expect(receipt.error == nil && receipt.value?.contains("后台核验") == true)
                    calls += 1
                }
            }
            total += calls
            let done = MeetingPiTransport.Event(kind: "done", id: nil, name: nil, status: nil, text: report,
                sessionFile: nil, parameters: nil, bridgeSentAtMs: nil, batchMs: nil, characters: nil)
            store.receive(done, id: c.id, meeting: meeting, sessionDirectory: dir)
            #expect(store.cards.first?.status == "completed")
            let end = ContinuousClock.now + .seconds(12)
            while store.cards.first?.findings?.contains(where: { $0.state == .pending }) == true && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(10))
            }
            let restored = try JSONDecoder().decode(Agent.Card.self, from: JSONEncoder().encode(store.cards[0]))
            #expect(restored.messages.last?.text == report && restored.status == "completed")
            let rows = try #require(restored.findings)
            #expect(!rows.isEmpty && !rows.contains { $0.state == .pending })
            if c.title == "千里" { #expect(rows.contains { $0.state == .confirmed }) }
            let confirmed = rows.filter { $0.state == .confirmed }.count
            #expect(rows.filter { $0.state == .confirmed }.allSatisfy { !$0.verifiedSources.isEmpty })
            let overlap = rows.filter { item in item.state == .confirmed && history.contains { $0.text == item.text } }.count
            print("REPLAY \(c.title) priorExactOverlap=\(overlap) calls=\(calls) items=\(rows.count) confirmed=\(confirmed) leads=\(rows.filter { $0.state == .lead }.count) matched=\(rows.filter { !$0.reason.contains("未匹配") }.count)")
        }
        #expect(total == 27)
    }
    #endif
}
