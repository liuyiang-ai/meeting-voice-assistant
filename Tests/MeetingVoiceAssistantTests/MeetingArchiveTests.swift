import Foundation
import MeetingCapture
import Testing
@testable import MeetingVoiceAssistant

struct MeetingArchiveTests {
    @Test
    func switchingToMicrophoneKeepsWaveTracksAligned() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(id: UUID(), root: root) { Issue.record(Comment(rawValue: $0)) }
        archive.append([0.3], dualTracks: .init(systemAudio: [0.2], microphone: [0.1]))
        archive.source(generation: 2, name: "microphone")
        archive.append([0.4, 0.5])
        archive.append([0.7], dualTracks: .init(systemAudio: [0.6], microphone: [0.1]))
        archive.append([0.8])
        archive.finish()
        await archive.settle()

        let expected: [(String, [Float])] = [
            ("audio.wav", [0.3, 0.4, 0.5, 0.7, 0.8]),
            ("microphone.wav", [0.1, 0.4, 0.5, 0.1, 0.8]),
            ("system.wav", [0.2, 0, 0, 0.6, 0])
        ]
        for (filename, samples) in expected {
            let data = try Data(contentsOf: archive.directory.appending(path: filename))
            #expect(data.count == 64)
            #expect(Array(data[40..<44]) == [20, 0, 0, 0])
            #expect(data.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } == samples)
        }
    }

    @Test
    func researchSnapshotsKeepArrayFormatAcrossUpdatesAndMeetingChanges() throws {
        let encoder = MeetingAgentStore.CardSnapshotEncoder()
        let firstMeeting = URL(fileURLWithPath: "/first")
        let secondMeeting = URL(fileURLWithPath: "/second")
        typealias Card = MeetingAgentStore.Card
        let reports = (0..<10).map { index in
            Card(id: UUID(), title: "Report \(index)", candidateID: nil, status: "completed",
                 messages: [.init(text: String(repeating: "findings\n", count: 500), user: false)], tools: [])
        }
        let original = try encoder.encode(reports, workspace: firstMeeting)
        #expect(try JSONDecoder().decode([Card].self, from: original) == reports)
        var changed = reports
        changed[0].messages.append(.init(text: "新研究结果", user: false))
        let updated = try encoder.encode(changed, workspace: firstMeeting)
        #expect(try JSONDecoder().decode([Card].self, from: updated) == changed)
        let nextMeeting = try encoder.encode([], workspace: secondMeeting)
        #expect(try JSONDecoder().decode([Card].self, from: nextMeeting).isEmpty)
    }

    @Test
    func obsidianArchiveKeepsCalendarIdentityAndOlderSubtitles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appending(path: "vault")
        try FileManager.default.createDirectory(at: vault.appending(path: ".obsidian"), withIntermediateDirectories: true)
        let id = UUID()
        let archive = MeetingArchive(id: id, root: root, ownership: .journal) { Issue.record(Comment(rawValue: $0)) }
        archive.calendar(.init(title: "Weekly example", start: "2026-12-07T14:00:00", end: "2026-12-07T15:00:00",
                               calendar: "Work", calendarID: "work-calendar", eventID: "event-123",
                               eventKey: "google:work-calendar/event-123", source: "google-calendar-json"))
        archive.record("userTerm", ["before": "托肯", "after": "token"])
        struct SavedReport: Encodable, Sendable {
            let topic = "Report topic"
            let result = ["summary": "Evidence text"]
        }
        archive.record("publicResearch", SavedReport())
        for i in 0..<105 {
            archive.record("subtitle", ["generation": "1", "segmentID": "row-\(i)", "text": "example caption \(i)!",
                                        "translation": "译文", "translationLanguage": "mandarinChinese"])
        }
        archive.finish()
        archive.setGeneratedTitle("从字幕选出的讨论主题")
        await archive.settle()
        let header = try #require(MeetingArchive.readHeader(in: archive.directory))
        #expect(header.title == "从字幕选出的讨论主题")
        #expect(header.calendarMatch?.title == "Weekly example")
        let agentDirectory = archive.directory.appending(path: "agent")
        try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
        let correctedResearch = """
            [{"title":"正确对象","status":"completed","firstCurrentReportIndex":2,"messages":[
              {"text":"调查原对象","user":true},{"text":"已取代的研究分支","user":false},
              {"text":"经核实的有效结论","user":false}]}]
            """
        try Data(correctedResearch.utf8).write(to: agentDirectory.appending(path: "tasks.json"))
        let note = try MeetingNoteExport.export(directory: archive.directory, header: header, vault: vault)
        let text = try String(contentsOf: note, encoding: .utf8)
        #expect(text.contains("calendar_event_id: \"event-123\""))
        #expect(text.contains("calendar_event_key: \"google:work-calendar\\/event-123\"") ||
                text.contains("calendar_event_key: \"google:work-calendar/event-123\""))
        #expect(text.contains("example caption 0!") && text.contains("example caption 104!"))
        #expect(text.contains("Evidence text"))
        #expect(text.contains("经核实的有效结论"))
        #expect(!text.contains("已取代的研究分支"))
        #expect(text.range(of: "## 研究结果")!.lowerBound < text.range(of: "## 字幕")!.lowerBound)
        try (text + "\n人工补充").write(to: note, atomically: true, encoding: .utf8)
        let updated = try MeetingNoteExport.export(directory: archive.directory, header: header, vault: vault)
        #expect(updated.resolvingSymlinksInPath().path == note.resolvingSymlinksInPath().path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: note.deletingLastPathComponent().path).count == 1)
        #expect(text.contains("译文") && text.contains("托肯 → token"))
        #expect(try String(contentsOf: note, encoding: .utf8).hasSuffix("人工补充"))
    }

    @Test
    func lifecycleUsesOriginalStartAndExplicitReminderDeferral() throws {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        var lifecycle = MeetingLifecycle(started: started, now: started)
        let threshold = started.addingTimeInterval(10_800)
        #expect(lifecycle.interruptionDeadline == threshold)
        #expect(lifecycle.deadline == threshold.addingTimeInterval(1_800))
        lifecycle.deferReminder(at: threshold)
        #expect(lifecycle.reminderAt == threshold.addingTimeInterval(3_600))
        #expect(lifecycle.workerDeadline(at: threshold) == threshold.addingTimeInterval(5_400))
        #expect(lifecycle.workerDeadline(at: threshold.addingTimeInterval(46)) == threshold)
        let restored = try JSONDecoder().decode(MeetingLifecycle.self, from: JSONEncoder().encode(lifecycle))
        #expect(restored.reminderAt == lifecycle.reminderAt)
    }

    @Test
    func independentAudioDiagnosticsHaveTheirOwnFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let journal = MeetingArchive(id: id, root: root, ownership: .journal) { Issue.record(Comment(rawValue: $0)) }
        journal.record("subtitle", ["text": "old"])
        await journal.settle()
        let audio = MeetingArchive(id: id, root: root, ownership: .audio) { Issue.record(Comment(rawValue: $0)) }
        audio.record("audio.mixer", ["microphonePaddedSamples": 80])
        audio.append([0.25])
        audio.finish()
        await audio.settle()

        let diagnostics = try String(contentsOf: audio.directory.appending(path: "audio-diagnostics.jsonl"), encoding: .utf8)
        let mainJournal = try String(contentsOf: journal.directory.appending(path: "events.jsonl"), encoding: .utf8)
        #expect(diagnostics.contains("microphonePaddedSamples"))
        #expect(diagnostics.contains("maxWriteAndIndexUs"))
        #expect(mainJournal.contains("subtitle"))
        #expect(!mainJournal.contains("audio.mixer"))
    }

    @Test
    func independentRecorderAppendsWhileJournalReopensWithoutLosingHistory() async throws {
        #expect(!MeetingRecordingWorker.shouldFlushAudioBatch(afterSampleCount: 1_199))
        #expect(MeetingRecordingWorker.shouldFlushAudioBatch(afterSampleCount: 1_200))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        var journal: MeetingArchive? = MeetingArchive(id: id, root: root, ownership: .journal) {
            Issue.record(Comment(rawValue: $0))
        }
        let directory = try #require(journal?.directory)
        journal?.record("subtitle", ["generation": "4", "segmentID": "a", "revision": "2", "text": "保留字幕"])
        await journal?.settle()
        let audio = MeetingArchive(id: id, root: root, ownership: .audio) {
            Issue.record(Comment(rawValue: $0))
        }
        audio.append([0.25])
        await audio.settle()
        journal = nil
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let header = try decoder.decode(MeetingArchive.Header.self, from: Data(contentsOf: directory.appending(path: "meeting.json")))
        let reopened = MeetingArchive(id: id, root: root, ownership: .resumedJournal(header)) {
            Issue.record(Comment(rawValue: $0))
        }
        reopened.record("subtitle", ["generation": "5", "segmentID": "b", "text": "新字幕"])
        audio.append([0.5])
        audio.finish()
        await audio.settle()
        await reopened.settle()
        #expect(MeetingArchive.recentSubtitles(in: directory).map(\.originalText) == ["保留字幕", "新字幕"])
        let tail = MeetingArchive(id: id, root: root, ownership: .audio) { Issue.record(Comment(rawValue: $0)) }
        tail.append([0.75])
        tail.finish()
        await tail.settle()
        let bytes = try Data(contentsOf: directory.appending(path: "audio.wav"))
        #expect(bytes.count == 56)
        #expect(Array(bytes[40..<44]) == [12, 0, 0, 0])
    }

    @Test
    func termCorrectionUpdatesOlderArchiveAndUndoRestoresItsTranslation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MeetingArchive(id: UUID(), root: root) { Issue.record(Comment(rawValue: $0)) }
        archive.record("subtitle", ["generation": "1", "segmentID": "old", "text": "请确认晨星",
                                    "revision": "1", "translation": "Confirm Morning Star"])
        archive.record("subtitle", ["generation": "1", "segmentID": "visible", "text": "晨星", "revision": "1"])
        let id = UUID()
        let changed = await archive.reviseArchivedTerm(id: id, before: "晨星", after: "辰星", excluding: ["1:visible"])
        #expect(changed == 1)
        archive.undoArchivedTerm(id: id)
        await archive.settle()
        let records = try String(contentsOf: archive.directory.appending(path: "events.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        let payloads = records.compactMap { $0["payload"] as? [String: String] }
        #expect(payloads.last?["revision"] == "3")
        #expect(payloads.last?["translation"] == "Confirm Morning Star")
        #expect(payloads.filter { $0["segmentID"] == "visible" }.count == 1)
    }

    @Test
    func writesAudioAndLateResultsWithCalendarAndManualTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let archive = MeetingArchive(id: UUID(), start: start, root: root) { Issue.record(Comment(rawValue: $0)) }
        archive.source(generation: 1, name: "microphone")
        archive.append([0.5, -0.5])
        archive.record("subtitle", ["text": "第一段"])
        archive.rename("自订标题")
        archive.calendar(.init(title: "日历标题", start: "10:00", end: "10:30"))
        archive.finish(at: start.addingTimeInterval(30))
        archive.setGeneratedTitle("异步回填的字幕标题")
        archive.record("publicResearch", ["summary": "会后返回"])
        await archive.settle()

        let data = try Data(contentsOf: archive.directory.appending(path: "audio.wav"))
        #expect(data.count == 52)
        #expect(Array(data[40..<44]) == [8, 0, 0, 0])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let metadata = try decoder.decode(MeetingArchive.Header.self, from: Data(contentsOf: archive.directory.appending(path: "meeting.json")))
        #expect(metadata.title == "自订标题")
        #expect(metadata.calendarMatch?.title == "日历标题")
        #expect(metadata.endedAt == start.addingTimeInterval(30))
        let journal = try String(contentsOf: archive.directory.appending(path: "events.jsonl"), encoding: .utf8)
        #expect(journal.split(separator: "\n").count == 3)
        #expect(journal.contains("会后返回"))
    }

    @Test
    func recoversSamplesWrittenBeforeAnInterruptedMeetingClosed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var archive: MeetingArchive? = MeetingArchive(id: UUID(), start: Date(timeIntervalSince1970: 100), root: root) {
            Issue.record(Comment(rawValue: $0))
        }
        let path = try #require(archive?.directory).appending(path: "audio.wav")
        archive?.append([0.25, 0.5, 0.75])
        await archive?.settle()
        MeetingArchive.recoverInterrupted(in: root, before: Date(timeIntervalSince1970: 200))
        let activeData = try Data(contentsOf: path)
        #expect(Array(activeData[40..<44]) == [0, 0, 0, 0])
        archive = nil
        MeetingArchive.recoverInterrupted(in: root, before: Date(timeIntervalSince1970: 200))
        let data = try Data(contentsOf: path)
        #expect(data.count == 56)
        #expect(Array(data[40..<44]) == [12, 0, 0, 0])
    }
}
