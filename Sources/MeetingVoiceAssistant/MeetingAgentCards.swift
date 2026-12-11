import AppKit
import NaturalLanguage
import OSLog
import SwiftUI

struct MeetingAgentCards: View {
    private static let log = Logger(subsystem: "com.yiang.meeting-voice-assistant", category: "ResearchStream")
    @ObservedObject var agent: MeetingAgentStore
    @State private var selectedID: UUID?

    var body: some View {
        let selected = agent.cards.first { $0.id == selectedID } ?? agent.cards.first
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { tabs in
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(agent.cards) { card in
                            Button {
                                selectedID = card.id
                            } label: {
                                HStack(spacing: 6) {
                                    Text(card.title).lineLimit(1).truncationMode(.tail).frame(maxWidth: 180)
                                    Text(status(card.status)).foregroundStyle(.secondary)
                                }
                                .font(MeetingTypography.control)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .background(selected?.id == card.id ? Color.accentColor.opacity(0.15) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                            .id(card.id)
                            .help(card.title)
                            .accessibilityAddTraits(selected?.id == card.id ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
                .onChange(of: agent.cards.map(\.id)) { old, new in
                    if let added = new.first(where: { !old.contains($0) }) { selectedID = added }
                }
                .onChange(of: selected?.id) { _, id in
                    if let id { tabs.scrollTo(id, anchor: .center) }
                }
            }
            Divider()
            if let selected {
                ScrollView {
                    detail(selected).padding(16)
                }
                .id(selected.id)
            }
        }
    }

    @ViewBuilder
    private func detail(_ card: MeetingAgentStore.Card) -> some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if let updates = card.meetingUpdates, !updates.isEmpty {
                DisclosureGroup("会中新增线索") {
                    Text(updates.joined(separator: "\n"))
                        .font(MeetingTypography.body)
                        .textSelection(.enabled)
                }
            }
            if card.candidateID != nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("我的要求")
                        .font(MeetingTypography.controlEmphasis)
                        .foregroundStyle(.secondary)
                    Text(card.title)
                        .font(MeetingTypography.body)
                        .textSelection(.enabled)
                    if let note = card.displayedCandidateNote {
                        Text(note)
                            .font(MeetingTypography.body)
                            .textSelection(.enabled)
                    }
                }
                .padding(12)
                .frame(maxWidth: 440, alignment: .leading)
                .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                .padding(.leading, 32)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            ForEach(Self.displayMessages(for: card)) { message in
                if message.user {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(message.id == card.messages.first(where: \.user)?.id ? "我的要求" : "继续研究")
                            .font(MeetingTypography.controlEmphasis)
                            .foregroundStyle(.secondary)
                        Text(message.text)
                            .font(MeetingTypography.body)
                            .textSelection(.enabled)
                    }
                    .padding(12)
                    .frame(maxWidth: 440, alignment: .leading)
                    .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.leading, 32)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    MeetingResearchReportCard(markdown: message.text, fallbackTitle: card.title)
                        .equatable()
                }
            }
            if card.isActive, let current = card.steps.last(where: { $0.ended == nil }) {
                stepLabel(current)
            } else if card.status == "running" {
                Text("正在整理报告").font(MeetingTypography.caption).foregroundStyle(.secondary)
            }
            if !card.isActive {
                let failedTools = card.steps.filter {
                    card.supersededStepIDs?.contains($0.id) != true
                        && ["timeout", "unavailable", "input_rejected"].contains($0.status)
                }
                ForEach(failedTools) { step in
                    VStack(alignment: .leading, spacing: 3) {
                        Label("\(step.title) · \(status(step.status))", systemImage: "exclamationmark.circle")
                            .font(MeetingTypography.caption)
                            .foregroundStyle(.secondary)
                        if step.name == "remember", let reason = step.evidence {
                            Text(reason)
                                .font(MeetingTypography.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            if !card.steps.isEmpty {
                DisclosureGroup("研究过程") {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(card.steps.filter { card.supersededStepIDs?.contains($0.id) != true }) { step in
                            DisclosureGroup {
                                if let evidence = step.evidence { ResearchMarkdownView(markdown: evidence).equatable() }
                            } label: { stepLabel(step) }
                        }
                    }
                }
                .font(MeetingTypography.caption)
                .foregroundStyle(.secondary)
            }
            if let error = card.error {
                Text(error).font(MeetingTypography.body).foregroundStyle(.orange)
            }
            HStack {
                if card.isActive {
                    Button("停止任务") { agent.cancel(card.id) }
                } else {
                    if ["failed", "partial", "timeout", "interrupted"].contains(card.status) {
                        Button("重试任务") { agent.retry(card.id) }
                    }
                    Button("继续对话") { agent.resume(card.id) }
                }
                if agent.canUndo(card.id) {
                    Button("撤销修改") { agent.undoEdit(card.id) }
                }
            }
            .controlSize(.large)
            .font(MeetingTypography.bodyEmphasis)
        }
        .padding(.top, 6)
    }

    static func displayMessages(for card: MeetingAgentStore.Card) -> [MeetingAgentStore.Message] {
        let initialCandidatePromptID = card.candidateID == nil ? nil : card.messages.first(where: \.user)?.id
        return card.messages.enumerated().compactMap { index, message in
            guard message.user || index >= (card.firstCurrentReportIndex ?? 0) else { return nil }
            if let initialCandidatePromptID, message.id == initialCandidatePromptID { return nil }
            return message
        }
    }

    private func stepLabel(_ step: MeetingAgentStore.Step) -> some View {
        TimelineView(.animation(minimumInterval: 1, paused: step.ended != nil)) { time in
            let elapsed = max(0, Int((step.ended ?? time.date).timeIntervalSince(step.began)))
            Text("\(step.title) · \(status(step.status)) · \(elapsed) 秒")
                .font(MeetingTypography.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func status(_ raw: String) -> String {
        switch raw {
        case "queued": "排队"
        case "running": "执行中"
        case "completed": "完成"
        case "retried": "已重试"
        case "partial": "部分完成"
        case "timeout": "超时"
        case "input_rejected": "输入未通过"
        case "cancelled": "已取消"
        case "interrupted": "已中断"
        case "failed": "失败"
        default: "不可用"
        }
    }
}

private struct MeetingResearchReportCard: View, Equatable {
    let markdown: String
    let fallbackTitle: String
    @State private var preview: ResearchReportPreview?
    @State private var showsReport = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown == rhs.markdown && lhs.fallbackTitle == rhs.fallbackTitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Pi · 研究结果")
                        .font(MeetingTypography.controlEmphasis)
                        .foregroundStyle(.secondary)
                    Text(preview?.title ?? fallbackTitle)
                        .font(MeetingTypography.paneTitle)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)
                Button("复制 Markdown", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(markdown, forType: .string)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("复制完整研究结果")
            }
            if let preview {
                if !preview.summary.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("摘要").font(MeetingTypography.controlEmphasis)
                        ForEach(Array(preview.summary.enumerated()), id: \.offset) { _, paragraph in
                            reportText(paragraph)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                }
                ForEach(preview.highlights, id: \.label) { highlight in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(highlight.label)
                            .font(MeetingTypography.controlEmphasis)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 54, alignment: .leading)
                        reportText(highlight.text)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                }
                if !preview.sources.isEmpty {
                    DisclosureGroup("来源 · \(preview.sources.count) 项") {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(preview.sources, id: \.self) { link in
                                Link(link.host() ?? "来源", destination: link)
                                    .help(link.absoluteString)
                            }
                        }
                        .padding(.top, 5)
                    }
                    .font(MeetingTypography.control)
                }
            }
            DisclosureGroup("完整报告", isExpanded: $showsReport) {
                if showsReport {
                    ResearchMarkdownView(markdown: markdown).equatable().padding(.top, 8)
                }
            }
            .font(MeetingTypography.controlEmphasis)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.09))
                .allowsHitTesting(false)
        }
        .environment(\.openURL, OpenURLAction { url in
            ResearchReportPreview.isPublicLink(url) ? .systemAction : .discarded
        })
        .task(id: markdown) {
            let source = markdown
            let title = fallbackTitle
            preview = nil
            let result = await Task.detached(priority: .utility) {
                ResearchReportPreview(markdown: source, fallbackTitle: title)
            }.value
            guard !Task.isCancelled else { return }
            preview = result
            if result.summary.isEmpty && result.highlights.isEmpty { showsReport = true }
        }
    }

    private func reportText(_ text: String) -> some View {
        let rendered = (try? AttributedString(markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        return Text(rendered).font(MeetingTypography.body).textSelection(.enabled)
    }
}

private struct ResearchReportPreview: Sendable {
    struct Highlight: Sendable {
        let label: String
        let text: String
    }

    let title: String
    let summary: [String]
    let highlights: [Highlight]
    let sources: [URL]

    init(markdown: String, fallbackTitle: String) {
        var headings: [String] = []
        var sections: [String: [String]] = [:]
        var opening: [String] = []
        var section: String?
        for block in ResearchMarkdownBlock.parse(markdown) {
            switch block {
            case let .text(.heading, heading):
                headings.append(heading)
                section = Self.sectionLabel(heading)
            case let .text(.body, body), let .text(.quote, body):
                if let section {
                    sections[section, default: []].append(body)
                } else if headings.count <= 1, opening.count < 4 {
                    opening.append(body)
                }
            default: break
            }
        }

        let heading = headings.first
        title = heading.flatMap { Self.sectionLabel($0) == nil ? $0 : nil } ?? fallbackTitle
        var summarySource = sections["摘要"] ?? sections["结论"] ?? opening
        if Self.sentenceCount(in: summarySource) < 2 {
            for paragraph in (sections["结论"] ?? []) + opening where !summarySource.contains(paragraph) {
                summarySource.append(paragraph)
                if Self.sentenceCount(in: summarySource) >= 3 { break }
            }
        }
        let paragraphs = Self.excerpt(summarySource, sentenceLimit: 4)
        summary = paragraphs
        highlights = ["结论", "主要风险", "下一步"].compactMap { label in
            guard let content = sections[label] else { return nil }
            let excerpt = Self.excerpt(content, sentenceLimit: 2)
            guard !excerpt.isEmpty, !paragraphs.starts(with: excerpt) else { return nil }
            return Highlight(label: label, text: excerpt.joined(separator: "\n"))
        }
        var seen = Set<URL>()
        sources = Array(markdown.matches(of: /https?:\/\/[^\s)\]<>"|」』\x60]+/).compactMap { match -> URL? in
            let value = String(match.0).trimmingCharacters(in: CharacterSet(charactersIn: "。，；,.;"))
            guard let url = URL(string: value), Self.isPublicLink(url), seen.insert(url).inserted else { return nil }
            return url
        }.prefix(8))
    }

    static func isPublicLink(_ url: URL) -> Bool {
        ["https", "http"].contains(url.scheme?.lowercased() ?? "") &&
            url.host() != nil && url.user == nil && url.password == nil
    }

    private static func sectionLabel(_ heading: String) -> String? {
        let heading = heading.lowercased()
        if ["摘要", "概览", "概要", "summary", "overview"].contains(where: heading.contains) { return "摘要" }
        if ["风险", "risk"].contains(where: heading.contains) { return "主要风险" }
        if ["下一步", "建议", "next step", "recommendation"].contains(where: heading.contains) { return "下一步" }
        if ["结论", "发现", "conclusion", "finding", "takeaway"].contains(where: heading.contains) { return "结论" }
        return nil
    }

    private static func excerpt(_ paragraphs: [String], sentenceLimit: Int) -> [String] {
        var remaining = sentenceLimit
        let tokenizer = NLTokenizer(unit: .sentence)
        return paragraphs.prefix(6).compactMap { paragraph in
            guard remaining > 0 else { return nil }
            tokenizer.string = paragraph
            var end = paragraph.startIndex
            tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { range, _ in
                end = range.upperBound
                remaining -= 1
                return remaining > 0
            }
            guard end != paragraph.startIndex else { return nil }
            return String(paragraph[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func sentenceCount(in paragraphs: [String]) -> Int {
        let tokenizer = NLTokenizer(unit: .sentence)
        return paragraphs.reduce(0) { count, paragraph in
            tokenizer.string = paragraph
            return count + tokenizer.tokens(for: paragraph.startIndex..<paragraph.endIndex).count
        }
    }
}
