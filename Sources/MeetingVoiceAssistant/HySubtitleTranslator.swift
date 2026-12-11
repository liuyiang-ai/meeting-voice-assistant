import Foundation
import MeetingCore

/// The Mac's separately managed llama.cpp service. The address stays on loopback.
struct HySubtitleTranslator: Sendable {
    static let model = "HY-MT3"
    private static let endpoint = URL(string: "http://127.0.0.1:18088/v1/chat/completions")!
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 4
        return URLSession(configuration: configuration, delegate: HyNoRedirect(), delegateQueue: nil)
    }()

    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
            let finish_reason: String?
        }
        let choices: [Choice]
    }

    func translate(_ request: TranslationRequest, onDraft: @escaping @Sendable (String?) async -> Void) async throws -> String {
        let prompt = Self.prompt(for: request)
        var urlRequest = URLRequest(url: Self.endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "hy-mt3", "messages": [["role": "user", "content": prompt]],
            "temperature": 0.7, "top_p": 0.6, "top_k": 20, "repeat_penalty": 1.05,
            "max_tokens": 256, "stream": true
        ])
        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let clock = ContinuousClock()
        var nextUpdate = clock.now
        var text = ""
        var finished = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if data == "[DONE]" { break }
            let event = try JSONDecoder().decode(Response.self, from: Data(data.utf8))
            guard let choice = event.choices.first else { continue }
            if let piece = choice.delta?.content, !piece.isEmpty {
                text += piece
                if SubtitleTranslationClient.hasLegacyPromptLeak(
                    text, source: request.sourceText, allowSourcePrefixEcho: true
                ) {
                    await onDraft(nil)
                    throw URLError(.cannotDecodeContentData)
                }
                if clock.now >= nextUpdate,
                   !SubtitleTranslationClient.shouldHoldLegacyPromptPrefix(text) {
                    await onDraft(text)
                    nextUpdate = clock.now.advanced(by: .milliseconds(80))
                }
            }
            if let reason = choice.finish_reason { finished = reason == "stop" }
        }
        let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard finished, !final.isEmpty,
              !SubtitleTranslationClient.hasLegacyPromptLeak(final, source: request.sourceText) else {
            await onDraft(nil)
            throw URLError(.cannotDecodeContentData)
        }
        return final
    }

    static func prompt(for request: TranslationRequest) -> String {
        let instruction = request.targetLanguage == .english
            ? "将以下文本翻译为 English，注意只需要输出翻译后的结果，不要额外解释："
            : "Translate the following text into Simplified Chinese. Note that you should only output the translated result without any additional explanation:"
        return instruction + "\n\n" + request.sourceText
    }
}

private final class HyNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
