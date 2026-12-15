import Foundation
import MeetingCore
import Testing
@testable import MeetingVoiceAssistant

@MainActor
struct ResearchUpgradeTests {
    typealias Agent = MeetingAgentStore
    typealias Client = MeetingResearchClient
    typealias Candidate = MeetingResearchStore.Candidate

    @Test func recallAfterRestartReservesRelatedAndRecentEvidence() throws {
        let direct = UUID(), related = UUID(), recent = UUID()
        var cards = [direct, related, recent].map {
            Agent.Card(id: UUID(), title: "主题", candidateID: $0, tools: [.codex])
        }
        var memory = Agent.Context()
        for n in 0..<60 {
            let group = n < 10 ? 0 : n < 20 ? 1 : 2
            let url = "https://example.com/\(n)"
            let text = "Evidence number \(n)"
            cards[group].steps.append(.init(id: "\(n)", name: "codex", status: "completed", began: Date(),
                                             evidence: "\(text) \(url)"))
            let task = cards[group].id
            memory.facts.append(.init(text: text, source: url, task: task, supports: [
                .init(task: task, step: "\(n)", source: url, excerpt: text)
            ]))
        }
        let restored = try JSONDecoder().decode(Agent.Context.self, from: JSONEncoder().encode(memory))
        #expect(restored.facts.count == 60)
        let tail = Agent.activeFacts(restored.facts, cards: cards, recentLimit: 10)
        #expect(tail.count == 10 && tail.first?.text == "Evidence number 50")
        cards[0].supersededStepIDs = ["9"]
        let valid = Agent.activeFacts(restored.facts, cards: cards)
        let picked = Agent.recall(valid, cards: cards, focus: .init(direct: [direct], related: [related]))
        #expect(picked.map(\.text) == [8,7,6,5,4,19,18,17,59,58].map { "Evidence number \($0)" })
        #expect(Agent.recall(valid, cards: cards, focus: .init()).count == 10)
    }

    @Test func avoidHomonymsAndUnverifiedAliasMerges() {
        var one = Candidate(topic: "星河", kind: "公司", original: "星河与天马")
        one.relatedMentions = ["天马"]
        one.suggestedAliases = ["Star"]
        let second = Candidate(topic: "星河", kind: "公司", original: "星河")
        let product = Candidate(topic: "天马", kind: "产品", original: "天马")
        let index = MeetingEntityIndex([one, second, product])
        let focus = index.focus(id: one.id, title: "星河")
        #expect(focus.direct == [one.id])
        #expect(focus.excluded == [second.id])
        #expect(focus.related == [product.id])
        #expect(focus.names.isEmpty)
        #expect(index.focus(id: nil, title: "天马的销售情况如何").direct == [product.id])
        #expect(index.focus(id: nil, title: "Star").direct.isEmpty)
        #expect(index.focus(id: nil, title: "星河").direct.isEmpty)
    }

    @Test func testimonyAndInferenceStaySeparate() {
        let id = UUID(), source = "https://example.com/a"
        let claim = "研究推断：可能扩产 依据：设备采购 \(source)"
        var card = Agent.Card(id: id, title: "工厂", candidateID: nil,
            messages: [.init(text: claim, user: true), .init(text: claim, user: false)], tools: [.codex])
        let fact = Agent.Fact(text: "采购设备", source: source, task: id,
                              supports: [.init(task: id, step: "s", source: source, excerpt: "采购设备")])
        #expect(Agent.hypotheses(for: card, facts: []).isEmpty)
        #expect(Agent.hypotheses(for: card, facts: [fact]) == [claim])
        card.firstCurrentReportIndex = 2
        #expect(Agent.hypotheses(for: card, facts: [fact]).isEmpty)
        let row = CommittedSubtitle(identity: .init(generation: 1, segmentID: "a"), originalText: "预计明年扩产",
            timing: .init(elapsedSeconds: 12, isApproximate: false), speaker: "发言人 A")
        let quote = Agent.testimony(row)
        #expect(quote.contains("未核实") && quote.contains("发言人 A") && quote.contains("1:a v1"))
    }

    @Test func legacyAndReducedBatchPolicies() throws {
        let base = #""version":1,"preset":"batch","execution_seconds":90,"client_seconds":110,"outer_seconds":130"#
        func decode(_ extra: String) throws -> Client.DoubaoPolicy {
            try JSONDecoder().decode(Client.DoubaoPolicy.self, from: Data("{\(base)\(extra)}".utf8))
        }
        #expect(try decode("").batchSize == 6)
        let new = try decode(#","settings":{"max_batch":2,"cooldown_seconds":75}"#)
        #expect(new.batchSize == 2)
        #expect(new.settings?.cooldown_seconds == 75)
    }

    @Test func partialDeliveryAndRetryBoundaries() throws {
        let items = ["甲公司","乙公司"].map { Client.BatchName(id: UUID(), mention: $0, kind: "公司", alternate: "") }
        func decode(_ reason: String, duplicate: Bool = false, delivery: String = "delivered", name: String = "甲公司") throws -> Client.BatchResult {
            let rows: [[String: Any]] = [
                ["id": items[0].id.uuidString, "status":"success", "name":name, "aliases":[], "answer":"首选甲公司", "failure":"", "sources":[]],
                ["id": items[duplicate ? 0 : 1].id.uuidString, "status":"unresolved", "name":"乙公司", "aliases":[], "answer":"", "failure":reason, "sources":[]]
            ]
            let object: [String: Any] = ["results":rows,"failure":"","conversation_cleanup":"deleted","invalid_numbering":false,
                "diagnostics":["delivery_state":delivery,"version":1,"preset":"batch","queue_ms":10,"chat_ms":20] as [String:Any]]
            return try Client.BatchResult.decode(JSONSerialization.data(withJSONObject: object), for: items)
        }
        let row = try decode("missing_number").results[1]
        #expect(row.shouldFollowUp(importance: 3, batchSize: 2, turn: 0))
        #expect(!row.shouldFollowUp(importance: 3, batchSize: 2, turn: 1))
        #expect(!row.shouldFollowUp(importance: 2, batchSize: 2, turn: 0))
        for reason in ["no_clear_preference", "ambiguous_preference", "rate_limited", "empty_reply"] {
            let item = try decode(reason).results[1]
            #expect(!item.shouldFollowUp(importance: 3, batchSize: 2, turn: 0))
        }
        #expect(throws: (any Error).self) { try decode("missing_number", duplicate: true) }
        #expect(throws: (any Error).self) { try decode("missing_number", delivery: "unknown") }
        #expect(throws: (any Error).self) { try decode("missing_number", name: "捏造名称") }
    }

    @Test func restartDoesNotResendUnknownDeliveryUntilCluesChange() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let subtitles = SubtitleStore()
        subtitles.beginMeeting(saveLocally: true, archiveRoot: root)
        subtitles.recognitionUnderPressure = true
        let archive = try #require(subtitles.meetingArchive)
        await archive.settle()
        var pending = Candidate(topic: "甲公司", kind: "公司", original: "甲公司", nameCheckPending: true,
                                requiresNameVerification: true)
        pending.lastLookupKey = "公司|甲公司|"
        pending.lastNameOutcome = "delivery_unknown"
        var updated = Candidate(topic: "乙公司", kind: "公司", original: "乙公司", nameCheckPending: true,
                                requiresNameVerification: true)
        updated.lastLookupKey = "公司|乙公司|"
        updated.nameClues = ["新产品线"]
        let data = try JSONEncoder().encode([pending, updated])
        try data.write(to: archive.directory.appending(path: "research-candidates.json"), options: .atomic)
        let store = MeetingResearchStore(subtitles: subtitles)
        await store.restoreCandidates(in: archive.directory)
        #expect(store.candidates.filter(\.nameCheckPending).map(\.id) == [updated.id])
        await store.settleForExit()
        await subtitles.settleForExit()
        await archive.settle()
    }

    @Test func archiveReplayExcludesOnlySameVersionReceipts() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let subtitles = SubtitleStore()
        subtitles.beginMeeting(saveLocally: true, archiveRoot: root)
        let archive = try #require(subtitles.meetingArchive)
        for n in 0..<315 {
            let key = ["generation":"1", "segmentID":"\(n)", "revision":"1"]
            archive.record("subtitle", key.merging(["text":"公开融资信息"]) { $1 })
            if n < 310 { archive.record("discoveryReceipt", key) }
        }
        archive.record("subtitle", ["generation":"1","segmentID":"0","revision":"2","text":"发布新产品"])
        await archive.settle()
        let rows = MeetingArchive.recentSubtitles(in: archive.directory, complete: true, uncoveredOnly: true)
        #expect(rows.map(\.identity.segmentID) == ["0","310","311","312","313","314"])
        #expect(rows.allSatisfy { SubtitleStore.priorityDiscovery($0.originalText) })
        await subtitles.settleForExit()
        await archive.settle()
    }
}
