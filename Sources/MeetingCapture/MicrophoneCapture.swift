import AVFoundation
import CoreAudio
import Foundation

/// Captures one scoped stream of owned 16 kHz mono Float32 microphone audio.
@MainActor
public enum MicrophoneCapture {
    public static func withFrames<T>(
        generation: UInt64,
        onFinishAvailable: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
        onDiagnostics: @Sendable ([String: Int]) -> Void = { _ in },
        consume: (AsyncThrowingStream<SystemAudioFrame, Error>) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard await AudioCaptureProbe.microphoneAuthorizationGranted() else {
            throw MicrophoneCaptureError.permissionDenied
        }
        try Task.checkCancellation()

        let session = MicrophoneCaptureSession(engine: AVAudioEngine())
        let worker = PCMConversionWorker(generation: generation, source: .microphone)
        worker.attach(stopNativeSession: { [weak session] in
            _ = Task { @MainActor in session?.cleanup() }
        })
        let stream = worker.makeStream()

        let outcome: Result<T, Error>
        do {
            let value = try await withTaskCancellationHandler {
                let format = try session.inputFormat()
                try worker.prepare(sourceFormat: format)
                session.observeConfigurationChanges(worker: worker)
                session.installTap(callback: makeTapCallback(worker: worker))
                session.prepare()
                try Task.checkCancellation()
                try session.start()
                try Task.checkCancellation()
                onFinishAvailable? { worker.finishGracefully() }
                let value = try await consume(stream)
                try Task.checkCancellation()
                return value
            } onCancel: {
                worker.cancel()
            }
            outcome = .success(value)
        } catch {
            outcome = .failure(error)
        }

        worker.stopAccepting()
        session.cleanup()
        let interruption = worker.shutdown()
        onDiagnostics(worker.diagnostics())
        if case .success = outcome, let interruption { throw interruption }
        return try outcome.get()
    }

    nonisolated private static func makeTapCallback(worker: PCMConversionWorker) -> AVAudioNodeTapBlock {
        { buffer, time in
            let format = buffer.format.streamDescription.pointee
            let timestamp = time.isHostTimeValid
                ? AVAudioTime.seconds(forHostTime: time.hostTime)
                : nil
            worker.receive(
                buffers: UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList),
                format: format,
                hostTimestamp: timestamp.flatMap { $0.isFinite ? $0 : nil },
                frameCount: Int(buffer.frameLength)
            )
        }
    }
}

public enum MicrophoneCaptureError: LocalizedError, Sendable {
    case permissionDenied
    case noInput
    case deviceConfigurationChanged

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "麦克风未获授权。请检查「隐私与安全性 → 麦克风」。"
        case .noInput:
            "找不到可用的麦克风输入。"
        case .deviceConfigurationChanged:
            "麦克风设备配置发生变化，采集已中断。请重新开始采集。"
        }
    }
}

@MainActor
private final class MicrophoneCaptureSession {
    private let engine: AVAudioEngine
    private let input: AVAudioInputNode
    private var observer: NSObjectProtocol?
    private var tapInstalled = false
    private var engineNeedsStop = true

    init(engine: AVAudioEngine) {
        self.engine = engine
        input = engine.inputNode
    }

    func inputFormat() throws -> AudioStreamBasicDescription {
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw MicrophoneCaptureError.noInput
        }
        return format.streamDescription.pointee
    }

    func observeConfigurationChanges(worker: PCMConversionWorker) {
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            worker.interrupt(MicrophoneCaptureError.deviceConfigurationChanged)
        }
    }

    func installTap(callback: @escaping AVAudioNodeTapBlock) {
        input.installTap(onBus: 0, bufferSize: 1_024, format: nil, block: callback)
        tapInstalled = true
    }

    func prepare() {
        engine.prepare()
    }

    func start() throws {
        engineNeedsStop = true
        try engine.start()
    }

    func cleanup() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        stopCapture()
    }

    private func stopCapture() {
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engineNeedsStop {
            engine.stop()
            engineNeedsStop = false
        }
    }
}
