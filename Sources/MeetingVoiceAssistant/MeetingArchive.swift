import Darwin
import Foundation
import MeetingCapture
import MeetingCore

final class MeetingArchive: @unchecked Sendable {
    enum Ownership: Sendable { case all, journal, resumedJournal(Header), audio }
    struct Header: Codable, Sendable {
        var id: UUID
        var title: String
        var startedAt: Date
        var startedHostTime: Double?
        var endedAt: Date?
        var recoveredAt: Date?
        var timeZone: String
        var calendarMatch: CalendarMatch?
        var endReason: String?
        var manuallyNamed: Bool?

        var preservesUserTitle: Bool {
            manuallyNamed ?? (title != "会议 \(startedAt.formatted(date: .numeric, time: .shortened))")
        }
    }

    struct CalendarMatch: Codable, Sendable {
        let title: String
        let start: String
        let end: String
        var calendar: String?
        var calendarID: String?
        var eventID: String?
        var eventKey: String?
        var source: String?

        private enum CodingKeys: String, CodingKey {
            case title, start, end, calendar, source
            case calendarID = "calendar_id", eventID = "event_id", eventKey = "event_key"
        }
    }

    private struct Event<Payload: Encodable>: Encodable {
        let type: String
        let time: Date
        let payload: Payload
    }

    private struct SubtitleJournalRow: Decodable {
        let type: String
        let payload: [String: String]

        var key: String? {
            guard type == "subtitle", let generation = payload["generation"], let segment = payload["segmentID"] else { return nil }
            return generation + ":" + segment
        }
    }

    private let queue = DispatchQueue(label: "meeting.archive", qos: .utility)
    let directory: URL
    private var header: Header
    private var audio: FileHandle?
    private var journal: FileHandle?
    private var audioDiagnostics: FileHandle?
    private var audioWriteCount = 0
    private var audioMaxQueueNs: UInt64 = 0
    private var audioMaxWriteNs: UInt64 = 0
    private var tracksWithPendingSilence = Set<DualAudioLane>()
    private var audioLastMeasurement: UInt64?
    private var writerLock: FileHandle?
    private var tracks: [DualAudioLane: FileHandle] = [:]
    private var sourceName: String?
    private var bytesWritten: UInt32 = 0
    private var bytesStamped: UInt32 = 0
    private let audioClock = RecognitionAudioClock()
    private let reportError: @Sendable (String) -> Void
    private let ownership: Ownership
    private var failed = false
    private var titleOverridden = false

    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "MeetingVoiceAssistant/Meetings", directoryHint: .isDirectory)

    init(id: UUID, start: Date = Date(), startedHostTime: Double? = nil, root: URL = root, ownership: Ownership = .all,
         reportError: @escaping @Sendable (String) -> Void) {
        directory = root.appending(path: id.uuidString, directoryHint: .isDirectory)
        header = Header(id: id, title: "会议 \(start.formatted(date: .numeric, time: .shortened))",
                        startedAt: start, startedHostTime: startedHostTime,
                        timeZone: TimeZone.current.identifier)
        self.reportError = reportError
        self.ownership = ownership
        if case let .resumedJournal(original) = ownership {
            header = original
            titleOverridden = original.preservesUserTitle
        }
        submit {
            let manager = FileManager.default
            try manager.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let audioURL = self.directory.appending(path: "audio.wav")
            let eventsURL = self.directory.appending(path: "events.jsonl")
            if case .resumedJournal = ownership {
                guard let lock = try Self.lockWriter(in: self.directory, name: ".journal-lock") else { throw CocoaError(.fileWriteNoPermission) }
                self.writerLock = lock
                self.journal = try FileHandle(forWritingTo: eventsURL)
                try self.journal?.seekToEnd()
                return
            }
            if case .journal = ownership {
                guard let lock = try Self.lockWriter(in: self.directory, name: ".journal-lock") else { throw CocoaError(.fileWriteNoPermission) }
                self.writerLock = lock
                guard !manager.fileExists(atPath: eventsURL.path),
                      manager.createFile(atPath: eventsURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { throw CocoaError(.fileWriteFileExists) }
                self.journal = try FileHandle(forWritingTo: eventsURL)
                try self.writeHeader()
                return
            }
            guard let lock = try Self.lockWriter(in: self.directory) else { throw CocoaError(.fileWriteNoPermission) }
            self.writerLock = lock
            if case .audio = ownership {
                let diagnostics = self.directory.appending(path: "audio-diagnostics.jsonl")
                if !manager.fileExists(atPath: diagnostics.path) {
                    _ = manager.createFile(atPath: diagnostics.path, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                if let handle = try? FileHandle(forWritingTo: diagnostics), (try? handle.seekToEnd()) != nil {
                    self.audioDiagnostics = handle
                }
                if !manager.fileExists(atPath: audioURL.path) {
                    guard manager.createFile(atPath: audioURL.path, contents: Self.waveHeader(bytes: 0),
                                             attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
                }
                try Self.repairAudio(audioURL)
                let handle = try FileHandle(forUpdating: audioURL)
                let size = try handle.seekToEnd()
                guard size >= 44, size - 44 <= UInt32.max - 36 else { throw CocoaError(.fileReadCorruptFile) }
                self.audio = handle
                self.bytesWritten = UInt32(size - 44)
                self.bytesStamped = self.bytesWritten
                for lane in DualAudioLane.allCases {
                    let url = self.directory.appending(path: Self.trackFilename(lane))
                    if manager.fileExists(atPath: url.path) {
                        let track = try FileHandle(forUpdating: url)
                        try track.truncate(atOffset: size)
                        try track.seek(toOffset: size)
                        self.tracks[lane] = track
                    }
                }
                try self.stampAudio()
                return
            }
            guard !manager.fileExists(atPath: audioURL.path), !manager.fileExists(atPath: eventsURL.path) else {
                throw CocoaError(.fileWriteFileExists)
            }
            try self.writeHeader()
            guard manager.createFile(atPath: audioURL.path, contents: Self.waveHeader(bytes: 0),
                                     attributes: [.posixPermissions: 0o600]),
                  manager.createFile(atPath: eventsURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
            self.audio = try FileHandle(forWritingTo: audioURL)
            self.journal = try FileHandle(forWritingTo: eventsURL)
            try self.audio?.seekToEnd()
        }
    }

    func append(_ samples: [Float], dualTracks: DualAudioTracks? = nil, hostTimestamp: TimeInterval? = nil,
                committed: (@Sendable (Int) throws -> Void)? = nil) {
        guard !samples.isEmpty else { return }
        audioClock.record(sampleCount: samples.count, hostTimestamp: hostTimestamp)
        let enqueuedAt = DispatchTime.now().uptimeNanoseconds
        submit {
            guard let audio = self.audio else { return }
            let started = DispatchTime.now().uptimeNanoseconds
            let bytes = samples.count * MemoryLayout<Float>.size
            guard UInt64(self.bytesWritten) + UInt64(bytes) <= UInt64(UInt32.max) - 36 else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            if let dualTracks,
               dualTracks.systemAudio.count != samples.count || dualTracks.microphone.count != samples.count {
                throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
            if dualTracks != nil && self.tracks.isEmpty {
                for lane in DualAudioLane.allCases {
                    let url = self.directory.appending(path: Self.trackFilename(lane))
                    guard FileManager.default.createFile(atPath: url.path, contents: Self.waveHeader(bytes: 0),
                                                         attributes: [.posixPermissions: 0o600]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    let file = try FileHandle(forWritingTo: url)
                    try file.seek(toOffset: UInt64(self.bytesWritten) + 44)
                    self.tracks[lane] = file
                }
            }
            for (lane, file) in self.tracks {
                let channel: [Float]
                if let dualTracks {
                    channel = lane == .systemAudio ? dualTracks.systemAudio : dualTracks.microphone
                } else if self.sourceName == lane.rawValue {
                    channel = samples
                } else {
                    self.tracksWithPendingSilence.insert(lane)
                    continue
                }
                if self.tracksWithPendingSilence.remove(lane) != nil {
                    try file.seek(toOffset: UInt64(self.bytesWritten) + 44)
                }
                try channel.withUnsafeBytes { try file.write(contentsOf: Data($0)) }
            }
            try samples.withUnsafeBytes { try audio.write(contentsOf: Data($0)) }
            let offset = Int(self.bytesWritten / 4)
            self.bytesWritten += UInt32(bytes)
            if self.bytesWritten - self.bytesStamped >= 64_000 { try self.stampAudio() }
            try committed?(offset)
            if self.audioDiagnostics != nil {
                let ended = DispatchTime.now().uptimeNanoseconds
                self.audioWriteCount += 1
                self.audioMaxQueueNs = max(self.audioMaxQueueNs, started - enqueuedAt)
                self.audioMaxWriteNs = max(self.audioMaxWriteNs, ended - started)
                if self.audioLastMeasurement == nil { self.audioLastMeasurement = ended }
                if let last = self.audioLastMeasurement, ended - last >= 30_000_000_000 {
                    self.writeAudioTimings()
                    self.audioLastMeasurement = ended
                }
            }
        }
    }

    func recordedSample(at hostTime: TimeInterval) -> Int? {
        audioClock.recordedSample(at: hostTime)
    }

    func observeRecordingFrame(offset: Int, count: Int, time: Double?) {
        audioClock.record(sampleCount: count, hostTimestamp: time, archiveOffset: offset)
    }

    func reviseArchivedTerm(id: UUID, before: String, after: String, excluding: Set<String>) async -> Int? {
        await reviseArchivedTerms(id: id, spellings: [before], after: after, excluding: excluding)
    }

    func reviseArchivedTerms(id: UUID, spellings: [String], after: String, excluding: Set<String>) async -> Int? {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    let count = try self.reviseArchivedSubtitles { key, current, _ in
                        guard !excluding.contains(key), let text = current["text"] else { return nil }
                        let replacement = SubtitleStore.applyingSpellings(spellings, after: after, in: text)
                        guard replacement != text else { return nil }
                        var revised = current
                        revised["text"] = replacement
                        revised["translation"] = ""
                        revised["translationLanguage"] = ""
                        revised["termEditID"] = id.uuidString
                        return revised
                    }
                    continuation.resume(returning: count)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    func undoArchivedTerm(id: UUID) {
        submit {
            _ = try self.reviseArchivedSubtitles { _, current, previous in
                guard current["termEditID"] == id.uuidString else { return nil }
                return previous
            }
        }
    }

    private func reviseArchivedSubtitles(
        _ revision: (String, [String: String], [String: String]?) -> [String: String]?
    ) throws -> Int {
        guard let journal else { throw CocoaError(.fileWriteUnknown) }
        let decoder = JSONDecoder()
        let source = try String(contentsOf: directory.appending(path: "events.jsonl"), encoding: .utf8)
        var rows: [String: (current: [String: String], previous: [String: String]?)] = [:]
        for line in source.split(separator: "\n") {
            guard let row = try? decoder.decode(SubtitleJournalRow.self, from: Data(line.utf8)),
                  let key = row.key else { continue }
            rows[key] = (row.payload, rows[key]?.current)
        }
        var changes = Data()
        var count = 0
        for (key, row) in rows {
            guard var value = revision(key, row.current, row.previous) else { continue }
            value["revision"] = String((row.current["revision"].flatMap(UInt64.init) ?? 1) + 1)
            changes.append(try Self.encoder().encode(Event(type: "subtitle", time: Date(), payload: value)))
            changes.append(10)
            count += 1
        }
        if !changes.isEmpty { try journal.write(contentsOf: changes) }
        return count
    }

    private func writeAudioTimings() {
        guard audioWriteCount > 0 else { return }
        writeDiagnostic("audioWrite", [
            "batches": audioWriteCount, "maxQueueUs": Int(audioMaxQueueNs / 1_000),
            "maxWriteAndIndexUs": Int(audioMaxWriteNs / 1_000)
        ], at: Date())
        audioWriteCount = 0
        audioMaxQueueNs = 0
        audioMaxWriteNs = 0
    }

    private func writeDiagnostic<Payload: Encodable>(_ type: String, _ payload: Payload, at time: Date) {
        guard let file = audioDiagnostics,
              var line = try? Self.encoder().encode(Event(type: type, time: time, payload: payload)) else { return }
        line.append(10)
        try? file.write(contentsOf: line)
    }

    func record<Payload: Encodable & Sendable>(_ type: String, _ payload: Payload, at time: Date = Date()) {
        submit {
            if case .audio = self.ownership {
                self.writeDiagnostic(type, payload, at: time)
                return
            }
            var line = try Self.encoder().encode(Event(type: type, time: time, payload: payload))
            line.append(10)
            try self.journal?.write(contentsOf: line)
            if self.header.endedAt != nil, ["subtitle", "publicResearch", "localResearch", "userTerm", "userTermUndo", "userTermSingle"].contains(type) {
                MeetingNoteExport.enqueue(directory: self.directory)
            }
        }
    }

    func source(generation: UInt64, name: String) {
        submit {
            self.sourceName = name
            let url = self.directory.appending(path: "audio.wav")
            let audioLength = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 44
            let offset = max(Int(self.bytesWritten / 4), max(0, audioLength - 44) / 4)
            let data = try Self.encoder().encode(Event(
                type: "source", time: Date(),
                payload: ["generation": String(generation), "source": name,
                          "audioStartSample": String(offset)]
            ))
            try self.journal?.write(contentsOf: data + Data([10]))
        }
    }

    static func recentSubtitles(in directory: URL, complete: Bool = false, uncoveredOnly: Bool = false) -> [CommittedSubtitle] {
        var receipts = [SubtitleSegmentIdentity: UInt64]()
        guard let journal = try? FileHandle(forReadingFrom: directory.appending(path: "events.jsonl")) else { return [] }
        defer { try? journal.close() }
        guard let end = try? journal.seekToEnd() else { return [] }
        let start = !complete && end > 512_000 ? end - 512_000 : 0
        guard (try? journal.seek(toOffset: start)) != nil,
              let data = try? journal.read(upToCount: Int(end - start)) else { return [] }
        let decoder = JSONDecoder()
        var rows: [SubtitleSegmentIdentity: CommittedSubtitle] = [:]
        var order: [SubtitleSegmentIdentity] = []
        for line in data.split(separator: 10) {
            guard let event = try? decoder.decode(SubtitleJournalRow.self, from: Data(line)),
                  let generation = event.payload["generation"].flatMap(UInt64.init),
                  let segment = event.payload["segmentID"] else { continue }
            let identity = SubtitleSegmentIdentity(generation: generation, segmentID: segment)
            if uncoveredOnly && event.type == "discoveryReceipt" {
                receipts[identity] = event.payload["revision"].flatMap(UInt64.init)
                continue
            }
            if event.type == "liveSpeaker" {
                rows[identity]?.speaker = event.payload["speaker"]
                continue
            }
            guard event.type == "subtitle", let text = event.payload["text"] else { continue }
            let version = event.payload["revision"].flatMap(UInt64.init) ?? 1
            let timing = event.payload["elapsedSeconds"].flatMap(Double.init).map { seconds in
                let lower = event.payload["recordedSampleStart"].flatMap(Int.init)
                let upper = event.payload["recordedSampleEnd"].flatMap(Int.init)
                let samples: Range<Int>? = if let lower, let upper, lower >= 0, upper > lower { lower..<upper } else { nil }
                return SubtitleTiming(elapsedSeconds: seconds, isApproximate: event.payload["timingSource"] != "audio",
                                      recordedSamples: samples)
            }
            let translation = event.payload["translationLanguage"].flatMap(SubtitleLanguage.init(rawValue:)).flatMap { language in
                event.payload["translation"].map { SubtitleTranslation(text: $0, targetLanguage: language,
                                                                          sourceOriginalVersion: version, requestVersion: 0) }
            }
            if rows[identity] == nil { order.append(identity) }
            rows[identity] = CommittedSubtitle(identity: identity, originalText: text, originalVersion: version,
                                               translationBasisVersion: version, translation: translation,
                                               correctionState: .consumed, timing: timing,
                                               speaker: event.payload["speaker"] ?? rows[identity]?.speaker)
        }
        if uncoveredOnly { order.removeAll { receipts[$0] == rows[$0]?.originalVersion } }
        return (complete ? order : Array(order.suffix(SubtitleState.committedHistoryLimit))).compactMap { rows[$0] }
    }

    static func restoredTerms(in directory: URL) -> [(before: String, after: String)] {
        guard let data = try? Data(contentsOf: directory.appending(path: "events.jsonl")) else { return [] }
        let decoder = JSONDecoder()
        var rules: [(before: String, after: String)] = []
        for line in data.split(separator: 10) {
            guard let event = try? decoder.decode(SubtitleJournalRow.self, from: Data(line)),
                  event.type == "userTerm" || event.type == "userTermUndo",
                  let before = event.payload["before"] else { continue }
            rules.removeAll { $0.before == before }
            if let after = event.payload["after"] ?? event.payload["restored"], !after.isEmpty {
                rules.append((before, after))
            }
        }
        return rules
    }

    func calendar(_ match: CalendarMatch) {
        submit {
            self.header.calendarMatch = match
            try self.writeHeader()
            if self.header.endedAt != nil { MeetingNoteExport.enqueue(directory: self.directory) }
        }
    }

    func rename(_ title: String) {
        submit {
            self.header.title = title
            self.titleOverridden = true
            self.header.manuallyNamed = true
            try self.writeHeader()
            if self.header.endedAt != nil { MeetingNoteExport.enqueue(directory: self.directory) }
        }
    }

    func setGeneratedTitle(_ title: String) {
        submit {
            guard !self.titleOverridden else { return }
            self.header.title = title
            self.header.manuallyNamed = false
            try self.writeHeader()
            if self.header.endedAt != nil { MeetingNoteExport.enqueue(directory: self.directory) }
        }
    }

    func finish(at end: Date = Date(), reason: String = "manual") {
        submit {
            guard self.header.endedAt == nil else { return }
            self.header.endedAt = end
            self.header.endReason = reason
            self.writeAudioTimings()
            try? self.audioDiagnostics?.close()
            self.audioDiagnostics = nil
            try self.stampAudio()
            try self.audio?.close()
            self.audio = nil
            for track in self.tracks.values { try track.close() }
            self.tracks.removeAll()
            if case .audio = self.ownership {} else {
                try self.writeHeader()
                MeetingNoteExport.enqueue(directory: self.directory)
            }
            try self.journal?.synchronize()
            self.writerLock = nil
        }
    }

    static func readHeader(in directory: URL) -> Header? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: directory.appending(path: "meeting.json")) else { return nil }
        return try? decoder.decode(Header.self, from: data)
    }

    func settle() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    static func recoverInterrupted(in root: URL = root, before launch: Date, excluding id: UUID? = nil) {
        let manager = FileManager.default
        let cutoff = Date(timeIntervalSince1970: floor(launch.timeIntervalSince1970))
        guard let directories = try? manager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for directory in directories where UUID(uuidString: directory.lastPathComponent) != nil {
            if let id, directory.lastPathComponent == id.uuidString { continue }
            do {
                guard let lock = try lockWriter(in: directory) else { continue }
                defer { try? lock.close() }
                guard let journalLock = try lockWriter(in: directory, name: ".journal-lock") else { continue }
                defer { try? journalLock.close() }
                let manifest = directory.appending(path: "meeting.json")
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                var header = try decoder.decode(Header.self, from: Data(contentsOf: manifest))
                guard header.endedAt == nil, header.recoveredAt == nil, header.startedAt < cutoff else { continue }
                for name in ["audio.wav"] + DualAudioLane.allCases.map(trackFilename) {
                    let url = directory.appending(path: name)
                    guard manager.fileExists(atPath: url.path) else { continue }
                    try repairAudio(url)
                }
                header.recoveredAt = launch
                try encoder().encode(header).write(to: manifest, options: .atomic)
            } catch {
                continue
            }
        }
    }

    private static func lockWriter(in directory: URL, name: String = ".recording-lock") throws -> FileHandle? {
        let path = directory.appending(path: name).path
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let reason = errno
            close(descriptor)
            if reason == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func trackFilename(_ lane: DualAudioLane) -> String {
        lane == .systemAudio ? "system.wav" : "microphone.wav"
    }

    private static func repairAudio(_ url: URL) throws {
        let audio = try FileHandle(forUpdating: url)
        defer { try? audio.close() }
        let length = try audio.seekToEnd()
        guard length >= 44, length - 44 <= UInt64(UInt32.max) - 36 else { return }
        let count = UInt32((length - 44) / 4 * 4)
        try audio.truncate(atOffset: UInt64(count) + 44)
        try audio.seek(toOffset: 0)
        try audio.write(contentsOf: waveHeader(bytes: count))
        try audio.synchronize()
    }

    private func submit(_ body: @escaping @Sendable () throws -> Void) {
        queue.async {
            guard !self.failed else { return }
            do { try body() } catch {
                self.failed = true
                self.reportError("会议归档写入失败：\(error.localizedDescription)")
            }
        }
    }

    private func writeHeader() throws {
        try Self.encoder().encode(header).write(to: directory.appending(path: "meeting.json"), options: .atomic)
    }

    private func stampAudio() throws {
        guard let audio else { return }
        try audio.seek(toOffset: 0)
        try audio.write(contentsOf: Self.waveHeader(bytes: bytesWritten))
        try audio.seek(toOffset: UInt64(bytesWritten) + 44)
        bytesStamped = bytesWritten
        let end = UInt64(bytesWritten) + 44
        for (lane, track) in tracks {
            if tracksWithPendingSilence.contains(lane) {
                try track.truncate(atOffset: end)
            }
            try track.seek(toOffset: 0)
            try track.write(contentsOf: Self.waveHeader(bytes: bytesWritten))
            try track.seek(toOffset: end)
        }
        tracksWithPendingSilence.removeAll()
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func waveHeader(bytes: UInt32) -> Data {
        var data = Data()
        func label(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        label("RIFF")
        number(bytes + 36)
        label("WAVE")
        label("fmt ")
        number(UInt32(16))
        number(UInt16(3))
        number(UInt16(1))
        number(UInt32(16_000))
        number(UInt32(64_000))
        number(UInt16(4))
        number(UInt16(32))
        label("data")
        number(bytes)
        return data
    }
}

extension MeetingArchive {
    static func lookupCalendar(from start: Date, to end: Date) async -> CalendarMatch? {
        guard let script = Bundle.main.url(forResource: "meeting-calendar", withExtension: "py") else { return nil }
        return await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, String(start.timeIntervalSince1970), String(end.timeIntervalSince1970)]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let result = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return nil }
                return try JSONDecoder().decode(CalendarMatch?.self, from: result)
            } catch {
                return nil
            }
        }.value
    }
}
