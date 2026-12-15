import MeetingCore
import Testing
@testable import MeetingVoiceAssistant

struct CaptionParagraphCacheTests {
    private func row(_ id: Int, _ text: String, speaker: String? = nil, generation: UInt64 = 1) -> CommittedSubtitle {
        CommittedSubtitle(identity: .init(generation: generation, segmentID: String(id)),
                          originalText: text, speaker: speaker)
    }

    private func grouped(_ rows: [CommittedSubtitle]) -> [[CommittedSubtitle]] {
        var result: [[CommittedSubtitle]] = []
        for row in rows where !row.originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let previous = result.last,
               previous.count < 4,
               previous.first?.identity.generation == row.identity.generation,
               previous.first?.speaker == row.speaker,
               previous.reduce(row.originalText.count, { $0 + $1.originalText.count }) <= 260 {
                result[result.count - 1].append(row)
            } else {
                result.append([row])
            }
        }
        return result
    }

    @Test func groupingPreservesBoundariesAndNavigationIdentities() {
        let cache = CaptionParagraphCache()
        let rows = [row(0, " \n"), row(1, String(repeating: "a", count: 259)), row(2, "b"),
                    row(3, "c"), row(4, "d", speaker: "A"), row(5, "e", speaker: "A"),
                    row(6, "f", speaker: "A", generation: 2), row(7, "g", speaker: "A", generation: 2),
                    row(8, "h", speaker: "A", generation: 2), row(9, "i", speaker: "A", generation: 2),
                    row(10, "j", speaker: "A", generation: 2), row(11, String(repeating: "😊", count: 261))]
        let result = cache.paragraphs(older: Array(rows.prefix(5)), current: Array(rows.dropFirst(5)))
        #expect(result == grouped(rows))
        #expect(result.map { $0.map(\.identity.segmentID) } == [["1", "2"], ["3"], ["4", "5"], ["6", "7", "8", "9"], ["10"], ["11"]])
    }

    @Test func unchangedSnapshotsAndAppendReuseHistory() {
        let cache = CaptionParagraphCache()
        let older = (0..<1000).map { row($0, "历史") }
        var current = (1000..<1005).map { row($0, "当前") }
        _ = cache.paragraphs(older: older, current: current)
        for _ in 0..<5 {
            #expect(cache.paragraphs(older: older, current: current) == grouped(older + current))
            #expect(cache.lastComparedRowCount == 0)
            #expect(cache.lastRecomputedRowCount == 0)
        }
        current.append(row(1005, "追加"))
        #expect(cache.paragraphs(older: older, current: current) == grouped(older + current))
        #expect(cache.lastComparedRowCount == 5)
        #expect(cache.lastRecomputedRowCount == 2)
    }

    @Test func editsPrependResetAndTranslationsMatchFullGrouping() {
        let cache = CaptionParagraphCache()
        var older = [row(2, "甲"), row(3, "乙")]
        var current = [row(4, "丙"), row(5, "丁"), row(6, "戊"), row(7, "己")]
        func check() {
            #expect(cache.paragraphs(older: older, current: current) == grouped(older + current))
        }
        check()
        current[1].speaker = "B"
        check()
        current[2].originalText = " \n"
        check()
        current[0].translation = .init(text: "translated", targetLanguage: .english,
                                       sourceOriginalVersion: 1, requestVersion: 3)
        check()
        older[0].originalText = String(repeating: "长", count: 260)
        check()
        older.insert(contentsOf: [row(0, "更早"), row(1, "更早二")], at: 0)
        check()
        older.append(current.removeFirst())
        check()
        current.removeLast()
        check()
        older = []
        current = []
        check()
        current = [row(4, "新会话", generation: 2), row(5, "同代", generation: 2)]
        check()
    }

    @Test func changesAtEveryPositionMatchFullGrouping() {
        let cache = CaptionParagraphCache()
        let base = (0..<30).map { row($0, $0 % 6 == 0 ? " " : String(repeating: "字", count: $0 * 13),
                                     speaker: $0 % 3 == 0 ? "A" : nil, generation: $0 < 15 ? 1 : 2) }
        for index in base.indices {
            var edited = base
            _ = cache.paragraphs(older: Array(base.prefix(12)), current: Array(base.dropFirst(12)))
            edited[index].originalText = index % 2 == 0 ? "" : "修改"
            edited[index].speaker = "C"
            #expect(cache.paragraphs(older: Array(edited.prefix(12)), current: Array(edited.dropFirst(12))) == grouped(edited))
        }
    }

    @Test func replacingLeadingWhitespaceAndShrinkingBeforeFirstParagraph() {
        let cache = CaptionParagraphCache()
        _ = cache.paragraphs(older: [], current: [row(0, " "), row(1, "\n"), row(2, "正文")])
        let replacement = [row(0, "新")]
        #expect(cache.paragraphs(older: [], current: replacement) == grouped(replacement))
    }
}
