import AppKit
import MeetingCapture
import MeetingCore
import SwiftUI

@main
enum MeetingVoiceAssistantEntry {
    @MainActor
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--recording-probe" {
            try await RecordingProcessProbe.run()
        } else if arguments.first == "--recording-reader-probe", arguments.count == 2 {
            try await RecordingProcessProbe.readActiveRecording(in: URL(fileURLWithPath: arguments[1]))
        } else if arguments.first == "--recording-worker", arguments.count == 3,
                  let run = UUID(uuidString: arguments[2]) {
            try await MeetingRecordingWorker.run(directory: URL(fileURLWithPath: arguments[1]), run: run)
        } else if arguments.first == "--qwen-asr-probe", arguments.count >= 2 {
            let terms = Array(arguments.dropFirst(2))
            try await QwenRecognitionProbe.run(audio: URL(fileURLWithPath: arguments[1]),
                                               terms: terms.filter { $0 != "--fallback" },
                                               useFallback: terms.contains("--fallback"))
        } else if arguments.first == "--speaker-overlap-probe", arguments.count == 2 {
            try MeetingSpeakerSeparation.probeOverlappingWindows(audio: URL(fileURLWithPath: arguments[1]))
        } else if arguments.first == "--speaker-backfill-probe", arguments.count == 2 {
            try await MeetingSpeakerSeparation.probeSpeakerBackfill(in: URL(fileURLWithPath: arguments[1]))
        } else {
            MeetingVoiceAssistantApp.main()
        }
    }
}

@MainActor
struct MeetingVoiceAssistantApp: App {
    @NSApplicationDelegateAdaptor(MeetingApplicationDelegate.self) private var applicationDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var subtitleStore: SubtitleStore
    @StateObject private var panelController: SubtitlePanelController
    @StateObject private var listeningController: ListeningController
    @StateObject private var meetingDetection: MeetingDetectionController
    @StateObject private var research: MeetingResearchStore
    @StateObject private var agent: MeetingAgentStore
    @State private var probeResult: String?
    @State private var probeTask: Task<Void, Never>?
    @State private var isQuitting = false

    private static let mainWindowID = "meeting-console"
    private var isProbing: Bool { probeTask != nil }

    init() {
        let launch = Date()
        let savedMeeting = RecordingSession.latestOpenMeeting()
        let restoredID = savedMeeting?.1.id
        Task.detached(priority: .utility) { MeetingArchive.recoverInterrupted(before: launch, excluding: restoredID) }
        let store = SubtitleStore()
        let panel = SubtitlePanelController(store: store)
        let listener = ListeningController(subtitleStore: store)
        _subtitleStore = StateObject(wrappedValue: store)
        _panelController = StateObject(wrappedValue: panel)
        _listeningController = StateObject(wrappedValue: listener)
        _meetingDetection = StateObject(wrappedValue: MeetingDetectionController(listener: listener, subtitles: panel))
        let agent = MeetingAgentStore(subtitles: store)
        _agent = StateObject(wrappedValue: agent)
        let research = MeetingResearchStore(subtitles: store, agent: agent)
        _research = StateObject(wrappedValue: research)
        if let (session, header) = savedMeeting {
            store.restoreMeeting(header, recordingGeneration: session?.generation ?? 0)
            listener.restoreRecording(session)
            if listener.isMeetingOpen, let directory = store.meetingArchive?.directory {
                Task {
                    await agent.restoreRecent(matching: header.id)
                    await research.restoreCandidates(in: directory)
                }
            }
        }
        MeetingNoteExport.resumePending()
    }

    var body: some Scene {
        Window("会议语音助手", id: Self.mainWindowID) {
            MeetingConsoleView(
                subtitleStore: subtitleStore,
                panelController: panelController,
                listeningController: listeningController,
                research: research,
                agent: agent,
                isProbing: isProbing,
                isQuitting: isQuitting
            )
            .alert("会议是否已经结束？", isPresented: Binding(
                get: { listeningController.meetingEndReminder != nil },
                set: { _ in }
            )) {
                Button("结束会议", role: .destructive) { listeningController.endMeeting() }
                Button("取消", role: .cancel) { listeningController.deferMeetingEnd() }
            } message: {
                if let deadline = listeningController.meetingEndReminder {
                    Text("若未处理，会议将在 \(deadline.formatted(date: .omitted, time: .shortened)) 自动结束。")
                }
            }
        }
        .defaultSize(width: 1_040, height: 700)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开主窗口") {
                    openMainWindow()
                }
            }
        }

        Settings {
            SubtitleTranslationSettings(store: subtitleStore)
        }

        MenuBarExtra {
            Button("打开主窗口") {
                openMainWindow()
            }
            SettingsLink { Text("设置…") }
            Divider()
            Text(listeningController.statusText)
            if let failureMessage = listeningController.failureMessage {
                Text(failureMessage)
            }
            if listeningController.isListening || listeningController.isStarting {
                Button("暂停监听") {
                    listeningController.stop()
                }
                .disabled(isProbing || isQuitting)
            } else {
                Button(listeningController.isMeetingOpen ? "继续监听" : "开始监听") {
                    guard !isProbing, !isQuitting else { return }
                    panelController.show()
                    listeningController.start()
                }
                .disabled(isProbing || isQuitting || listeningController.isBusy)
            }
            if listeningController.isMeetingOpen {
                Button("结束会议…") {
                    let prompt = NSAlert()
                    prompt.messageText = "结束这场会议？"
                    prompt.informativeText = "监听将停止。下次开始监听会开启新会议。"
                    prompt.addButton(withTitle: "取消").keyEquivalent = "\r"
                    prompt.addButton(withTitle: "确认结束").hasDestructiveAction = true
                    if prompt.runModal() == .alertSecondButtonReturn { listeningController.endMeeting() }
                }
                .disabled(isQuitting)
            }
            Menu("选择音源") {
                Button { listeningController.selectSource(.both) } label: { sourceLabel(.both) }
                    .disabled(isProbing || isQuitting)
                Button {
                    listeningController.selectSource(.systemAudio)
                } label: {
                    sourceLabel(.systemAudio)
                }
                .disabled(isProbing || isQuitting)
                Button {
                    listeningController.selectSource(.microphone)
                } label: {
                    sourceLabel(.microphone)
                }
                .disabled(isProbing || isQuitting)
            }
            Toggle("自动检测线上会议", isOn: $meetingDetection.isEnabled)
                .disabled(isQuitting)
            Divider()
            Button(panelController.isVisible ? "隐藏字幕" : "显示字幕") {
                panelController.toggle()
            }
            Divider()
            Button("测试系统音频（3 秒）") {
                runProbe(AudioCaptureProbe.systemAudio)
            }
            .disabled(isProbing || isQuitting || listeningController.isBusy)
            Button("测试 Core Audio 系统音频（3 秒）") {
                runProbe(AudioCaptureProbe.coreAudioSystemAudio)
            }
            .disabled(isProbing || isQuitting || listeningController.isBusy)
            Button("测试麦克风（3 秒）") {
                runProbe(AudioCaptureProbe.microphone)
            }
            .disabled(isProbing || isQuitting || listeningController.isBusy)
            if let probeResult {
                Text(probeResult)
            }
            Divider()
            Button("退出") {
                guard !isQuitting else { return }
                isQuitting = true
                meetingDetection.isSuspended = true
                let activeProbe = probeTask
                activeProbe?.cancel()
                Task { @MainActor in
                    await agent.stopForExit()
                    await research.settleForExit()
                    await listeningController.stopAndSettle()
                    await subtitleStore.settleForExit()
                    if let activeProbe {
                        await activeProbe.value
                    }
                    NSApp.terminate(nil)
                }
            }
            .disabled(isQuitting)
        } label: {
            Label("会议语音助手", systemImage: "waveform")
        }
        .menuBarExtraStyle(.menu)
    }

    private func openMainWindow() {
        openWindow(id: Self.mainWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func runProbe(_ capture: @escaping @MainActor () async throws -> AudioCaptureProbe.Report) {
        guard !isProbing, !isQuitting, !listeningController.isBusy else { return }
        probeResult = "正在测试音频…"
        meetingDetection.isSuspended = true
        probeTask = Task { @MainActor in
            defer {
                probeTask = nil
                if !isQuitting { meetingDetection.isSuspended = false }
            }
            do {
                let result = try await capture()
                let level = result.peak.map { String(format: "%.3f", $0) } ?? "—"
                let format = result.float32 ? "Float32" : "其他格式"
                let layout = result.interleaved ? "交错" : "非交错"
                probeResult = "\(Int(result.sampleRate)) Hz · \(result.channels) 声道 · \(format) · \(layout)\n\(result.frames) 帧 · 峰值 \(level)\n时间戳 \(result.timedBuffers)/\(result.buffers) · 回退 \(result.timestampRegressions)"
            } catch {
                probeResult = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func sourceLabel(_ source: SubtitleAudioSource) -> some View {
        if listeningController.requestedSource == source {
            Label(source.displayName, systemImage: "checkmark")
        } else {
            Text(source.displayName)
        }
    }

}

@MainActor
private final class MeetingApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard let resource = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              let url = Bundle.main.url(forResource: resource, withExtension: nil),
              let icon = NSImage(contentsOf: url) else { return }
        NSApplication.shared.applicationIconImage = icon
    }
}
