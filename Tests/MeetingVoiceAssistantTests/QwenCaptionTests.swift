import MeetingCapture
import Testing
@testable import MeetingVoiceAssistant

struct QwenCaptionTests {
    @Test
    func exposesContiguousDraftDeltasAfterTwoSecondsOfNewAudio() throws {
        var segmenter = QwenCaptionRecognizer.Segmenter()
        for index in 0..<19 {
            _ = segmenter.append(frame(at: index * 1_600, value: 0.1))
            let delta = segmenter.takeDraftDeltaIfReady()
            #expect(delta == nil)
        }
        _ = segmenter.append(frame(at: 19 * 1_600, value: 0.1))
        let firstDraft = segmenter.takeDraftDeltaIfReady()
        let first = try #require(firstDraft)
        #expect(first.windowStart == 0)
        #expect(first.sampleOffset == 0)
        #expect(first.samples.count == 32_000)

        for index in 20..<39 {
            _ = segmenter.append(frame(at: index * 1_600, value: 0.1))
            let delta = segmenter.takeDraftDeltaIfReady()
            #expect(delta == nil)
        }
        _ = segmenter.append(frame(at: 39 * 1_600, value: 0.1))
        let secondDraft = segmenter.takeDraftDeltaIfReady()
        let second = try #require(secondDraft)
        #expect(second.windowStart == first.windowStart)
        #expect(second.sampleOffset == first.sampleOffset + first.samples.count)
        #expect(second.samples.count == 32_000)
    }

    @Test
    func cutsAtPauseAndKeepsThePendingTail() throws {
        var segmenter = QwenCaptionRecognizer.Segmenter()
        var output: [QwenCaptionRecognizer.Window] = []
        for index in 0..<28 {
            output += segmenter.append(frame(at: index * 1_600, value: index < 20 ? 0.1 : 0))
        }
        let first = try #require(output.first)
        #expect(output.count == 1)
        #expect(first.range == 0..<35_200)
        #expect(first.samples.count == first.range.count)
        #expect(first.host?.lowerBound == 1)
        for index in 28..<34 {
            _ = segmenter.append(frame(at: index * 1_600, value: 0.1))
        }
        #expect(segmenter.finish()?.range == 43_200..<54_400)
        #expect(segmenter.finish() == nil)
    }

    @Test
    func usesArchiveOffsetsAndSplitsAtGapsAndMaximumWindowSize() throws {
        var segmenter = QwenCaptionRecognizer.Segmenter()
        var output: [QwenCaptionRecognizer.Window] = []
        for index in 0..<3 {
            _ = segmenter.append(frame(at: index * 1_600, value: 0.1))
        }
        output += segmenter.append(frame(at: 96_000, value: 0.1))
        #expect(output.first?.range == 0..<4_800)
        for index in 1...101 {
            output += segmenter.append(frame(at: 96_000 + index * 1_600, value: 0.1))
        }
        let subsequent = try #require(output.last)
        #expect(subsequent.range == 96_000..<256_000)
        #expect(subsequent.samples.count <= QwenCaptionRecognizer.maxSamples)
        #expect(segmenter.finish()?.range == 256_000..<259_200)
    }

    private func frame(at offset: Int, value: Float) -> SystemAudioFrame {
        SystemAudioFrame(generation: 1, sequence: UInt64(offset), sampleOffset: UInt64(offset),
                         hostTimestamp: 1 + Double(offset) / 16_000,
                         samples: Array(repeating: value, count: 1_600))
    }
}
