import Combine
import Foundation
import MeetingCore

@MainActor
final class CaptionPipelineReplay {
    struct Event: Encodable {
        let segmentID: String
        let revision: UInt64
        let source: String
        let translation: String?
        let elapsedSeconds: Double
        let wordEndToEventSeconds: Double?
    }

    struct Snapshot: Encodable {
        let whisperEnabled: Bool
        let translationEnabled: Bool
        let events: [Event]
        let finalText: String
        let acceptedCorrections: Int
        let mergedSegments: Int
        let translationErrors: [String]
        let translationModels: [String: Int]
        let pendingTranslations: Int
        let whisperStatus: String?
        let pendingWhisperWork: Bool
        let completedWhisperGroups: Int?
        let longestWhisperGroupSeconds: Double?
        let completedWhisperWindows: Int?
        let combinedWhisperWindows: Int?
        let longestWhisperWindowSeconds: Double?
    }

    let store = SubtitleStore()
    private let language: SubtitleLanguage?
    private let whisperEnabled: Bool
    private let translationEnabled: Bool
    private let clock = ContinuousClock()
    private var startedAt: ContinuousClock.Instant?
    private var ends: [SubtitleSegmentIdentity: Double] = [:]
    private var lastPublished: [SubtitleSegmentIdentity: CommittedSubtitle] = [:]
    private var events: [Event] = []
    private var errors: [String] = []
    private var translationModels: [String: Int] = [:]
    private lazy var correction = WhisperCorrectionController(store: store)
    private var observations: Set<AnyCancellable> = []

    init(language: SubtitleLanguage, automaticLanguage: Bool = false, whisperEnabled: Bool, translate: Bool) throws {
        self.language = automaticLanguage ? nil : language
        self.whisperEnabled = whisperEnabled
        self.translationEnabled = translate
        store.send(.changeSource(.systemAudio))
        if translate {
            guard let config = SubtitleTranslationConfiguration.openCodeGoFromPi() else {
                throw NSError(domain: "CaptionPipelineReplay", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Pi OpenCode Go credential unavailable"])
            }
            store.configureTranslation(language == .english ? .translateToMandarinChinese : .translateToEnglish,
                                       using: config)
        }
    }

    func begin(at instant: ContinuousClock.Instant) {
        startedAt = instant
        if whisperEnabled { correction.begin(generation: store.state.generation) }
        store.$state.sink { [weak self] in self?.record($0) }.store(in: &observations)
        store.$translationError.compactMap { $0 }.sink { [weak self] in self?.errors.append($0) }
            .store(in: &observations)
        store.$latestTranslation.compactMap { $0?.model }.sink { [weak self] model in
            self?.translationModels[model, default: 0] += 1
        }.store(in: &observations)
    }

    func append(_ samples: [Float]) {
        if whisperEnabled { correction.append(samples, generation: store.state.generation) }
    }

    func accept(_ event: NemotronTranscriptEvent) {
        switch event {
        case let .partial(id, text):
            store.send(.partial(generation: store.state.generation, segmentID: id, text: text))
        case let .completed(id, text, range, _, _):
            commit(id: id, text: text, audio: range)
        case let .clearTemporary(id):
            store.send(.clearTemporary(generation: store.state.generation, segmentID: id))
        }
    }

    func settle() async throws -> Snapshot {
        if whisperEnabled { await correction.finish(language: language) }
        let deadline = clock.now.advanced(by: .seconds(30))
        while clock.now < deadline &&
            (!store.state.pendingTranslationRequests.isEmpty || (whisperEnabled && correction.isWorking)) {
            try await Task.sleep(for: .milliseconds(100))
        }
        let captions = store.state.committedSubtitles
        return Snapshot(
            whisperEnabled: whisperEnabled, translationEnabled: translationEnabled, events: events,
            finalText: captions.map(\.originalText).joined(separator: " "),
            acceptedCorrections: captions.filter { $0.originalVersion > 1 }.count,
            mergedSegments: 0, translationErrors: errors, translationModels: translationModels,
            pendingTranslations: store.state.pendingTranslationRequests.count,
            whisperStatus: whisperEnabled ? correction.status : nil,
            pendingWhisperWork: whisperEnabled && correction.isWorking,
            completedWhisperGroups: whisperEnabled ? correction.completedGroups : nil,
            longestWhisperGroupSeconds: whisperEnabled ? correction.longestGroupSeconds : nil,
            completedWhisperWindows: whisperEnabled ? correction.completedWindows : nil,
            combinedWhisperWindows: whisperEnabled ? correction.combinedWindows : nil,
            longestWhisperWindowSeconds: whisperEnabled ? correction.longestWindowSeconds : nil
        )
    }

    func end() {
        correction.end()
        observations.removeAll()
    }

    private func commit(id: String, text: String, audio: Range<Int>?) {
        let identity = SubtitleSegmentIdentity(generation: store.state.generation, segmentID: id)
        ends[identity] = audio.map { Double($0.upperBound) / 16_000 }
        store.send(.commit(generation: identity.generation, segmentID: id, text: text))
        if whisperEnabled { correction.submit(identity: identity, audioRange: audio, language: language) }
    }

    private func record(_ state: SubtitleState) {
        guard let startedAt else { return }
        let duration = startedAt.duration(to: clock.now).components
        let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        for caption in state.committedSubtitles {
            let previous = lastPublished.updateValue(caption, forKey: caption.identity)
            guard previous?.originalVersion != caption.originalVersion || previous?.translation != caption.translation else { continue }
            events.append(Event(segmentID: caption.identity.segmentID, revision: caption.originalVersion,
                                source: caption.originalText, translation: caption.translation?.text,
                                elapsedSeconds: elapsed, wordEndToEventSeconds: ends[caption.identity].map { elapsed - $0 }))
        }
    }
}
