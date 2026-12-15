import Foundation
import MeetingCapture
import MeetingCore
import Testing
@testable import MeetingVoiceAssistant

@MainActor
struct ResearchReliabilityTests {
    typealias Agent = MeetingAgentStore

    @Test
    func sourceMustOwnTheEvidence() {
        let url = "https://example.com/a"
        let evidence = #"{"results":[{"url":"https://example.com/a","snippet":"Alpha makes chips."},{"url":"https://example.com/b","snippet":"Beta raised 50 million."}]}"#
        #expect(Agent.citation(url, in: evidence) == "Alpha makes chips.")
        #expect(Agent.citation(url, in: "Other claim\n\(url)") == nil)
        #expect(Agent.citation(url, in: "Other claim \(url) https://example.com/b") == nil)
        #expect(Agent.citation(url, in: "Alpha makes chips. [ref](\(url))") == "Alpha makes chips.")
        #expect(Agent.citation(url, in: "\(url)") == nil)
    }

    @Test
    func oldBranchCannotLeakIntoReopenedMemory() throws {
        let first = UUID(), second = UUID()
        let a = "https://example.com/a", b = "https://example.com/b"
        let text = "Alpha makes chips."
        func card(_ id: UUID, _ url: String) -> Agent.Card {
            Agent.Card(id: id, title: "Alpha", candidateID: nil,
                steps: [.init(id: "s", name: "codex", status: "completed", began: Date(), evidence: "\(text) \(url)")],
                tools: [.codex])
        }
        var cards = [card(first, a), card(second, b)]
        let fact = Agent.Fact(text: text, source: a + "\n" + b, task: first, supports: [
            .init(task: first, step: "s", source: a, excerpt: text),
            .init(task: second, step: "s", source: b, excerpt: text)
        ])
        let legacy = Agent.Fact(text: "Unverified", source: a, task: first)
        let encoded = try JSONEncoder().encode([fact, legacy])
        let facts = try JSONDecoder().decode([Agent.Fact].self, from: encoded)
        #expect(Agent.activeFacts(facts, cards: cards).map(\.source) == [a + "\n" + b])
        cards[0].supersededStepIDs = ["s"]
        let restored = try JSONDecoder().decode([Agent.Card].self, from: JSONEncoder().encode(cards))
        #expect(Agent.activeFacts(facts, cards: restored).map(\.source) == [b])
        cards[1].steps[0].status = "interrupted"
        #expect(Agent.activeFacts(facts, cards: cards).isEmpty)
        cards[1].steps[0].status = "completed"
        cards[1].steps[0].evidence = "Different claim \(b)"
        #expect(Agent.activeFacts(facts, cards: cards).isEmpty)
    }

    @Test
    func providerBudgetAndRecovery() {
        var budget = MeetingResearchStore.LookupBudget()
        func reserve(_ provider: MeetingResearchStore.LookupBudget.Provider, now: Date) -> Bool {
            budget.reserve(provider, now: now)
        }
        let t = Date()
        for _ in 0..<3 {
            #expect(reserve(.doubao, now: t))
            budget.record(.doubao, failed: true, now: t)
        }
        #expect(!reserve(.doubao, now: t))
        for _ in 0..<13 { #expect(reserve(.search, now: t)) }
        #expect(!reserve(.codex, now: t))
        #expect(reserve(.doubao, now: t.addingTimeInterval(61)))
        #expect(MeetingResearchStore.lookupError(MeetingResearchClient.ResearchError.timeout) == "timeout")
        #expect(MeetingResearchStore.lookupError(URLError(.timedOut)) == "timeout")
    }

    @Test
    func longMeetingKeepsFirstMentionAndNewClues() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        for index in 0...110 {
            let name = "项目\(index == 110 ? 0 : index)"
            let clue = index == 110 ? "云服务" : "芯片研发"
            let text = "\(name)从事\(clue)"
            subtitles.send(.commit(generation: subtitles.state.generation, segmentID: "\(index)", text: text))
            let row = try #require(subtitles.state.committedSubtitles.last)
            let request = TranslationRequest(identity: row.identity, sourceOriginalVersion: row.originalVersion,
                targetLanguage: .english, requestVersion: 0, sourceText: text, recentContext: [])
            subtitles.researchHints.send((request, [.init(mention: name, topic: name, kind: "公司", clues: [clue])]))
        }
        #expect(research.visibleCandidates.count == 110)
        #expect(research.candidates.first?.nameClues == ["芯片研发", "云服务"])
    }

    @Test
    func sameSegmentLinksRelatedCandidatesWithoutMergingKinds() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        subtitles.send(.commit(generation: subtitles.state.generation, segmentID: "related", text: "星河科技与云舟平台合作，星河科技也是一款产品。"))
        let row = try #require(subtitles.state.committedSubtitles.last)
        let request = TranslationRequest(identity: row.identity, sourceOriginalVersion: row.originalVersion,
            targetLanguage: .english, requestVersion: 0, sourceText: row.originalText, recentContext: [])
        subtitles.researchHints.send((request, [
            .init(mention: "星河科技", topic: "星河科技", kind: "公司"),
            .init(mention: "云舟平台", topic: "云舟平台", kind: "组织"),
            .init(mention: "星河科技", topic: "星河科技", kind: "产品")
        ]))

        let company = try #require(research.candidates.first { $0.kind == "公司" })
        let organization = try #require(research.candidates.first { $0.kind == "组织" })
        let product = try #require(research.candidates.first { $0.kind == "产品" })
        #expect(research.candidates.count == 3)
        #expect(company.topic == product.topic)
        #expect(company.id != product.id)
        #expect(company.relatedMentions == ["云舟平台"])
        #expect(product.relatedMentions == ["云舟平台"])
        #expect(organization.relatedMentions == ["星河科技"])
    }

    @Test
    func sameCompanyNameWithConflictingTickersKeepsSeparateCandidates() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        subtitles.send(.commit(generation: subtitles.state.generation, segmentID: "tickers", text: "星河科技（股票代码：600000）与星河科技（股票代码：000001）是不同公司。"))
        let row = try #require(subtitles.state.committedSubtitles.last)
        let request = TranslationRequest(identity: row.identity, sourceOriginalVersion: row.originalVersion,
            targetLanguage: .english, requestVersion: 0, sourceText: row.originalText, recentContext: [])
        subtitles.researchHints.send((request, [
            .init(mention: "星河科技", topic: "星河科技", kind: "公司", clues: ["股票代码：600000"]),
            .init(mention: "星河科技", topic: "星河科技", kind: "公司", clues: ["股票代码：000001"])
        ]))

        let candidates = research.candidates.filter { $0.kind == "公司" }
        #expect(candidates.count == 2)
        #expect(candidates[0].id != candidates[1].id)
        #expect(Set(candidates.compactMap { $0.nameClues.first }) == ["股票代码：600000", "股票代码：000001"])
    }

    @Test
    func supportedTitlesRequireLiteralMention() {
        for kind in ["模型", "产品", "作品", "术语"] {
            let json = #"[{"mention":"Nebula","topic":"Nebula","kind":"\#(kind)"}]"#
            #expect(SubtitleTranslationClient.verifiedHints(json, source: "Nebula")?.first?.kind == kind)
            #expect(SubtitleTranslationClient.verifiedHints(json, source: "No mention") == nil)
        }
    }

    @Test
    func restartKeepsBacklogAndHonoursManualDecisions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let subtitles = SubtitleStore()
        subtitles.beginMeeting(saveLocally: true, archiveRoot: root)
        let archive = try #require(subtitles.meetingArchive)
        await archive.settle()
        subtitles.recognitionUnderPressure = true
        var rows = (0..<21).map { index in
            MeetingResearchStore.Candidate(topic: "公司\(index)", kind: "公司", original: "名称",
                                           nameCheckPending: true, requiresNameVerification: true)
        }
        rows[0].dismissed = true
        rows[1].edited = true
        rows[2].confirmed = true
        let file = archive.directory.appending(path: "research-candidates.json")
        try JSONEncoder().encode(rows).write(to: file, options: .atomic)
        let store = MeetingResearchStore(subtitles: subtitles)
        await store.restoreCandidates(in: archive.directory)
        #expect(store.candidates.filter(\.nameCheckPending).count == 18)
        store.dismiss(rows[3].id)
        store.edit(rows[4].id, topic: "更正后的名称", note: "保留")
        await store.settleForExit()
        let restored = MeetingResearchStore(subtitles: subtitles)
        await restored.restoreCandidates(in: archive.directory)
        #expect(restored.candidates.filter(\.nameCheckPending).count == 16)
        #expect(restored.candidates[3].dismissed)
        #expect(restored.candidates[4].topic == "更正后的名称")
        #expect(restored.candidates[4].note == "保留")
        await restored.settleForExit()
        await subtitles.settleForExit()
        await archive.settle()
    }

    @Test
    func recoveredAudioIsSeparatedFromEditedCaptions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appending(path: "vault")
        try FileManager.default.createDirectory(at: vault.appending(path: ".obsidian"), withIntermediateDirectories: true)
        let archive = MeetingArchive(id: UUID(), root: root, ownership: .journal) { Issue.record(Comment(rawValue: $0)) }
        archive.record("subtitle", ["generation": "1", "segmentID": "1", "text": "人工定稿", "revision": "2"])
        archive.finish()
        struct Recovered: Encodable, Sendable {
            let start = 32000
            let end = 48000
            let text = "遗漏的句子"
        }
        archive.record("qwenRecoveredText", Recovered())
        archive.record("qwenRecoveredText", Recovered())
        await archive.settle()
        let header = try #require(MeetingArchive.readHeader(in: archive.directory))
        let note = try MeetingNoteExport.export(directory: archive.directory, header: header, vault: vault)
        let body = try String(contentsOf: note, encoding: .utf8)
        #expect(body.contains("人工定稿"))
        #expect(body.contains("**00:00:02** 遗漏的句子"))
        #expect(body.components(separatedBy: "遗漏的句子").count == 2)
    }

    @Test
    func audioLagUsesSamplesAndRecoverySkipsCompletedRanges() {
        let feed = ListeningController.CaptionFeed()
        let stream = feed.start()
        func audio(_ offset: UInt64) -> SystemAudioFrame {
            .init(generation: 1, sequence: offset, sampleOffset: offset, hostTimestamp: nil, samples: [0.1])
        }
        feed.append(audio(48_000))
        #expect(feed.backlog(after: audio(0)) == 3)
        #expect(feed.backlog(after: audio(64_000)) == 0)
        feed.finish()
        withExtendedLifetime(stream) {}
        let journal = """
        {"type":"qwenWindowUntranscribed","payload":{"start":0,"end":165000}}
        {"type":"qwenWindowUntranscribed","payload":{"start":0,"end":165000}}
        {"type":"qwenWindowUntranscribed","payload":{"start":-1,"end":200}}
        {"type":"qwenRecoveredText","payload":{"start":0,"end":160000,"text":"完成"}}
        """
        #expect(QwenCaptionRecognizer.missingWindows(in: Data(journal.utf8)) == [160000..<165000])
    }
}
