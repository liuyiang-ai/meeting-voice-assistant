import AVFoundation
import CoreAudio
import Darwin
import Foundation
import Testing
@testable import MeetingCapture

private var stereo48k: AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    )
}

@Test("Owned 48 kHz stereo PCM converts to sequenced 16 kHz mono frames")
func convertsOwnedSystemAudioPCM() async throws {
    let worker = PCMConversionWorker(generation: 42)
    let stream = worker.makeStream()
    try worker.prepare(sourceFormat: stereo48k)

    let sourceFrames = 4_096
    for chunkIndex in 0..<3 {
        var interleaved: [Float] = []
        interleaved.reserveCapacity(sourceFrames * 2)
        for frameIndex in 0..<sourceFrames {
            let position = Double(chunkIndex * sourceFrames + frameIndex)
            interleaved.append(Float(sin(2 * .pi * 440 * position / 48_000)) * 0.4)
            interleaved.append(Float(sin(2 * .pi * 880 * position / 48_000)) * 0.3)
        }
        let ownedBytes = interleaved.withUnsafeBytes { Data($0) }
        worker.submitOwned(OwnedPCMChunk(
            frameCount: sourceFrames,
            hostTimestamp: 1_000 + Double(chunkIndex * sourceFrames) / 48_000,
            buffers: [OwnedAudioBuffer(channelCount: 2, bytes: ownedBytes)]
        ))
    }

    worker.shutdown()

    var frames: [SystemAudioFrame] = []
    for try await frame in stream { frames.append(frame) }
    #expect(frames.count >= 2)
    #expect(frames.first?.generation == 42)
    #expect(frames.first?.sequence == 0)
    #expect(frames.first?.sampleOffset == 0)
    #expect(frames.allSatisfy { $0.sampleRate == 16_000 })
    #expect(frames.allSatisfy { !$0.samples.isEmpty && $0.samples.allSatisfy(\.isFinite) })

    for (previous, next) in zip(frames, frames.dropFirst()) {
        #expect(next.sequence == previous.sequence + 1)
        #expect(next.sampleOffset == previous.sampleOffset + UInt64(previous.samples.count))
    }

    let outputSampleCount = frames.reduce(0) { $0 + $1.samples.count }
    #expect(outputSampleCount > 0)
    #expect(abs(outputSampleCount - sourceFrames) < 512, "Allow converter priming latency and a short unflushed tail")
    #expect(frames.flatMap(\.samples).contains { abs($0) > 0.01 })
}

@Test("Input capacity follows source rate and remains byte bounded")
func inputCapacityUsesSourceDuration() throws {
    let worker = PCMConversionWorker(generation: 43)
    try worker.prepare(sourceFormat: stereo48k)
    let metrics = worker.diagnostics()
    let frameCapacity = try #require(metrics["inputFrameCapacity"])
    let allocatedBytes = try #require(metrics["inputAllocatedByteCapacity"])
    #expect(frameCapacity >= 43_200 && frameCapacity <= 48_000)
    #expect(try #require(metrics["inputBufferCount"]) > 24)
    #expect(allocatedBytes <= PCMConversionWorker.maximumBufferedInputBytes)
    #expect(try #require(metrics["inputSlotFrameCapacity"]) <= 1_024)
    _ = worker.shutdown()
}

@Test("Callback PCM is copied into the reusable input buffer")
func copiesCallbackPCMBeforeReturning() async throws {
    var description = stereo48k
    let format = try #require(AVAudioFormat(streamDescription: &description))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_048))
    buffer.frameLength = 2_048
    let source = (0..<2_048).flatMap { index -> [Float] in
        let time = Double(index) / 48_000
        return [Float(sin(2 * .pi * 440 * time)) * 0.4, Float(sin(2 * .pi * 880 * time)) * 0.3]
    }
    let byteCount = source.count * MemoryLayout<Float>.size
    let destination = try #require(buffer.mutableAudioBufferList.pointee.mBuffers.mData)
    source.withUnsafeBytes { bytes in
        if let base = bytes.baseAddress { memcpy(destination, base, byteCount) }
    }

    let worker = PCMConversionWorker(generation: 44)
    let stream = worker.makeStream()
    try worker.prepare(sourceFormat: stereo48k)
    worker.receive(buffers: UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList),
                   format: stereo48k, hostTimestamp: 12.5, frameCount: 2_048)
    memset(destination, 0, byteCount)
    worker.finishGracefully()

    var frames: [SystemAudioFrame] = []
    for try await frame in stream { frames.append(frame) }
    #expect(!frames.isEmpty)
    #expect(frames.first?.hostTimestamp == 12.5)
    #expect(frames.first?.samples.contains(where: { abs($0) > 0.01 }) == true)
    _ = worker.shutdown()
}

@Test("A stalled consumer receives a bounded-buffer interruption")
func interruptsOnQueueOverflow() async throws {
    let worker = PCMConversionWorker(generation: 7)
    let stream = worker.makeStream()
    try worker.prepare(sourceFormat: stereo48k)
    let sourceFrames = 4_096
    let chunk = OwnedPCMChunk(
        frameCount: sourceFrames,
        hostTimestamp: nil,
        buffers: [OwnedAudioBuffer(channelCount: 2, bytes: Data(count: sourceFrames * 8))]
    )
    for _ in 0..<32 { worker.submitOwned(chunk) }
    let interruption = try #require(worker.shutdown() as? SystemAudioCaptureError)
    switch interruption {
    case .inputQueueOverflow, .consumerQueueOverflow:
        break
    default:
        Issue.record("Expected queue overflow, got \(interruption)")
    }

    var frames = 0
    do {
        for try await _ in stream { frames += 1 }
        Issue.record("The stream ended without reporting the interruption")
    } catch let error as SystemAudioCaptureError {
        switch error {
        case .inputQueueOverflow, .consumerQueueOverflow:
            break
        default:
            Issue.record("Expected a stream overflow error, got \(error)")
        }
    }
    #expect(frames <= 8)
}

@Test("Converted PCM survives short backlog and records an exact recoverable gap")
func recoversAfterPCMOutputBackpressure() async throws {
    let worker = PCMConversionWorker(generation: 7, source: .microphone)
    let stream = worker.makeStream()
    try worker.prepare(sourceFormat: stereo48k)
    let chunk = OwnedPCMChunk(frameCount: 512, hostTimestamp: nil,
        buffers: [OwnedAudioBuffer(channelCount: 2, bytes: Data(count: 512 * 8))])
    let capacity = try #require(worker.diagnostics()["outputBufferCount"])
    for _ in 0..<80 {
        worker.submitOwned(chunk)
        _ = worker.diagnostics()
    }
    #expect(worker.diagnostics()["discardedConvertedSamples"] == 0)
    for _ in 80..<(capacity + 8) {
        worker.submitOwned(chunk)
        _ = worker.diagnostics()
    }
    let diagnostics = worker.diagnostics()
    let first = try #require(diagnostics["firstDiscardedOutputSample"])
    let end = try #require(diagnostics["lastDiscardedOutputEnd"])
    #expect(end > first)
    #expect(end - first == diagnostics["discardedConvertedSamples"])
    var iterator = stream.makeAsyncIterator()
    _ = try #require(try await iterator.next())
    worker.submitOwned(chunk)
    worker.finishGracefully()
    var last: SystemAudioFrame?
    while let frame = try await iterator.next() { last = frame }
    #expect(last?.sampleOffset == UInt64(end))
    #expect(worker.shutdown() == nil)
}

@Test("Persistent converted PCM loss interrupts the stalled consumer")
func interruptsAfterPersistentPCMOutputLoss() async throws {
    let worker = PCMConversionWorker(generation: 8, source: .microphone)
    let stream = worker.makeStream()
    try worker.prepare(sourceFormat: stereo48k)
    let chunk = OwnedPCMChunk(frameCount: 512, hostTimestamp: nil,
        buffers: [OwnedAudioBuffer(channelCount: 2, bytes: Data(count: 512 * 8))])
    let capacity = try #require(worker.diagnostics()["outputBufferCount"])
    for _ in 0..<(capacity + 110) {
        worker.submitOwned(chunk)
        _ = worker.diagnostics()
    }
    #expect(worker.diagnostics()["discardedConvertedSamples", default: 0] >= 16_000)
    worker.finishGracefully()
    do {
        for try await _ in stream {}
        Issue.record("Expected a stalled consumer interruption")
    } catch let error as PCMConversionOverflowError {
        #expect(error.kind == .output)
    }
}

@Test("PCM receive rejects a frame count beyond the AudioBufferList data")
func rejectsOversizedPCMFrameCount() async throws {
    var sourceDescription = stereo48k
    let sourceFormat = try #require(AVAudioFormat(streamDescription: &sourceDescription))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 8))
    buffer.frameLength = 8

    let worker = PCMConversionWorker(generation: 8)
    let stream = worker.makeStream()
    try worker.prepare(sourceFormat: stereo48k)
    worker.receive(
        buffers: UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList),
        format: stereo48k,
        hostTimestamp: nil,
        frameCount: 9
    )
    _ = worker.shutdown()

    do {
        for try await _ in stream { Issue.record("The invalid input ended without an error") }
    } catch let error as SystemAudioCaptureError {
        if case .invalidInputBuffers = error { return }
        Issue.record("Expected invalidInputBuffers, got \(error)")
    } catch {
        Issue.record("Expected a PCM input error, got \(error)")
    }
}
