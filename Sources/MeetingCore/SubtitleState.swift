import Foundation

public struct SubtitleState: Equatable, Sendable {
    public static let committedHistoryLimit = 100

    public private(set) var generation: UInt64 = 0
    public private(set) var source: SubtitleAudioSource?
    public private(set) var translationMode: SubtitleTranslationMode = .subtitlesOnly
    public private(set) var temporarySubtitle: TemporarySubtitle?
    public private(set) var committedSubtitles: [CommittedSubtitle] = []

    private var seenCommittedSegmentIDs: Set<String> = []
    private var nextRequestVersion: UInt64 = 0
    private var pendingTranslations: [UInt64: PendingTranslation] = [:]

    public init() {}

    public mutating func restoreMeetingHistory(_ rows: [CommittedSubtitle], generation: UInt64) {
        committedSubtitles = Array(rows.suffix(Self.committedHistoryLimit))
        self.generation = max(generation, rows.map(\.identity.generation).max() ?? 0)
    }

    public var pendingTranslationRequests: [TranslationRequest] {
        pendingTranslations.values
            .map(\.request)
            .sorted { $0.requestVersion < $1.requestVersion }
    }

    public var displayedSubtitle: SubtitleDisplayItem? {
        if let temporarySubtitle {
            return SubtitleDisplayItem(
                identity: temporarySubtitle.identity,
                originalText: temporarySubtitle.text,
                translation: nil,
                isTemporary: true
            )
        }

        guard let latest = committedSubtitles.last else { return nil }
        let visibleTranslation: SubtitleTranslation?
        if let expectedLanguage = translationMode.targetLanguage,
           latest.translation?.targetLanguage == expectedLanguage {
            visibleTranslation = latest.translation
        } else {
            visibleTranslation = nil
        }
        return SubtitleDisplayItem(
            identity: latest.identity,
            originalText: latest.originalText,
            translation: visibleTranslation,
            isTemporary: false
        )
    }

    @discardableResult
    public mutating func apply(_ event: SubtitleEvent) -> [SubtitleEffect] {
        switch event {
        case let .partial(eventGeneration, segmentID, text):
            guard eventGeneration == generation,
                  !seenCommittedSegmentIDs.contains(segmentID)
            else { return [] }
            let identity = SubtitleSegmentIdentity(
                generation: eventGeneration,
                segmentID: segmentID
            )
            guard !committedSubtitles.contains(where: { $0.identity == identity }) else {
                return []
            }
            temporarySubtitle = TemporarySubtitle(identity: identity, text: text)
            return []

        case let .commit(eventGeneration, segmentID, text, timing, speaker):
            guard eventGeneration == generation,
                  seenCommittedSegmentIDs.insert(segmentID).inserted
            else { return [] }

            let identity = SubtitleSegmentIdentity(
                generation: eventGeneration,
                segmentID: segmentID
            )
            committedSubtitles.append(
                CommittedSubtitle(identity: identity, originalText: text, timing: timing, speaker: speaker)
            )
            if temporarySubtitle?.identity == identity {
                temporarySubtitle = nil
            }

            var effects: [SubtitleEffect] = []
            while committedSubtitles.count > Self.committedHistoryLimit {
                let evicted = committedSubtitles.removeFirst()
                effects += cancelPendingTranslations(for: evicted.identity)
            }

            if let targetLanguage = translationMode.targetLanguage {
                let request = makeRequest(
                    identity: identity,
                    sourceOriginalVersion: 1,
                    targetLanguage: targetLanguage,
                    sourceText: text
                )
                pendingTranslations[request.requestVersion] = PendingTranslation(
                    request: request,
                    purpose: .initial
                )
                effects.append(.requestTranslation(request))
            }
            return effects

        case let .labelSpeaker(identity, speaker):
            if let index = committedSubtitles.firstIndex(where: { $0.identity == identity }) {
                committedSubtitles[index].speaker = speaker
            }
            return []

        case let .clearTemporary(eventGeneration, segmentID):
            let identity = SubtitleSegmentIdentity(
                generation: eventGeneration,
                segmentID: segmentID
            )
            guard eventGeneration == generation,
                  temporarySubtitle?.identity == identity
            else { return [] }
            temporarySubtitle = nil
            return []

        case let .changeSource(newSource, preserveTemporary):
            generation += 1
            source = newSource
            if !preserveTemporary || newSource != nil {
                temporarySubtitle = nil
            }
            seenCommittedSegmentIDs.removeAll(keepingCapacity: true)
            return cancelPendingCorrections()

        case .beginMeeting:
            let requests = pendingTranslationRequests
            pendingTranslations.removeAll(keepingCapacity: true)
            committedSubtitles.removeAll(keepingCapacity: true)
            temporarySubtitle = nil
            seenCommittedSegmentIDs.removeAll(keepingCapacity: true)
            generation += 1
            source = nil
            return requests.map { .cancelTranslation($0) }

        case .finishCapture:
            generation += 1
            source = nil
            temporarySubtitle = nil
            seenCommittedSegmentIDs.removeAll(keepingCapacity: true)
            return []

        case let .setTranslationMode(newMode):
            guard newMode != translationMode else { return [] }
            translationMode = newMode
            let requests = pendingTranslations.values
                .sorted { $0.request.requestVersion < $1.request.requestVersion }
            pendingTranslations.removeAll(keepingCapacity: true)
            for pending in requests {
                if case .correction = pending.purpose {
                    setCorrectionState(.consumed, for: pending.request.identity)
                }
            }
            return requests.map { .cancelTranslation($0.request) }

        case let .translateRecent(generations):
            guard let target = translationMode.targetLanguage else { return [] }
            let recent = committedSubtitles.filter { generations.contains($0.identity.generation) }.suffix(3)
            var effects: [SubtitleEffect] = []
            for subtitle in recent {
                guard subtitle.translation?.targetLanguage != target
                        || subtitle.translation?.sourceOriginalVersion != subtitle.translationBasisVersion,
                      !pendingTranslations.values.contains(where: { $0.request.identity == subtitle.identity })
                else { continue }
                let request = makeRequest(
                    identity: subtitle.identity,
                    sourceOriginalVersion: subtitle.translationBasisVersion,
                    targetLanguage: target,
                    sourceText: subtitle.originalText
                )
                pendingTranslations[request.requestVersion] = PendingTranslation(request: request, purpose: .initial)
                effects.append(.requestTranslation(request))
            }
            return effects

        case let .reviewTranslation(identity, expectedRequestVersion):
            guard let target = translationMode.targetLanguage,
                  let subtitle = committedSubtitles.first(where: { $0.identity == identity }),
                  subtitle.translation?.requestVersion == expectedRequestVersion,
                  subtitle.translation?.targetLanguage == target,
                  !pendingTranslations.values.contains(where: { $0.request.identity == identity }) else { return [] }
            let request = makeRequest(identity: identity, sourceOriginalVersion: subtitle.translationBasisVersion,
                                      targetLanguage: target, sourceText: subtitle.originalText)
            pendingTranslations[request.requestVersion] = PendingTranslation(request: request, purpose: .initial)
            return [.requestTranslation(request)]

        case let .correction(candidate):
            return applyCorrection(candidate)

        case let .manualEdit(identity, version, original, translation):
            guard let index = committedSubtitles.firstIndex(where: { $0.identity == identity }),
                  committedSubtitles[index].originalVersion == version,
                  original != nil || (translation != nil && translationMode.targetLanguage != nil)
            else { return [] }
            var effects = cancelPendingTranslations(for: identity)
            let sourceChanged = original.map { $0 != committedSubtitles[index].originalText } ?? false
            committedSubtitles[index].originalVersion += 1
            let revision = committedSubtitles[index].originalVersion
            committedSubtitles[index].correctionState = .consumed
            if sourceChanged, let original {
                committedSubtitles[index].originalText = original
                committedSubtitles[index].translationBasisVersion = revision
                committedSubtitles[index].translation = nil
            }
            if let target = translationMode.targetLanguage {
                if let translation {
                    nextRequestVersion += 1
                    committedSubtitles[index].translation = SubtitleTranslation(
                        text: translation, targetLanguage: target,
                        sourceOriginalVersion: committedSubtitles[index].translationBasisVersion,
                        requestVersion: nextRequestVersion
                    )
                } else if sourceChanged, let original {
                    let request = makeRequest(identity: identity, sourceOriginalVersion: revision,
                                              targetLanguage: target, sourceText: original)
                    pendingTranslations[request.requestVersion] = PendingTranslation(request: request, purpose: .correction)
                    committedSubtitles[index].correctionState = .awaitingTranslation
                    effects.append(.requestTranslation(request))
                }
            }
            return effects

        case let .translationSucceeded(request, translatedText):
            return applyTranslation(request, translatedText: translatedText)

        case let .translationFailed(request), let .translationCancelled(request):
            finishFailedTranslation(request)
            return []
        }
    }

    private mutating func applyCorrection(
        _ candidate: SubtitleCorrectionCandidate
    ) -> [SubtitleEffect] {
        guard candidate.identity.generation == generation,
              let index = committedSubtitles.firstIndex(where: {
                  $0.identity == candidate.identity
              }),
              committedSubtitles[index].originalVersion == candidate.expectedOriginalVersion,
              committedSubtitles[index].correctionState == .available
        else { return [] }

        let currentText = committedSubtitles[index].originalText
        let revisedVersion = committedSubtitles[index].originalVersion + 1
        let formattingOnly = formattingEquivalent(currentText, candidate.correctedText)

        if candidate.correctedText == currentText {
            committedSubtitles[index].correctionState = .consumed
            return []
        }

        if formattingOnly {
            committedSubtitles[index].originalText = candidate.correctedText
            committedSubtitles[index].originalVersion = revisedVersion
            committedSubtitles[index].correctionState = .consumed
            return []
        }

        let cancelled = cancelPendingTranslations(for: candidate.identity)
        committedSubtitles[index].originalText = candidate.correctedText
        committedSubtitles[index].originalVersion = revisedVersion
        committedSubtitles[index].translationBasisVersion = revisedVersion
        committedSubtitles[index].translation = nil
        committedSubtitles[index].correctionState = .consumed
        guard let targetLanguage = translationMode.targetLanguage else { return cancelled }

        let request = makeRequest(
            identity: candidate.identity,
            sourceOriginalVersion: revisedVersion,
            targetLanguage: targetLanguage,
            sourceText: candidate.correctedText
        )
        committedSubtitles[index].correctionState = .awaitingTranslation
        pendingTranslations[request.requestVersion] = PendingTranslation(
            request: request,
            purpose: .correction
        )
        return cancelled + [.requestTranslation(request)]
    }

    private mutating func applyTranslation(
        _ request: TranslationRequest,
        translatedText: String
    ) -> [SubtitleEffect] {
        guard let pending = pendingTranslations[request.requestVersion],
              pending.request == request,
              translationMode.targetLanguage == request.targetLanguage
        else { return [] }
        pendingTranslations.removeValue(forKey: request.requestVersion)

        guard let index = committedSubtitles.firstIndex(where: {
            $0.identity == request.identity
        }) else { return [] }

        switch pending.purpose {
        case .initial:
            guard committedSubtitles[index].translationBasisVersion
                    == request.sourceOriginalVersion
            else { return [] }
            committedSubtitles[index].translation = SubtitleTranslation(
                text: translatedText,
                targetLanguage: request.targetLanguage,
                sourceOriginalVersion: request.sourceOriginalVersion,
                requestVersion: request.requestVersion
            )
            return []

        case .correction:
            guard committedSubtitles[index].translationBasisVersion == request.sourceOriginalVersion,
                  committedSubtitles[index].correctionState == .awaitingTranslation
            else { return [] }

            let staleRequests = pendingTranslations.values
                .filter { $0.request.identity == request.identity }
                .sorted { $0.request.requestVersion < $1.request.requestVersion }
            for stale in staleRequests {
                pendingTranslations.removeValue(forKey: stale.request.requestVersion)
            }

            committedSubtitles[index].translation = SubtitleTranslation(
                text: translatedText,
                targetLanguage: request.targetLanguage,
                sourceOriginalVersion: request.sourceOriginalVersion,
                requestVersion: request.requestVersion
            )
            committedSubtitles[index].correctionState = .consumed
            return staleRequests.map { .cancelTranslation($0.request) }
        }
    }

    private mutating func finishFailedTranslation(_ request: TranslationRequest) {
        guard let pending = pendingTranslations[request.requestVersion],
              pending.request == request
        else { return }
        pendingTranslations.removeValue(forKey: request.requestVersion)
        if case .correction = pending.purpose {
            setCorrectionState(.consumed, for: request.identity)
        }
    }

    private mutating func cancelPendingCorrections() -> [SubtitleEffect] {
        let corrections = pendingTranslations.values
            .filter {
                if case .correction = $0.purpose { return true }
                return false
            }
            .sorted { $0.request.requestVersion < $1.request.requestVersion }
        for pending in corrections {
            pendingTranslations.removeValue(forKey: pending.request.requestVersion)
            setCorrectionState(.consumed, for: pending.request.identity)
        }
        return corrections.map { .cancelTranslation($0.request) }
    }

    private mutating func cancelPendingTranslations(
        for identity: SubtitleSegmentIdentity
    ) -> [SubtitleEffect] {
        let matches = pendingTranslations.values
            .filter { $0.request.identity == identity }
            .sorted { $0.request.requestVersion < $1.request.requestVersion }
        for pending in matches {
            pendingTranslations.removeValue(forKey: pending.request.requestVersion)
            if case .correction = pending.purpose {
                setCorrectionState(.consumed, for: identity)
            }
        }
        return matches.map { .cancelTranslation($0.request) }
    }

    private mutating func setCorrectionState(
        _ state: SubtitleCorrectionState,
        for identity: SubtitleSegmentIdentity
    ) {
        guard let index = committedSubtitles.firstIndex(where: {
            $0.identity == identity
        }) else { return }
        committedSubtitles[index].correctionState = state
    }

    private mutating func makeRequest(
        identity: SubtitleSegmentIdentity,
        sourceOriginalVersion: UInt64,
        targetLanguage: SubtitleLanguage,
        sourceText: String
    ) -> TranslationRequest {
        nextRequestVersion += 1
        let context = committedSubtitles
            .prefix(while: { $0.identity != identity })
            .filter { $0.identity.generation == identity.generation }
            .suffix(3)
            .map { String($0.originalText.suffix(240)) }
        return TranslationRequest(
            identity: identity,
            sourceOriginalVersion: sourceOriginalVersion,
            targetLanguage: targetLanguage,
            requestVersion: nextRequestVersion,
            sourceText: sourceText,
            recentContext: context
        )
    }

    private func formattingEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        func comparable(_ text: String) -> String {
            var text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            // A missing final period is cosmetic. Keep punctuation within the sentence.
            if text.last == "。" { text.removeLast() }
            if text.last == ".", text.dropLast().last?.isNumber != true { text.removeLast() }
            return text
        }
        return comparable(lhs) == comparable(rhs)
    }

    private struct PendingTranslation: Equatable, Sendable {
        let request: TranslationRequest
        let purpose: Purpose

        enum Purpose: Equatable, Sendable {
            case initial
            case correction
        }
    }
}
