import Darwin
import Foundation
@testable import MeetingCapture
import MeetingCore
import Synchronization

private let replaySampleRate = 16_000
private let replayFrameSamples = 1_600
private let replayBufferCapacity = 16

private struct ReplayUtterance: Decodable {
    let text: String
    let anchor: String
}

private struct ReplaySpeechInterval: Codable, Sendable {
    let utteranceIndex: Int
    let startSample: Int
    let endSample: Int
}

private struct ReplayManifest: Decodable {
    let id: String
    let language: String
    let audioSampleCount: Int
    let audioDurationSeconds: Double
    let utterances: [ReplayUtterance]
    let speechIntervals: [ReplaySpeechInterval]
}

private struct ReplayArguments {
    let wavePath: URL
    let manifestPath: URL
    let speechContextsPath: URL?
    let pipelineWhisper: Bool?
    let automaticLanguage: Bool
    let translate: Bool
}

private struct FinalTranscriptSegment: Codable, Sendable {
    let text: String
    let elapsedSeconds: Double
}

private struct RecorderSnapshot: Sendable {
    let draftElapsedSeconds: [Double]
    let finalSegments: [FinalTranscriptSegment]
    let finalText: String
    let ready: Bool
    let receivedFirstSamples: Bool
}

private struct ReplayOutput: Encodable {
    let schemaVersion: Int
    let fixtureID: String
    let language: String
    let audioDurationSeconds: Double
    let speechIntervals: [ReplaySpeechInterval]
    let draftElapsedSeconds: [Double]
    let finalSegments: [FinalTranscriptSegment]
    let finalText: String
    let eofElapsedSeconds: Double
    let ready: Bool
    let receivedFirstSamples: Bool
    let pipeline: CaptionPipelineReplay.Snapshot?
}

private final class ReplayEOFMarker: Sendable {
    private let elapsed = Mutex<Double?>(nil)

    func mark(_ value: Double) {
        elapsed.withLock { $0 = value }
    }

    func read() -> Double? {
        elapsed.withLock { $0 }
    }
}

private enum ReplayHarnessError: LocalizedError {
    case usage
    case invalidManifest(String)
    case invalidSpeechContexts(String)
    case invalidWave(String)
    case streamOverflow
    case streamTerminated
    case missingReady
    case missingSamples
    case missingEOF
    case missingDraft
    case missingFinal

    var errorDescription: String? {
        switch self {
        case .usage:
            "Usage: CaptionReplay --wave <file.wav> --manifest <fixture.json> [--speech-contexts <contexts.json>] [--automatic-language] [--pipeline baseline|whisper [--translate]]"
        case let .invalidManifest(reason):
            "Invalid replay manifest: \(reason)"
        case let .invalidSpeechContexts(reason):
            "Invalid replay speech contexts: \(reason)"
        case let .invalidWave(reason):
            "Invalid replay WAV: \(reason)"
        case .streamOverflow:
            "Replay frame stream overflowed its bounded buffer."
        case .streamTerminated:
            "Replay frame stream terminated before audio EOF."
        case .missingReady:
            "The production recognizer did not report ready."
        case .missingSamples:
            "The production recognizer did not accept the first audio samples."
        case .missingEOF:
            "Replay audio EOF was not recorded immediately before stream finish."
        case .missingDraft:
            "The production recognizer emitted no nonempty draft; full_partial_transcript may be unavailable."
        case .missingFinal:
            "The production recognizer emitted no final transcript."
        }
    }
}

@MainActor
private final class ReplayRecorder {
    private var subtitleState = SubtitleState()
    private(set) var generation: UInt64
    private var draftElapsedSeconds: [Double] = []
    private var finalSegments: [FinalTranscriptSegment] = []
    private var ready = false
    private var receivedFirstSamples = false

    init() {
        _ = subtitleState.apply(.changeSource(.systemAudio))
        generation = subtitleState.generation
    }

    func markReady() {
        ready = true
    }

    func markFirstSamples() {
        receivedFirstSamples = true
    }

    func record(_ event: NemotronTranscriptEvent, elapsedSeconds: Double) {
        switch event {
        case let .partial(segmentID, text):
            _ = subtitleState.apply(
                .partial(generation: generation, segmentID: segmentID, text: text)
            )
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draftElapsedSeconds.append(elapsedSeconds)
            }
        case let .completed(segmentID, transcript, _, _, _):
            let priorCount = subtitleState.committedSubtitles.count
            _ = subtitleState.apply(
                .commit(generation: generation, segmentID: segmentID, text: transcript)
            )
            if subtitleState.committedSubtitles.count > priorCount {
                finalSegments.append(
                    FinalTranscriptSegment(text: transcript, elapsedSeconds: elapsedSeconds)
                )
            }
        case let .clearTemporary(segmentID):
            _ = subtitleState.apply(
                .clearTemporary(generation: generation, segmentID: segmentID)
            )
        }
    }

    func snapshot() -> RecorderSnapshot {
        RecorderSnapshot(
            draftElapsedSeconds: draftElapsedSeconds,
            finalSegments: finalSegments,
            finalText: subtitleState.committedSubtitles.map(\.originalText).joined(separator: " "),
            ready: ready,
            receivedFirstSamples: receivedFirstSamples
        )
    }
}

private func elapsedSeconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
    let duration = start.duration(to: end).components
    return Double(duration.seconds) + Double(duration.attoseconds) / 1_000_000_000_000_000_000
}

private func readLittleEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

private func readLittleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
    UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
}

private func fourCC(_ data: Data, at offset: Int) -> String {
    String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
}

private func readMonoPCM16Wave(at url: URL) throws -> [Float] {
    let data = try Data(contentsOf: url)
    guard data.count >= 12,
          fourCC(data, at: 0) == "RIFF",
          fourCC(data, at: 8) == "WAVE"
    else {
        throw ReplayHarnessError.invalidWave("missing RIFF/WAVE header")
    }

    let declaredEnd = min(data.count, Int(readLittleEndianUInt32(data, at: 4)) + 8)
    var offset = 12
    var format: (tag: UInt16, channels: UInt16, sampleRate: UInt32, bitsPerSample: UInt16)?
    var sampleRange: Range<Int>?
    while offset + 8 <= declaredEnd {
        let identifier = fourCC(data, at: offset)
        let chunkSize = Int(readLittleEndianUInt32(data, at: offset + 4))
        let payloadStart = offset + 8
        guard chunkSize >= 0, payloadStart <= declaredEnd, chunkSize <= declaredEnd - payloadStart else {
            throw ReplayHarnessError.invalidWave("chunk extends beyond the RIFF payload")
        }
        let payloadEnd = payloadStart + chunkSize
        if identifier == "fmt " {
            guard chunkSize >= 16 else {
                throw ReplayHarnessError.invalidWave("PCM format chunk is incomplete")
            }
            format = (
                tag: readLittleEndianUInt16(data, at: payloadStart),
                channels: readLittleEndianUInt16(data, at: payloadStart + 2),
                sampleRate: readLittleEndianUInt32(data, at: payloadStart + 4),
                bitsPerSample: readLittleEndianUInt16(data, at: payloadStart + 14)
            )
        } else if identifier == "data" {
            sampleRange = payloadStart..<payloadEnd
        }
        offset = payloadEnd + (chunkSize & 1)
    }

    guard let format else {
        throw ReplayHarnessError.invalidWave("missing format chunk")
    }
    guard format.tag == 1,
          format.channels == 1,
          format.sampleRate == replaySampleRate,
          format.bitsPerSample == 16
    else {
        throw ReplayHarnessError.invalidWave("expected uncompressed mono 16-bit PCM at 16000 Hz")
    }
    guard let sampleRange, !sampleRange.isEmpty, sampleRange.count.isMultiple(of: 2) else {
        throw ReplayHarnessError.invalidWave("missing complete PCM samples")
    }

    var samples: [Float] = []
    samples.reserveCapacity(sampleRange.count / 2)
    for sampleOffset in stride(from: sampleRange.lowerBound, to: sampleRange.upperBound, by: 2) {
        let sample = Int16(bitPattern: readLittleEndianUInt16(data, at: sampleOffset))
        samples.append(Float(sample) / 32_768.0)
    }
    return samples
}

private func parseArguments() throws -> ReplayArguments {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments.count >= 4,
          arguments[0] == "--wave",
          arguments[2] == "--manifest"
    else {
        throw ReplayHarnessError.usage
    }
    var contexts: URL?
    var whisper: Bool?
    var translate = false
    var automaticLanguage = false
    var rest = arguments.dropFirst(4)
    while let option = rest.popFirst() {
        switch option {
        case "--speech-contexts":
            guard contexts == nil, let path = rest.popFirst() else { throw ReplayHarnessError.usage }
            contexts = URL(fileURLWithPath: path)
        case "--pipeline":
            guard whisper == nil, let mode = rest.popFirst(), ["baseline", "whisper"].contains(mode)
            else { throw ReplayHarnessError.usage }
            whisper = mode == "whisper"
        case "--automatic-language":
            guard !automaticLanguage else { throw ReplayHarnessError.usage }
            automaticLanguage = true
        case "--translate":
            guard !translate else { throw ReplayHarnessError.usage }
            translate = true
        default: throw ReplayHarnessError.usage
        }
    }
    guard !translate || whisper != nil else { throw ReplayHarnessError.usage }
    return ReplayArguments(
        wavePath: URL(fileURLWithPath: arguments[1]),
        manifestPath: URL(fileURLWithPath: arguments[3]),
        speechContextsPath: contexts, pipelineWhisper: whisper, automaticLanguage: automaticLanguage, translate: translate
    )
}

private func loadSpeechContexts(from path: URL?) throws -> [NemotronSpeechContext] {
    guard let path else { return [] }
    let data: Data
    do {
        data = try Data(contentsOf: path)
    } catch {
        throw ReplayHarnessError.invalidSpeechContexts(error.localizedDescription)
    }
    let contexts: [NemotronSpeechContext]
    do {
        contexts = try JSONDecoder().decode([NemotronSpeechContext].self, from: data)
    } catch {
        throw ReplayHarnessError.invalidSpeechContexts(error.localizedDescription)
    }
    guard contexts.allSatisfy({
        !$0.phrases.isEmpty
            && $0.phrases.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && $0.boost.isFinite
    }) else {
        throw ReplayHarnessError.invalidSpeechContexts(
            "each context needs nonempty phrases and a finite boost"
        )
    }
    return contexts
}

private func feedAudioFrames(
    _ samples: [Float],
    generation: UInt64,
    startedAt: ContinuousClock.Instant,
    clock: ContinuousClock,
    continuation: AsyncThrowingStream<SystemAudioFrame, Error>.Continuation,
    eofMarker: ReplayEOFMarker
) async throws {
    var sampleOffset = 0
    var sequence: UInt64 = 0
    do {
        while sampleOffset < samples.count {
            try Task.checkCancellation()
            let count = min(replayFrameSamples, samples.count - sampleOffset)
            let frameEnd = startedAt.advanced(
                by: .seconds(Double(sampleOffset + count) / Double(replaySampleRate))
            )
            try await clock.sleep(until: frameEnd, tolerance: .milliseconds(4))
            let frame = SystemAudioFrame(
                generation: generation,
                sequence: sequence,
                sampleOffset: UInt64(sampleOffset),
                hostTimestamp: nil,
                samples: Array(samples[sampleOffset..<(sampleOffset + count)])
            )
            switch continuation.yield(frame) {
            case .enqueued:
                break
            case .dropped:
                throw ReplayHarnessError.streamOverflow
            case .terminated:
                throw ReplayHarnessError.streamTerminated
            @unknown default:
                throw ReplayHarnessError.streamTerminated
            }
            sampleOffset += count
            sequence += 1
        }

        let eofTime = elapsedSeconds(from: startedAt, to: clock.now)
        eofMarker.mark(eofTime)
        continuation.finish()
    } catch {
        continuation.finish(throwing: error)
        throw error
    }
}

@main
private struct CaptionReplay {
    @MainActor
    static func main() async {
        do {
            try await run()
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            fputs("caption replay harness: \(detail)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    @MainActor
    private static func run() async throws {
        let arguments = try parseArguments()
        let speechContexts = try loadSpeechContexts(from: arguments.speechContextsPath)
        let manifestData = try Data(contentsOf: arguments.manifestPath)
        let manifest: ReplayManifest
        do {
            manifest = try JSONDecoder().decode(ReplayManifest.self, from: manifestData)
        } catch {
            throw ReplayHarnessError.invalidManifest(error.localizedDescription)
        }
        guard !manifest.id.isEmpty,
              !manifest.utterances.isEmpty,
              manifest.speechIntervals.count == manifest.utterances.count,
              manifest.audioSampleCount > 0
        else {
            throw ReplayHarnessError.invalidManifest("missing fixture ID, utterances, intervals, or samples")
        }
        let samples = try readMonoPCM16Wave(at: arguments.wavePath)
        guard samples.count == manifest.audioSampleCount else {
            throw ReplayHarnessError.invalidManifest(
                "manifest sample count does not match the synthesized WAV"
            )
        }
        let measuredDuration = Double(samples.count) / Double(replaySampleRate)
        guard abs(measuredDuration - manifest.audioDurationSeconds) < 0.000_001 else {
            throw ReplayHarnessError.invalidManifest("manifest duration does not match the WAV sample count")
        }
        for (index, interval) in manifest.speechIntervals.enumerated() {
            guard interval.utteranceIndex == index,
                  interval.startSample >= 0,
                  interval.startSample < interval.endSample,
                  interval.endSample <= samples.count
            else {
                throw ReplayHarnessError.invalidManifest("speech intervals are invalid or out of order")
            }
        }

        let language: SubtitleLanguage
        switch manifest.language {
        case "english":
            language = .english
        case "mandarinChinese":
            language = .mandarinChinese
        default:
            throw ReplayHarnessError.invalidManifest("unsupported recognizer language")
        }

        let recorder = ReplayRecorder()
        let generation = recorder.generation
        let recognizer = NemotronSpeechRecognizer()
        let pipeline = try arguments.pipelineWhisper.map {
            try CaptionPipelineReplay(language: language, automaticLanguage: arguments.automaticLanguage, whisperEnabled: $0, translate: arguments.translate)
        }
        defer { pipeline?.end() }
        let session = try await recognizer.connect(
            language: arguments.automaticLanguage ? nil : language,
            speechContexts: speechContexts,
            wordTimestamps: pipeline != nil
        )
        let clock = ContinuousClock()
        let startedAt = clock.now
        pipeline?.begin(at: startedAt)
        let onPCM: (@Sendable ([Float], Int) async -> Void)?
        if let pipeline, arguments.pipelineWhisper == true {
            onPCM = { samples, _ in await pipeline.append(samples) }
        } else {
            onPCM = nil
        }
        let (frames, continuation) = AsyncThrowingStream<SystemAudioFrame, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(replayBufferCapacity)
        )
        let eofMarker = ReplayEOFMarker()
        let producer = Task.detached(priority: .userInitiated) {
            try await feedAudioFrames(
                samples,
                generation: generation,
                startedAt: startedAt,
                clock: clock,
                continuation: continuation,
                eofMarker: eofMarker
            )
        }

        do {
            try await recognizer.transcribe(
                frames: frames,
                generation: generation,
                session: session,
                onReady: {
                    recorder.markReady()
                },
                onFirstSamples: {
                    recorder.markFirstSamples()
                },
                onFrameTelemetry: { _, _, _ in },
                onPCM: onPCM,
                onTranscript: { event in
                    recorder.record(event, elapsedSeconds: elapsedSeconds(from: startedAt, to: clock.now))
                    pipeline?.accept(event)
                }
            )
            try await producer.value
        } catch {
            producer.cancel()
            continuation.finish(throwing: error)
            _ = await producer.result
            throw error
        }

        guard let eof = eofMarker.read() else {
            throw ReplayHarnessError.missingEOF
        }
        let snapshot = recorder.snapshot()
        guard snapshot.ready else { throw ReplayHarnessError.missingReady }
        guard snapshot.receivedFirstSamples else { throw ReplayHarnessError.missingSamples }
        guard !snapshot.draftElapsedSeconds.isEmpty else { throw ReplayHarnessError.missingDraft }
        guard !snapshot.finalSegments.isEmpty, !snapshot.finalText.isEmpty else {
            throw ReplayHarnessError.missingFinal
        }

        let output = ReplayOutput(
            schemaVersion: 1,
            fixtureID: manifest.id,
            language: manifest.language,
            audioDurationSeconds: measuredDuration,
            speechIntervals: manifest.speechIntervals,
            draftElapsedSeconds: snapshot.draftElapsedSeconds,
            finalSegments: snapshot.finalSegments,
            finalText: snapshot.finalText,
            eofElapsedSeconds: eof,
            ready: snapshot.ready,
            receivedFirstSamples: snapshot.receivedFirstSamples,
            pipeline: try await pipeline?.settle()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try encoder.encode(output)
        FileHandle.standardOutput.write(json)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}
