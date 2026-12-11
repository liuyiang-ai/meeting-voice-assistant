import AVFoundation
import Darwin
import Foundation
import MeetingCore

enum MeetingSpeakerSeparation {
    struct Turn: Decodable, Sendable {
        let start: Double
        let end: Double
        let speaker: String
    }

    struct LiveWindow: Sendable {
        let interval: Range<Double>
        let turns: [Turn]
        var hasSpeech = true
        var hasAssignedNames = false
    }

    actor LiveStream {
        private struct Snapshot: Decodable {
            let start: Double
            let end: Double
            let turns: [Turn]
        }

        private let process = Process()
        private let scratch: URL
        private let output: URL

        init(in directory: URL) {
            scratch = FileManager.default.temporaryDirectory.appending(path: "MeetingSpeakerStream-\(UUID())")
            output = scratch.appending(path: "speakers.json")
            process.arguments = ["meeting-speaker-stream", directory.appending(path: "audio.wav").path,
                                 output.path, String(ProcessInfo.processInfo.processIdentifier)]
        }

        func start() throws {
            guard let helper = try MeetingSpeakerSeparation.fluidAudioCLI() else { throw SeparationError.missingRuntime }
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            process.executableURL = helper
            process.qualityOfService = .utility
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        }

        func window() throws -> LiveWindow? {
            guard process.isRunning else { throw SeparationError.fluidAudioFailed }
            guard let data = try? Data(contentsOf: output), data.count <= 262_144 else { return nil }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            guard snapshot.start.isFinite, snapshot.end.isFinite,
                  snapshot.start >= 0, snapshot.end > snapshot.start else { return nil }
            let turns = MeetingSpeakerSeparation.validTurns(snapshot.turns)
            return LiveWindow(interval: snapshot.start..<snapshot.end, turns: turns, hasSpeech: !turns.isEmpty)
        }

        func close() {
            OwnedChildProcess.stop(process)
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    static func liveWindow(in directory: URL, after previous: LiveWindow?) async throws -> LiveWindow? {
        let task = Task.detached(priority: .utility) {
            let file = directory.appending(path: "audio.wav")
            guard FileManager.default.fileExists(atPath: file.path) else { return nil as LiveWindow? }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            let bytesPerSecond: UInt64 = 64_000
            let length = try input.seekToEnd()
            guard length >= 44 else { return nil }
            let end = (length - 44) / bytesPerSecond
            guard end >= 30, previous == nil || Double(end) >= (previous?.interval.upperBound ?? 0) + 12 else { return nil }
            let start = end - 30
            let count = Int(30 * bytesPerSecond)
            try input.seek(toOffset: 44 + start * bytesPerSecond)
            guard let data = try input.read(upToCount: count), data.count == count else { return nil }
            let interval = Double(start)..<Double(end)
            guard hasSignal(data) else {
                return LiveWindow(interval: interval, turns: [], hasSpeech: false,
                                  hasAssignedNames: previous?.hasAssignedNames ?? false)
            }
            let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: scratch) }
            let clip = scratch.appending(path: "window.wav")
            try (MeetingArchive.waveHeader(bytes: UInt32(count)) + data).write(to: clip)
            let result = try diarize(clip, result: scratch.appending(path: "turns.json"), timeout: 25)
            let runs = validTurns(result.segments)
            let located = runs.map { Turn(start: $0.start + Double(start), end: $0.end + Double(start), speaker: $0.speaker) }
            let names: [String: String]
            if let previous, previous.hasAssignedNames {
                let intersection = interval.clamped(to: previous.interval)
                names = reconcileOverlap(previous: previous.turns, current: located, overlap: intersection)
            } else {
                let speakers = located.reduce(into: [String]()) { if !$0.contains($1.speaker) { $0.append($1.speaker) } }
                names = Dictionary(uniqueKeysWithValues: speakers.prefix(26).enumerated().map {
                    ($0.element, "发言人 \(String(UnicodeScalar(65 + $0.offset)!))")
                })
                if names.isEmpty { return nil }
            }
            let turns = located.compactMap { turn in
                names[turn.speaker].map { Turn(start: turn.start, end: turn.end, speaker: $0) }
            }
            return LiveWindow(interval: interval, turns: turns,
                              hasAssignedNames: !names.isEmpty || (previous?.hasAssignedNames ?? false))
        }
        return try await task.value
    }

    private static func hasSignal(_ audio: Data) -> Bool {
        audio.withUnsafeBytes { bytes in
            // Sample every 16th frame. Require more than an isolated click in this window.
            var active = 0
            for offset in stride(from: 0, to: bytes.count - 3, by: 64) {
                let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                let sample = Float(bitPattern: UInt32(littleEndian: bits))
                if sample.isFinite, abs(sample) > 0.001 {
                    active += 1
                    if active >= 80 { return true }
                }
            }
            return false
        }
    }

    /// Reconcile model-local speaker IDs using the same audio present in consecutive windows.
    /// Callers use meeting-relative times and keep only turns with an established match.
    static func reconcileOverlap(previous: [Turn], current: [Turn], overlap: Range<Double>) -> [String: String] {
        guard !overlap.isEmpty else { return [:] }
        var support: [String: [String: Double]] = [:]
        for recent in current where recent.start < overlap.upperBound && recent.end > overlap.lowerBound {
            for known in previous {
                let start = max(known.start, recent.start, overlap.lowerBound)
                let end = min(known.end, recent.end, overlap.upperBound)
                if end > start {
                    support[recent.speaker, default: [:]][known.speaker, default: 0] += end - start
                }
            }
        }
        var proposals: [String: String] = [:]
        for (speaker, scores) in support {
            let sorted = scores.sorted { $0.value > $1.value }
            guard let best = sorted.first, best.value >= 1,
                  best.value > (sorted.dropFirst().first?.value ?? 0) * 2 else { continue }
            proposals[speaker] = best.key
        }
        let claimed = Dictionary(grouping: proposals.values, by: { $0 })
        return proposals.filter { claimed[$0.value]?.count == 1 }
    }

    struct Label: Codable, Equatable, Sendable {
        let generation: UInt64
        let segmentID: String
        let name: String

        var identity: SubtitleSegmentIdentity { .init(generation: generation, segmentID: segmentID) }
    }

    private struct TurnResult: Decodable {
        let segments: [Turn]
        let verifiedSelfSpeaker: String?

        private enum CodingKeys: String, CodingKey {
            case segments
            case verifiedSelfSpeaker = "verified_self_speaker"
        }
    }
    private struct FluidAudioSegment: Decodable {
        let speaker: String
        let startTimeSeconds: Double
        let endTimeSeconds: Double
    }
    private struct FluidAudioResult: Decodable {
        let segments: [FluidAudioSegment]
    }
    private struct SubtitleRecord: Decodable {
        let type: String
        let payload: [String: String]?
    }

    private enum SeparationError: LocalizedError {
        case missingRuntime, noAudio, failed, fluidAudioFailed, fluidAudioTimedOut, invalidFluidAudioOutput
        case fluidAudioHelperMissing(String), fluidAudioHelperNotExecutable(String)
        case backfillProbeFailed(String)
        var errorDescription: String? {
            switch self {
            case .missingRuntime: "本机未找到 OpenPlaud 分人声环境。"
            case .noAudio: "本场没有可用于分人声的录音。"
            case .failed: "本机分人声失败。原录音和字幕已保留。"
            case .fluidAudioFailed: "LS-EEND 分声失败。原录音和字幕已保留。"
            case .fluidAudioTimedOut: "LS-EEND 分声超过 120 秒，已终止分析进程。原录音和字幕已保留。"
            case .invalidFluidAudioOutput: "LS-EEND 输出无法读取。原录音和字幕已保留。"
            case let .fluidAudioHelperMissing(path): "已配置的 LS-EEND helper 不存在：\(path)"
            case let .fluidAudioHelperNotExecutable(path): "选中的 LS-EEND helper 不可执行：\(path)"
            case let .backfillProbeFailed(reason): "LS-EEND 回填探针失败：\(reason)"
            }
        }
    }

    static var fluidAudioHelperIsAvailable: Bool {
        do { return try fluidAudioCLI() != nil }
        catch { return false }
    }

    static func run(in directory: URL) async throws -> [Label] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try separate(in: directory) })
            }
        }
    }

    private static func separate(in directory: URL) throws -> [Label] {
        if let helper = try fluidAudioCLI() {
            return try separateWithFluidAudio(in: directory, helper: helper)
        }
        return try separateWithCommunity1(in: directory)
    }

    private static func separateWithFluidAudio(in directory: URL, helper: URL) throws -> [Label] {
        let audio = directory.appending(path: "audio.wav")
        guard (try audio.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 64_000 else {
            throw SeparationError.noAudio
        }
        let turns = try diarizeFluidAudio(audio, helper: helper)
        let speakers = (0..<26).map { "Speaker \($0)" }
        return try backfillLabels(in: directory, turns: turns, speakers: speakers,
                                  dual: false, verifiedSelfSpeaker: nil)
    }

    private static func separateWithCommunity1(in directory: URL) throws -> [Label] {
        let fm = FileManager.default
        let system = directory.appending(path: "system.wav")
        let dual = fm.fileExists(atPath: system.path)
        let audio = dual ? system : directory.appending(path: "audio.wav")
        guard (try audio.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 64_000 else {
            throw SeparationError.noAudio
        }
        let result = directory.appending(path: "speaker-turns.json")
        let separation = try diarize(audio, result: result)
        let turns = validTurns(separation.segments)
        let speakers = turns.reduce(into: [String]()) { if !$0.contains($1.speaker) { $0.append($1.speaker) } }
        return try backfillLabels(in: directory, turns: turns, speakers: speakers,
                                  dual: dual, verifiedSelfSpeaker: separation.verifiedSelfSpeaker)
    }

    private static func backfillLabels(in directory: URL, turns: [Turn], speakers: [String],
                                       dual: Bool, verifiedSelfSpeaker: String?) throws -> [Label] {
        let decoder = JSONDecoder()
        let journal = try String(contentsOf: directory.appending(path: "events.jsonl"), encoding: .utf8)
        var labels: [SubtitleSegmentIdentity: Label] = [:]
        for line in journal.split(separator: "\n") {
            guard let record = try? decoder.decode(SubtitleRecord.self, from: Data(line.utf8)),
                  record.type == "subtitle", let row = record.payload,
                  let generation = row["generation"].flatMap(UInt64.init), let segment = row["segmentID"],
                  let start = row["recordedSampleStart"].flatMap(Int.init), let end = row["recordedSampleEnd"].flatMap(Int.init),
                  start >= 0, start < end, !dual || row["speaker"]?.hasPrefix("远端") == true,
                  let speaker = dominantSpeaker(start: Double(start) / 16_000, end: Double(end) / 16_000, turns: turns),
                  let index = speakers.firstIndex(of: speaker), index < 26 else { continue }
            let letter = Character(UnicodeScalar(65 + index)!)
            let anonymousName = dual ? "远端 \(letter)" : "发言人 \(letter)"
            let name = !dual && speaker == verifiedSelfSpeaker ? "我" : anonymousName
            let label = Label(generation: generation, segmentID: segment, name: name)
            labels[label.identity] = label
        }
        let orderedLabels = labels.values.sorted { ($0.generation, $0.segmentID) < ($1.generation, $1.segmentID) }
        try JSONEncoder().encode(orderedLabels).write(to: directory.appending(path: "speaker-labels.json"), options: .atomic)
        return orderedLabels
    }

    private static func fluidAudioCLI() throws -> URL? {
        let fm = FileManager.default
        if let configured = ProcessInfo.processInfo.environment["MEETING_SPEAKER_FLUIDAUDIO_CLI"], !configured.isEmpty {
            return try validateFluidAudioCLI(URL(fileURLWithPath: configured))
        }
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/fluidaudiocli")
        guard fm.fileExists(atPath: bundled.path) else { return nil }
        return try validateFluidAudioCLI(bundled)
    }

    private static func validateFluidAudioCLI(_ url: URL) throws -> URL {
        let path = url.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw SeparationError.fluidAudioHelperMissing(path)
        }
        guard !isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: path) else {
            throw SeparationError.fluidAudioHelperNotExecutable(path)
        }
        return URL(fileURLWithPath: path)
    }

    private static func diarizeFluidAudio(_ audio: URL, helper: URL) throws -> [Turn] {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appending(path: "MeetingSpeakerSeparation-\(UUID().uuidString)",
                                                       directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let output = scratch.appending(path: "segments.json")
        let process = Process()
        process.executableURL = helper
        process.arguments = ["lseend", audio.path, "--variant", "ami", "--step-size", "500ms",
                             "--output", output.path]
        process.qualityOfService = .utility
        process.environment = [
            "HOME": ProcessInfo.processInfo.environment["HOME"] ?? fm.homeDirectoryForCurrentUser.path,
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "TMPDIR": fm.temporaryDirectory.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try runFluidAudioProcess(process) }
        catch let error as SeparationError { throw error }
        catch { throw SeparationError.fluidAudioFailed }
        guard process.terminationStatus == 0 else { throw SeparationError.fluidAudioFailed }
        guard let data = try? Data(contentsOf: output),
              let result = try? JSONDecoder().decode(FluidAudioResult.self, from: data) else {
            throw SeparationError.invalidFluidAudioOutput
        }
        return validTurns(result.segments.map {
            Turn(start: $0.startTimeSeconds, end: $0.endTimeSeconds, speaker: $0.speaker)
        })
    }

    private static func runFluidAudioProcess(_ process: Process) throws {
        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in terminated.signal() }
        try process.run()
        guard terminated.wait(timeout: .now() + .seconds(120)) == .success else {
            let processID = process.processIdentifier
            if process.isRunning { process.terminate() }
            if terminated.wait(timeout: .now() + .seconds(3)) == .timedOut, process.isRunning {
                _ = kill(processID, SIGKILL)
            }
            process.waitUntilExit()
            throw SeparationError.fluidAudioTimedOut
        }
        process.waitUntilExit()
    }

    private static func validTurns(_ turns: [Turn]) -> [Turn] {
        turns.filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }
            .sorted { $0.start < $1.start }
    }

    private static func diarize(_ audio: URL, result: URL, timeout: Int? = nil) throws -> TurnResult {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let runtime = ProcessInfo.processInfo.environment["MEETING_SPEAKER_PYTHON"].map { URL(fileURLWithPath: $0) }
            ?? home.appending(path: "PlaudExports/model-benchmarks/community1-single-user-test-20261021/.venv/bin/python")
        guard fm.isExecutableFile(atPath: runtime.path),
              let helper = Bundle.main.url(forResource: "meeting-speakers", withExtension: "py") else {
            throw SeparationError.missingRuntime
        }
        let process = Process()
        process.executableURL = runtime
        process.arguments = [helper.path, audio.path, result.path]
        if let timeout { process.arguments?.append(String(timeout)); process.qualityOfService = .utility }
        var environment = ["HOME": home.path, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                           "TMPDIR": fm.temporaryDirectory.path]
        if let openplaud = ProcessInfo.processInfo.environment["MEETING_SPEAKER_OPENPLAUD"] {
            environment["MEETING_SPEAKER_OPENPLAUD"] = openplaud
        }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SeparationError.failed }
        return try JSONDecoder().decode(TurnResult.self, from: Data(contentsOf: result))
    }

    static func probeOverlappingWindows(audio: URL) throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let input = try AVAudioFile(forReading: audio)
        let rate = input.processingFormat.sampleRate
        guard Double(input.length) / rate >= 45 else { throw SeparationError.noAudio }
        let start = ProcessInfo.processInfo.systemUptime
        let windows = try [0.0, 15.0].enumerated().map { index, offset in
            let clip = scratch.appending(path: "window-\(index).wav")
            let frames = AVAudioFrameCount(30 * rate)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frames) else {
                throw SeparationError.failed
            }
            input.framePosition = AVAudioFramePosition(offset * rate)
            try input.read(into: buffer, frameCount: frames)
            do {
                let output = try AVAudioFile(forWriting: clip, settings: input.processingFormat.settings)
                try output.write(from: buffer)
            }
            let result = try diarize(clip, result: scratch.appending(path: "window-\(index).json"))
            return validTurns(result.segments).map { Turn(start: $0.start + offset, end: $0.end + offset, speaker: $0.speaker) }
        }
        let matches = reconcileOverlap(previous: windows[0], current: windows[1], overlap: 15..<30)
        print("分声片段数 \(windows.map(\.count))，匹配编号数 \(matches.count)，耗时 \(ProcessInfo.processInfo.systemUptime - start) 秒")
    }

    static func probeSpeakerBackfill(in directory: URL) async throws {
        let counts = try await Task.detached(priority: .utility) {
            let decoder = JSONDecoder()
            let journal = try String(contentsOf: directory.appending(path: "events.jsonl"), encoding: .utf8)
            var untimed = Set<SubtitleSegmentIdentity>()
            for line in journal.split(separator: "\n") {
                guard let record = try? decoder.decode(SubtitleRecord.self, from: Data(line.utf8)),
                      record.type == "subtitle", let row = record.payload,
                      let generation = row["generation"].flatMap(UInt64.init), let segment = row["segmentID"] else {
                    continue
                }
                guard row["recordedSampleStart"].flatMap(Int.init) != nil,
                      row["recordedSampleEnd"].flatMap(Int.init) != nil else {
                    untimed.insert(.init(generation: generation, segmentID: segment))
                    continue
                }
            }
            let first = try await run(in: directory)
            let second = try await run(in: directory)
            let names = Set(first.map(\.name))
            guard names.count >= 2 else { throw SeparationError.backfillProbeFailed("真人标注样本未产生至少两种发言人标签") }
            guard untimed.isDisjoint(with: Set(first.map(\.identity))) else {
                throw SeparationError.backfillProbeFailed("无时间信息的字幕被错误标注")
            }
            guard first == second else { throw SeparationError.backfillProbeFailed("重复回填结果不一致") }
            return (first.count, names.count, untimed.count)
        }.value
        print("LS-EEND 回填验证：标签 \(counts.0) 条、发言人 \(counts.1) 位、无时间字幕 \(counts.2) 条未标注、重跑一致")
    }

    static func dominantSpeaker(start: Double, end: Double, turns: [Turn]) -> String? {
        guard end > start else { return nil }
        var duration: [String: Double] = [:]
        for turn in turns where turn.start < end && turn.end > start {
            duration[turn.speaker, default: 0] += min(turn.end, end) - max(turn.start, start)
        }
        let best = duration.sorted { $0.value > $1.value }
        guard let first = best.first, first.value >= (end - start) * 0.5,
              first.value > (best.dropFirst().first?.value ?? 0) * 1.8 else { return nil }
        return first.key
    }
}
