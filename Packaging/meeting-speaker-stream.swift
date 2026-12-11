import Darwin
import FluidAudio
import Foundation

enum MeetingSpeakerStream {
    private struct Turn: Encodable {
        let start: Double
        let end: Double
        let speaker: String
    }

    private struct Snapshot: Encodable {
        let start: Double
        let end: Double
        let turns: [Turn]
    }

    private static let sampleRate = 16_000
    private static let headerSize: UInt64 = 44

    static func run(arguments: [String]) async throws {
        guard arguments.count == 3, let parent = Int32(arguments[2]), parent > 1 else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let audio = URL(fileURLWithPath: arguments[0])
        let output = URL(fileURLWithPath: arguments[1])
        var config = DiarizerTimelineConfig.default(numSpeakers: 1, frameDurationSeconds: 0.1)
        config.maxStoredFrames = 1_200
        let diarizer = LSEENDDiarizer(timelineConfig: config)
        try await diarizer.initialize(variant: .ami, stepSize: .step500ms)
        let encoder = JSONEncoder()
        var cursor = headerSize
        var lastPublished = 0
        while getppid() == parent {
            let attributes = try? FileManager.default.attributesOfItem(atPath: audio.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            // The recorder appends Float32 frames before patching the WAV size field.
            if size > Int(cursor) {
                let input = try FileHandle(forReadingFrom: audio)
                defer { try? input.close() }
                if cursor == headerSize {
                    let header = try input.read(upToCount: Int(headerSize)) ?? Data()
                    guard validArchiveHeader(header) else { throw CocoaError(.fileReadCorruptFile) }
                }
                try input.seek(toOffset: cursor)
                let count = min(Int(UInt64(size) - cursor) / 4, sampleRate * 6)
                if count > 0, let bytes = try input.read(upToCount: count * 4) {
                    let samples = bytes.withUnsafeBytes { data in
                        (0..<(data.count / 4)).map { index in
                            Float(bitPattern: UInt32(littleEndian: data.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)))
                        }
                    }
                    cursor += UInt64(samples.count * 4)
                    _ = try diarizer.process(samples: samples, sourceSampleRate: Double(sampleRate))
                    let frames = diarizer.timeline.numFinalizedFrames
                    if frames - lastPublished >= 25 {
                        let snapshot = snapshot(from: diarizer.timeline)
                        try encoder.encode(snapshot).write(to: output, options: .atomic)
                        lastPublished = frames
                    }
                    if size - Int(cursor) >= sampleRate * 4 { continue }
                }
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private static func validArchiveHeader(_ data: Data) -> Bool {
        guard data.count == Int(headerSize),
              data.prefix(4) == Data("RIFF".utf8),
              data[8..<16] == Data("WAVEfmt ".utf8),
              data[36..<40] == Data("data".utf8) else { return false }
        return data.withUnsafeBytes { bytes in
            UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 20, as: UInt16.self)) == 3
                && UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 22, as: UInt16.self)) == 1
                && UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 24, as: UInt32.self)) == UInt32(sampleRate)
                && UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 34, as: UInt16.self)) == 32
        }
    }

    private static func snapshot(from timeline: DiarizerTimeline) -> Snapshot {
        let predictions = timeline.finalizedPredictions
        let speakers = timeline.speakerCapacity
        let period = Double(timeline.config.frameDurationSeconds)
        let firstFrame = timeline.numFinalizedFrames - predictions.count / speakers
        let endFrame = max(firstFrame, timeline.numFinalizedFrames - Int((2 / period).rounded()))
        let cutoff = timeline.config.onsetThreshold
        var turns: [Turn] = []
        for speaker in 0..<min(speakers, 26) {
            var start: Int?
            for frame in firstFrame...endFrame {
                let active = frame < endFrame && predictions[(frame - firstFrame) * speakers + speaker] > cutoff
                if active {
                    if start == nil { start = frame }
                } else if let began = start {
                    if frame - began >= 2 {
                        turns.append(Turn(start: Double(began) * period, end: Double(frame) * period,
                                          speaker: "发言人 \(Character(UnicodeScalar(65 + speaker)!))"))
                    }
                    start = nil
                }
            }
        }
        return Snapshot(start: Double(firstFrame) * period, end: Double(endFrame) * period, turns: turns)
    }
}
