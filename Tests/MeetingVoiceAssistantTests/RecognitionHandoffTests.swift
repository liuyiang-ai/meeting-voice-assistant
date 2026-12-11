import MeetingCapture
import Testing
@testable import MeetingVoiceAssistant

struct RecognitionHandoffTests {
    @Test
    func autoAndExplicitModelRoutes() {
        #expect(MeetingRecognitionModel.automatic.resolved(for: .chinese) == .qwen)
        #expect(MeetingRecognitionModel.automatic.resolved(for: .english) == .nemotron)
        #expect(MeetingRecognitionModel.qwen.resolved(for: .english) == .qwen)
        #expect(MeetingRecognitionModel.nemotron.resolved(for: .chinese) == .nemotron)
    }

    @Test
    func capturesFrameBoundaryWhileOldConsumerDrains() async throws {
        let feed = ListeningController.CaptionFeed()
        let first = feed.start()
        for index in 0..<31 { #expect(feed.append(frame(index)) == nil) }
        let next = feed.start()
        for index in 31..<1_400 { #expect(feed.append(frame(index)) == nil) }
        feed.finish()
        var before: [UInt64] = []
        var after: [UInt64] = []
        for try await audio in first { before.append(audio.sequence) }
        for try await audio in next { after.append(audio.sequence) }
        #expect(before == (0..<31).map(UInt64.init))
        #expect(after == (31..<1_400).map(UInt64.init))
    }

    private func frame(_ index: Int) -> SystemAudioFrame {
        SystemAudioFrame(generation: 1, sequence: UInt64(index), sampleOffset: UInt64(index * 170),
                         hostTimestamp: nil, samples: Array(repeating: 0.1, count: 170))
    }
}
