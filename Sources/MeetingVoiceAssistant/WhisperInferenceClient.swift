import Foundation
import MeetingCore

struct WhisperInferenceClient: Sendable {
    private static let sampleRate = 16_000
    static let maximumSampleCount = 30 * sampleRate
    private static let timestampOverrunTolerance = 1.0

    private let port: UInt16
    private let namespace: UUID

    init(port: UInt16, namespace: UUID) {
        self.port = port
        self.namespace = namespace
    }

    func checkReady() async throws {
        let url = try endpoint(path: "health")
        var request = makeRequest(url: url, method: "GET", timeout: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await perform(request)
        try requireHTTP200(response)

        guard let health = try? JSONDecoder().decode(HealthResponse.self, from: data),
              health.status == "ok" else {
            throw WhisperInferenceClientError.invalidResponse
        }
    }

    func transcribe(
        samples: [Float],
        language: SubtitleLanguage?,
        preferredTerms: [String] = []
    ) async throws -> WhisperInferenceResult {
        guard !samples.isEmpty, samples.count <= Self.maximumSampleCount else {
            throw WhisperInferenceClientError.invalidAudio
        }

        let url = try endpoint(path: "inference")
        let boundary = "WhisperInference-\(UUID().uuidString)"
        var request = makeRequest(url: url, method: "POST", timeout: 18)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.multipartBody(
            samples: samples,
            language: Self.languageCode(for: language),
            preferredTerms: preferredTerms, boundary: boundary
        )

        let (data, response) = try await perform(request)
        try requireHTTP200(response)

        guard let result = try? JSONDecoder().decode(WhisperInferenceResult.self, from: data) else {
            throw WhisperInferenceClientError.invalidResponse
        }
        try Self.validate(result, audioDuration: Double(samples.count) / Double(Self.sampleRate))
        return result
    }

    private func endpoint(path: String) throws -> URL {
        guard port != 0 else { throw WhisperInferenceClientError.invalidPort }

        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/\(namespace.uuidString)/\(path)"
        guard let url = components.url else {
            throw WhisperInferenceClientError.invalidConfiguration
        }
        return url
    }

    private func makeRequest(url: URL, method: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval

        let redirectDelegate = WhisperInferenceRedirectDelegate()
        let session = URLSession(
            configuration: configuration,
            delegate: redirectDelegate,
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }

        do {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard !redirectDelegate.didRejectRedirect else {
                throw WhisperInferenceClientError.redirectRejected
            }
            return (data, response)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WhisperInferenceClientError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw WhisperInferenceClientError.requestFailed((error as? URLError)?.code.rawValue)
        }
    }

    private func requireHTTP200(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else {
            throw WhisperInferenceClientError.invalidResponse
        }
        guard response.statusCode == 200 else {
            throw WhisperInferenceClientError.httpStatus(response.statusCode)
        }
    }

    private static func validate(
        _ result: WhisperInferenceResult,
        audioDuration: TimeInterval
    ) throws {
        let maximumTimestamp = audioDuration + timestampOverrunTolerance
        for segment in result.segments {
            guard segment.start.isFinite,
                  segment.end.isFinite,
                  segment.start >= 0,
                  segment.end >= 0,
                  segment.end >= segment.start,
                  segment.start <= maximumTimestamp,
                  segment.end <= maximumTimestamp else {
                throw WhisperInferenceClientError.invalidResponse
            }
        }
    }

    private static func languageCode(for language: SubtitleLanguage?) -> String {
        switch language {
        case .english: "en"
        case .mandarinChinese: "zh"
        case nil: "auto"
        }
    }

    private static func multipartBody(samples: [Float], language: String, preferredTerms: [String], boundary: String) -> Data {
        var body = Data()
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(wavData(samples: samples))
        body.append(contentsOf: "\r\n".utf8)
        appendField("response_format", value: "verbose_json", boundary: boundary, to: &body)
        appendField("language", value: language, boundary: boundary, to: &body)
        appendField("temperature", value: "0.0", boundary: boundary, to: &body)
        if !preferredTerms.isEmpty {
            let safeTerms = preferredTerms.map {
                $0.components(separatedBy: .controlCharacters).joined(separator: " ")
            }
            appendField("prompt", value: safeTerms.joined(separator: ", "), boundary: boundary, to: &body)
        }
        body.append(contentsOf: "--\(boundary)--\r\n".utf8)
        return body
    }

    private static func appendField(
        _ name: String,
        value: String,
        boundary: String,
        to data: inout Data
    ) {
        data.append(contentsOf: "--\(boundary)\r\n".utf8)
        data.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8)
        data.append(contentsOf: value.utf8)
        data.append(contentsOf: "\r\n".utf8)
    }

    private static func wavData(samples: [Float]) -> Data {
        var pcm = Data(capacity: samples.count * MemoryLayout<Int16>.size)
        for sample in samples {
            let finiteSample = sample.isFinite ? sample : 0
            let clipped = min(max(finiteSample, -1), 1)
            let value = clipped < 0
                ? Int16(clipped * 32_768)
                : Int16(clipped * 32_767)
            let bits = UInt16(bitPattern: value)
            pcm.append(UInt8(truncatingIfNeeded: bits))
            pcm.append(UInt8(truncatingIfNeeded: bits >> 8))
        }

        var wav = Data(capacity: 44 + pcm.count)
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
        appendLittleEndian(UInt32(36 + pcm.count), to: &wav)
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45])
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20])
        appendLittleEndian(UInt32(16), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav)
        appendLittleEndian(UInt32(sampleRate), to: &wav)
        appendLittleEndian(UInt32(sampleRate * MemoryLayout<Int16>.size), to: &wav)
        appendLittleEndian(UInt16(MemoryLayout<Int16>.size), to: &wav)
        appendLittleEndian(UInt16(16), to: &wav)
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
        appendLittleEndian(UInt32(pcm.count), to: &wav)
        wav.append(pcm)
        return wav
    }

    private static func appendLittleEndian(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private static func appendLittleEndian(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 24))
    }
}

struct WhisperInferenceResult: Decodable, Sendable {
    let text: String
    let segments: [WhisperInferenceSegment]
}

struct WhisperInferenceSegment: Decodable, Sendable {
    let text: String
    let start: Double
    let end: Double
}

private struct HealthResponse: Decodable {
    let status: String
}

private enum WhisperInferenceClientError: LocalizedError {
    case invalidPort
    case invalidConfiguration
    case invalidAudio
    case invalidResponse
    case httpStatus(Int)
    case redirectRejected
    case requestFailed(Int?)

    var errorDescription: String? {
        switch self {
        case .invalidPort:
            "The local Whisper port must be nonzero."
        case .invalidConfiguration:
            "The local Whisper endpoint could not be constructed."
        case .invalidAudio:
            "Audio must contain between 1 and 480000 samples."
        case .invalidResponse:
            "The local Whisper server returned an invalid response."
        case .httpStatus(let status):
            "The local Whisper server returned HTTP \(status)."
        case .redirectRejected:
            "The local Whisper server attempted a redirect."
        case let .requestFailed(code):
            code.map { "本地推理请求失败（\($0)）" } ?? "本地推理请求失败"
        }
    }
}

private final class WhisperInferenceRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var rejected = false

    var didRejectRedirect: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rejected
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        rejected = true
        lock.unlock()
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
