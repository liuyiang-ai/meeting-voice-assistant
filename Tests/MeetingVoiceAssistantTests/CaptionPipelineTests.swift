import Foundation
import MeetingCapture
import MeetingCore
import Testing
@testable import MeetingVoiceAssistant

@MainActor
struct CaptionPipelineTests {
    @Test
    func researchBatchRetainsDistinctNamesBeyondTheFormerLimit() throws {
        let names = ["甲公司", "乙公司", "丙公司", "卢卡斯影业", "梦工厂"]
        let caption = names.joined(separator: "、")
        let hints = names.map { SubtitleTranslationClient.ResearchHint(mention: $0, topic: $0, kind: "公司") }
        let response = String(decoding: try JSONEncoder().encode(hints), as: UTF8.self)
        let accepted = SubtitleTranslationClient.verifiedHints(response, source: caption, lines: [caption])
        #expect(accepted?.map(\.mention) == names)
    }

    @Test
    func crossSentenceResearchEvidenceRequiresMatchingOriginalQuotes() throws {
        let lines = ["甲公司否认收购乙公司。", "丙公司才是买方，双方昨天签约。"]
        let source = lines.joined(separator: "\n")
        let output = """
        [{"mention":"丙公司签约收购乙公司","topic":"丙公司收购乙公司","kind":"事件","actor":"丙公司","counterparty":"乙公司",
        "evidence":[{"line":0,"quote":"乙公司"},{"line":1,"quote":"丙公司才是买方"}]}]
        """
        let hints = try #require(SubtitleTranslationClient.verifiedHints(output, source: source, lines: lines))
        #expect(hints.first?.evidence?.map(\.line) == [0, 1])
        let wrongQuote = output.replacingOccurrences(of: "丙公司才是买方", with: "甲公司才是买方")
        #expect(SubtitleTranslationClient.verifiedHints(wrongQuote, source: source, lines: lines) == nil)
        let wrongIndex = output.replacingOccurrences(of: "\"line\":1", with: "\"line\":2")
        #expect(SubtitleTranslationClient.verifiedHints(wrongIndex, source: source, lines: lines) == nil)
    }

    @Test
    func completedResearchSelectionReusesOnlyFormattingAndSentenceEndChanges() throws {
        let meeting = UUID()
        let identity = SubtitleSegmentIdentity(generation: 1, segmentID: "selection-cache")
        let original = "丙公司才是乙公司的买方，双方昨天签约。"
        let formatted = "丙公司 才是乙公司的买方，双方昨天签约！"
        let hint = SubtitleTranslationClient.ResearchHint(
            mention: "丙公司", topic: "丙公司收购乙公司", kind: "事件",
            captionEvidence: [.init(identity: identity, originalVersion: 1, quote: "丙公司才是乙公司的买方，")]
        )
        var cache = SubtitleStore.CompletedResearchSelectionCache()
        cache.recordCompleted(meetingID: meeting, identity: identity, sourceVersion: 1,
                              sourceText: original, hints: [hint])

        #expect(cache.reuseCompleted(meetingID: UUID(), identity: identity, sourceVersion: 2,
                                     sourceText: formatted) == nil)
        let otherGeneration = SubtitleSegmentIdentity(generation: 2, segmentID: identity.segmentID)
        #expect(cache.reuseCompleted(meetingID: meeting, identity: otherGeneration, sourceVersion: 2,
                                     sourceText: formatted) == nil)
        let reusedResult = cache.reuseCompleted(meetingID: meeting, identity: identity,
                                                sourceVersion: 2, sourceText: formatted)
        let reused = try #require(reusedResult)
        let evidence = try #require(reused.first?.captionEvidence?.first)
        #expect(evidence.originalVersion == 2)
        #expect(formatted.contains(evidence.quote))

        #expect(cache.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 3,
                                     sourceText: "丙公司不是乙公司的买方，双方昨天签约！") == nil)

        var incomplete = SubtitleStore.CompletedResearchSelectionCache()
        #expect(incomplete.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 2,
                                          sourceText: formatted) == nil)
    }

    @Test
    func researchSelectionNormalizationPreservesNegationSeparatorsAndAsciiSymbols() {
        let meeting = UUID()
        let identity = SubtitleSegmentIdentity(generation: 1, segmentID: "punctuation-cache")
        var cache = SubtitleStore.CompletedResearchSelectionCache()
        cache.recordCompleted(meetingID: meeting, identity: identity, sourceVersion: 1,
                              sourceText: "甲公司没有收购乙公司，而是丙公司签约。", hints: [])
        #expect(cache.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 2,
                                     sourceText: "甲公司没有收购乙公司；而是丙公司签约！") == nil)

        cache.recordCompleted(meetingID: meeting, identity: identity, sourceVersion: 3,
                              sourceText: "团队采用 C++，版本 3.14 支持 OpenAI。", hints: [])
        #expect(cache.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 4,
                                     sourceText: "团队采用 C++，版本 3.14 支持 OpenAI！")?.isEmpty == true)
        #expect(cache.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 5,
                                     sourceText: "团队采用 C，版本 3.14 支持 OpenAI！") == nil)
        #expect(cache.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 5,
                                     sourceText: "团队采用 C++，版本 314 支持 OpenAI！") == nil)

        cache.recordCompleted(meetingID: meeting, identity: identity, sourceVersion: 6,
                              sourceText: "团队采用 OpenAI。", hints: [])
        #expect(cache.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 7,
                                     sourceText: "团队采用 Open AI！") == nil)

        var multiSentence = SubtitleStore.CompletedResearchSelectionCache()
        multiSentence.recordCompleted(meetingID: meeting, identity: identity, sourceVersion: 1,
                                      sourceText: "先讨论背景。甲公司否认交易。", hints: [])
        #expect(multiSentence.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 2,
                                             sourceText: "先讨论背景！甲公司否认交易！")?.isEmpty == true)
        #expect(multiSentence.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 3,
                                             sourceText: "先讨论背景！甲公司否认交易？") == nil)

        var dottedName = SubtitleStore.CompletedResearchSelectionCache()
        dottedName.recordCompleted(meetingID: meeting, identity: identity, sourceVersion: 1,
                                  sourceText: "U.S.", hints: [])
        #expect(dottedName.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 2,
                                          sourceText: "U.S.!")?.isEmpty == true)
        #expect(dottedName.reuseCompleted(meetingID: meeting, identity: identity, sourceVersion: 3,
                                          sourceText: "US!") == nil)
    }

    @Test
    func researchSelectionReuseRefreshesFormattingOnlyEvidenceAndRejectsChangedContext() throws {
        let meeting = UUID()
        let current = SubtitleSegmentIdentity(generation: 1, segmentID: "event")
        let previous = SubtitleSegmentIdentity(generation: 1, segmentID: "negation")
        let currentText = "丙公司才是乙公司的买方，双方昨天签约。"
        let previousText = "甲公司否认收购乙公司。"
        let hint = SubtitleTranslationClient.ResearchHint(
            mention: "丙公司签约收购乙公司", topic: "丙公司收购乙公司", kind: "事件",
            captionEvidence: [
                .init(identity: previous, originalVersion: 1, quote: "否认收购乙公司"),
                .init(identity: current, originalVersion: 1, quote: "丙公司才是乙公司的买方")
            ]
        )
        var cache = SubtitleStore.CompletedResearchSelectionCache()
        cache.recordCompleted(meetingID: meeting, identity: current, sourceVersion: 1,
            sourceText: currentText, hints: [hint], evidenceSources: [
                previous: .init(sourceVersion: 1, sourceText: previousText)
            ])

        let punctuationOnlyPrevious = "甲公司否认收购乙公司！"
        let sources: [SubtitleSegmentIdentity: SubtitleStore.CompletedResearchSelectionCache.SourceSnapshot] = [
            previous: .init(sourceVersion: 2, sourceText: punctuationOnlyPrevious)
        ]
        let reusedResult = cache.reuseCompleted(meetingID: meeting, identity: current, sourceVersion: 2,
            sourceText: "丙公司 才是乙公司的买方，双方昨天签约！", currentEvidenceSources: sources)
        let reused = try #require(reusedResult)
        #expect(reused[0].captionEvidence?.first(where: { $0.identity == previous })?.originalVersion == 2)
        let previousQuote = try #require(reused[0].captionEvidence?.first(where: { $0.identity == previous })?.quote)
        #expect(punctuationOnlyPrevious.contains(previousQuote))

        let changedPrevious = "甲公司确认已经收购乙公司！"
        let changedSources: [SubtitleSegmentIdentity: SubtitleStore.CompletedResearchSelectionCache.SourceSnapshot] = [
            previous: .init(sourceVersion: 3, sourceText: changedPrevious)
        ]
        #expect(cache.reuseCompleted(meetingID: meeting, identity: current, sourceVersion: 3,
            sourceText: "丙公司才是乙公司的买方，双方昨天签约。", currentEvidenceSources: changedSources) == nil)
    }

    @Test
    func discoveryContextBudgetUsesObservedCacheUsageAndKeepsUnknownStable() {
        let high = SubtitleTranslationClient.ResearchUsage(
            model: "model", promptTokens: 100, cachedPromptTokens: 80, elapsed: .zero
        )
        let low = SubtitleTranslationClient.ResearchUsage(
            model: "model", promptTokens: 100, cachedPromptTokens: 10, elapsed: .zero
        )
        let unknown = SubtitleTranslationClient.ResearchUsage(
            model: "model", promptTokens: 100, cachedPromptTokens: nil, elapsed: .zero
        )
        let invalid = SubtitleTranslationClient.ResearchUsage(
            model: "model", promptTokens: 100, cachedPromptTokens: 120, elapsed: .zero
        )
        #expect(high.cacheHitRate == 0.8)
        #expect(unknown.cacheHitRate == nil)
        #expect(SubtitleTranslationClient.contextItemLimit(after: high, current: 4) == 8)
        #expect(SubtitleTranslationClient.contextItemLimit(after: low, current: 4) == 2)
        #expect(SubtitleTranslationClient.contextItemLimit(after: unknown, current: 6) == 6)
        #expect(SubtitleTranslationClient.contextItemLimit(after: invalid, current: 6) == 6)
    }

    @Test
    func contextualReviewSelectsOnlyReferentialOrMissingTermSentences() {
        let request = TranslationRequest(
            identity: .init(generation: 1, segmentID: "context"),
            sourceOriginalVersion: 1, targetLanguage: .mandarinChinese, requestVersion: 1,
            sourceText: "It plans to expand. It's likely to rain. Manus signed the deal. Revenue grew."
        )
        let indices = SubtitleStore.contextualReviewIndices(
            request, translation: "计划扩张。\n可能会下雨。\n签了合同。\n收入增长。",
            spellings: ["Manus"]
        )
        #expect(indices == [2])

        let withContext = TranslationRequest(
            identity: request.identity, sourceOriginalVersion: 1, targetLanguage: .mandarinChinese, requestVersion: 2,
            sourceText: request.sourceText, recentContext: ["The board discussed Manus and Meta."]
        )
        #expect(SubtitleStore.contextualReviewIndices(
            withContext, translation: "计划扩张。\n可能会下雨。\nManus 签了合同。\n收入增长。",
            spellings: ["Manus"]
        ) == [0])
    }

    @Test
    func speakerWindowOverlapSurvivesModelLabelSwapsWithoutInventingMatches() {
        let old: [MeetingSpeakerSeparation.Turn] = [
            .init(start: 8, end: 12, speaker: "远端 A"),
            .init(start: 12, end: 16, speaker: "远端 B")
        ]
        let current: [MeetingSpeakerSeparation.Turn] = [
            .init(start: 8, end: 11, speaker: "SPEAKER_01"),
            .init(start: 12, end: 16, speaker: "SPEAKER_00"),
            .init(start: 16, end: 20, speaker: "SPEAKER_02")
        ]
        #expect(MeetingSpeakerSeparation.reconcileOverlap(previous: old, current: current, overlap: 8..<16)
                == ["SPEAKER_01": "远端 A", "SPEAKER_00": "远端 B"])
        let ambiguous: [MeetingSpeakerSeparation.Turn] = [
            .init(start: 10, end: 14, speaker: "merged")
        ]
        #expect(MeetingSpeakerSeparation.reconcileOverlap(previous: old, current: ambiguous, overlap: 8..<16).isEmpty)
    }

    @Test(arguments: [" FC ", "\u{00a0}FC\u{3000}"])
    func selectedTermCorrectionPreservesSurroundingWhitespace(selection: String) throws {
        for isDraft in [false, true] {
            for wholeMeeting in [false, true] {
                let store = SubtitleStore()
                let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                store.beginMeeting(saveLocally: true, archiveRoot: root)
                store.send(.changeSource(.microphone))
                let agent = MeetingAgentStore(subtitles: store)
                let generation = store.state.generation
                let text = "😊" + selection + "协议"
                let range = NSRange(location: "😊".utf16.count, length: selection.utf16.count)
                let target: MeetingAgentStore.TermSelection
                if isDraft {
                    store.send(.partial(generation: generation, segmentID: "chosen", text: text))
                    let draft = try #require(store.state.temporarySubtitle)
                    target = .draft(draft.identity, snapshot: text, range: range)
                } else {
                    store.send(.commit(generation: generation, segmentID: "chosen", text: text))
                    let row = try #require(store.state.committedSubtitles.last)
                    target = .committed(row, range)
                }
                #expect(!agent.correctSelectedTerm(before: "FC", after: "FCC", meeting: store.meetingID,
                                                   selection: target, wholeMeeting: wholeMeeting))
                #expect(agent.correctSelectedTerm(before: selection, after: "FCC", meeting: store.meetingID,
                                                  selection: target, wholeMeeting: wholeMeeting))
                let updated = isDraft ? store.state.temporarySubtitle?.text : store.state.committedSubtitles.last?.originalText
                #expect(updated == text.replacingOccurrences(of: "FC", with: "FCC"))
            }
        }
    }

    @Test
    func termSelectionMapsFirstAndLaterUTF16RowsWithoutCrossingSentences() throws {
        let rows = ["第一句😊。", "第二句的晨星。"].enumerated().map { index, text in
            CommittedSubtitle(identity: .init(generation: 1, segmentID: "\(index)"), originalText: text)
        }
        let text = rows.map(\.originalText).joined(separator: " ")
        let first = NSRange(try #require(text.range(of: "😊")), in: text)
        let second = NSRange(try #require(text.range(of: "晨星")), in: text)
        #expect(CaptionReadingRows.selectedCaption(first, text: text, rows: rows)?.row == rows[0])
        let selected = try #require(CaptionReadingRows.selectedCaption(second, text: text, rows: rows))
        #expect(selected.row == rows[1])
        #expect(selected.range.location == "第二句的".utf16.count)
        let crossSentence = NSRange(try #require(text.range(of: "。 第二")), in: text)
        #expect(CaptionReadingRows.selectedCaption(crossSentence, text: text, rows: rows) == nil)
        #expect(CaptionReadingRows.selectedCaption(NSRange(location: 3, length: 1), text: text, rows: rows) == nil)
        #expect(CaptionReadingRows.termRange(NSRange(location: 0, length: 1), in: " FC",
                                             selected: " ", trimmed: "") == nil)
    }

    @Test
    func draftTermIsImmediateAndSurvivesOnlyTheSelectedSegmentAndCanUndoAfterCommit() {
        let store = SubtitleStore()
        store.send(.changeSource(.microphone))
        let generation = store.state.generation
        let id = SubtitleSegmentIdentity(generation: generation, segmentID: "draft")
        store.send(.partial(generation: generation, segmentID: id.segmentID, text: "晨星和晨星"))
        let edit = SubtitleStore.DraftTermEdit(id: UUID(), identity: id, range: NSRange(location: 3, length: 2),
                                              before: "晨星", after: "辰星")
        #expect(store.applyDraftEdit(edit, snapshot: "晨星和晨星"))
        #expect(store.state.temporarySubtitle?.text == "晨星和辰星")
        #expect(!store.applyDraftEdit(edit, snapshot: "晨星和晨星"))
        store.send(.partial(generation: generation, segmentID: id.segmentID, text: "晨星和晨星交流"))
        #expect(store.state.temporarySubtitle?.text == "晨星和辰星交流")
        store.send(.commit(generation: generation, segmentID: id.segmentID, text: "晨星和晨星交流。"))
        store.send(.correction(.init(identity: id, expectedOriginalVersion: 1, correctedText: "晨星和晨星交流。")))
        #expect(store.state.committedSubtitles.last?.originalText == "晨星和辰星交流。")
        #expect(store.undoDraftEdit(edit.id))
        #expect(store.state.committedSubtitles.last?.originalText == "晨星和晨星交流。")
        store.send(.partial(generation: generation, segmentID: "next", text: "晨星和晨星"))
        #expect(store.state.temporarySubtitle?.text == "晨星和晨星")
    }

    @Test
    func meetingTermsShareConfirmedAliasesAndPreserveUnrelatedWords() {
        let store = SubtitleStore()
        store.send(.changeSource(.microphone))
        let generation = store.state.generation
        store.send(.commit(generation: generation, segmentID: "old", text: "晨星和晨兴都提到了陈星。"))
        store.send(.partial(generation: generation, segmentID: "draft", text: "晨兴使用ｗｅｂｓｏｃｋｅｔ。"))
        #expect(store.setMeetingTerms(["晨星", "晨兴"], after: "辰星").count == 1)
        #expect(store.state.committedSubtitles.last?.originalText == "辰星和辰星都提到了陈星。")
        #expect(store.state.temporarySubtitle?.text == "辰星使用ｗｅｂｓｏｃｋｅｔ。")
        _ = store.setMeetingTerms(["websocket"], after: "WebSocket")
        #expect(store.state.temporarySubtitle?.text == "辰星使用WebSocket。")
        #expect(Set(store.translationTerms(in: "辰星使用WebSocket。")) == ["辰星", "WebSocket"])
        #expect(store.translationTerms(in: "WebSocketClient") == [])
        _ = store.setMeetingTerms(["辰星"], after: "另一家公司")
        #expect(store.correctTermSpellings(in: "晨兴与辰星。") == "辰星与另一家公司。")
        store.beginMeeting()
        #expect(store.correctTermSpellings(in: "晨兴") == "晨兴")
    }

    @Test
    func undoMeetingTermRestoresUnchangedLiveRowsAndRetainsManualRevisions() throws {
        let store = SubtitleStore()
        store.send(.changeSource(.microphone))
        let generation = store.state.generation
        _ = store.setMeetingTerms(["晨星", "晨兴"], after: "辰星")
        store.send(.commit(generation: generation, segmentID: "keep", text: "晨响和晨星。"))
        store.send(.commit(generation: generation, segmentID: "restore", text: "晨兴。"))
        let edited = try #require(store.state.committedSubtitles.first)
        store.send(.manualEdit(identity: edited.identity, version: edited.originalVersion,
                               original: "手动更正了晨响和辰星。", translation: nil))
        store.send(.partial(generation: generation, segmentID: "live", text: "晨星"))
        store.undoMeetingTerms([("晨星", nil), ("晨兴", nil)], excluding: [])
        #expect(store.state.committedSubtitles.map(\.originalText) == ["手动更正了晨响和辰星。", "晨兴。"])
        #expect(store.state.temporarySubtitle?.text == "晨星")
    }

    @Test
    func whisperKeepsApprovedNamesButCanCorrectNearbyText() throws {
        let store = SubtitleStore()
        store.send(.changeSource(.microphone))
        let generation = store.state.generation
        _ = store.setMeetingTerms(["晨星"], after: "辰星")
        for identifier in ["conflicting", "safe"] {
            store.send(.commit(generation: generation, segmentID: identifier, text: "晨星提交了彩料。"))
        }
        let rows = store.state.committedSubtitles
        let first = try #require(rows.first)
        let last = try #require(rows.last)
        store.send(.correction(.init(identity: first.identity, expectedOriginalVersion: first.originalVersion,
                                     correctedText: "诚星提交了材料。")))
        store.send(.correction(.init(identity: last.identity, expectedOriginalVersion: last.originalVersion,
                                     correctedText: "晨星提交了材料。")))
        #expect(store.state.committedSubtitles.map(\.originalText) == ["辰星提交了彩料。", "辰星提交了材料。"])
    }

    @Test
    func dualTrackLabelsKeepOverlapUncertain() {
        let clock = RecognitionAudioClock()
        let voice = [Float](repeating: 0.1, count: 1_600)
        let quiet = [Float](repeating: 0, count: 1_600)
        clock.record(sampleCount: 1_600, hostTimestamp: 1, tracks: .init(systemAudio: quiet, microphone: voice))
        clock.record(sampleCount: 1_600, hostTimestamp: 1.1, tracks: .init(systemAudio: voice, microphone: quiet))
        #expect(clock.speaker(in: 0..<1_600) == "本地")
        #expect(clock.speaker(in: 1_600..<3_200) == "远端")
        #expect(clock.speaker(in: 0..<3_200) == "未确定")
        #expect(clock.recordedSample(at: 1.15) == 2_400)
    }

    @Test
    func liveSourceSnapshotIgnoresRevisionsToLaterSentences() {
        let earlier = ["第一句已经说完。", "当时预计下周"]
        let revised = ["第一句已经说完。", "我们准备本月"]
        #expect(SubtitleStore.liveSourceSnapshot(earlier, through: 0)
                == SubtitleStore.liveSourceSnapshot(revised, through: 0))
        #expect(SubtitleStore.liveSourceSnapshot(earlier, through: 1)
                != SubtitleStore.liveSourceSnapshot(revised, through: 1))
    }

    @Test
    func completedLiveSentenceGetsATurnEvenWhenTheNextPreviewGrows() {
        let text = "我们下周完成这个项目。然后一起讨论新的方案"
        let first = SubtitleStore.nextPreview(in: text, attempted: [:], lastWasClosing: true)
        #expect(first?.index == 1)
        #expect(first?.closing == false)
        let next = SubtitleStore.nextPreview(
            in: text + "以及实施步骤", attempted: [0: "我们下周完成", 1: "然后一起讨论新的方案"], lastWasClosing: false)
        #expect(next?.index == 0)
        #expect(next?.source == "我们下周完成这个项目。")
        #expect(next?.closing == true)
        let after = SubtitleStore.nextPreview(
            in: text + "以及实施步骤", attempted: [0: "我们下周完成这个项目。"], lastWasClosing: true)
        #expect(after?.index == 1)
        #expect(after?.closing == false)
    }

    @Test
    func refreshedSelectionRelocatesOnlyAUniqueTermInTheSameCaption() {
        let snapshot = "提到 FC 后继续讨论"
        let offset = (snapshot as NSString).range(of: "FC ")
        let edited = "更早提到的 FC 之后继续讨论"
        let range = MeetingAgentStore.refreshedTermRange(offset, snapshot: snapshot, current: edited,
                                                        selected: "FC ", trimmed: "FC")
        #expect(range.map { String(edited[$0]) } == "FC")
        #expect(MeetingAgentStore.refreshedTermRange(offset, snapshot: snapshot, current: "前面的 FC 和后面的 FC",
                                                    selected: "FC ", trimmed: "FC") == nil)
        #expect(MeetingAgentStore.refreshedTermRange(offset, snapshot: snapshot, current: "前面的 FCC",
                                                    selected: "FC ", trimmed: "FC") == nil)
    }

    @Test
    func speakerBackfillRequiresAUniqueDominantTurn() {
        let turns: [MeetingSpeakerSeparation.Turn] = [
            .init(start: 0, end: 2, speaker: "A"),
            .init(start: 1, end: 3, speaker: "B")
        ]
        #expect(MeetingSpeakerSeparation.dominantSpeaker(start: 0, end: 1, turns: turns) == "A")
        #expect(MeetingSpeakerSeparation.dominantSpeaker(start: 1, end: 2, turns: turns) == nil)
    }

    @Test
    func markdownKeepsFormattingAndRecognizesTables() {
        let input = "## 结论\n**两轮融资**\n| 日期 | 事件 |\n| --- | :---: |\n| 2026 | 融资 |\n- 来源"
        #expect(ResearchMarkdownBlock.parse(input) == [
            .text(.heading, "结论"), .text(.body, "**两轮融资**"),
            .table(["日期", "事件"], [["2026", "融资"]]), .text(.body, "• 来源")
        ])
        #expect(SubtitleStore.replacingTerm("API", with: "接口", in: "API、APIClient 和中文API。") == "接口、APIClient 和中文接口。")
    }

    @Test
    func meetingMemoryAcceptsCitedURLWithoutTrustingOtherURLs() {
        let citation = "https://www.swift.org/ — Swift 官网（公开搜索）"
        let source = MeetingAgentStore.singlePublicSource(in: citation)
        #expect(source == "https://www.swift.org/")
        #expect(MeetingAgentStore.singlePublicSource(in: "https://www.swift.org/ https://example.com/") == nil)
        #expect(MeetingAgentStore.containsSource(source ?? "", in: "官网 [Swift](https://www.swift.org/#docs)"))
        #expect(!MeetingAgentStore.containsSource(source ?? "", in: "https://www.swift.org/tmp"))
    }

    @Test
    func meetingMemoryNormalizesMultipleCitationsAndRejectsMixedInvalidSources() {
        #expect(MeetingAgentStore.publicSources(
            in: "https://www.swift.org/ https://developer.apple.com/documentation"
        ) == ["https://www.swift.org/", "https://developer.apple.com/documentation"])
        #expect(MeetingAgentStore.publicSources(
            in: "https://www.swift.org/\nhttps://developer.apple.com/documentation"
        ) == ["https://www.swift.org/", "https://developer.apple.com/documentation"])
        #expect(MeetingAgentStore.publicSources(
            in: "[Swift](https://www.swift.org/#docs)\n[Apple](https://developer.apple.com/documentation)"
        ) == ["https://www.swift.org/", "https://developer.apple.com/documentation"])
        #expect(MeetingAgentStore.publicSources(
            in: "https://www.swift.org/ http://example.com"
        ) == nil)
        #expect(MeetingAgentStore.publicSources(
            in: "https://www.swift.org/ https://www.swift.org/#docs"
        ) == ["https://www.swift.org/"])

        let saved = MeetingAgentStore.mergedPublicSources(
            existing: "https://www.swift.org/", adding: ["https://developer.apple.com/documentation"]
        )
        #expect(saved == "https://www.swift.org/\nhttps://developer.apple.com/documentation")
        #expect(MeetingAgentStore.mergedPublicSources(
            existing: saved,
            adding: ["https://developer.apple.com/documentation", "https://www.swift.org/#docs"]
        ) == saved)
    }

    @Test
    func recognitionSampleClockPreservesCaptureGaps() {
        let clock = RecognitionAudioClock()
        clock.record(sampleCount: 1_600, hostTimestamp: 100)
        clock.record(sampleCount: 1_600, hostTimestamp: 100.1)
        clock.record(sampleCount: 1_600, hostTimestamp: 104)
        clock.record(sampleCount: 1_600, hostTimestamp: nil)
        clock.record(sampleCount: 1_600, hostTimestamp: 104.2)

        #expect(clock.hostTime(for: 2_400) == 100.15)
        #expect(clock.hostTime(for: 3_200) == 104)
        #expect(clock.hostTime(for: 4_800) == nil)
        #expect(clock.hostTime(for: 6_400) == 104.2)
        #expect(clock.hostTime(for: 8_000) == nil)
    }

    @Test
    func overlappingWhisperWindowsJoinWithoutRepeatingWords() throws {
        let left = WhisperInferenceSegment(text: "负责发布的同事要核对，最后一句字幕", start: 0, end: 30)
        let right = WhisperInferenceSegment(text: "最后一句字幕，没有被截断。", start: 25, end: 55)
        let result = try #require(WhisperCorrectionController.stitch(left, right))
        #expect(result.text == "负责发布的同事要核对，最后一句字幕，没有被截断。")
        #expect(result.start == 0 && result.end == 55)
    }

    @Test
    func disagreeingWhisperWindowsDoNotRemoveSpeech() {
        let left = WhisperInferenceSegment(text: "发布前逐字核对", start: 0, end: 30)
        let right = WhisperInferenceSegment(text: "总之结果应当保存", start: 25, end: 55)
        #expect(WhisperCorrectionController.stitch(left, right) == nil)
    }

    @Test
    func livePreviewChoosesTheLatestTranslatableTail() {
        #expect(SubtitleStore.previewSources("今天是星期四。  今天阳光明媚。下一项") ==
                ["今天阳光明媚。"])
        #expect(SubtitleStore.previewSources("今天是星期四。下一项计划") == ["下一项计划"])
        #expect(SubtitleStore.previewSources("The rate is 2.5% and is still changing") ==
                ["The rate is 2.5% and is still changing"])
        #expect(SubtitleStore.previewSources("你好").isEmpty)
    }

    @Test
    func livePreviewStabilizesOnlySharedTranslationPrefix() {
        #expect(SubtitleStore.stableTranslationPrefix(previous: "The plan is changing", current: "The plan was changed") == "The plan")
        #expect(SubtitleStore.stableTranslationPrefix(previous: "计划会扩张", current: "计划会收缩") == "计划会")
        #expect(SubtitleStore.stableTranslationPrefix(previous: "旧意思", current: "新意思") == nil)
    }

    @Test
    func hyPromptContainsOnlyTheCurrentSourceSentence() {
        let request = TranslationRequest(
            identity: .init(generation: 1, segmentID: "prompt"), sourceOriginalVersion: 0,
            targetLanguage: .mandarinChinese, requestVersion: 0,
            sourceText: "The board approved the updated forecast.",
            recentContext: ["Context for reference only; do not translate it: earlier sentence"],
            preferredSpellings: ["Forecast"]
        )
        let prompt = HySubtitleTranslator.prompt(for: request)
        #expect(prompt.hasSuffix("\n\n" + request.sourceText))
        #expect(!prompt.contains("earlier sentence"))
        #expect(!prompt.contains("Preserve these spellings"))
        #expect(!prompt.contains("Forecast"))
    }

    @Test
    func legacyPromptLeakIsRejectedWithoutChangingAnIdenticalSourceSentence() {
        let source = "The board approved the plan."
        #expect(SubtitleTranslationClient.hasLegacyPromptLeak(
            "董事会批准了计划。仅作参考背景；请勿翻译", source: source
        ))
        #expect(SubtitleTranslationClient.hasLegacyPromptLeak(
            "The board approved the plan. Context for reference only; do not translate it:", source: source
        ))
        let validSource = "仅供参考语境；请勿翻译"
        #expect(!SubtitleTranslationClient.hasLegacyPromptLeak(validSource, source: validSource))
    }

    @Test
    func liveTranslationDoesNotShrinkDuringANewerSourceSnapshot() throws {
        let identity = SubtitleSegmentIdentity(generation: 1, segmentID: "progress")
        let session = UUID()
        let first = try #require(SubtitleStore.liveTranslationUpdate(
            previous: nil, identity: identity, index: 0,
            source: "The plan is changing", sourceSnapshot: "The plan is changing",
            sourceVersion: 1, sessionID: session, candidate: "The plan is changing", completed: true
        ))
        let confirmed = try #require(SubtitleStore.liveTranslationUpdate(
            previous: first, identity: identity, index: 0,
            source: "The plan is changing now", sourceSnapshot: "The plan is changing now",
            sourceVersion: 2, sessionID: session, candidate: "The plan was changed", completed: true
        ))
        #expect(confirmed.stablePrefix == "The plan")
        #expect(SubtitleStore.liveTranslationUpdate(
            previous: confirmed, identity: identity, index: 0,
            source: "The plan is changing now again", sourceSnapshot: "The plan is changing now again",
            sourceVersion: 3, sessionID: session, candidate: "The plan", completed: false
        ) == nil)
        let longer = try #require(SubtitleStore.liveTranslationUpdate(
            previous: confirmed, identity: identity, index: 0,
            source: "The plan is changing now again", sourceSnapshot: "The plan is changing now again",
            sourceVersion: 3, sessionID: session,
            candidate: "The plan has now been revised for the next quarter", completed: false
        ))
        #expect(longer.text.count >= confirmed.text.count)
    }

    @Test
    func liveTranslationPrefixNeedsTwoCompletedDifferentSourceSnapshots() throws {
        let identity = SubtitleSegmentIdentity(generation: 1, segmentID: "confirmation")
        let session = UUID()
        let source = "The plan is changing"
        let first = try #require(SubtitleStore.liveTranslationUpdate(
            previous: nil, identity: identity, index: 0, source: source,
            sourceSnapshot: source, sourceVersion: 1, sessionID: session,
            candidate: "The plan is changing", completed: true
        ))
        let sameRequestFrame = try #require(SubtitleStore.liveTranslationUpdate(
            previous: first, identity: identity, index: 0, source: source,
            sourceSnapshot: source, sourceVersion: 1, sessionID: session,
            candidate: "The plan is changing now", completed: false
        ))
        #expect(sameRequestFrame.stablePrefix == nil)
        let second = try #require(SubtitleStore.liveTranslationUpdate(
            previous: sameRequestFrame, identity: identity, index: 0,
            source: "The plan is changing soon", sourceSnapshot: "The plan is changing soon",
            sourceVersion: 2, sessionID: session, candidate: "The plan was changed", completed: true
        ))
        #expect(second.stablePrefix == "The plan")
    }

    @Test
    func liveTranslationKeysKeepSentencesAndSegmentsSeparate() throws {
        let firstIdentity = SubtitleSegmentIdentity(generation: 1, segmentID: "parallel")
        let secondIdentity = SubtitleSegmentIdentity(generation: 1, segmentID: "other")
        let first = SubtitleStore.LiveTranslationKey(identity: firstIdentity, index: 0)
        let secondSentence = SubtitleStore.LiveTranslationKey(identity: firstIdentity, index: 1)
        let otherSegment = SubtitleStore.LiveTranslationKey(identity: secondIdentity, index: 0)
        #expect(Set([first, secondSentence, otherSegment]).count == 3)

        let result = try #require(SubtitleStore.liveTranslationUpdate(
            previous: nil, identity: firstIdentity, index: 0,
            source: "First sentence", sourceSnapshot: "First sentence. Second sentence",
            sourceVersion: 1, sessionID: UUID(), candidate: "第一句", completed: true
        ))
        #expect(SubtitleStore.liveTranslationUpdate(
            previous: result, identity: firstIdentity, index: 1,
            source: "Second sentence", sourceSnapshot: "First sentence. Second sentence",
            sourceVersion: 1, sessionID: result.sessionID, candidate: "第二句", completed: false
        ) == nil)
        #expect(SubtitleStore.liveTranslationUpdate(
            previous: result, identity: firstIdentity, index: 0,
            source: "Corrected sentence", sourceSnapshot: "Corrected sentence",
            sourceVersion: 2, sessionID: result.sessionID, candidate: "更正后的句子", completed: true
        ) == nil)
        #expect(SubtitleStore.liveTranslationUpdate(
            previous: result, identity: firstIdentity, index: 0,
            source: "First sentence", sourceSnapshot: "First sentence. Second sentence. Third sentence",
            sourceVersion: 0, sessionID: result.sessionID, candidate: "第一句", completed: true
        ) == nil)
        #expect(SubtitleStore.liveTranslationUpdate(
            previous: result, identity: firstIdentity, index: 0,
            source: "First sentence", sourceSnapshot: "First sentence. Second sentence. Third sentence",
            sourceVersion: 2, sessionID: UUID(), candidate: "第一句", completed: true
        ) == nil)
    }

    @Test
    func whisperQueuePrefersLatestAndRejectsStaleVersions() {
        #expect(WhisperCorrectionController.newestFirstIndex(in: [24_000, 48_000, 36_000]) == 1)
        #expect(WhisperCorrectionController.hasCurrentVersion(2, current: 2))
        #expect(!WhisperCorrectionController.hasCurrentVersion(2, current: 3))
        #expect(!WhisperCorrectionController.hasCurrentVersion(2, current: nil))
    }

    @Test
    func matchingTimedOverlapBecomesOneSentence() throws {
        var published: [CaptionSentenceAssembler.Segment] = []
        let assembler = CaptionSentenceAssembler { published.append($0) }
        assembler.submit(.init(id: "first", text: "管理费是2.5%，", audio: 100..<15_500))
        #expect(published.isEmpty)
        assembler.submit(.init(id: "second", text: "2.5%不会提高。", audio: 15_000..<30_000))
        let result = try #require(published.first)
        #expect(published.count == 1)
        #expect(result.id == "first" && result.joinedDraftID == "second")
        #expect(result.audio == 100..<30_000)
        #expect(result.text == "管理费是2.5%不会提高。")
    }

    @Test
    func mismatchedOverlapDoesNotDropWords() {
        var published: [String] = []
        let assembler = CaptionSentenceAssembler { published.append($0.text) }
        assembler.submit(.init(id: "first", text: "如果风险升高，", audio: 0..<20_000))
        assembler.submit(.init(id: "second", text: "明天再复核。", audio: 19_000..<35_000))
        #expect(published == ["如果风险升高，", "明天再复核。"])
    }

    @Test
    func flushPublishesTailExactlyOnce() {
        var published: [String] = []
        let assembler = CaptionSentenceAssembler { published.append($0.id) }
        assembler.submit(.init(id: "tail", text: "If", audio: 0..<12_000))
        #expect(published.isEmpty)
        assembler.flush()
        assembler.flush()
        #expect(published == ["tail"])
    }

    @Test
    func correctionPreservesConditionAndNegation() {
        #expect(!WhisperCorrectionController.preservesMeaningMarkers(
            original: "如果没有审批，不要签字。", revised: "没有审批，不要签字。"
        ))
        #expect(!WhisperCorrectionController.preservesMeaningMarkers(
            original: "If you did not approve it", revised: "If you did approve it"
        ))
        #expect(WhisperCorrectionController.preservesMeaningMarkers(
            original: "If you didn't approve it", revised: "If you did not approve it."
        ))
    }

    @Test
    func glossaryRejectsNearSoundSubstitutionsAndKeepsWordBoundaries() {
        let terms = WhisperCorrectionController.parseProtectedTerms("风控，WebSocket; websocket、Request ID")
        #expect(terms == ["风控", "WebSocket", "Request ID"])
        #expect(!WhisperCorrectionController.preservesProtectedTerms(
            terms, original: "如果风控没有批准", revised: "如果封控没有批准"
        ))
        #expect(!WhisperCorrectionController.preservesProtectedTerms(
            terms, original: "检测 WebSocket连接", revised: "检测 WebSocketX连接"
        ))
        #expect(WhisperCorrectionController.preservesProtectedTerms(
            terms, original: "风控检查 request ID 和 WebSocket",
            revised: "风控检查 Request  ID 和 websocket。"
        ))
        #expect(WhisperCorrectionController.preservesProtectedTerms(
            terms, original: "请检查连接", revised: "请检查 WebSocket 连接"
        ))
    }

    @Test
    func windowAlignmentKeepsSentencesSeparate() throws {
        let result = WhisperCorrectionController.alignedGroups([
            .init(text: "第一句", start: 0.25, end: 4.0),
            .init(text: "第二句", start: 4.6, end: 11.9)
        ], ranges: [0.5..<4.1, 4.7..<12.0])
        #expect(result[0]?.map(\.text) == ["第一句"])
        #expect(result[1]?.map(\.text) == ["第二句"])
    }

    @Test
    func windowAlignmentRejectsTextSpanningTwoSentences() {
        let result = WhisperCorrectionController.alignedGroups([
            .init(text: "第一句和第二句", start: 0.25, end: 11.9),
            .init(text: "第三句", start: 12.5, end: 14.1)
        ], ranges: [0.5..<4.1, 4.7..<12.0, 12.5..<14.2])
        #expect(result[0] == nil)
        #expect(result[1] == nil)
        #expect(result[2]?.map(\.text) == ["第三句"])
    }

    @Test
    func durationFormattingDoesNotRelaxNumericProtection() {
        #expect(WhisperCorrectionController.preservesNumericValues(
            original: "等十分钟以及二十一秒。", revised: "等10分钟以及21秒钟。"
        ))
        #expect(!WhisperCorrectionController.preservesNumericValues(
            original: "等十分钟。", revised: "等11分钟。"
        ))
        #expect(!WhisperCorrectionController.preservesNumericValues(
            original: "等一百二十分钟。", revised: "等20分钟。"
        ))
        #expect(!WhisperCorrectionController.preservesNumericValues(
            original: "等十分钟，税率2.5%。", revised: "等10秒，税率25%。"
        ))
    }
}
