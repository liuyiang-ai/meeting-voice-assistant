import Testing
@testable import MeetingCore

struct SubtitleStateTests {
    @Test
    func backgroundReviewKeepsFirstTranslationAndRejectsStaleResults() throws {
        var state = SubtitleState()
        state.apply(.changeSource(.both))
        state.apply(.setTranslationMode(.translateToMandarinChinese))
        let id = SubtitleSegmentIdentity(generation: state.generation, segmentID: "review")
        state.apply(.commit(generation: id.generation, segmentID: id.segmentID, text: "Manus is independent."))
        let first = try #require(state.pendingTranslationRequests.first)
        state.apply(.translationSucceeded(request: first, translatedText: "它已独立。"))

        state.apply(.reviewTranslation(id, expectedRequestVersion: first.requestVersion))
        let review = try #require(state.pendingTranslationRequests.first)
        #expect(state.committedSubtitles.last?.translation?.text == "它已独立。")
        state.apply(.translationFailed(request: review))
        #expect(state.committedSubtitles.last?.translation?.text == "它已独立。")

        state.apply(.reviewTranslation(id, expectedRequestVersion: first.requestVersion))
        let laterReview = try #require(state.pendingTranslationRequests.first)
        state.apply(.manualEdit(identity: id, version: 1, original: nil, translation: "手动译文"))
        state.apply(.translationSucceeded(request: laterReview, translatedText: "过期译文"))
        state.apply(.reviewTranslation(id, expectedRequestVersion: first.requestVersion))
        #expect(state.pendingTranslationRequests.isEmpty)
        #expect(state.committedSubtitles.last?.translation?.text == "手动译文")
    }

    @Test
    func finalSubtitleKeepsItsAudioTimingThroughEditsAndCapturePause() {
        var state = SubtitleState()
        state.apply(.changeSource(.both))
        let id = SubtitleSegmentIdentity(generation: state.generation, segmentID: "timed")
        let timing = SubtitleTiming(elapsedSeconds: 61.4, isApproximate: false)
        state.apply(.commit(generation: id.generation, segmentID: id.segmentID, text: "第一句", timing: timing))
        state.apply(.manualEdit(identity: id, version: 1, original: "修订后", translation: nil))
        state.apply(.finishCapture)
        state.apply(.changeSource(.microphone))
        #expect(state.committedSubtitles.last?.originalText == "修订后")
        #expect(state.committedSubtitles.last?.timing == timing)
    }

    @Test
    func aPausedCaptureRetainsHistoryAndANewMeetingClearsIt() {
        var state = SubtitleState()
        state.apply(.changeSource(.both))
        let previous = state.generation
        state.apply(.commit(generation: previous, segmentID: "one", text: "一场会议。"))
        state.apply(.finishCapture)
        #expect(state.committedSubtitles.count == 1)
        state.apply(.changeSource(.microphone))
        #expect(state.committedSubtitles.count == 1)
        state.apply(.beginMeeting)
        #expect(state.committedSubtitles.isEmpty)
        state.apply(.commit(generation: previous, segmentID: "old", text: "迟到的字幕"))
        #expect(state.committedSubtitles.isEmpty)
    }

    @Test
    func manualTranslationEditSurvivesOldProviderResult() throws {
        var state = SubtitleState()
        state.apply(.changeSource(.microphone))
        state.apply(.setTranslationMode(.translateToEnglish))
        let id = SubtitleSegmentIdentity(generation: state.generation, segmentID: "one")
        state.apply(.commit(generation: id.generation, segmentID: id.segmentID, text: "简茶科技"))
        let earlier = try #require(state.pendingTranslationRequests.first)
        state.apply(.manualEdit(identity: id, version: 1, original: nil, translation: "Jiancha Technology"))
        state.apply(.translationSucceeded(request: earlier, translatedText: "Old translation"))
        state.apply(.manualEdit(identity: id, version: 1, original: "旧结果", translation: nil))
        #expect(state.committedSubtitles.last?.originalText == "简茶科技")
        #expect(state.committedSubtitles.last?.translation?.text == "Jiancha Technology")
    }

    @Test
    func stoppingCaptureLetsRevisedTranslationFillIn() throws {
        var state = SubtitleState()
        state.apply(.changeSource(.microphone))
        state.apply(.setTranslationMode(.translateToEnglish))
        let id = SubtitleSegmentIdentity(generation: state.generation, segmentID: "one")
        state.apply(.commit(generation: state.generation, segmentID: id.segmentID, text: "陈总今天到场。"))
        state.apply(.correction(.init(identity: id, expectedOriginalVersion: 1, correctedText: "程总今天到场。")))
        let revised = try #require(state.pendingTranslationRequests.first)
        #expect(revised.sourceOriginalVersion == 2)
        state.apply(.finishCapture)
        #expect(state.source == nil)
        state.apply(.translationSucceeded(request: revised, translatedText: "Mr. Cheng arrived today."))
        #expect(state.committedSubtitles.last?.translation?.text == "Mr. Cheng arrived today.")
    }

    @Test
    func enablingTranslationCanBackfillOnlyTheThreeMostRecentCaptionsOfThisMeeting() {
        var state = SubtitleState()
        state.apply(.commit(generation: 0, segmentID: "oldMeeting", text: "上一场"))
        state.apply(.changeSource(.systemAudio))
        state.apply(.commit(generation: 1, segmentID: "first", text: "第一句"))
        state.apply(.commit(generation: 1, segmentID: "second", text: "第二句"))
        state.apply(.changeSource(.microphone))
        state.apply(.commit(generation: 2, segmentID: "third", text: "第三句"))
        state.apply(.commit(generation: 2, segmentID: "fourth", text: "第四句"))
        state.apply(.changeSource(nil))

        state.apply(.setTranslationMode(.translateToEnglish))
        let effects = state.apply(.translateRecent(generations: [1, 2]))
        #expect(effects.count == 3)
        #expect(state.pendingTranslationRequests.map(\.identity.segmentID) == ["second", "third", "fourth"])
        #expect(state.apply(.translateRecent(generations: [1, 2])).isEmpty)
        if let request = state.pendingTranslationRequests.last {
            state.apply(.translationSucceeded(request: request, translatedText: "Fourth sentence"))
        }
        #expect(state.committedSubtitles.last?.translation?.text == "Fourth sentence")
    }

    @Test
    func testTemporaryTextUpdatesThenCommitLocksAndDeduplicatesSegment() {
        var state = SubtitleState()

        state.apply(.partial(generation: 0, segmentID: "s1", text: "Hel"))
        state.apply(.partial(generation: 0, segmentID: "s1", text: "Hello"))
        #expect(state.temporarySubtitle?.text == "Hello")

        state.apply(.commit(generation: 0, segmentID: "s1", text: "Hello there."))
        state.apply(.partial(generation: 0, segmentID: "s1", text: "late partial"))
        state.apply(.commit(generation: 0, segmentID: "s1", text: "duplicate changed text"))

        #expect(state.temporarySubtitle == nil)
        #expect(state.committedSubtitles.count == 1)
        #expect(state.committedSubtitles[0].originalText == "Hello there.")
    }

    @Test
    func testClearTemporaryRequiresCurrentGenerationAndMatchingSegment() {
        var state = SubtitleState()
        state.apply(.partial(generation: 0, segmentID: "current", text: "unfinished"))

        state.apply(.clearTemporary(generation: 0, segmentID: "other"))
        #expect(state.temporarySubtitle?.text == "unfinished")

        state.apply(.changeSource(.microphone))
        state.apply(.partial(generation: 1, segmentID: "current", text: "new generation"))
        state.apply(.clearTemporary(generation: 0, segmentID: "current"))
        #expect(state.temporarySubtitle?.text == "new generation")

        state.apply(.clearTemporary(generation: 1, segmentID: "current"))
        #expect(state.temporarySubtitle == nil)
    }

    @Test
    func testSourceChangeKeepsHistoryClearsTemporaryAndRejectsOldGeneration() {
        var state = SubtitleState()
        state.apply(.partial(generation: 0, segmentID: "same", text: "unfinished"))
        state.apply(.commit(generation: 0, segmentID: "same", text: "kept"))

        state.apply(.changeSource(.microphone))
        #expect(state.generation == 1)
        #expect(state.source == .microphone)
        #expect(state.temporarySubtitle == nil)

        state.apply(.partial(generation: 0, segmentID: "old", text: "stale"))
        state.apply(.commit(generation: 0, segmentID: "old", text: "stale"))
        state.apply(.commit(generation: 1, segmentID: "same", text: "new source"))

        #expect(state.committedSubtitles.count == 2)
        #expect(state.committedSubtitles[0].identity.generation == 0)
        #expect(state.committedSubtitles[1].identity.generation == 1)
        #expect(state.committedSubtitles[1].originalText == "new source")
    }

    @Test
    func testInitialTranslationCanBackfillCommittedPriorGeneration() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToMandarinChinese))
        let effects = state.apply(.commit(generation: 0, segmentID: "old", text: "Good morning."))
        let request = try #require(translationRequest(in: effects))

        let switchEffects = state.apply(.changeSource(.systemAudio))
        #expect(switchEffects.isEmpty)
        state.apply(.translationSucceeded(request: request, translatedText: "早上好。"))

        let oldSubtitle = try #require(state.committedSubtitles.first)
        #expect(state.generation == 1)
        #expect(oldSubtitle.identity.generation == 0)
        #expect(oldSubtitle.translation?.text == "早上好。")
        #expect(oldSubtitle.translation?.targetLanguage == .mandarinChinese)
    }

    @Test
    func testTranslationResponsesMatchFullRequestAndMayArriveOutOfOrder() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToEnglish))
        let first = try #require(translationRequest(in: state.apply(
            .commit(generation: 0, segmentID: "one", text: "第一句")
        )))
        let second = try #require(translationRequest(in: state.apply(
            .commit(generation: 0, segmentID: "two", text: "第二句")
        )))

        state.apply(.translationSucceeded(request: second, translatedText: "Second."))
        #expect(state.committedSubtitles[1].translation?.text == "Second.")
        #expect(state.committedSubtitles[0].translation == nil)

        let mismatched = TranslationRequest(
            identity: first.identity,
            sourceOriginalVersion: first.sourceOriginalVersion,
            targetLanguage: .mandarinChinese,
            requestVersion: first.requestVersion,
            sourceText: first.sourceText
        )
        state.apply(.translationSucceeded(request: mismatched, translatedText: "错误方向"))
        #expect(state.committedSubtitles[0].translation == nil)

        state.apply(.translationSucceeded(request: first, translatedText: "First."))
        #expect(state.committedSubtitles[0].translation?.text == "First.")
    }

    @Test
    func testChangingTranslationDirectionInvalidatesOldRequests() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToEnglish))
        let request = try #require(translationRequest(in: state.apply(
            .commit(generation: 0, segmentID: "s1", text: "你好")
        )))

        let effects = state.apply(.setTranslationMode(.translateToMandarinChinese))
        #expect(effects == [.cancelTranslation(request)])
        state.apply(.translationSucceeded(request: request, translatedText: "Hello"))

        #expect(state.committedSubtitles[0].translation == nil)
        #expect(state.pendingTranslationRequests.isEmpty)
    }

    @Test
    func testFormattingCorrectionKeepsTranslationRequestAssociationAndConsumesCorrection() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToMandarinChinese))
        let initialRequest = try #require(translationRequest(in: state.apply(
            .commit(generation: 0, segmentID: "s1", text: "hello world")
        )))
        let identity = try #require(state.committedSubtitles.first?.identity)

        let effects = state.apply(.correction(SubtitleCorrectionCandidate(
            identity: identity,
            expectedOriginalVersion: 1,
            correctedText: "hello\nworld"
        )))
        #expect(effects.isEmpty)
        #expect(state.committedSubtitles[0].originalText == "hello\nworld")
        #expect(state.committedSubtitles[0].originalVersion == 2)
        #expect(state.committedSubtitles[0].translationBasisVersion == 1)
        #expect(state.committedSubtitles[0].correctionState == .consumed)
        #expect(state.pendingTranslationRequests == [initialRequest])

        let secondCorrection = state.apply(.correction(SubtitleCorrectionCandidate(
            identity: identity,
            expectedOriginalVersion: 2,
            correctedText: "hello, codex!"
        )))
        #expect(secondCorrection.isEmpty)
        state.apply(.translationSucceeded(request: initialRequest, translatedText: "你好，世界！"))

        #expect(state.committedSubtitles[0].originalText == "hello\nworld")
        #expect(state.committedSubtitles[0].translation?.text == "你好，世界！")
    }

    @Test
    func testSubtitleOnlyModeAppliesSubstantiveCorrectionImmediately() throws {
        var state = SubtitleState()
        state.apply(.commit(generation: 0, segmentID: "s1", text: "I saw a cat."))
        let identity = try #require(state.committedSubtitles.first?.identity)

        let effects = state.apply(.correction(SubtitleCorrectionCandidate(
            identity: identity,
            expectedOriginalVersion: 1,
            correctedText: "I saw a dog."
        )))

        #expect(effects.isEmpty)
        #expect(state.committedSubtitles[0].originalText == "I saw a dog.")
        #expect(state.committedSubtitles[0].originalVersion == 2)
        #expect(state.committedSubtitles[0].translation == nil)
        #expect(state.committedSubtitles[0].correctionState == .consumed)
    }

    @Test
    func testBilingualCorrectionUpdatesOriginalBeforeTranslationArrives() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToMandarinChinese))
        let initialRequest = try #require(translationRequest(in: state.apply(
            .commit(generation: 0, segmentID: "s1", text: "I saw a cat.")
        )))
        state.apply(.translationSucceeded(request: initialRequest, translatedText: "我看见一只猫。"))
        let identity = try #require(state.committedSubtitles.first?.identity)

        let effects = state.apply(.correction(SubtitleCorrectionCandidate(
            identity: identity,
            expectedOriginalVersion: 1,
            correctedText: "I saw a dog."
        )))
        let revisionRequest = try #require(translationRequest(in: effects))
        #expect(revisionRequest.sourceOriginalVersion == 2)
        #expect(revisionRequest.sourceText == "I saw a dog.")
        #expect(state.committedSubtitles[0].originalText == "I saw a dog.")
        #expect(state.committedSubtitles[0].translation == nil)
        #expect(state.committedSubtitles[0].correctionState == .awaitingTranslation)

        state.apply(.translationSucceeded(request: revisionRequest, translatedText: "我看见一只狗。"))

        #expect(state.committedSubtitles[0].originalText == "I saw a dog.")
        #expect(state.committedSubtitles[0].originalVersion == 2)
        #expect(state.committedSubtitles[0].translation?.text == "我看见一只狗。")
        #expect(state.committedSubtitles[0].translation?.sourceOriginalVersion == 2)
        #expect(state.committedSubtitles[0].correctionState == .consumed)
    }

    @Test
    func testFailedRetranslationKeepsCorrectedOriginalAndDropsOutdatedTranslation() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToEnglish))
        let initialRequest = try #require(translationRequest(in: state.apply(
            .commit(generation: 0, segmentID: "s1", text: "原文初版")
        )))
        state.apply(.translationSucceeded(request: initialRequest, translatedText: "Initial draft"))
        let identity = try #require(state.committedSubtitles.first?.identity)
        let revisionRequest = try #require(translationRequest(in: state.apply(.correction(
            SubtitleCorrectionCandidate(
                identity: identity,
                expectedOriginalVersion: 1,
                correctedText: "校订版本"
            )
        ))))

        state.apply(.translationFailed(request: revisionRequest))
        let segment = state.committedSubtitles[0]
        #expect(segment.originalText == "校订版本")
        #expect(segment.translation == nil)
        #expect(segment.correctionState == .consumed)

        let retry = state.apply(.correction(SubtitleCorrectionCandidate(
            identity: identity,
            expectedOriginalVersion: 1,
            correctedText: "另一个校订"
        )))
        #expect(retry.isEmpty)
    }

    @Test
    func testSourceChangeCancelsPendingRevisionAndRejectsLateResult() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToEnglish))
        let initialRequest = try #require(translationRequest(in: state.apply(
            .commit(generation: 0, segmentID: "s1", text: "初版")
        )))
        let identity = try #require(state.committedSubtitles.first?.identity)
        let revisionRequest = try #require(translationRequest(in: state.apply(.correction(
            SubtitleCorrectionCandidate(
                identity: identity,
                expectedOriginalVersion: 1,
                correctedText: "校订"
            )
        ))))

        let effects = state.apply(.changeSource(.microphone))
        #expect(effects == [.cancelTranslation(revisionRequest)])
        state.apply(.translationSucceeded(request: revisionRequest, translatedText: "Revised"))
        state.apply(.translationSucceeded(request: initialRequest, translatedText: "Initial"))

        #expect(state.committedSubtitles[0].originalText == "校订")
        #expect(state.committedSubtitles[0].translation == nil)
        #expect(state.committedSubtitles[0].correctionState == .consumed)
    }

    @Test
    func testHistoryLimitAndDuplicateEvictedCommit() {
        var state = SubtitleState()
        for index in 0...SubtitleState.committedHistoryLimit {
            state.apply(.commit(
                generation: 0,
                segmentID: "s\(index)",
                text: "line \(index)"
            ))
        }

        #expect(state.committedSubtitles.count == SubtitleState.committedHistoryLimit)
        #expect(state.committedSubtitles.first?.identity.segmentID == "s1")
        #expect(state.committedSubtitles.last?.identity.segmentID == "s100")

        state.apply(.commit(generation: 0, segmentID: "s0", text: "duplicate"))
        #expect(state.committedSubtitles.count == SubtitleState.committedHistoryLimit)
        #expect(state.committedSubtitles.first?.identity.segmentID == "s1")
    }

    @Test
    func punctuationInsideNumberRequiresNewTranslation() throws {
        var state = SubtitleState()
        state.apply(.setTranslationMode(.translateToMandarinChinese))
        state.apply(.commit(generation: 0, segmentID: "number", text: "Revenue grew 25%."))
        let identity = try #require(state.committedSubtitles.first?.identity)

        let effects = state.apply(.correction(SubtitleCorrectionCandidate(
            identity: identity,
            expectedOriginalVersion: 1,
            correctedText: "Revenue grew 2.5%."
        )))

        #expect(translationRequest(in: effects)?.sourceText == "Revenue grew 2.5%.")
        #expect(state.committedSubtitles[0].originalText == "Revenue grew 2.5%.")
    }

    private func translationRequest(in effects: [SubtitleEffect]) -> TranslationRequest? {
        effects.compactMap { effect -> TranslationRequest? in
            guard case let .requestTranslation(request) = effect else { return nil }
            return request
        }.first
    }
}
