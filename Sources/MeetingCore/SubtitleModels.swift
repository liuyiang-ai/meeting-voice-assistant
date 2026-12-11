import Foundation

public enum SubtitleAudioSource: String, CaseIterable, Hashable, Sendable {
    case systemAudio
    case microphone
    case both
}

public enum SubtitleLanguage: String, CaseIterable, Hashable, Sendable {
    case english
    case mandarinChinese
}

public enum SubtitleTranslationMode: Sendable, Hashable {
    case subtitlesOnly
    case translateToEnglish
    case translateToMandarinChinese

    public var targetLanguage: SubtitleLanguage? {
        switch self {
        case .subtitlesOnly:
            return nil
        case .translateToEnglish:
            return .english
        case .translateToMandarinChinese:
            return .mandarinChinese
        }
    }
}

public struct SubtitleSegmentIdentity: Hashable, Codable, Sendable {
    public let generation: UInt64
    public let segmentID: String

    public init(generation: UInt64, segmentID: String) {
        self.generation = generation
        self.segmentID = segmentID
    }
}

public struct TemporarySubtitle: Equatable, Sendable {
    public let identity: SubtitleSegmentIdentity
    public let text: String

    public init(identity: SubtitleSegmentIdentity, text: String) {
        self.identity = identity
        self.text = text
    }
}

public enum SubtitleCorrectionState: Sendable, Equatable {
    case available
    case awaitingTranslation
    case consumed
}

public struct SubtitleTranslation: Equatable, Sendable {
    public let text: String
    public let targetLanguage: SubtitleLanguage
    public let sourceOriginalVersion: UInt64
    public let requestVersion: UInt64

    public init(
        text: String,
        targetLanguage: SubtitleLanguage,
        sourceOriginalVersion: UInt64,
        requestVersion: UInt64
    ) {
        self.text = text
        self.targetLanguage = targetLanguage
        self.sourceOriginalVersion = sourceOriginalVersion
        self.requestVersion = requestVersion
    }
}

public struct SubtitleTiming: Equatable, Sendable {
    public let elapsedSeconds: TimeInterval
    public let isApproximate: Bool
    public let recordedSamples: Range<Int>?

    public init(elapsedSeconds: TimeInterval, isApproximate: Bool, recordedSamples: Range<Int>? = nil) {
        self.elapsedSeconds = elapsedSeconds
        self.isApproximate = isApproximate
        self.recordedSamples = recordedSamples
    }
}

public struct CommittedSubtitle: Equatable, Sendable {
    public let identity: SubtitleSegmentIdentity
    public let timing: SubtitleTiming?
    public var speaker: String?
    public var originalText: String
    public var originalVersion: UInt64
    public var translationBasisVersion: UInt64
    public var translation: SubtitleTranslation?
    public var correctionState: SubtitleCorrectionState

    public init(
        identity: SubtitleSegmentIdentity,
        originalText: String,
        originalVersion: UInt64 = 1,
        translationBasisVersion: UInt64 = 1,
        translation: SubtitleTranslation? = nil,
        correctionState: SubtitleCorrectionState = .available,
        timing: SubtitleTiming? = nil,
        speaker: String? = nil
    ) {
        self.identity = identity
        self.timing = timing
        self.speaker = speaker
        self.originalText = originalText
        self.originalVersion = originalVersion
        self.translationBasisVersion = translationBasisVersion
        self.translation = translation
        self.correctionState = correctionState
    }
}

public struct TranslationRequest: Equatable, Sendable {
    public let identity: SubtitleSegmentIdentity
    public let sourceOriginalVersion: UInt64
    public let targetLanguage: SubtitleLanguage
    public let requestVersion: UInt64
    public let sourceText: String
    public let recentContext: [String]
    public let preferredSpellings: [String]

    public init(
        identity: SubtitleSegmentIdentity,
        sourceOriginalVersion: UInt64,
        targetLanguage: SubtitleLanguage,
        requestVersion: UInt64,
        sourceText: String,
        recentContext: [String] = [],
        preferredSpellings: [String] = []
    ) {
        self.identity = identity
        self.sourceOriginalVersion = sourceOriginalVersion
        self.targetLanguage = targetLanguage
        self.requestVersion = requestVersion
        self.sourceText = sourceText
        self.recentContext = recentContext
        self.preferredSpellings = preferredSpellings
    }
}

public struct SubtitleCorrectionCandidate: Equatable, Sendable {
    public let identity: SubtitleSegmentIdentity
    public let expectedOriginalVersion: UInt64
    public let correctedText: String

    public init(
        identity: SubtitleSegmentIdentity,
        expectedOriginalVersion: UInt64,
        correctedText: String
    ) {
        self.identity = identity
        self.expectedOriginalVersion = expectedOriginalVersion
        self.correctedText = correctedText
    }
}

public struct SubtitleDisplayItem: Equatable, Sendable {
    public let identity: SubtitleSegmentIdentity
    public let originalText: String
    public let translation: SubtitleTranslation?
    public let isTemporary: Bool

    public init(
        identity: SubtitleSegmentIdentity,
        originalText: String,
        translation: SubtitleTranslation?,
        isTemporary: Bool
    ) {
        self.identity = identity
        self.originalText = originalText
        self.translation = translation
        self.isTemporary = isTemporary
    }
}

public enum SubtitleEvent: Sendable, Equatable {
    case partial(generation: UInt64, segmentID: String, text: String)
    case commit(generation: UInt64, segmentID: String, text: String, timing: SubtitleTiming? = nil, speaker: String? = nil)
    case labelSpeaker(SubtitleSegmentIdentity, String)
    case clearTemporary(generation: UInt64, segmentID: String)
    case changeSource(SubtitleAudioSource?, preserveTemporary: Bool = false)
    case beginMeeting
    case finishCapture
    case setTranslationMode(SubtitleTranslationMode)
    case translateRecent(generations: Set<UInt64>)
    case reviewTranslation(SubtitleSegmentIdentity, expectedRequestVersion: UInt64)
    case correction(SubtitleCorrectionCandidate)
    case manualEdit(identity: SubtitleSegmentIdentity, version: UInt64, original: String?, translation: String?)
    case translationSucceeded(request: TranslationRequest, translatedText: String)
    case translationFailed(request: TranslationRequest)
    case translationCancelled(request: TranslationRequest)
}

public enum SubtitleEffect: Sendable, Equatable {
    case requestTranslation(TranslationRequest)
    case cancelTranslation(TranslationRequest)
}
