import Foundation
import Testing
import MeetingCore
@testable import MeetingVoiceAssistant

@MainActor
struct DoubaoBudgetTests {
    typealias Store = MeetingResearchStore
    let meeting = UUID()
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(1800)

    @Test func persistenceAndPriority() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let task = UUID()
        let q = DoubaoBudget(file: file)
        let a = try #require(q.reserve(meeting: meeting, items: 6, now: now))
        #expect(q.reserve(meeting: meeting, research: task, now: now+65) == nil)
        q.finish(a, failure: "", now: now)
        #expect(q.reserve(meeting: meeting, now: now+299) == nil)
        #expect(q.reserve(meeting: meeting, research: task, now: now+59) == nil)
        let b = try #require(q.reserve(meeting: meeting, research: task, now: now+60))
        q.finish(b, failure: "", now: now+60)
        let next = DoubaoBudget(file: file)
        #expect(next.reserve(meeting: meeting, research: task, now: now+350) == nil)
        let id = try #require(next.reserve(meeting: meeting, now: now+350))
        next.finish(id, failure: "rate_limited", retry: 4000, now: now+350)
        let restored = DoubaoBudget(file: file)
        #expect(restored.reserve(meeting: UUID(), research: UUID(), now: now+4349) == nil)
        #expect(restored.reserve(meeting: meeting, now: now+4400) == nil)
        let second = try #require(restored.reserve(meeting: UUID(), now: now+4400))
        restored.finish(second, failure: "rate_limited", now: now+4400)
        #expect(restored.reserve(meeting: UUID(), research: UUID(), now: now+12000) == nil)
    }

    @Test func rateCaps() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let q = DoubaoBudget(file: file)
        for n in 0..<20 {
            let t = now + Double(n * 300 + (n >= 6 ? 3600 : 0))
            let id = try #require(q.reserve(meeting: meeting, research: n < 8 ? nil : UUID(), now: t))
            q.finish(id, failure: "", now: t)
            if n == 5 { #expect(q.blocked(meeting: meeting, research: nil, now: t+300) == "hourly") }
            if n == 7 { #expect(q.blocked(meeting: meeting, research: nil, now: t+300) == "meeting_limit") }
        }
        #expect(q.blocked(meeting: UUID(), research: UUID(), now: now+12000) == "daily")
        #expect(q.blocked(meeting: UUID(), research: UUID(), now: now+86400) == nil)
    }

    @Test func failuresAndManualRecovery() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let q = DoubaoBudget(file: file)
        for (offset, delay) in [(0.0,300.0),(300,1800)] {
            let id = try #require(q.reserve(meeting: meeting, now: now+offset))
            q.finish(id, failure: "timeout", now: now+offset)
            #expect(q.state.until == now+offset+delay)
        }
        let id = try #require(q.reserve(meeting: meeting, now: now+2100))
        q.finish(id, failure: "captcha_required", now: now+2100)
        let restored = DoubaoBudget(file: file)
        #expect(restored.blocked(meeting: meeting, research: nil, now: now+86400) == "login")
        restored.resumeAfterLogin()
        #expect(restored.blocked(meeting: meeting, research: nil, now: now+86400) == nil)
    }

    @Test func eligibility() {
        var row = Store.Candidate(topic: "星河", kind: "公司", importance: 3, original: "星河",
                                  alternateSpelling: "星禾", nameClues: ["视频生成"])
        #expect(Store.eligibleForDoubao(row))
        row.importance = 2
        #expect(!Store.eligibleForDoubao(row))
        row.importance = 3
        row.alternateSpelling = nil
        #expect(!Store.eligibleForDoubao(row))
        row.topic = "李总"
        #expect(!Store.keepOnRestore(row))
        row.edited = true
        #expect(Store.keepOnRestore(row))
        row.edited = false
        row.confirmed = true
        #expect(Store.keepOnRestore(row))
        for brand in ["小米", "小鹏", "小马", "老干妈", "哥伦比亚"] {
            #expect(!ResearchAddress.skip(topic: brand, kind: "公司"))
        }
    }

    @Test func mentionFilterAndManualEntry() throws {
        let subs = SubtitleStore()
        let store = Store(subtitles: subs)
        subs.beginMeeting()
        subs.send(.changeSource(.microphone))
        let text = "张总和王哥提到小米和雷军。"
        subs.send(.commit(generation: subs.state.generation, segmentID: "address", text: text))
        let row = try #require(subs.state.committedSubtitles.last)
        let request = TranslationRequest(identity: row.identity, sourceOriginalVersion: row.originalVersion,
            targetLanguage: .english, requestVersion: 0, sourceText: text, recentContext: [])
        subs.researchHints.send((request, ["张总","王哥","小米","雷军"].map {
            .init(mention: $0, topic: $0, kind: $0 == "小米" ? "公司" : "人物", clues: [])
        }))
        #expect(Set(store.visibleCandidates.map(\.topic)) == ["小米","雷军"])
        #expect(store.filteredAddresses == 2)
        #expect(store.add(topic: "张总", kind: "人物") != nil)
        #expect(store.visibleCandidates.contains { $0.topic == "张总" && !$0.nameCheckPending })
        #expect(subs.state.committedSubtitles.last?.originalText == text)
    }

    #if DEBUG
    @Test func piAndBatchShareLedger() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let q = DoubaoBudget(file: file)
        let subs = SubtitleStore()
        let card = MeetingAgentStore.Card(id: UUID(), title: "研究", candidateID: nil, status: "running", tools: [.doubao])
        let store = MeetingAgentStore(replaying: card, meeting: meeting, subtitles: subs, budget: q)
        func call(_ name: String, _ args: [String: String]) async -> MeetingPiTransport.Reply {
            let event = MeetingPiTransport.Event(kind: "call", id: "test", name: name, status: nil,
                text: nil, sessionFile: nil, parameters: args.mapValues { .text($0) },
                bridgeSentAtMs: nil, batchMs: nil, characters: nil)
            return await store.handleTool(event, id: card.id, meeting: meeting)
        }
        let ticket = await call("doubao_reserve", [:])
        let key = try #require(ticket.value)
        let reply = await call("doubao_finish", ["ticket":key, "failure":"rate_limited", "retry":"4800"])
        #expect(reply.error == nil)
        #expect(q.state.stopped.contains(meeting))
        #expect(q.state.until.timeIntervalSinceNow > 4700)
        #expect(q.reserve(meeting: meeting) == nil)
        let denied = await call("doubao_reserve", [:])
        #expect(denied.error != nil && q.state.calls.count == 1)
    }
    #endif

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETING_NAME_REPLAY"] != nil))
    func offlineArchive() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MEETING_NAME_REPLAY"]))
        let data = try Data(contentsOf: directory.appending(path: "research-candidates.json"))
        let rows = try JSONDecoder().decode([Store.Candidate].self, from: data)
        let filtered = rows.filter { !Store.keepOnRestore($0) }
        let short = rows.filter { $0.topic.wholeMatch(of: /[一-龥A-Za-z]{1,2}[总哥]/) != nil }
        #expect(short.count == 20)
        #expect(short.allSatisfy { !Store.keepOnRestore($0) && !Store.eligibleForDoubao($0) })
        let copy = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        let subs = SubtitleStore()
        subs.beginMeeting(saveLocally: true, archiveRoot: copy)
        let archive = try #require(subs.meetingArchive)
        await archive.settle()
        subs.recognitionUnderPressure = true
        try data.write(to: archive.directory.appending(path: "research-candidates.json"))
        let store = Store(subtitles: subs)
        await store.restoreCandidates(in: archive.directory)
        let ids = Set(short.map(\.id))
        #expect(!store.visibleCandidates.contains { ids.contains($0.id) })
        #expect(!store.candidates.contains { ids.contains($0.id) && $0.nameCheckPending })
        let ignored = Set(short.filter(\.dismissed).map(\.id))
        #expect(ignored.isSubset(of: Set(store.candidates.filter(\.dismissed).map(\.id))))
        let confirmed = Set(rows.filter(\.confirmed).map(\.id))
        #expect(confirmed.isSubset(of: Set(store.candidates.filter(\.confirmed).map(\.id))))
        print("RESTORE short=\(ids.count) ignored=\(ignored.count) removed=\(store.filteredAddresses) confirmed=\(confirmed.count)")
        await store.settleForExit()
        await subs.settleForExit()
        await archive.settle()
        let log = try String(contentsOf: directory.appending(path: "events.jsonl"), encoding: .utf8)
        let formatter = ISO8601DateFormatter()
        var attempts = 0, sent = 0, items = 0
        for line in log.split(separator: "\n") {
            let record = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            guard record?["type"] as? String == "nameBatch", let row = record?["payload"] as? [String: Any] else { continue }
            let time = try #require(formatter.date(from: record?["time"] as? String ?? ""))
            let count = try #require(Int(row["items"] as? String ?? ""))
            let failure = try #require(row["failure"] as? String)
            attempts += 1
            items += count
            let q = DoubaoBudget(file: file)
            guard let id = q.reserve(meeting: meeting, items: count, now: time) else { continue }
            sent += 1
            q.finish(id, failure: failure, now: time)
        }
        print("OFFLINE rows=\(rows.count) removed=\(filtered.count) eligible=\(rows.filter(Store.eligibleForDoubao).count) old=\(attempts) items=\(items) allowed=\(sent)")
        #expect(attempts == 39 && items == 159 && sent == 1)
    }
}
