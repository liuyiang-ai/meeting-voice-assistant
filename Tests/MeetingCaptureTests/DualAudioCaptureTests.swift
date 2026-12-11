import Testing
@testable import MeetingCapture

struct DualAudioCaptureTests {
    @Test
    func alignsSeparateTracksAndMixesSharedInterval() async throws {
        let (frames, output) = AsyncThrowingStream<SystemAudioFrame, Error>.makeStream()
        let mixer = DualAudioMixer(generation: 7, output: output)
        let system = SystemAudioFrame(generation: 7, sequence: 0, sampleOffset: 0, hostTimestamp: 10,
                                      samples: Array(repeating: 0.25, count: 1600))
        let mic = SystemAudioFrame(generation: 7, sequence: 0, sampleOffset: 0, hostTimestamp: 10.05,
                                   samples: Array(repeating: 0.5, count: 800))
        await mixer.receive(system, from: .systemAudio)
        await mixer.receive(mic, from: .microphone)
        await mixer.end(.systemAudio, failure: nil)
        await mixer.end(.microphone, failure: nil)
        var iterator = frames.makeAsyncIterator()
        let frame = try #require(try await iterator.next())
        let tracks = try #require(frame.dualTracks)
        #expect(frame.sampleOffset == 0 && frame.samples.count == 1600)
        #expect(tracks.systemAudio.allSatisfy { $0 == 0.25 })
        #expect(tracks.microphone.prefix(800).allSatisfy { $0 == 0 })
        #expect(tracks.microphone.suffix(800).allSatisfy { $0 == 0.5 })
        #expect(frame.samples[800] == 0.75)
        #expect(try await iterator.next() == nil)
    }

    @Test
    func keepsCapturingWhenOneTrackIsUnavailable() async throws {
        let (frames, output) = AsyncThrowingStream<SystemAudioFrame, Error>.makeStream()
        let mixer = DualAudioMixer(generation: 1, output: output)
        await mixer.end(.microphone, failure: "无权限")
        await mixer.receive(.init(generation: 1, sequence: 0, sampleOffset: 0, hostTimestamp: 20,
                                   samples: [0.5, -0.5]), from: .systemAudio)
        await mixer.end(.systemAudio, failure: nil)
        var iterator = frames.makeAsyncIterator()
        let frame = try #require(try await iterator.next())
        #expect(frame.samples == [0.5, -0.5])
        #expect(frame.dualTracks?.microphone == [0, 0])
        #expect(try await iterator.next() == nil)
    }
}
