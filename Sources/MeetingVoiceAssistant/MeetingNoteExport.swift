import CryptoKit
import Foundation

enum MeetingNoteExport {
    private struct ReportCard: Decodable {
        struct Message: Decodable { let text: String; let user: Bool }
        let title: String
        let status: String
        let messages: [Message]
        let firstCurrentReportIndex: Int?
        let meetingUpdates: [String]?
    }
    private static let queue = DispatchQueue(label: "meeting.obsidian.export", qos: .utility)
    private static let marker = "\n<!-- meeting-assistant-generated-sha256: "
    private static let vault = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Mobile Documents/iCloud~md~obsidian/Documents/Obsidian Vault", directoryHint: .isDirectory)
    static let folder = vault.appending(path: "20 meeting assistant", directoryHint: .isDirectory)

    static func savedNote(for directory: URL) -> URL? {
        guard let data = try? Data(contentsOf: directory.appending(path: "obsidian-export.json")),
              let receipt = try? JSONDecoder().decode([String: String].self, from: data),
              receipt["state"] == "saved", let filename = receipt["details"],
              filename.hasSuffix(" [\(directory.lastPathComponent)].md"), !filename.contains("/") else { return nil }
        let note = folder.appending(path: filename)
        return FileManager.default.fileExists(atPath: note.path) ? note : nil
    }

    static func enqueue(directory: URL) {
        guard directory.deletingLastPathComponent().standardizedFileURL.path == MeetingArchive.root.standardizedFileURL.path,
              UUID(uuidString: directory.lastPathComponent) != nil else { return }
        queue.async {
            guard let header = MeetingArchive.readHeader(in: directory),
                  header.endedAt != nil, header.endReason != nil else { return }
            do {
                let url = try export(directory: directory, header: header, vault: vault)
                status("saved", details: url.lastPathComponent, directory: directory)
            } catch {
                status("pending", details: error.localizedDescription, directory: directory)
            }
        }
    }

    static func resumePending(root: URL = MeetingArchive.root) {
        queue.async {
            let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for directory in directories {
                let state = directory.appending(path: "obsidian-export.json")
                let saved = (try? Data(contentsOf: state)).flatMap {
                    (try? JSONDecoder().decode([String: String].self, from: $0))?["state"]
                }
                if saved != "saved", MeetingArchive.readHeader(in: directory)?.endReason != nil {
                    enqueue(directory: directory)
                }
            }
        }
    }

    static func export(directory: URL, header: MeetingArchive.Header, vault: URL) throws -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: vault.appending(path: ".obsidian").path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let folder = vault.appending(path: "20 meeting assistant", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        guard folder.resolvingSymlinksInPath().path == vault.resolvingSymlinksInPath().appending(path: folder.lastPathComponent).path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let suffix = " [\(header.id.uuidString)].md"
        let existing = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(suffix) }
        guard existing.count <= 1 else { throw CocoaError(.fileWriteFileExists) }
        let dates = ISO8601DateFormatter()
        let title = String(header.title.map { $0 == "/" || $0 == ":" || $0.isNewline ? "-" : $0 }.prefix(64))
        let stamp = dates.string(from: header.startedAt).replacingOccurrences(of: ":", with: "-")
        let note = existing.first ?? folder.appending(path: stamp + " " + title + suffix)
        var userText = ""
        if !existing.isEmpty {
            guard note.resolvingSymlinksInPath().deletingLastPathComponent().path == folder.resolvingSymlinksInPath().path else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            let previous = try String(contentsOf: note, encoding: .utf8)
            guard let start = previous.range(of: marker, options: .backwards),
                  let end = previous.range(of: " -->", range: start.upperBound..<previous.endIndex),
                  digest(String(previous[..<start.lowerBound])) == previous[start.upperBound..<end.lowerBound] else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey: "笔记的自动生成正文已有人工改动。"])
            }
            userText = String(previous[end.upperBound...])
        }
        let generated = try contents(directory: directory, header: header, dates: dates)
        try (generated + marker + digest(generated) + " -->" + (existing.isEmpty ? "\n" : userText))
            .write(to: note, atomically: true, encoding: .utf8)
        return note
    }

    private static func contents(directory: URL, header: MeetingArchive.Header, dates: ISO8601DateFormatter) throws -> String {
        let match = header.calendarMatch
        let fields: [(String, String?)] = [
            ("type", "meeting-notes"), ("source", "meeting-voice-assistant"),
            ("meeting_id", header.id.uuidString), ("title", header.title),
            ("started_at", dates.string(from: header.startedAt)), ("ended_at", header.endedAt.map(dates.string)),
            ("timezone", header.timeZone), ("end_reason", header.endReason),
            ("calendar_match_status", match?.eventKey != nil ? "matched" : match == nil ? "unmatched" : "matched_missing_id"),
            ("calendar_event_key", match?.eventKey), ("calendar_event_id", match?.eventID),
            ("calendar_id", match?.calendarID), ("calendar_name", match?.calendar),
            ("calendar_source", match?.source), ("calendar_event_title", match?.title),
            ("calendar_event_start", match?.start), ("calendar_event_end", match?.end)
        ]
        let attributes = try fields.compactMap { key, value -> String? in
            guard let value else { return nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            return key + ": " + String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let journal = try Data(contentsOf: directory.appending(path: "events.jsonl"))
        var terms: [String] = []
        var olderReports: [String] = []
        var recovered: [Int: String] = [:]
        for line in journal.split(separator: 10) {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = event["type"] as? String, let payload = event["payload"] as? [String: Any] else { continue }
            if ["userTerm", "userTermUndo", "userTermSingle"].contains(type), let before = payload["before"] as? String {
                let after = payload["after"] as? String ?? payload["restored"] as? String ?? ""
                let action = type == "userTermUndo" ? "撤销" : type == "userTermSingle" ? "仅更正选区" : "本场更正"
                terms.append("- \(event["time"] as? String ?? "") · \(action) · \(before) → \(after)")
            }
            if type == "qwenRecoveredText", let offset = payload["start"] as? Int, let text = payload["text"] as? String {
                recovered[offset] = text
            }
            if type == "publicResearch", let report = payload["result"] as? [String: Any],
               let text = report["summary"] as? String {
                let links = (report["sources"] as? [[String: String]] ?? []).compactMap { $0["url"] }.joined(separator: "\n")
                olderReports.append("### \(payload["topic"] as? String ?? "研究")\n\n\(text)\n\n\(links)")
            }
            if type == "localResearch", let matches = payload["result"] as? [[String: Any]], !matches.isEmpty {
                let entries = matches.map { match in
                    let title = match["title"] as? String ?? match["file"] as? String ?? "本地资料"
                    let excerpt = match["excerpt"] as? String ?? ""
                    return "- \(title)\(excerpt.isEmpty ? "" : "\n  \(excerpt)")"
                }.joined(separator: "\n")
                olderReports.append("### \(payload["topic"] as? String ?? "研究") · 本地资料\n\n\(entries)")
            }
        }
        let tasks = directory.appending(path: "agent/tasks.json")
        let cards = try FileManager.default.fileExists(atPath: tasks.path)
            ? JSONDecoder().decode([ReportCard].self, from: Data(contentsOf: tasks)) : []
        let reports = cards.map { card in
            let text = card.messages.dropFirst(max(0, card.firstCurrentReportIndex ?? 0))
                .filter { !$0.user }.map(\.text).joined(separator: "\n\n")
            let updates = card.meetingUpdates ?? []
            let followup = updates.isEmpty ? "" :
                "\n\n#### 会中新增线索（待核对）\n\n" + updates.map { "- \($0)" }.joined(separator: "\n")
            return "### \(card.title)\n\n状态 · \(card.status)\n\n\(text)\(followup)"
        } + olderReports
        let captions = MeetingArchive.recentSubtitles(in: directory, complete: true).map { row in
            let seconds = max(0, Int(row.timing?.elapsedSeconds ?? 0))
            let timestamp = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            let label = row.speaker.map { " · " + $0 } ?? ""
            return "**\(timestamp)\(label)** \(row.originalText)" + (row.translation.map { "\n\n" + $0.text } ?? "")
        }
        let frontmatter = "---\n" + attributes.joined(separator: "\n") + "\n---"
        let research = reports.isEmpty ? "暂无研究结果。" : reports.joined(separator: "\n\n")
        let corrections = terms.isEmpty ? "暂无术语纠正。" : terms.joined(separator: "\n")
        var transcript = captions.joined(separator: "\n\n")
        if !recovered.isEmpty {
            transcript += "\n\n## 会后补转写（录音时间）\n\n" + recovered.keys.sorted().map { offset in
                let t = offset / 16_000
                return String(format: "**%02d:%02d:%02d** ", t / 3600, t / 60 % 60, t % 60) + (recovered[offset] ?? "")
            }.joined(separator: "\n\n")
        }
        return "\(frontmatter)\n\n## 研究结果\n\n\(research)\n\n## 术语纠正\n\n\(corrections)\n\n## 字幕\n\n\(transcript)"
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func status(_ state: String, details: String, directory: URL) {
        guard let data = try? JSONEncoder().encode(["state": state, "details": details]) else { return }
        try? data.write(to: directory.appending(path: "obsidian-export.json"), options: .atomic)
    }
}
