import Testing
@testable import MeetingVoiceAssistant

struct ClaimTextTests {
    @Test func testChineseClausesAndProtectedNumbers() {
        let parts = ClaimText.split("公司收入达到1,250.5万元，利润增长12.5%；研发投入增加。")
        #expect(parts.count == 3)
        #expect(parts[0].contains("1,250.5"))
        #expect(parts[1].contains("12.5%"))
    }

    @Test func testGroupsAndConditions() {
        let parts = ClaimText.split("公司发布计划（含甲、乙；丙），截至2026年12月仅适用于试点。")
        #expect(parts.count == 1)
        #expect(parts[0].contains("截至2026年12月"))
    }

    @Test func testEnglishPredicates() {
        let parts = ClaimText.split("Revenue increased 12.5% and reached $1,250 in 2026.")
        #expect(parts.count == 2)
        #expect(parts[1].hasPrefix("and reached"))
    }

    @Test func testExcerptPreservesOriginalPDFText() {
        let body = "会议议程。\n公司营业收入达到\n1,250.5 万元，同比增长12.5%。\n其他事项另行通知。"
        let excerpt = ClaimText.excerpt(in: body, for: "公司营业收入达到1,250.5万元")
        #expect(excerpt == "公司营业收入达到\n1,250.5 万元，同比增长12.5%。")
        if let excerpt { #expect(body.contains(excerpt)) }
    }

    @Test func testUnrelatedAndLengthLimit() {
        #expect(ClaimText.excerpt(in: "天气晴朗，适合出行。", for: "Revenue increased 25%") == nil)
        let body = String(repeating: "无关内容", count: 210) + "。 Revenue rose 25%."
        let excerpt = ClaimText.excerpt(in: body, for: "Revenue rose 25%")
        #expect(excerpt == "Revenue rose 25%.")
        #expect((excerpt?.count ?? 801) <= 800)
    }
}
