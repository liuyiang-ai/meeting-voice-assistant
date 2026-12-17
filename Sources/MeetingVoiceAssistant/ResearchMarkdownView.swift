import Foundation
import OSLog
import SwiftUI

struct ResearchMarkdownView: View, Equatable {
    let markdown: String
    @State private var parsedMarkdown = ""
    @State private var blocks: [ResearchMarkdownBlock] = []

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.markdown == rhs.markdown }

    private var visibleBlocks: [ResearchMarkdownBlock] {
        parsedMarkdown == markdown ? blocks : []
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(Array(visibleBlocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .text(style, content):
                    Text(style == .code ? AttributedString(content) : Self.inline(content))
                        .font(font(for: style))
                        .foregroundStyle(style == .quote ? Color.secondary : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case let .table(header, rows):
                    DisclosureGroup {
                        ScrollView(.horizontal) {
                            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                                tableRow(header, header: true)
                                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                    tableRow(row, header: false)
                                }
                            }
                        }
                        .defaultScrollAnchor(.leading)
                    } label: {
                        Text(Self.inline(header.joined(separator: " · ")))
                            .font(MeetingTypography.bodyEmphasis)
                            .lineLimit(1)
                    }
                    .padding(8)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host() != nil, url.user == nil, url.password == nil else { return .discarded }
            return .systemAction
        })
        .task(id: markdown) {
            let source = markdown
            let parsed = await Task.detached(priority: .utility) {
                ResearchMarkdownBlock.parse(source)
            }.value
            guard !Task.isCancelled else { return }
            blocks = parsed
            parsedMarkdown = source
        }
    }

    private func tableRow(_ cells: [String], header: Bool) -> some View {
        GridRow {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                Text(Self.inline(cell))
                    .font(header ? MeetingTypography.bodyEmphasis : MeetingTypography.control)
                    .frame(minWidth: 70, maxWidth: 240, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(7)
                    .background(Color.primary.opacity(header ? 0.07 : 0.025))
            }
        }
    }

    private func font(for style: ResearchMarkdownBlock.Style) -> Font {
        return switch style {
        case .heading: MeetingTypography.sectionTitle
        case .code: .system(size: MeetingTypography.bodySize, design: .monospaced)
        case .body, .quote: MeetingTypography.body
        }
    }

    static func inline(_ text: String) -> AttributedString {
        let readable = ReportLinks.readableMarkdown(text)
        return (try? AttributedString(markdown: readable,
                               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(readable)
    }
}

enum ResearchMarkdownBlock: Equatable, Sendable {
    private static let log = Logger(subsystem: "com.yiang.meeting-voice-assistant", category: "ResearchStream")
    enum Style: Equatable, Sendable { case body, heading, code, quote }

    case text(Style, String)
    case table([String], [[String]])

    static func parse(_ markdown: String) -> [Self] {
        let began = DispatchTime.now().uptimeNanoseconds
        defer {
            let elapsed = (DispatchTime.now().uptimeNanoseconds - began) / 1_000
            Self.log.debug("markdownParseUs=\(elapsed) bytes=\(markdown.utf8.count)")
        }
        let lines = markdown.components(separatedBy: .newlines)
        var output: [Self] = []
        var index = 0
        var inCode = false
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            index += 1
            if line.hasPrefix("```") { inCode.toggle(); continue }
            if inCode {
                output.append(.text(.code, lines[index - 1]))
            } else if line.isEmpty {
                continue
            } else if index < lines.count,
                      let header = tableCells(line),
                      let separator = tableCells(lines[index]),
                      separator.count == header.count,
                      separator.allSatisfy(isTableSeparator) {
                index += 1
                var rows: [[String]] = []
                while index < lines.count, let row = tableCells(lines[index]) {
                    rows.append(Array((row + Array(repeating: "", count: header.count)).prefix(header.count)))
                    index += 1
                }
                output.append(.table(header, rows))
            } else if let heading = line.firstMatch(of: /^#{1,6}\s+(.+)$/) {
                output.append(.text(.heading, String(heading.1)))
            } else if line.hasPrefix("> ") {
                output.append(.text(.quote, String(line.dropFirst(2))))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                output.append(.text(.body, "• " + line.dropFirst(2)))
            } else {
                output.append(.text(.body, line))
            }
        }
        return output
    }

    private static func tableCells(_ line: String) -> [String]? {
        var parts: [String] = []
        var cell = ""
        var escaped = false
        for character in line.trimmingCharacters(in: .whitespaces) {
            if escaped {
                if character != "|" { cell.append("\\") }
                cell.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                parts.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        parts.append(cell.trimmingCharacters(in: .whitespaces))
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return parts.count > 1 ? parts : nil
    }

    private static func isTableSeparator(_ cell: String) -> Bool {
        let dashes = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return dashes.count >= 3 && dashes.allSatisfy { $0 == "-" }
    }
}
