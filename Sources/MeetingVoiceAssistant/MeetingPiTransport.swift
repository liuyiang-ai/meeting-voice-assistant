import Darwin
import Foundation
import OSLog

struct MeetingPiTransport: Sendable {
    static let codexTimeoutSeconds = 360
    private static let log = Logger(subsystem: "com.yiang.meeting-voice-assistant", category: "ResearchStream")

    struct Request: Encodable, Sendable {
        let kind = "start"
        let workspace: String
        let sessionDirectory: String
        let sessionFile: String?
        let instructions: String
        let prompt: String
        let tools: [String]
        let codexTimeoutSeconds = MeetingPiTransport.codexTimeoutSeconds
        var correctionTimeoutSeconds: Int?
        var doubaoPolicy: MeetingResearchClient.DoubaoPolicy?
        let qmdTimeoutSeconds = MeetingResearchClient.localResearchTimeoutSeconds
    }

    struct Event: Decodable, Sendable {
        let kind: String
        let id: String?
        let name: String?
        let status: String?
        var text: String?
        let sessionFile: String?
        let parameters: [String: StringOrInteger]?
        let bridgeSentAtMs: Int64?
        let batchMs: Int?
        let characters: Int?
        var receivedAt: UInt64? = nil

        private enum CodingKeys: String, CodingKey {
            case kind, id, name, status, text, sessionFile, parameters, bridgeSentAtMs, batchMs, characters
        }
    }

    enum StringOrInteger: Decodable, Sendable {
        case text(String), integer(UInt64)
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) { self = .text(text) }
            else { self = .integer(try value.decode(UInt64.self)) }
        }
        var text: String? { if case let .text(s) = self { s } else { nil } }
        var integer: UInt64? { if case let .integer(n) = self { n } else { nil } }
    }

    struct Reply: Encodable, Sendable {
        let kind = "result"
        let id: String
        let value: String?
        let error: String?
        var errorCode: String? = nil
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    func run(
        _ request: Request,
        observe: @escaping @MainActor @Sendable (Event) -> Void,
        tool: @escaping @MainActor @Sendable (Event) async -> Reply
    ) async throws {
        var request = request
        let doubaoPolicy = request.tools.contains("doubao")
            ? try? await MeetingResearchClient().doubaoPolicy(preset: "pi") : nil
        request.doubaoPolicy = doubaoPolicy
        // Public search, Codex, optional single-name fallback, evidence and IPC.
        let single = request.tools.contains("correct_research_subject")
            ? try? await MeetingResearchClient().doubaoPolicy(preset: "single") : nil
        let correctionSeconds = 10 + 22 + Int(single?.outer_seconds ?? 15) + 9 + 5
        request.correctionTimeoutSeconds = correctionSeconds
        try Task.checkCancellation()
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        let local = home.appending(path: ".local/bin/node")
        let paths = [local.path, "/opt/homebrew/bin/node", "/usr/local/bin/node"]
        let package = Bundle.main.url(forResource: "meeting-pi-agent", withExtension: "mjs")
        guard let script = package, let node = paths.first(where: manager.isExecutableFile(atPath:)) else {
            throw Failure("找不到本机 Node 或会议 Pi 适配器。")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: node)
        proc.arguments = [script.path]
        proc.currentDirectoryURL = URL(fileURLWithPath: request.workspace)
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [home.appending(path: ".local/bin").path, home.appending(path: ".npm-global/bin").path,
                               "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
        for key in ["NODE_OPTIONS", "NODE_PATH", "CODEX_API_KEY", "OPENAI_API_KEY"] { environment.removeValue(forKey: key) }
        proc.environment = environment
        let stdin = Pipe()
        let stdout = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = FileHandle.nullDevice
        let input = stdin.fileHandleForWriting
        let output = stdout.fileHandleForReading
        let (events, continuation) = AsyncThrowingStream<Event, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let answer = AssistantAnswer()
        let diagnosticID = URL(fileURLWithPath: request.sessionDirectory).lastPathComponent
        let meetingID = URL(fileURLWithPath: request.workspace).deletingLastPathComponent().lastPathComponent
        try proc.run()
        let reader = Task.detached(priority: .utility) {
            do {
                var partial = Data()
                let decoder = JSONDecoder()
                var buffer = [UInt8](repeating: 0, count: 8192)
                while true {
                    let count = buffer.withUnsafeMutableBytes {
                        Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count)
                    }
                    if count == 0 { break }
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw Failure("无法读取 Pi 进程输出。")
                    }
                    partial.append(contentsOf: buffer.prefix(count))
                    while let newline = partial.firstIndex(of: 10) {
                        let line = partial.prefix(upTo: newline)
                        partial.removeSubrange(...newline)
                        guard var event = try? decoder.decode(Event.self, from: line) else { continue }
                        if event.kind == "delta" || event.kind == "done" {
                            event.receivedAt = DispatchTime.now().uptimeNanoseconds
                            if let sent = event.bridgeSentAtMs {
                                let elapsed = Int64(Date().timeIntervalSince1970 * 1_000) - sent
                                Self.log.debug("receive meeting=\(meetingID, privacy: .public) task=\(diagnosticID, privacy: .public) batchMs=\(event.batchMs ?? 0) wireMs=\(elapsed) characters=\(event.characters ?? 0)")
                            }
                        }
                        if case .dropped = continuation.yield(event) { throw Failure("Agent 输出过快，任务已停止。") }
                    }
                    guard partial.count < 512_000 else { throw Failure("Agent 单条输出过大。") }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let budget = RunDeadline()
        let watchdog = Task.detached(priority: .utility) {
            do {
                while true {
                    let deadline = await budget.end
                    try await Task.sleep(until: deadline, clock: .continuous)
                    if await budget.end <= ContinuousClock.now {
                        continuation.finish(throwing: Failure("研究总时限已到，已保留部分结果。"))
                        return
                    }
                }
            } catch {}
        }
        defer {
            watchdog.cancel()
            reader.cancel()
            try? input.close()
            OwnedChildProcess.stop(proc)
        }
        do {
            try await withTaskCancellationHandler {
                func write<T: Encodable>(_ value: T) throws {
                    let data = try JSONEncoder().encode(value)
                    try input.write(contentsOf: data + Data([10]))
                }
                try write(request)
                try await withThrowingTaskGroup(of: Void.self) { group in
                    defer { group.cancelAll() }
                    for try await event in events {
                        try Task.checkCancellation()
                        if event.kind == "call" {
                            if event.name == "codex", request.tools.contains("codex") {
                                await budget.allowTool(seconds: Self.codexTimeoutSeconds)
                            }
                            group.addTask {
                                let reply = await tool(event)
                                try Task.checkCancellation()
                                _ = try? await Self.writeSerialized(reply, to: input)
                            }
                            continue
                        }
                        if event.kind == "step", event.status == "running",
                           event.name == "doubao", let doubaoPolicy {
                            await budget.allowTool(seconds: Int(doubaoPolicy.outer_seconds), grace: 0)
                        }
                        if event.kind == "step", event.status == "running",
                           event.name == "correct_research_subject", request.tools.contains("correct_research_subject") {
                            await budget.allowTool(seconds: correctionSeconds, grace: 40)
                        }
                        if event.kind == "delta" {
                            if let text = event.text { await answer.append(text) }
                            continue
                        }
                        if event.kind == "done" {
                            var final = event
                            if let text = event.text, !text.isEmpty {
                                final.text = text
                            } else {
                                final.text = await answer.contents
                            }
                            await answer.markCompleted()
                            await observe(final)
                        } else if event.kind == "failed" {
                            throw Failure(event.text ?? "Pi 任务失败。")
                        } else {
                            await observe(event)
                        }
                        if let receivedAt = event.receivedAt {
                            let elapsed = (DispatchTime.now().uptimeNanoseconds - receivedAt) / 1_000_000
                            Self.log.debug("published meeting=\(meetingID, privacy: .public) task=\(diagnosticID, privacy: .public) phase=\(event.kind, privacy: .public) receiveToPublishMs=\(elapsed)")
                        }
                        if event.kind == "done" { return }
                    }
                    throw Failure("Pi 进程已退出，已保留部分结果。")
                }
            } onCancel: {
                continuation.finish()
                OwnedChildProcess.stop(proc)
            }
        } catch {
            let snapshot = await answer.snapshot()
            if !snapshot.completed, !snapshot.contents.isEmpty {
                await observe(Self.transcriptEvent(kind: "partial", text: snapshot.contents))
            }
            throw error
        }
    }

    private static func transcriptEvent(kind: String, text: String) -> Event {
        Event(kind: kind, id: nil, name: nil, status: nil, text: text, sessionFile: nil,
              parameters: nil, bridgeSentAtMs: nil, batchMs: nil, characters: nil, receivedAt: nil)
    }

    private actor RunDeadline {
        private(set) var end = ContinuousClock.now + .seconds(155)
        func allowTool(seconds: Int, grace: Int = 40) {
            // Allow the bridge to report a tool timeout and Pi to finish the answer.
            end = max(end, ContinuousClock.now + .seconds(seconds + grace))
        }
    }

    private static func writeSerialized(_ reply: Reply, to output: FileHandle) async throws {
        try await writer.write(reply, to: output)
    }

    private static let writer = ReplyWriter()

    private actor ReplyWriter {
        func write(_ reply: Reply, to output: FileHandle) throws {
            let bytes = try JSONEncoder().encode(reply)
            try output.write(contentsOf: bytes + Data([10]))
        }
    }
}

private actor AssistantAnswer {
    static let limit = 30_000

    private(set) var contents = ""
    private var completed = false

    func append(_ chunk: String) {
        let remaining = Self.limit - contents.count
        guard remaining > 0 else { return }
        contents.append(contentsOf: chunk.prefix(remaining))
    }

    func markCompleted() { completed = true }

    func snapshot() -> (contents: String, completed: Bool) { (contents, completed) }
}
