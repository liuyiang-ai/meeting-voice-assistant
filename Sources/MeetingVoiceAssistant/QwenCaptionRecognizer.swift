import Foundation
import MeetingCapture
import MeetingCore

enum MeetingRecognitionMode: String, CaseIterable, Sendable {
    case chinese, english

    var title: String { self == .chinese ? "中文／混说" : "英语会议" }
}

enum MeetingRecognitionModel: String, CaseIterable, Sendable {
    case automatic, qwen, nemotron

    var title: String {
        switch self {
        case .automatic: "自动"
        case .qwen: "Qwen MLX"
        case .nemotron: "Nemotron 3.5"
        }
    }

    func resolved(for mode: MeetingRecognitionMode) -> Self {
        self == .automatic ? (mode == .chinese ? .qwen : .nemotron) : self
    }
}

struct QwenCaptionRecognizer: Sendable {
    static let maxSamples = 10 * 16_000
    private static let sampleRate = 16_000

    struct Result: Decodable, Sendable {
        let text: String
        let language: String?
    }

    struct DraftResult: Decodable, Sendable {
        let text: String
        let stableText: String

        enum CodingKeys: String, CodingKey {
            case text
            case stableText = "stable_text"
        }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    struct Backend: Sendable {
        private let process: Process
        private let input: FileHandle
        private let session: URLSession
        private let endpoint: URL

        static func start(worker: URL? = Bundle.main.url(forResource: "meeting-qwen-asr", withExtension: "py")) async throws -> Self {
            let root = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/MeetingVoiceAssistant/QwenMLX")
            let python = root.appending(path: "venv/bin/python")
            let model = root.appending(path: "model-1.7b-8bit")
            let files = FileManager.default
            guard let worker, files.isExecutableFile(atPath: python.path),
                  files.isReadableFile(atPath: model.appending(path: "weights.safetensors").path) else {
                throw Failure("本机 Qwen MLX 运行环境或模型缺失。")
            }

            let token = UUID().uuidString
            let readyDirectory = files.temporaryDirectory.appending(path: "meeting-qwen-" + token, directoryHint: .isDirectory)
            try files.createDirectory(at: readyDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: readyDirectory) }
            let ready = readyDirectory.appending(path: "port")
            let input = Pipe()
            let process = Process()
            process.executableURL = python
            process.arguments = ["-I", worker.path, model.path, ready.path, token]
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(7))
                while ContinuousClock.now < deadline, process.isRunning {
                    try Task.checkCancellation()
                    if let address = try? String(contentsOf: ready, encoding: .utf8),
                       let port = UInt16(address), port > 0,
                       let endpoint = URL(string: "http://127.0.0.1:\(port)/\(token)") {
                        return Self(process: process, input: input.fileHandleForWriting,
                                    session: localSession(), endpoint: endpoint)
                    }
                    try await Task.sleep(for: .milliseconds(80))
                }
                throw Failure("Qwen MLX 启动超时或提前退出。")
            } catch {
                try? input.fileHandleForWriting.close()
                OwnedChildProcess.stop(process)
                throw error
            }
        }

        func transcribe(_ samples: [Float], terms: [String]) async throws -> Result {
            struct Input: Encodable {
                let pcm: Data
                let terms: [String]
            }
            let payload = Input(pcm: samples.withUnsafeBytes { Data($0) }, terms: terms)
            var request = URLRequest(url: endpoint, timeoutInterval: 4)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(payload)
            return try await QwenCaptionRecognizer.run(request, using: session)
        }

        func transcribeDraft(_ delta: DraftDelta, terms: [String]) async throws -> DraftResult {
            struct Input: Encodable {
                let windowStart: Int
                let sampleOffset: Int
                let pcm: Data
                let terms: [String]

                enum CodingKeys: String, CodingKey {
                    case windowStart = "window_start"
                    case sampleOffset = "sample_offset"
                    case pcm
                    case terms
                }
            }
            let payload = Input(windowStart: delta.windowStart, sampleOffset: delta.sampleOffset,
                                pcm: delta.samples.withUnsafeBytes { Data($0) }, terms: terms)
            var request = URLRequest(url: endpoint.appending(path: "draft"), timeoutInterval: 2)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(payload)
            let (body, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  body.count < 80_000 else { throw Failure("Qwen MLX 草稿请求失败。") }
            return try JSONDecoder().decode(DraftResult.self, from: body)
        }

        func close() {
            session.invalidateAndCancel()
            try? input.close()
            OwnedChildProcess.stop(process)
        }
    }

    struct Window: Sendable {
        let samples: [Float]
        let range: Range<Int>
        let host: Range<Double>?
        let speaker: String?
    }

    struct DraftDelta: Sendable, Equatable {
        let windowStart: Int
        let sampleOffset: Int
        let samples: [Float]
    }

    struct Segmenter {
        private var samples: [Float] = []
        private var start: Int?
        private var draftedSamples = 0
        private var preRoll: SystemAudioFrame?
        private var quietSamples = 0
        private var voicedSamples = 0
        private let clock = RecognitionAudioClock()

        var currentWindowStart: Int? { start }

        mutating func takeDraftDeltaIfReady() -> DraftDelta? {
            guard let start, samples.count - draftedSamples >= 2 * sampleRate else { return nil }
            let lowerBound = draftedSamples
            let delta = DraftDelta(windowStart: start, sampleOffset: start + lowerBound,
                                   samples: Array(samples[lowerBound...]))
            draftedSamples = samples.count
            return delta
        }

        mutating func append(_ frame: SystemAudioFrame) -> [Window] {
            var result: [Window] = []
            let offset = Int(frame.sampleOffset)
            if let start, offset != start + samples.count || samples.count + frame.samples.count > QwenCaptionRecognizer.maxSamples {
                if let window = finish() { result.append(window) }
            }
            let squareSum = frame.samples.reduce(Float.zero) { sum, sample in
                sample.isFinite ? sum + sample * sample : sum
            }
            let isSpeech = squareSum / Float(max(1, frame.samples.count)) > 0.000_04
            if start == nil, !isSpeech {
                preRoll = frame
                return result
            }
            if start == nil {
                if let preRoll, preRoll.sampleOffset + UInt64(preRoll.samples.count) == frame.sampleOffset {
                    start = Int(preRoll.sampleOffset)
                    collect(preRoll, speech: false)
                } else {
                    start = offset
                }
                preRoll = nil
            }
            collect(frame, speech: isSpeech)
            if samples.count >= maxSamples || (samples.count >= 2 * sampleRate && quietSamples >= 8_800) {
                if let window = finish() { result.append(window) }
            }
            return result
        }

        private mutating func collect(_ frame: SystemAudioFrame, speech: Bool) {
            clock.record(sampleCount: frame.samples.count, hostTimestamp: frame.hostTimestamp,
                         tracks: frame.dualTracks, archiveOffset: Int(frame.sampleOffset))
            if speech {
                voicedSamples += frame.samples.count
                quietSamples = 0
            } else {
                quietSamples += frame.samples.count
            }
            samples.append(contentsOf: frame.samples.map { $0.isFinite ? $0 : 0 })
        }

        mutating func finish() -> Window? {
            guard let start else { return nil }
            defer {
                self.start = nil
                samples.removeAll(keepingCapacity: true)
                draftedSamples = 0
                quietSamples = 0
                voicedSamples = 0
            }
            guard voicedSamples >= 2_400 else { return nil }
            let end = samples.count - max(0, quietSamples - 3_200)
            let range = start..<(start + end)
            return Window(samples: Array(samples.prefix(end)), range: range,
                          host: clock.hostRange(for: range), speaker: clock.speaker(in: range))
        }
    }

    // Use the existing local Nemotron service on the original window if Qwen has already consumed it.
    static func fallback(_ samples: [Float], using session: URLSession) async throws -> Result {
        let boundary = UUID().uuidString
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8080/v1/audio/transcriptions")!, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        let pcm = samples.map { Int16((max(-1, min(1, $0)) * 32_767).rounded()).littleEndian }
        func put<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { body.append(contentsOf: $0) }
        }
        let bytes = UInt32(pcm.count * 2)
        body.append(contentsOf: "RIFF".utf8)
        put(bytes + 36)
        body.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(UInt32(sampleRate))
        put(UInt32(sampleRate * 2))
        put(UInt16(2))
        put(UInt16(16))
        body.append(contentsOf: "data".utf8)
        put(bytes)
        pcm.withUnsafeBytes { body.append(contentsOf: $0) }
        body.append(contentsOf: "\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n.nemotron-3.5-asr-streaming-0.6b.q8_0.gguf\r\n--\(boundary)--\r\n".utf8)
        request.httpBody = body
        return try await run(request, using: session)
    }

    static func localSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    private static func run(_ request: URLRequest, using session: URLSession) async throws -> Result {
        let (body, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              body.count < 80_000 else { throw Failure("本地识别请求失败。") }
        return try JSONDecoder().decode(Result.self, from: body)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
