import Foundation
import Testing
@testable import MeetingVoiceAssistant

struct ReportLinksTests {
    @Test func readableLinksPreserveMarkdownAndPunctuation() {
        let input = "**见** https://example.com/a。 [报告](https://example.org/r) | https://example.net"
        let rendered = ReportLinks.readableMarkdown(input)
        #expect(rendered == "**见** [example.com](https://example.com/a)。 [报告](https://example.org/r) | [example.net](https://example.net)")
        #expect(ReportLinks.readableMarkdown("<https://example.com>") == "[example.com](https://example.com)")
    }

    @Test func sourcesDeduplicateAndPreferTitles() {
        let sources = ReportLinks.sources(in: "https://example.com/a#one [研究报告](https://example.com/a#two) https://example.org")
        #expect(sources.count == 2)
        #expect(sources.first?.title == "研究报告")
        #expect(sources.last?.title == "example.org")
    }

    @Test func removesSourceListsWithoutDroppingProse() {
        let input = "# 标题\n正文\n## 来源\n- [报告](https://example.com)\n说明仍然有效。\n## 结论\n保留结论。\n## References\n1. https://example.org"
        let cleaned = ReportLinks.removingSourceSections(input)
        #expect(cleaned.contains("正文"))
        #expect(cleaned.contains("## 来源"))
        #expect(cleaned.contains("说明仍然有效。"))
        #expect(cleaned.contains("## 结论"))
        #expect(!cleaned.contains("https://example.com"))
        #expect(!cleaned.contains("References"))
    }

    @Test @MainActor func URLLabelsAndPlainReferenceHeadings() {
        let body = "中文 [https://example.org/a](https://example.org/a) 文末"
        let rendered = ResearchMarkdownView.inline(body)
        #expect(String(rendered.characters) == "中文 example.org 文末")
        #expect(rendered.runs.contains { $0.link?.absoluteString == "https://example.org/a" })
        #expect(ReportLinks.removingSourceSections("正文\n**来源：**\n- https://example.org") == "正文")
    }

    @Test func labeledSourcesKeepTheirNamesAtTheEnd() {
        let input = "正文\n## 参考资料\n- 公司公告：https://example.com/notice\n- [访谈](https://example.org)"
        #expect(ReportLinks.removingSourceSections(input) == "正文")
        #expect(ReportLinks.sources(in: input).map(\.title) == ["公司公告", "访谈"])
    }

    @Test func rejectsUnsafeLinks() {
        for value in ["javascript:alert(1)", "file:///tmp/test", "https://user:pass@example.com", "https:///path"] {
            if let url = URL(string: value) { #expect(!ReportLinks.isPublicLink(url)) }
        }
        #expect(ReportLinks.sources(in: "https://user:pass@example.com").isEmpty)
        #expect(ReportLinks.isPublicLink(URL(string: "https://example.com")!))
    }
}
