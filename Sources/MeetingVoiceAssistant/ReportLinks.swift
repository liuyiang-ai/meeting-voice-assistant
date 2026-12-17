import Foundation

enum ReportLinks {
    struct Source: Identifiable, Equatable, Sendable {
        let url: URL
        let title: String
        var id: String { url.absoluteString }
    }

    static func isPublicLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            && !(url.host ?? "").isEmpty && url.user == nil && url.password == nil
    }

    private static let pattern = #"\[([^\]\n]+)\]\((https?://[^\s)]+)\)|<(https?://[^\s<>]+)>|(https?://[^\s<>\]\[()"|，。；！？、\x60]+)"#

    private static func matches(_ text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func entries(in text: String) -> [(NSRange, Source)] {
        let ns = text as NSString
        return matches(text).compactMap { match in
            let named = match.range(at: 2).location != NSNotFound
            let angled = match.range(at: 3).location != NSNotFound
            let range = match.range(at: named ? 2 : angled ? 3 : 4)
            guard range.location != NSNotFound else { return nil }
            let raw = ns.substring(with: range)
            let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?"))
            guard let url = URL(string: cleaned), isPublicLink(url) else { return nil }
            let label = named ? ns.substring(with: match.range(at: 1)) : ""
            let title = label.isEmpty || !matches(label).isEmpty ? (url.host ?? "来源") : label
            let full = named || angled ? match.range : NSRange(location: range.location, length: (cleaned as NSString).length)
            return (full, Source(url: url, title: title))
        }
    }

    static func sources(in text: String) -> [Source] {
        var titles: [URL: String] = [:]
        _ = splitSections(text, titles: &titles)
        return unique(entries(in: text).map { _, source in
            guard source.title == source.url.host, let title = titles[source.url] else { return source }
            return Source(url: source.url, title: title)
        })
    }

    static func unique(_ sources: [Source]) -> [Source] {
        var indices: [String: Int] = [:]
        var result: [Source] = []
        for source in sources where isPublicLink(source.url) {
            var components = URLComponents(url: source.url, resolvingAgainstBaseURL: false)
            let scheme = components?.scheme?.lowercased()
            components?.scheme = scheme
            let host = components?.host?.lowercased()
            components?.host = host
            components?.fragment = nil
            let key = components?.string ?? source.id
            if let index = indices[key] {
                if result[index].title == result[index].url.host, source.title != source.url.host {
                    result[index] = source
                }
            } else {
                indices[key] = result.count
                result.append(source)
            }
        }
        return result
    }

    static func readableMarkdown(_ text: String) -> String {
        let result = NSMutableString(string: text)
        for (range, source) in entries(in: text).reversed() {
            let title = source.title.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            let destination = source.url.absoluteString.replacingOccurrences(of: ")", with: "%29")
            result.replaceCharacters(in: range, with: "[\(title)](\(destination))")
        }
        return result as String
    }

    static func removingSourceSections(_ markdown: String) -> String {
        var titles: [URL: String] = [:]
        return splitSections(markdown, titles: &titles)
    }

    private static func splitSections(_ markdown: String, titles: inout [URL: String]) -> String {
        let lines = markdown.components(separatedBy: "\n")
        var output: [String] = []
        var sourceHeading: String?
        var retainedProse = false
        var inCode = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") {
                if let heading = sourceHeading {
                    if !retainedProse { output.append(heading) }
                    sourceHeading = nil
                }
                inCode.toggle()
                output.append(line)
                continue
            }
            let label = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "* :："))
            if !inCode, ["来源", "参考资料", "参考来源", "资料来源", "参考文献", "sources", "references"].contains(label.lowercased()) {
                sourceHeading = line
                retainedProse = false
                continue
            }
            if !inCode, let heading = trimmed.firstMatch(of: /^#{1,6}\s+(.+)$/) {
                sourceHeading = nil
                retainedProse = false
                let name = String(heading.1).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "* :："))
                if ["来源", "参考资料", "参考来源", "资料来源", "参考文献", "sources", "references", "citations"].contains(name) {
                    sourceHeading = line
                } else {
                    output.append(line)
                }
                continue
            }
            if let heading = sourceHeading {
                if trimmed.isEmpty { continue }
                let stripped = trimmed.replacingOccurrences(of: #"^(?:[-*+]\s+|\d+[.)]\s+)"#, with: "", options: .regularExpression)
                let ns = stripped as NSString
                let found = entries(in: stripped)
                if found.count == 1 {
                    let remainder = ns.replacingCharacters(in: found[0].0, with: "")
                        .trimmingCharacters(in: CharacterSet(charactersIn: " 。，；：:,-—–·"))
                    if remainder.isEmpty { continue }
                    let (range, source) = found[0]
                    let prefix = ns.substring(to: range.location).trimmingCharacters(in: .whitespaces)
                    if NSMaxRange(range) == ns.length, prefix.hasSuffix("：") || prefix.hasSuffix(":"),
                       remainder.count <= 80, !remainder.contains(where: { "。！？；".contains($0) }) {
                        titles[source.url] = remainder
                        continue
                    }
                }
                if !retainedProse { output.append(heading); retainedProse = true }
            }
            output.append(line)
        }
        return output.joined(separator: "\n")
    }
}
