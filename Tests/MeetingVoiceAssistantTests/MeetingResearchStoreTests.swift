import Foundation
import MeetingCore
import Testing
@testable import MeetingVoiceAssistant

@MainActor
struct MeetingResearchStoreTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETING_RESEARCH_LIVE_TEST"] == "1"))
    func liveCandidateExtractionGroundsAnAcquisitionAcrossTwoCaptions() async throws {
        let configuration = try #require(SubtitleTranslationConfiguration.openCodeGoFromPi())
        let lines = [
            "甲公司否认收购乙公司，并表示未参与这项交易。",
            "丙公司才是乙公司的买方，双方昨天签约。",
            "片尾顺带提到了卢卡斯影业和梦工厂。"
        ]
        let hints = try await SubtitleTranslationClient().extractResearchHints(
            lines: lines, context: [], using: configuration, sessionID: UUID()
        )
        let acquisition = try #require(hints.first { $0.kind == "事件" && $0.actor == "丙公司" })
        #expect(acquisition.counterparty == "乙公司")
        #expect(acquisition.evidence?.contains { $0.line == 1 } == true)
        #expect(!hints.contains { $0.kind == "事件" && $0.actor == "甲公司" })
        #expect(Set(hints.filter { $0.kind == "公司" }.map(\.mention)).isSuperset(of: ["卢卡斯影业", "梦工厂"]))
    }

    @Test
    func verifiedResearchSubjectCorrectionPreservesTaskIdentityAndUserNote() async throws {
        let subtitles = SubtitleStore()
        subtitles.beginMeeting(saveLocally: true, archiveRoot: temporaryRoot())
        let directory = try #require(subtitles.meetingArchive?.directory)
        var candidate = MeetingResearchStore.Candidate(
            topic: "爱因斯毯", kind: "人物", origin: nil, original: "讨论爱因斯毯的相对论。"
        )
        candidate.confirmed = true
        candidate.piTaskCreated = true
        candidate.note = "核对与相对论的关系"
        candidate.nameClues = ["相对论"]
        try writeCandidates([candidate], in: directory)
        let research = MeetingResearchStore(subtitles: subtitles)
        await research.restoreCandidates(in: directory)

        let match = MeetingResearchClient.NameMatch(
            name: "爱因斯坦", citationTitle: "Albert Einstein",
            url: "https://www.nobelprize.org/prizes/physics/1921/einstein/facts/"
        )
        #expect(!research.applyResearchSubjectCorrection(candidate.id, from: "另一个名字", match: match))
        #expect(research.applyResearchSubjectCorrection(candidate.id, from: candidate.topic, match: match))
        let updated = try #require(research.candidates.first)
        #expect(updated.id == candidate.id)
        #expect(updated.note == candidate.note)
        #expect(updated.topic == match.name)
        #expect(updated.originalMention == candidate.topic)
        #expect(research.visibleCandidates.isEmpty)
    }

    @Test
    func candidateCardsDisplayLiteralRequestDataAndHideGeneratedPromptsIncludingLegacyTasks() throws {
        let candidateID = UUID()
        let internalPrompt = "核对这个研究对象：青禾光仪\n字幕身份与事件线索：智能光学"
        let newCard = MeetingAgentStore.Card(
            id: UUID(), title: "青禾光仪", candidateID: candidateID, candidateNote: "核对最近的公开公告",
            messages: [.init(text: internalPrompt, user: true)], tools: []
        )
        let restoredNewCard = try JSONDecoder().decode(
            MeetingAgentStore.Card.self, from: JSONEncoder().encode(newCard)
        )
        #expect(restoredNewCard.title == "青禾光仪")
        #expect(restoredNewCard.candidateNote == "核对最近的公开公告")
        #expect(MeetingAgentCards.displayMessages(for: restoredNewCard).isEmpty)

        let legacyCard = MeetingAgentStore.Card(
            id: UUID(), title: "青禾光仪", candidateID: candidateID,
            messages: [.init(text: internalPrompt, user: true)], tools: []
        )
        let legacyObject = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyCard)) as? [String: Any]
        )
        var oldObject = legacyObject
        oldObject.removeValue(forKey: "candidateNote")
        let oldData = try JSONSerialization.data(withJSONObject: oldObject)
        let restoredLegacyCard = try JSONDecoder().decode(MeetingAgentStore.Card.self, from: oldData)
        #expect(restoredLegacyCard.candidateNote == nil)
        #expect(MeetingAgentCards.displayMessages(for: restoredLegacyCard).isEmpty)

        var legacyWithNote = restoredLegacyCard
        legacyWithNote.messages = [.init(text: """
        核对这个研究对象：青禾光仪
        类别：公司
        用户要求：核对最近的公开公告
        字幕身份与事件线索（待核对）：智能光学
        已定位的字幕短引：
        """, user: true)]
        #expect(legacyWithNote.displayedCandidateNote == "核对最近的公开公告")

        let directChat = MeetingAgentStore.Card(
            id: UUID(), title: "青禾光仪", candidateID: nil,
            messages: [.init(text: "请核对青禾光仪的公开公告", user: true)], tools: []
        )
        #expect(MeetingAgentCards.displayMessages(for: directChat).map(\.text) == ["请核对青禾光仪的公开公告"])
    }

    @Test
    func manuallyAddingAnUnverifiedCandidateRevealsItAndKeepsItAfterCaptionRevision() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        subtitles.beginMeeting(saveLocally: true, archiveRoot: root)
        subtitles.send(.changeSource(.microphone))
        let caption = commit("今天提到了青禾光仪。", into: subtitles)
        submit([.init(mention: "青禾光仪", topic: "青禾光仪", kind: "公司")], for: caption, into: subtitles)
        let candidate = try #require(research.candidates.first)
        #expect(candidate.requiresNameVerification)
        #expect(research.visibleCandidates.map(\.id) == [candidate.id])

        let added = try #require(research.add(topic: " 青禾光仪 ", from: caption))
        #expect(added == candidate.id)
        #expect(research.visibleCandidates.map(\.id) == [added])
        #expect(research.add(topic: "青禾光仪", from: caption) == added)

        subtitles.send(.correction(.init(identity: caption.identity, expectedOriginalVersion: 1,
                                         correctedText: "今天提到了另外一家公司。")))
        let revised = try #require(subtitles.state.committedSubtitles.first)
        submit([], for: revised, into: subtitles)
        #expect(research.visibleCandidates.map(\.topic) == ["青禾光仪"])
    }

    @Test
    func namedEntityCandidatesDoNotNeedAResearchValueThreshold() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let caption = commit("甲今日发布公告。", into: subtitles)
        submit([.init(mention: "甲", topic: "甲", kind: "公司")], for: caption, into: subtitles)

        let candidate = try #require(research.visibleCandidates.first)
        #expect(candidate.topic == "甲")
        #expect(candidate.kind == "公司")
    }

    @Test
    func automaticNameCorrectionRequiresOneExactHomophone() {
        let text = "会上提到马星瑞的任职。"
        let range = MeetingResearchStore.exactNameCorrectionRange(before: "马星瑞", after: "马兴瑞", in: text)
        #expect(range.flatMap { Range($0, in: text) }.map { String(text[$0]) } == "马星瑞")
        #expect(MeetingResearchStore.exactNameCorrectionRange(before: "马星瑞", after: "马晓瑞", in: text) == nil)
        #expect(MeetingResearchStore.exactNameCorrectionRange(before: "马星瑞", after: "马兴瑞", in: "马星瑞和马星瑞") == nil)
        #expect(MeetingResearchStore.exactNameCorrectionRange(before: "FC", after: "FCC", in: "谈到了 FC") == nil)
    }

    @Test
    func captureSwitchRetainsCandidatesUntilExplicitNewMeeting() {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let first = commit("腾讯发布财报。", into: subtitles)
        submit([.init(mention: "腾讯", topic: "腾讯", kind: "公司")], for: first, into: subtitles)
        let originalIDs = research.visibleCandidates.map(\.id)
        #expect(originalIDs.count == 1)

        subtitles.send(.changeSource(.systemAudio))
        let second = commit("腾讯计划投资一家新公司。", into: subtitles)
        submit([.init(mention: "腾讯", topic: "腾讯", kind: "公司")], for: second, into: subtitles)
        subtitles.send(.changeSource(nil))
        #expect(research.visibleCandidates.map(\.id) == originalIDs)
        subtitles.beginMeeting()
        #expect(research.visibleCandidates.isEmpty)
        submit([.init(mention: "腾讯", topic: "腾讯", kind: "公司")], for: second, into: subtitles)
        #expect(research.visibleCandidates.isEmpty)
    }

    @Test
    func eventSubjectMustBeGroundedInPriorCaption() {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        subtitles.beginMeeting(saveLocally: true, archiveRoot: root)
        subtitles.send(.changeSource(.microphone))
        let caption = commit("他们上周完成了 B 轮融资。", into: subtitles)
        submit([.init(mention: "他们上周完成了 B 轮融资", topic: "青禾光仪完成 B 轮融资", kind: "事件", actor: "青禾光仪"),
                .init(mention: "他们上周完成了 B 轮融资", topic: "虚构公司完成 B 轮融资", kind: "事件", actor: "虚构公司")],
               for: caption, into: subtitles, context: ["刚才说的是青禾光仪。"])
        #expect(research.visibleCandidates.map(\.topic) == ["青禾光仪完成 B 轮融资"])
    }

    @Test
    func candidatePayloadMustPointToAnExactMentionAndSupportedKind() throws {
        let payload = """
        [{"mention":"马星瑞","topic":"马兴瑞","kind":"人物"},
         {"mention":"比亚迪","topic":"比亚迪","kind":"品牌"},
         {"mention":"华为","topic":"华为","kind":"公司"},
         {"mention":"ECAPA","topic":"ECAPA","kind":"术语"}]
        """
        let hints = try #require(SubtitleTranslationClient.verifiedHints(payload, source: "马星瑞参加了比亚迪的活动，讨论了 ECAPA。"))
        #expect(hints.map(\.mention) == ["马星瑞", "ECAPA"])
        #expect(SubtitleTranslationClient.verifiedHints("[]", source: "没有候选")?.isEmpty == true)
        #expect(SubtitleTranslationClient.verifiedHints(
            "[{\"mention\":\"未出现\",\"topic\":\"未出现\",\"kind\":\"事件\"}]", source: "没有候选"
        ) == nil)
    }

    @Test
    func researchCoverageTreatsEmptyArraysAsCoveredAndLocalOrRetainedSentencesAsUncovered() {
        let coveredByEmpty = SubtitleTranslationClient.Translation(
            text: "没有候选", model: "cloud", elapsed: .zero, fallbackReason: nil, researchHints: []
        )
        let coveredByHint = SubtitleTranslationClient.Translation(
            text: "讨论了Rust", model: "cloud", elapsed: .zero, fallbackReason: nil,
            researchHints: [.init(mention: "Rust", topic: "Rust", kind: "术语")]
        )
        let localWithoutHints = SubtitleTranslationClient.Translation(
            text: "本地翻译", model: "HY-MT3", elapsed: .zero, fallbackReason: nil
        )
        let uncovered = SubtitleTranslationClient.uncoveredResearchTexts(
            sentences: ["第一句没有候选。", "第二句讨论 Rust。", "第三句由本地翻译。", "第四句保留旧译文。"],
            results: [0: coveredByEmpty, 1: coveredByHint, 2: localWithoutHints],
            retainedIndices: [3]
        )
        #expect(uncovered == ["第三句由本地翻译。", "第四句保留旧译文。"])
    }

    @Test
    func chineseDisplayLabelsFollowTheCandidateTopicAndContainValidChineseText() throws {
        let payload = """
        [{"mention":"OpenAI","topic":"OpenAI launches a model","kind":"事件","topicZH":"OpenAI 发布模型"},
         {"mention":"Rust","topic":"Rust","kind":"术语","topicZH":"Rust runtime"},
         {"mention":"Acme","topic":"Acme","kind":"公司","topicZH":"艾克米"}]
        """
        let english = try #require(SubtitleTranslationClient.verifiedHints(
            payload, source: "OpenAI launches a model. Rust improves runtime safety. Acme expanded its team."
        ))
        #expect(english.map(\.topicZH) == ["OpenAI 发布模型", nil, nil])

        let chinese = try #require(SubtitleTranslationClient.verifiedHints(
            payload, source: "OpenAI 在中国发布模型。"
        ))
        #expect(chinese.map(\.topicZH) == ["OpenAI 发布模型"])
        #expect(SubtitleTranslationClient.validatedTopicZH(
            "标签\n换行", kind: "事件", source: "提到 Rust。", topic: "Rust"
        ) == nil)
        #expect(SubtitleTranslationClient.validatedTopicZH(
            String(repeating: "标", count: 81), kind: "事件", source: "提到 Rust。", topic: "Rust"
        ) == nil)
    }

    @Test
    func englishCandidateLabelIsNotGatedByRecognitionMode() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let caption = commit("服务使用 Rust runtime。", into: subtitles)
        submit([.init(mention: "Rust", topic: "Rust", kind: "术语", topicZH: "Rust 运行时")],
               for: caption, into: subtitles)
        #expect(research.visibleCandidates.first?.topic == "Rust")
        #expect(research.visibleCandidates.first?.topicZH == "Rust 运行时")
    }

    @Test
    func manuallyAddedCandidatesCanKeepAnExplicitCategory() throws {
        let research = MeetingResearchStore(subtitles: SubtitleStore())
        let id = try #require(research.add(topic: "青禾光仪", kind: "组织"))
        let candidate = try #require(research.visibleCandidates.first)
        #expect(candidate.id == id)
        #expect(candidate.kind == "组织")
        #expect(candidate.topicZH == nil)
        #expect(!SubtitleTranslationClient.needsChineseTopicLabel(topic: "Alice", kind: "人物"))
        #expect(!SubtitleTranslationClient.needsChineseTopicLabel(topic: "Acme", kind: "公司"))
    }

    @Test
    func candidatePoolUsesFirstAddedTimeAndKeepsPositionAfterUpdates() async throws {
        let subtitles = SubtitleStore()
        subtitles.beginMeeting(saveLocally: true, archiveRoot: temporaryRoot())
        let directory = try #require(subtitles.meetingArchive?.directory)
        let addedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var firstAdded = MeetingResearchStore.Candidate(
            topic: "最早加入", kind: "手动添加", origin: nil, original: ""
        )
        firstAdded.observedAt = addedAt
        firstAdded.importance = 3
        var addedAtSameTime = MeetingResearchStore.Candidate(
            topic: "同一时刻后加入", kind: "手动添加", origin: nil, original: ""
        )
        addedAtSameTime.observedAt = addedAt
        addedAtSameTime.importance = 1
        var older = MeetingResearchStore.Candidate(
            topic: "更早加入", kind: "手动添加", origin: nil, original: ""
        )
        older.observedAt = addedAt.addingTimeInterval(-1)
        try writeCandidates([firstAdded, addedAtSameTime, older], in: directory)

        let research = MeetingResearchStore(subtitles: subtitles)
        await research.restoreCandidates(in: directory)
        let originalOrder = [addedAtSameTime.id, firstAdded.id, older.id]
        #expect(research.visibleCandidates.map(\.id) == originalOrder)

        research.edit(firstAdded.id, topic: "稍后更新的候选", note: "更新说明")
        #expect(research.visibleCandidates.map(\.id) == originalOrder)
        #expect(research.candidates.first(where: { $0.id == firstAdded.id })?.observedAt == addedAt)
    }

    @Test
    func unverifiedNamedCandidatesStayVisibleWhileInvalidAndStartedCandidatesRemainHidden() async throws {
        let subtitles = SubtitleStore()
        subtitles.beginMeeting(saveLocally: true, archiveRoot: temporaryRoot())
        let directory = try #require(subtitles.meetingArchive?.directory)
        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

        var ambiguous = MeetingResearchStore.Candidate(
            topic: "张三", kind: "人物", origin: nil, original: "提到张三"
        )
        ambiguous.requiresNameVerification = true
        ambiguous.observedAt = baseTime
        var company = MeetingResearchStore.Candidate(
            topic: "青禾光仪", kind: "公司", origin: nil, original: "提到青禾光仪"
        )
        company.requiresNameVerification = true
        company.observedAt = baseTime.addingTimeInterval(1)
        var organization = MeetingResearchStore.Candidate(
            topic: "清华大学", kind: "组织", origin: nil, original: "提到清华大学"
        )
        organization.requiresNameVerification = true
        organization.observedAt = baseTime.addingTimeInterval(2)
        var invalid = MeetingResearchStore.Candidate(
            topic: "人物 · 待补充主体", kind: "人物", origin: nil, original: ""
        )
        invalid.requiresNameVerification = true
        invalid.needsReview = true
        invalid.observedAt = baseTime.addingTimeInterval(3)
        var startedInPi = MeetingResearchStore.Candidate(
            topic: "已交给 Pi", kind: "术语", origin: nil, original: ""
        )
        startedInPi.confirmed = true
        startedInPi.observedAt = baseTime.addingTimeInterval(4)
        var restartedInPi = MeetingResearchStore.Candidate(
            topic: "已交给 Pi 的旧快查对象", kind: "术语", origin: nil, original: ""
        )
        restartedInPi.confirmed = true
        restartedInPi.piTaskCreated = true
        restartedInPi.background = MeetingResearchReport(summary: "旧快查结果。", sources: [], directions: [])
        restartedInPi.observedAt = baseTime.addingTimeInterval(5)
        var correctable = MeetingResearchStore.Candidate(
            topic: "马星瑞", kind: "人物", origin: nil, original: "提到马星瑞"
        )
        correctable.requiresNameVerification = true
        correctable.confirmed = true
        correctable.nameClues = ["任职"]
        correctable.background = MeetingResearchReport(summary: "已有快查结果。", sources: [], directions: [])
        correctable.observedAt = baseTime.addingTimeInterval(6)
        var legacyLookup = MeetingResearchStore.Candidate(
            topic: "旧快查结果", kind: "术语", origin: nil, original: ""
        )
        legacyLookup.confirmed = true
        legacyLookup.background = MeetingResearchReport(summary: "已有快查结果。", sources: [], directions: [])
        legacyLookup.observedAt = baseTime.addingTimeInterval(-1)
        try writeCandidates(
            [ambiguous, company, organization, invalid, startedInPi, restartedInPi, correctable, legacyLookup],
            in: directory
        )

        let research = MeetingResearchStore(subtitles: subtitles)
        await research.restoreCandidates(in: directory)
        let originalOrder = [correctable.id, organization.id, company.id, ambiguous.id, legacyLookup.id]
        #expect(research.visibleCandidates.map(\.id) == originalOrder)
        #expect(!research.visibleCandidates.contains { $0.id == invalid.id })
        #expect(!research.visibleCandidates.contains { $0.id == startedInPi.id })
        #expect(!research.visibleCandidates.contains { $0.id == restartedInPi.id })
        let unverifiedCompany = try #require(research.visibleCandidates.first { $0.id == company.id })
        #expect(unverifiedCompany.origin == nil)
        #expect(unverifiedCompany.nameCheckSource == nil)
        #expect(MeetingResearchSidebar.canResearch(
            unverifiedCompany, topic: unverifiedCompany.topic, subjectEdited: false
        ))
        #expect(!MeetingResearchSidebar.canResearch(invalid, topic: invalid.topic, subjectEdited: false))

        let match = MeetingResearchClient.NameMatch(
            name: "马兴瑞", citationTitle: "公开资料", url: "https://example.org/profile"
        )
        #expect(research.applyResearchSubjectCorrection(correctable.id, from: correctable.topic, match: match))
        #expect(research.visibleCandidates.map(\.id) == originalOrder)
        #expect(research.candidates.first(where: { $0.id == correctable.id })?.observedAt == correctable.observedAt)

        let manuallyAdded = try #require(research.add(topic: "张三"))
        #expect(manuallyAdded == ambiguous.id)
        #expect(research.visibleCandidates.contains { $0.id == manuallyAdded })
        #expect(!research.visibleCandidates.contains { $0.id == invalid.id })
        #expect(!research.visibleCandidates.contains { $0.id == startedInPi.id })
        #expect(!research.visibleCandidates.contains { $0.id == restartedInPi.id })
    }

    @Test
    func dismissedAutomaticCandidateStaysDismissedAfterResuggestionCorrectionAndRestore() async throws {
        let subtitles = SubtitleStore()
        subtitles.beginMeeting(saveLocally: true, archiveRoot: temporaryRoot())
        subtitles.send(.changeSource(.microphone))
        let directory = try #require(subtitles.meetingArchive?.directory)
        let research = MeetingResearchStore(subtitles: subtitles)
        let first = commit("今天讨论了关键方案。", into: subtitles)
        let hint: [SubtitleTranslationClient.ResearchHint] = [
            .init(mention: "关键方案", topic: "关键方案", kind: "术语")
        ]
        submit(hint, for: first, into: subtitles)
        let candidate = try #require(research.candidates.first)
        research.dismiss(candidate.id)
        #expect(research.visibleCandidates.isEmpty)

        let second = commit("后来再次提到关键方案。", segmentID: "b", into: subtitles)
        submit(hint, for: second, into: subtitles)
        subtitles.send(.correction(.init(identity: first.identity, expectedOriginalVersion: first.originalVersion,
                                         correctedText: "今天更新了关键方案的细节。")))
        let revised = try #require(subtitles.state.committedSubtitles.first { $0.identity == first.identity })
        submit(hint, for: revised, into: subtitles)
        #expect(research.candidates.filter { $0.id == candidate.id }.count == 1)
        #expect(research.candidates.first { $0.id == candidate.id }?.dismissed == true)
        #expect(research.visibleCandidates.isEmpty)

        let persisted = try #require(await waitForDismissedCandidate(candidate.id, in: directory))
        #expect(persisted.dismissed)
        let restored = MeetingResearchStore(subtitles: subtitles)
        await restored.restoreCandidates(in: directory)
        #expect(restored.candidates.filter { $0.id == candidate.id }.count == 1)
        #expect(restored.visibleCandidates.isEmpty)

        let later = commit("又讨论了关键方案。", segmentID: "c", into: subtitles)
        submit(hint, for: later, into: subtitles)
        #expect(restored.candidates.filter { $0.topic == "关键方案" }.count == 1)
        #expect(restored.visibleCandidates.isEmpty)
    }

    @Test
    func candidateEventMetadataPersistsAndOlderArchiveWithoutOptionalFieldsStillDecodes() throws {
        var candidate = MeetingResearchStore.Candidate(
            topic: "Acme Series B 融资", topicZH: "Acme B轮融资", kind: "事件",
            actor: "Acme", counterparty: "Target", stage: "Series B", reason: "完成关键融资", importance: 3,
            origin: nil, original: "Acme completed Series B funding for Target."
        )
        candidate.piTaskCreated = true
        let encoded = try JSONEncoder().encode([candidate])
        let current = try JSONDecoder().decode([MeetingResearchStore.Candidate].self, from: encoded)
        #expect(current.first?.actor == "Acme")
        #expect(current.first?.counterparty == "Target")
        #expect(current.first?.stage == "Series B")
        #expect(current.first?.reason == "完成关键融资")
        #expect(current.first?.importance == 3)
        #expect(current.first?.piTaskCreated == true)

        var archive = try #require(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        var oldCandidate = try #require(archive.first)
        oldCandidate.removeValue(forKey: "topicZH")
        oldCandidate.removeValue(forKey: "actor")
        oldCandidate.removeValue(forKey: "counterparty")
        oldCandidate.removeValue(forKey: "stage")
        oldCandidate.removeValue(forKey: "reason")
        oldCandidate.removeValue(forKey: "importance")
        oldCandidate.removeValue(forKey: "piTaskCreated")
        archive[0] = oldCandidate
        let data = try JSONSerialization.data(withJSONObject: archive)
        let restored = try JSONDecoder().decode([MeetingResearchStore.Candidate].self, from: data)
        #expect(restored.first?.topic == "Acme Series B 融资")
        #expect(restored.first?.topicZH == nil)
        #expect(restored.first?.actor == nil)
        #expect(restored.first?.importance == nil)
        #expect(restored.first?.piTaskCreated == nil)
    }

    @Test
    func reconciledCandidateKeepsEnglishResearchTopicAndManualRenameClearsChineseLabel() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let first = commit("Rust powers the service runtime.", into: subtitles)
        submit([.init(mention: "Rust", topic: "Rust", kind: "术语", topicZH: "Rust 运行时")],
               for: first, into: subtitles)
        let candidate = try #require(research.visibleCandidates.first)
        #expect(candidate.topic == "Rust")
        #expect(candidate.topicZH == "Rust 运行时")

        subtitles.send(.correction(.init(identity: first.identity, expectedOriginalVersion: first.originalVersion,
                                         correctedText: "Rust powers the updated service runtime.")))
        let revised = try #require(subtitles.state.committedSubtitles.first)
        submit([.init(mention: "Rust", topic: "Rust", kind: "术语", topicZH: "Rust 服务运行时")],
               for: revised, into: subtitles)
        let updated = try #require(research.visibleCandidates.first)
        #expect(updated.id == candidate.id)
        #expect(updated.topic == "Rust")
        #expect(updated.topicZH == "Rust 服务运行时")

        research.edit(updated.id, topic: "Rust runtime", note: "")
        #expect(research.candidates.first?.topic == "Rust runtime")
        #expect(research.candidates.first?.topicZH == nil)
    }

    @Test
    func peopleAndCompaniesIgnoreChineseDisplayLabels() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let caption = commit("Alice joined Acme to lead product research.", into: subtitles)
        submit([.init(mention: "Alice", topic: "Alice", kind: "人物", topicZH: "爱丽丝"),
                .init(mention: "Acme", topic: "Acme", kind: "公司", topicZH: "艾克米")],
               for: caption, into: subtitles)
        #expect(research.visibleCandidates.map(\.kind) == ["公司", "人物"])
        #expect(research.visibleCandidates.allSatisfy { $0.topicZH == nil })
    }

    @Test
    func revisedCandidateReplacesOldSuggestionButKeepsManuallySelectedText() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let first = commit("马星瑞发表讲话。", into: subtitles)
        submit([.init(mention: "马星瑞", topic: "马兴瑞", kind: "人物")], for: first, into: subtitles)
        #expect(research.visibleCandidates.first?.topic == "马星瑞")
        let selected = try #require(research.add(topic: "发表讲话", from: first))

        subtitles.send(.correction(.init(identity: first.identity, expectedOriginalVersion: 1,
                                         correctedText: "马兴瑞发表讲话。")))
        let revised = try #require(subtitles.state.committedSubtitles.first)
        submit([.init(mention: "马兴瑞", topic: "马兴瑞", kind: "人物")], for: revised, into: subtitles)
        submit([.init(mention: "马星瑞", topic: "马星瑞", kind: "人物")], for: first, into: subtitles)
        #expect(research.visibleCandidates.contains { $0.topic == "马兴瑞" })
        #expect(!research.visibleCandidates.contains { $0.topic == "马星瑞" })
        #expect(research.visibleCandidates.contains { $0.id == selected })
        #expect(research.visibleCandidates.allSatisfy { !$0.confirmed })
    }

    @Test
    func candidateCanBeAnOrganizationOrAConcreteEvent() {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let caption = commit("清华发布三季报。腾讯计划领投比亚迪的一轮融资。", into: subtitles)
        #expect(research.visibleCandidates.isEmpty)
        submit([.init(mention: "清华", topic: "清华", kind: "组织"),
                .init(mention: "腾讯计划领投比亚迪的一轮融资", topic: "腾讯拟领投比亚迪融资", kind: "事件")],
               for: caption, into: subtitles)
        #expect(research.visibleCandidates.contains { $0.topic == "清华" && $0.kind == "组织" })
        #expect(research.visibleCandidates.contains { $0.topic == "腾讯拟领投比亚迪融资" && $0.kind == "事件" })
    }

    @Test
    func eventStagesRemainDistinctAndCandidatesOrderByFirstAddedTime() throws {
        let subtitles = SubtitleStore()
        let research = MeetingResearchStore(subtitles: subtitles)
        subtitles.beginMeeting()
        subtitles.send(.changeSource(.microphone))
        let caption = commit("腾讯拟领投比亚迪A轮融资，之后又拟领投比亚迪B轮融资。", into: subtitles)
        submit([
            .init(mention: "腾讯拟领投比亚迪A轮融资", topic: "腾讯领投比亚迪融资", kind: "事件",
                  actor: "腾讯", reason: "涉及关键融资阶段", importance: 3,
                  counterparty: "比亚迪", stage: "A轮"),
            .init(mention: "腾讯拟领投比亚迪A轮融资", topic: "腾讯领投比亚迪融资", kind: "事件",
                  actor: "腾讯", reason: "涉及关键融资阶段", importance: 3,
                  counterparty: "比亚迪", stage: "A轮"),
            .init(mention: "腾讯拟领投比亚迪B轮融资", topic: "腾讯领投比亚迪融资", kind: "事件",
                  actor: "腾讯", reason: "后续融资阶段", importance: 1,
                  counterparty: "比亚迪", stage: "B轮")
        ], for: caption, into: subtitles)
        let manualID = try #require(research.add(topic: "手动补充的议题"))
        let visible = research.visibleCandidates
        #expect(visible.count == 3)
        #expect(visible[0].id == manualID)
        #expect(visible[1].stage == "B轮")
        #expect(visible[2].stage == "A轮")
        #expect(visible[2].importance == 3)
        #expect(research.recommendationReason(for: visible[2]) == "涉及关键融资阶段")
        #expect(visible.contains { $0.id == manualID })
        #expect(Set(visible.compactMap(\.stage)) == ["A轮", "B轮"])
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    }

    private func writeCandidates(_ candidates: [MeetingResearchStore.Candidate], in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(candidates)
        try data.write(to: directory.appending(path: "research-candidates.json"), options: .atomic)
    }

    private func waitForDismissedCandidate(_ id: UUID, in directory: URL) async throws -> MeetingResearchStore.Candidate? {
        let file = directory.appending(path: "research-candidates.json")
        for _ in 0..<100 {
            if let data = try? Data(contentsOf: file),
               let candidates = try? JSONDecoder().decode([MeetingResearchStore.Candidate].self, from: data),
               let candidate = candidates.first(where: { $0.id == id && $0.dismissed }) {
                return candidate
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    private func commit(_ text: String, segmentID: String = "a", into subtitles: SubtitleStore) -> CommittedSubtitle {
        subtitles.send(.commit(generation: subtitles.state.generation, segmentID: segmentID, text: text))
        return subtitles.state.committedSubtitles.last!
    }

    private func submit(_ hints: [SubtitleTranslationClient.ResearchHint], for caption: CommittedSubtitle,
                        into subtitles: SubtitleStore, context: [String] = []) {
        let request = TranslationRequest(identity: caption.identity, sourceOriginalVersion: caption.originalVersion,
                                         targetLanguage: .english, requestVersion: 0, sourceText: caption.originalText,
                                         recentContext: context)
        subtitles.researchHints.send((request, hints))
    }
}
