import Foundation
import MeetingCore

struct CaptionReadingRow: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let segment: SubtitleSegmentIdentity
        let index: Int
    }

    let id: ID
    let text: String
}

enum CaptionReadingRows {
    static func characterRange(_ selection: NSRange, in text: String) -> Range<String.Index>? {
        guard selection.location >= 0, selection.length > 0,
              selection.location <= text.utf16.count,
              selection.length <= text.utf16.count - selection.location,
              let range = Range(selection, in: text),
              text.indices.contains(range.lowerBound),
              range.upperBound == text.endIndex || text.indices.contains(range.upperBound) else { return nil }
        return range
    }

    static func termRange(_ selection: NSRange, in text: String, selected: String, trimmed: String) -> Range<String.Index>? {
        guard !trimmed.isEmpty, let range = characterRange(selection, in: text),
              text[range] == selected,
              let term = text.range(of: trimmed, options: .literal, range: range) else { return nil }
        return characterRange(NSRange(term, in: text), in: text)
    }

    static func selectedCaption(
        _ selection: NSRange, text: String, rows: [CommittedSubtitle]
    ) -> (row: CommittedSubtitle, range: NSRange)? {
        guard selection.location >= 0, selection.length > 0,
              selection.location <= text.utf16.count,
              selection.length <= text.utf16.count - selection.location else { return nil }
        var start = 0
        for row in rows {
            let length = row.originalText.utf16.count
            if selection.location >= start, NSMaxRange(selection) <= start + length {
                let range = NSRange(location: selection.location - start, length: selection.length)
                guard characterRange(range, in: row.originalText) != nil else { return nil }
                return (row, range)
            }
            start += length + 1
        }
        return nil
    }

    static func draftRanges(in text: String, rows: [CaptionReadingRow]) -> [NSRange] {
        var start = text.startIndex
        return rows.map { row in
            guard let range = text.range(of: row.text, options: .literal, range: start..<text.endIndex) else {
                return NSRange(location: NSNotFound, length: 0)
            }
            start = range.upperBound
            return NSRange(range, in: text)
        }
    }

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "mx", "dr", "prof", "rev", "sr", "jr", "st",
        "vs", "etc", "e.g", "i.e", "a.m", "p.m", "no", "fig", "eq", "vol",
        "inc", "ltd", "corp", "co", "dept", "approx", "et", "al", "jan", "feb",
        "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    static func make(text: String, segment: SubtitleSegmentIdentity) -> [CaptionReadingRow] {
        sentenceParts(in: text).enumerated().map { entry in
            CaptionReadingRow(id: .init(segment: segment, index: entry.offset), text: entry.element)
        }
    }

    static func recentText(_ text: String, maximumCharacters: Int = 110) -> String {
        guard maximumCharacters > 1, text.count > maximumCharacters else { return text }
        return "…" + String(text.suffix(maximumCharacters - 1))
    }

    static func sentenceParts(in text: String, includeTrailingFragment: Bool = true) -> [String] {
        var parts: [String] = []
        var sentenceStart = text.startIndex
        var cursor = text.startIndex

        while cursor < text.endIndex {
            let mark = text[cursor]
            var longClause = false
            if (mark == "，" || mark == ","), text.distance(from: sentenceStart, to: cursor) >= 72 {
                let next = text.index(after: cursor)
                let insideNumber = mark == "," && text[text.index(before: cursor)].isNumber
                    && next < text.endIndex && text[next].isNumber
                longClause = !insideNumber
            }
            guard isTerminator(mark) || longClause,
                  text[cursor] != "." || !isAbbreviationPeriod(in: text, at: cursor)
            else {
                cursor = text.index(after: cursor)
                continue
            }

            var sentenceEnd = longClause ? text.index(after: cursor) : cursor
            while sentenceEnd < text.endIndex, isTerminator(text[sentenceEnd]) {
                sentenceEnd = text.index(after: sentenceEnd)
            }
            while sentenceEnd < text.endIndex, isSentenceCloser(text[sentenceEnd]) {
                sentenceEnd = text.index(after: sentenceEnd)
            }

            append(text[sentenceStart..<sentenceEnd], to: &parts)
            sentenceStart = sentenceEnd
            cursor = sentenceEnd
        }

        if includeTrailingFragment {
            append(text[sentenceStart..<text.endIndex], to: &parts)
        }
        return parts
    }

    private static func append(_ text: Substring, to parts: inout [String]) {
        let part = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !part.isEmpty {
            parts.append(part)
        }
    }

    private static func isAbbreviationPeriod(in text: String, at period: String.Index) -> Bool {
        guard period > text.startIndex else { return false }
        let previous = text[text.index(before: period)]
        let afterPeriod = text.index(after: period)
        let next = afterPeriod < text.endIndex ? text[afterPeriod] : nil

        if previous.isNumber, next?.isNumber == true {
            return true
        }
        if previous.isASCII, previous.isLetter, let next, next.isASCII, next.isLetter {
            return true
        }

        var tokenStart = period
        while tokenStart > text.startIndex {
            let previousIndex = text.index(before: tokenStart)
            let character = text[previousIndex]
            guard character.isLetter || character == "." else { break }
            tokenStart = previousIndex
        }

        let token = text[tokenStart..<period].lowercased()
        if abbreviations.contains(token) {
            return true
        }

        let dottedInitials = token.split(separator: ".")
        if dottedInitials.count > 1,
           dottedInitials.allSatisfy({ $0.count == 1 && $0.first?.isLetter == true }) {
            return true
        }

        if token.count == 1,
           token.first?.isLetter == true,
           let nextWordCharacter = nextNonWhitespaceCharacter(in: text, after: afterPeriod),
           nextWordCharacter.isUppercase {
            return true
        }

        return false
    }

    private static func nextNonWhitespaceCharacter(in text: String, after index: String.Index) -> Character? {
        var cursor = index
        while cursor < text.endIndex {
            let character = text[cursor]
            if !character.isWhitespace {
                return character
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func isTerminator(_ character: Character) -> Bool {
        ".!?…。！？".contains(character)
    }

    private static func isSentenceCloser(_ character: Character) -> Bool {
        ")]}>»”’\"'」』】）〕〉》".contains(character)
    }
}
