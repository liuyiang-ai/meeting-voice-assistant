import Foundation
import MeetingCapture

enum RecordingProcessProbe {
    static func readActiveRecording(in directory: URL) async throws {
        guard let session = RecordingSession.load(in: directory), session.isRunning(in: directory)
        else { throw MeetingRecordingWorker.Failure(message: "没有活跃的录音进程。") }
        let connection = RecordingConnection(directory: directory, session: session)
        let (stream, output) = AsyncThrowingStream<SystemAudioFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(4))
        let reader = Task.detached(priority: .utility) {
            await connection.readFrames(generation: session.generation, reattaching: true, into: output)
        }
        defer { reader.cancel() }
        var iterator = stream.makeAsyncIterator()
        guard let frame = try await iterator.next(), !frame.samples.isEmpty else {
            throw MeetingRecordingWorker.Failure(message: "未接收到录音样本。")
        }
        print("\(session.meeting.uuidString) \(session.run.uuidString) \(frame.sampleOffset) \(frame.samples.count)")
    }

    static func run() async throws {
        let arguments = CommandLine.arguments.dropFirst(2)
        guard arguments.count == 1, let seconds = arguments.first.flatMap(Int.init),
              (1...30).contains(seconds) else { throw CocoaError(.validationMissingMandatoryProperty) }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let archive = MeetingArchive(id: UUID(), root: root) { message in
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
        print(archive.directory.path)
        fflush(nil)
        defer { try? FileManager.default.removeItem(at: root) }
        let peaks = try await DualAudioCapture.withFrames(
            generation: 1,
            onFinishAvailable: { finish in
                Task.detached {
                    try await Task.sleep(for: .seconds(seconds))
                    finish()
                }
            },
            onLaneEnded: { lane, reason in
                archive.record("audioLaneEnded", ["lane": lane.rawValue, "reason": reason ?? "采集停止"])
            }
        ) { frames in
            var systemPeak: Float = 0
            var microphonePeak: Float = 0
            for try await frame in frames {
                if let tracks = frame.dualTracks {
                    for sample in tracks.systemAudio { systemPeak = max(systemPeak, abs(sample)) }
                    for sample in tracks.microphone { microphonePeak = max(microphonePeak, abs(sample)) }
                }
                archive.append(frame.samples, dualTracks: frame.dualTracks, hostTimestamp: frame.hostTimestamp)
            }
            return (systemPeak, microphonePeak)
        }
        archive.finish(at: Date())
        await archive.settle()
        let sizes = try ["audio.wav", "system.wav", "microphone.wav"].map { name in
            try archive.directory.appending(path: name).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        }
        guard sizes.allSatisfy({ $0 > 44 }), Set(sizes).count == 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        print("三轨字节数：\(sizes)")
        print("系统音频峰值 \(peaks.0)，麦克风峰值 \(peaks.1)")
    }
}
