import AVFoundation
import CoreAudio
import Darwin
import Foundation
import ScreenCaptureKit
import Synchronization

/// A bounded device diagnostic. Audio samples are inspected in the callback and discarded.
public enum AudioCaptureProbe {
    @MainActor
    public static func systemAudio() async throws -> Report {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true
            )
            guard let display = content.displays.first else { throw Failure.noDisplay }
            let output = SystemAudioOutput()
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
            let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                try? await stream.stopCapture()
                throw error
            }
            try await stream.stopCapture()
            return try output.statistics.report()
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw Failure.systemPermission
        }
    }

    @MainActor
    public static func coreAudioSystemAudio() async throws -> Report {
        try Task.checkCancellation()
        let (session, format) = try prepareCoreAudioTap()
        let statistics = Statistics()
        do {
            try session.createIOProc(format: format) { buffers, callbackFormat, inputTime in
                guard let frames = frameCount(in: buffers, format: callbackFormat) else {
                    statistics.invalidTapBuffers()
                    return
                }
                let timestamp = hostTimestamp(inputTime)
                let level = frames > 0 ? peak(in: buffers, format: callbackFormat) : nil
                statistics.record(
                    description: callbackFormat, frameCount: frames, timestamp: timestamp, peak: level
                )
            }
            try session.start()
            try await Task.sleep(for: .seconds(3))
        } catch {
            do {
                try session.cleanup()
            } catch let cleanupError as Failure {
                throw cleanupError.including(error)
            }
            throw error
        }
        try session.cleanup()
        return try statistics.report(noFrames: .noTapFrames)
    }

    static func prepareCoreAudioTap() throws -> (CoreAudioTapSession, AudioStreamBasicDescription) {
        let outputUID = try defaultOutputDeviceUID()
        let processObjectID = try currentProcessObjectID()
        let tapUUID = UUID()
        let tapDescription = CATapDescription()
        tapDescription.name = "会议语音助手系统音频诊断"
        tapDescription.uuid = tapUUID
        tapDescription.processes = [processObjectID]
        tapDescription.isExclusive = true
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .unmuted
        tapDescription.deviceUID = outputUID
        tapDescription.stream = 0

        let session = CoreAudioTapSession()
        do {
            let tapID = try session.createTap(tapDescription)
            try session.createAggregate(tapUID: tapUUID.uuidString)
            return (session, try tapFormat(for: tapID))
        } catch {
            do {
                try session.cleanup()
            } catch let cleanupError as Failure {
                throw cleanupError.including(error)
            }
            throw error
        }
    }

    @MainActor
    public static func microphone() async throws -> Report {
        guard await microphoneAuthorizationGranted() else { throw Failure.micPermission }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure.noInput }
        let statistics = Statistics()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            statistics.interrupted()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        input.installTap(onBus: 0, bufferSize: 1_024, format: nil, block: microphoneTap(statistics))
        defer {
            input.removeTap(onBus: 0)
            engine.stop()
        }
        engine.prepare()
        try engine.start()
        try await Task.sleep(for: .seconds(3))
        return try statistics.report()
    }

    @MainActor
    static func microphoneAuthorizationGranted() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    private static func microphoneTap(_ statistics: Statistics) -> AVAudioNodeTapBlock {
        { buffer, time in
            let timestamp = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : nil
            let description = buffer.format.streamDescription.pointee
            statistics.record(
                description: description,
                frameCount: Int(buffer.frameLength), timestamp: timestamp,
                peak: peak(in: UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList), format: description)
            )
        }
    }

    public struct Report: Sendable {
        public let sampleRate: Double
        public let channels: UInt32
        public let float32: Bool
        public let interleaved: Bool
        public let buffers: Int
        public let frames: Int
        public let timedBuffers: Int
        public let timestampRegressions: Int
        public let peak: Float?
    }

    enum Failure: LocalizedError {
        case systemPermission, micPermission, noDisplay, noInput, noDefaultOutput, noProcessObject
        case invalidTapFormat, invalidTapBuffers, interrupted, noBuffers, noTapFrames
        case coreAudio(stage: String, status: OSStatus)
        case cleanup(stage: String, status: OSStatus, whileHandling: String)

        var errorDescription: String? {
            switch self {
            case .systemPermission: "系统音频采集未获授权。请检查「隐私与安全性 → 屏幕与系统音频录制」。"
            case .micPermission: "麦克风未获授权。请检查「隐私与安全性 → 麦克风」。"
            case .noDisplay: "找不到可采集的显示器。"
            case .noInput: "找不到可用的麦克风输入。"
            case .noDefaultOutput: "找不到默认输出设备。请连接或选择一个音频输出设备后重试。"
            case .noProcessObject: "Core Audio 未返回当前进程对象，无法排除本应用自身音频。"
            case .invalidTapFormat: "Core Audio Tap 返回了无效或不支持的 PCM 格式。"
            case .invalidTapBuffers: "Core Audio Tap 输入缓冲区与报告格式不匹配。"
            case .interrupted: "测试期间采集中断或设备配置发生变化。请重试。"
            case .noBuffers: "未收到音频。请确认音源有声音后重试。"
            case .noTapFrames: "3 秒内未收到系统音频帧。请确认默认输出设备正在播放，并检查「隐私与安全性 → 仅系统音频录制」。"
            case let .coreAudio(stage, status):
                "\(stage)失败（OSStatus \(status)）。请检查「隐私与安全性 → 仅系统音频录制」。"
            case let .cleanup(stage, status, operation):
                "\(stage)失败（OSStatus \(status)）。原错误：\(operation)"
            }
        }

        func including(_ error: Error) -> Failure {
            guard case let .coreAudio(stage, status) = self else { return self }
            return .cleanup(stage: stage, status: status, whileHandling: error.localizedDescription)
        }
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let deviceStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        try checkCoreAudio(deviceStatus, stage: "读取默认输出设备")
        guard deviceID != kAudioObjectUnknown else { throw Failure.noDefaultOutput }

        address = propertyAddress(kAudioDevicePropertyDeviceUID)
        var unmanagedUID: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let uidStatus = AudioObjectGetPropertyData(
            deviceID, &address, 0, nil, &size, &unmanagedUID
        )
        try checkCoreAudio(uidStatus, stage: "读取默认输出设备 UID")
        guard let unmanagedUID else { throw Failure.noDefaultOutput }
        return unmanagedUID.takeRetainedValue() as String
    }

    private static func currentProcessObjectID() throws -> AudioObjectID {
        var address = propertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var processID = AudioObjectID(kAudioObjectUnknown)
        var processIdentifier = getpid()
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &processIdentifier,
            &size,
            &processID
        )
        try checkCoreAudio(status, stage: "查询当前进程对象")
        guard processID != kAudioObjectUnknown else { throw Failure.noProcessObject }
        return processID
    }

    private static func tapFormat(for tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = propertyAddress(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        try checkCoreAudio(status, stage: "读取 Process Tap 格式")
        guard size == UInt32(MemoryLayout<AudioStreamBasicDescription>.size), isValidTapFormat(format) else {
            throw Failure.invalidTapFormat
        }
        return format
    }

    private static func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func checkCoreAudio(_ status: OSStatus, stage: String) throws {
        guard status == noErr else { throw Failure.coreAudio(stage: stage, status: status) }
    }

    static func isValidTapFormat(_ format: AudioStreamBasicDescription) -> Bool {
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mSampleRate.isFinite, format.mSampleRate > 0,
              format.mChannelsPerFrame > 0,
              format.mFramesPerPacket == 1,
              format.mBytesPerFrame > 0,
              format.mBytesPerPacket == format.mBytesPerFrame,
              format.mBitsPerChannel > 0 else { return false }

        let bytesPerFrame = Int(format.mBytesPerFrame)
        let channelCount = Int(format.mChannelsPerFrame)
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bytesPerSample: Int
        if nonInterleaved {
            bytesPerSample = bytesPerFrame
        } else {
            guard bytesPerFrame % channelCount == 0 else { return false }
            bytesPerSample = bytesPerFrame / channelCount
        }
        return bytesPerSample > 0 && bytesPerSample * 8 >= Int(format.mBitsPerChannel)
    }

    static func frameCount(
        in buffers: UnsafeMutableAudioBufferListPointer,
        format: AudioStreamBasicDescription
    ) -> Int? {
        guard isValidTapFormat(format) else { return nil }
        guard buffers.count > 0 else { return 0 }

        let channelCount = Int(format.mChannelsPerFrame)
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bytesPerSample: Int
        if nonInterleaved {
            bytesPerSample = Int(format.mBytesPerFrame)
        } else {
            let bytesPerFrame = Int(format.mBytesPerFrame)
            guard bytesPerFrame % channelCount == 0 else { return nil }
            bytesPerSample = bytesPerFrame / channelCount
        }

        var totalChannels = 0
        var minimumFrames: Int?
        for buffer in buffers {
            let bufferChannels = Int(buffer.mNumberChannels)
            guard bufferChannels > 0,
                  bufferChannels <= channelCount - totalChannels,
                  !nonInterleaved || bufferChannels == 1 else { return nil }
            totalChannels += bufferChannels

            let bytesPerBufferFrame = bytesPerSample * bufferChannels
            guard bytesPerBufferFrame > 0 else { return nil }
            let frames = buffer.mData == nil ? 0 : Int(buffer.mDataByteSize) / bytesPerBufferFrame
            minimumFrames = min(minimumFrames ?? frames, frames)
        }
        guard totalChannels == channelCount else { return nil }
        return minimumFrames ?? 0
    }

    static func hostTimestamp(_ time: AudioTimeStamp) -> Double? {
        guard time.mFlags.contains(.hostTimeValid) else { return nil }
        let seconds = Double(AudioConvertHostTimeToNanos(time.mHostTime)) / 1_000_000_000
        return seconds.isFinite ? seconds : nil
    }

    final class CoreAudioTapSession: @unchecked Sendable {
        private var tapID: AudioObjectID?
        private var aggregateID: AudioObjectID?
        private var ioProcID: AudioDeviceIOProcID?
        private var isRunning = false
        private let queue = DispatchQueue(label: "meeting-voice-assistant.core-audio-tap-probe")
        private let lifecycleLock = NSLock()

        func createTap(_ description: CATapDescription) throws -> AudioObjectID {
            var createdID = AudioObjectID(kAudioObjectUnknown)
            let status = AudioHardwareCreateProcessTap(description, &createdID)
            if createdID != kAudioObjectUnknown { tapID = createdID }
            try checkCoreAudio(status, stage: "创建 Core Audio Process Tap")
            guard tapID != nil else {
                throw Failure.coreAudio(stage: "创建 Core Audio Process Tap（未返回对象）", status: kAudioHardwareBadObjectError)
            }
            return createdID
        }

        func createAggregate(tapUID: String) throws {
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey: "会议语音助手系统音频诊断",
                kAudioAggregateDeviceUIDKey: "com.yiang.meeting-voice-assistant.probe.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]],
            ]
            var createdID = AudioObjectID(kAudioObjectUnknown)
            let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &createdID)
            if createdID != kAudioObjectUnknown { aggregateID = createdID }
            try checkCoreAudio(status, stage: "创建私有 Tap 聚合设备")
            guard aggregateID != nil else {
                throw Failure.coreAudio(stage: "创建私有 Tap 聚合设备（未返回对象）", status: kAudioHardwareBadObjectError)
            }
        }

        func createIOProc(
            format: AudioStreamBasicDescription,
            onInput: @escaping @Sendable (
                UnsafeMutableAudioBufferListPointer,
                AudioStreamBasicDescription,
                AudioTimeStamp
            ) -> Void
        ) throws {
            guard let aggregateID else { throw Failure.invalidTapFormat }
            var createdID: AudioDeviceIOProcID?
            let status = AudioDeviceCreateIOProcIDWithBlock(&createdID, aggregateID, queue) {
                _, inputData, inputTime, _, _ in
                // The Core Audio input list is const; the shared buffer helpers only read it.
                let buffers = UnsafeMutableAudioBufferListPointer(
                    UnsafeMutablePointer(mutating: inputData)
                )
                onInput(buffers, format, inputTime.pointee)
            }
            if let createdID { ioProcID = createdID }
            try checkCoreAudio(status, stage: "创建音频 IOProc")
            guard ioProcID != nil else { throw Failure.invalidTapFormat }
        }

        func start() throws {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            guard let aggregateID, let ioProcID else { throw Failure.invalidTapFormat }
            let status = AudioDeviceStart(aggregateID, ioProcID)
            try checkCoreAudio(status, stage: "启动音频 IOProc")
            isRunning = true
        }

        func stop() throws {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            try stopIfRunning()
        }

        func cleanup() throws {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            var firstFailure: Failure?
            do {
                try stopIfRunning()
            } catch let failure as Failure {
                firstFailure = failure
            }
            if let aggregateID, let ioProcID {
                let status = AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
                self.ioProcID = nil
                if status != noErr, case nil = firstFailure {
                    firstFailure = .coreAudio(stage: "移除音频 IOProc", status: status)
                }
            }
            if let aggregateID {
                let status = AudioHardwareDestroyAggregateDevice(aggregateID)
                self.aggregateID = nil
                if status != noErr, case nil = firstFailure {
                    firstFailure = .coreAudio(stage: "销毁私有 Tap 聚合设备", status: status)
                }
            }
            if let tapID {
                let status = AudioHardwareDestroyProcessTap(tapID)
                self.tapID = nil
                if status != noErr, case nil = firstFailure {
                    firstFailure = .coreAudio(stage: "销毁 Core Audio Process Tap", status: status)
                }
            }
            if let firstFailure { throw firstFailure }
        }

        private func stopIfRunning() throws {
            guard isRunning, let aggregateID, let ioProcID else { return }
            let status = AudioDeviceStop(aggregateID, ioProcID)
            try checkCoreAudio(status, stage: "停止音频 IOProc")
            isRunning = false
        }
    }

    private final class SystemAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate {
        let queue = DispatchQueue(label: "meeting-voice-assistant.system-audio-probe")
        let statistics = Statistics()

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .audio, sampleBuffer.isValid,
                  let description = sampleBuffer.formatDescription?.audioStreamBasicDescription else { return }
            let timestamp = sampleBuffer.presentationTimeStamp.seconds
            let level = try? sampleBuffer.withAudioBufferList { buffers, _ in
                peak(in: buffers, format: description)
            }
            statistics.record(
                description: description, frameCount: sampleBuffer.numSamples,
                timestamp: timestamp.isFinite ? timestamp : nil, peak: level ?? nil
            )
        }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
            statistics.interrupted()
        }
    }

    private static func peak(in buffers: UnsafeMutableAudioBufferListPointer, format: AudioStreamBasicDescription) -> Float? {
        guard isFloat32(format) else { return nil }
        var peak: Float = 0
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let samples = UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: Float.self),
                count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            )
            for sample in samples where sample.isFinite { peak = max(peak, abs(sample)) }
        }
        return peak
    }

    private static func isFloat32(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
    }

    private final class Statistics: Sendable {
        private struct State: Sendable {
            var description: AudioStreamBasicDescription?
            var buffers = 0
            var frames = 0
            var timedBuffers = 0
            var lastTimestamp: Double?
            var regressions = 0
            var peak: Float?
            var interrupted = false
            var invalidTapBuffers = false
        }

        private let state = Mutex(State())

        func record(description: AudioStreamBasicDescription, frameCount: Int, timestamp: Double?, peak: Float?) {
            state.withLock { state in
                state.description = description
                state.buffers += 1
                state.frames += frameCount
                if let timestamp {
                    state.timedBuffers += 1
                    if let previous = state.lastTimestamp, timestamp < previous { state.regressions += 1 }
                    state.lastTimestamp = timestamp
                }
                if let peak { state.peak = max(state.peak ?? 0, peak) }
            }
        }

        func interrupted() { state.withLock { $0.interrupted = true } }
        func invalidTapBuffers() { state.withLock { $0.invalidTapBuffers = true } }

        func report(noFrames: Failure = .noBuffers) throws -> Report {
            try state.withLock { state in
                guard !state.interrupted else { throw Failure.interrupted }
                guard !state.invalidTapBuffers else { throw Failure.invalidTapBuffers }
                guard let description = state.description, state.frames > 0 else { throw noFrames }
                return Report(
                    sampleRate: description.mSampleRate, channels: description.mChannelsPerFrame,
                    float32: isFloat32(description),
                    interleaved: description.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
                    buffers: state.buffers, frames: state.frames, timedBuffers: state.timedBuffers,
                    timestampRegressions: state.regressions, peak: state.peak
                )
            }
        }
    }
}
