import Foundation

enum ClaimText {
    // Delimiters inside paired punctuation belong to the surrounding text.
    private nonisolated static func boundaries(_ text: String, clauses: Bool) -> [Range<String.Index>] {
        let chars = Array(text)
        let indices = Array(text.indices) + [text.endIndex]
        let pairs: [Character: Character] = ["(": ")", "（": "）", "[": "]", "【": "】", "“": "”", "‘": "’", "\"": "\"", "「": "」", "《": "》"]
        var stack: [Character] = []
        var start = 0
        var result: [Range<String.Index>] = []
        for i in chars.indices {
            let c = chars[i]
            if let close = stack.last, c == close {
                stack.removeLast()
                continue
            }
            if let close = pairs[c] {
                stack.append(close)
                continue
            }
            guard stack.isEmpty else { continue }
            let prev = i > 0 ? chars[i - 1] : " "
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            let numeric = prev.isNumber && next.isNumber
            let sentence = "。！？!?".contains(c) || (c == "." && !numeric && next.isWhitespace)
            let separator = clauses && (c == "；" || c == ";" || (c == "，" && !numeric))
            if sentence || separator {
                let end = sentence ? i + 1 : i
                if start < end { result.append(indices[start]..<indices[end]) }
                start = i + 1
            }
        }
        if start < chars.count { result.append(indices[start]..<text.endIndex) }
        return result
    }

    nonisolated static func split(_ fact: String) -> [String] {
        let parts = boundaries(fact, clauses: true)
        var result: [String] = []
        // Split only explicit coordinated predicates. Keep the conjunction with
        // the predicate, and never synthesize a subject.
        let pattern = #"\s+(?i:and|but)\s+(?=(?:is|are|was|were|has|have|increased|decreased|reached|grew|reported|recorded|rose|fell)\b)|(?:并且|而且|同时|并)(?=增长|下降|提高|减少|达到|实现|完成|保持|超过|增加|降低)"#
        let regex = try? NSRegularExpression(pattern: pattern)
        for range in parts {
            let part = String(fact[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { continue }
            let matches = regex?.matches(in: part, range: NSRange(part.startIndex..., in: part)) ?? []
            var cursor = part.startIndex
            for match in matches {
                guard let r = Range(match.range, in: part) else { continue }
                // Reuse the delimiter scanner to exclude matches in quotes or parentheses.
                let prefix = String(part[..<r.lowerBound])
                if hasOpenGroup(prefix) { continue }
                let left = String(part[cursor..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard substantial(left) else { continue }
                result.append(left)
                cursor = r.lowerBound
            }
            let tail = String(part[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if substantial(tail) || result.isEmpty { result.append(tail) }
            else if let last = result.popLast() { result.append(last + "，" + tail) }
        }
        // Keep short qualifiers attached to the preceding clause.
        var joined: [String] = []
        for part in result {
            if !substantial(part), let last = joined.popLast() {
                joined.append(last + "，" + part)
            } else if !part.isEmpty {
                joined.append(part)
            }
        }
        return joined
    }

    private nonisolated static func substantial(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^(?:截至|同比|环比|其中|但|除非|仅|只有|如果|在此|according to|unless|if\b|as of|year.over.year)"#, options: [.regularExpression, .caseInsensitive]) != nil { return false }
        return trimmed.filter { $0.isLetter || $0.isNumber }.count >= 6
    }

    private nonisolated static func hasOpenGroup(_ text: String) -> Bool {
        let pairs: [Character: Character] = ["(": ")", "（": "）", "[": "]", "【": "】", "“": "”", "‘": "’", "\"": "\"", "「": "」", "《": "》"]
        var stack: [Character] = []
        for c in text {
            if c == stack.last { stack.removeLast() }
            else if let close = pairs[c] { stack.append(close) }
        }
        return !stack.isEmpty
    }

    private nonisolated static func terms(_ text: String) -> Set<String> {
        let lower = text.lowercased()
        let regex = try? NSRegularExpression(pattern: #"[0-9]+(?:[,.][0-9]+)*%?|[a-z]+|[\p{Han}]+"#)
        let stop: Set<String> = ["the", "and", "for", "with", "was", "were", "are", "has", "have", "that", "this", "from", "into", "but", "its", "than", "的", "了", "是", "和", "与"]
        var tokens = Set<String>()
        for match in regex?.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)) ?? [] {
            guard let r = Range(match.range, in: lower) else { continue }
            let word = String(lower[r])
            if let first = word.first, first.unicodeScalars.first.map({ $0.value >= 0x4E00 && $0.value <= 0x9FFF }) == true {
                let letters = Array(word)
                if letters.count == 1 { continue }
                for i in 0..<(letters.count - 1) {
                    let token = String(letters[i...i+1])
                    if !stop.contains(token) { tokens.insert(token) }
                }
            } else if !stop.contains(word), word.count > 2 || word.first?.isNumber == true {
                tokens.insert(word)
            }
        }
        return tokens
    }

    nonisolated static func excerpt(in body: String, for fact: String) -> String? {
        let wanted = terms(fact)
        guard !wanted.isEmpty else { return nil }
        let ranges = boundaries(body, clauses: false)
        guard !ranges.isEmpty else { return nil }
        var best: String?
        var bestScore = 0
        for i in ranges.indices {
            // Consider adjacent sentences so related facts can span a PDF line break.
            for j in i..<min(i + 3, ranges.count) {
                let range = ranges[i].lowerBound..<ranges[j].upperBound
                let candidate = String(body[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard candidate.count <= 800 else { break }
                let overlap = wanted.intersection(terms(candidate))
                let score = overlap.reduce(0) { $0 + ($1.first?.isNumber == true ? 5 : 1) }
                if score > bestScore || (score == bestScore && score > 0 && candidate.count < (best?.count ?? Int.max)) {
                    best = candidate
                    bestScore = score
                }
            }
        }
        // A single short word or one Chinese bigram is insufficient evidence.
        guard let best else { return nil }
        let overlap = wanted.intersection(terms(best))
        guard overlap.count >= 2 || overlap.contains(where: { $0.first?.isNumber == true || $0.count >= 4 }) else { return nil }
        return best
    }
}
