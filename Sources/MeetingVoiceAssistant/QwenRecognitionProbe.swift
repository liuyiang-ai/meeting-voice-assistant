import AVFoundation
import Foundation
import MeetingCapture

enum QwenRecognitionProbe {
    static func run(audio: URL, terms: [String], useFallback: Bool) async throws {
        let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_200) else {
            throw QwenCaptionRecognizer.Failure("测试音频必须为 16 kHz 单声道。")
        }
        let backend = useFallback ? nil : try await QwenCaptionRecognizer.Backend.start()
        let fallback = QwenCaptionRecognizer.localSession()
        defer {
            backend?.close()
            fallback.invalidateAndCancel()
        }
        var segmenter = QwenCaptionRecognizer.Segmenter()
        var offset: UInt64 = 0
        var count = 0
        func process(_ windows: [QwenCaptionRecognizer.Window]) async throws {
            for window in windows {
                let output: QwenCaptionRecognizer.Result
                if let backend { output = try await backend.transcribe(window.samples, terms: terms) }
                else { output = try await QwenCaptionRecognizer.fallback(window.samples, using: fallback) }
                count += 1
                print("\(window.range.lowerBound)-\(window.range.upperBound) \(output.text)")
            }
        }
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard let channel = buffer.floatChannelData?.pointee, buffer.frameLength > 0 else { break }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let frame = SystemAudioFrame(generation: 1, sequence: offset, sampleOffset: offset,
                                         hostTimestamp: Double(offset) / 16_000, samples: samples)
            try await process(segmenter.append(frame))
            offset += UInt64(samples.count)
        }
        if let tail = segmenter.finish() { try await process([tail]) }
        guard count > 0 else { throw QwenCaptionRecognizer.Failure("没有可转写的测试片段。") }
    }
}
