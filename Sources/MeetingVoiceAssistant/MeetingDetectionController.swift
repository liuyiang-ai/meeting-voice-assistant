import AppKit
import CoreAudio
import SwiftUI

@MainActor
final class MeetingDetectionController: ObservableObject {
    private struct AudioActivity {
        var input = false
        var output = false
    }

    private struct Candidate {
        var name: String
        var overlapSince: TimeInterval?
        var lastActive: TimeInterval
        var handled = false
    }

    private static let preferenceKey = "detectOnlineMeetings"
    private static let startDelay: TimeInterval = 3
    private static let quietDelay: TimeInterval = 20

    @Published var isEnabled = UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.preferenceKey)
            if !isEnabled { resetObservations() }
        }
    }

    var isSuspended = false {
        didSet { if isSuspended { dismissPrompt() } }
    }

    private let listener: ListeningController
    private let subtitles: SubtitlePanelController
    private var monitor: Task<Void, Never>?
    private var candidates: [String: Candidate] = [:]
    private var promptedApp: String?
    private var prompt: NSPanel?

    init(listener: ListeningController, subtitles: SubtitlePanelController) {
        self.listener = listener
        self.subtitles = subtitles
        monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.poll()
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private func poll() {
        guard isEnabled else { return }
        guard let processes = Self.processObjects() else {
            for key in Array(candidates.keys) { candidates[key]?.overlapSince = nil }
            dismissPrompt()
            return
        }

        let apps = NSWorkspace.shared.runningApplications
            .filter {
                !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                    && $0.bundleIdentifier != nil && $0.bundleURL?.pathExtension == "app"
            }
        var activity: [String: AudioActivity] = [:]
        var names: [String: String] = [:]
        for object in processes {
            guard let pid: pid_t = Self.property(kAudioProcessPropertyPID, on: object, initial: 0),
                  pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { continue }
            let input: UInt32 = Self.property(kAudioProcessPropertyIsRunningInput, on: object, initial: 0) ?? 0
            let output: UInt32 = Self.property(kAudioProcessPropertyIsRunningOutput, on: object, initial: 0) ?? 0
            guard input != 0 || output != 0,
                  let app = Self.owner(of: pid, among: apps),
                  let bundle = app.bundleIdentifier else { continue }
            let key = "\(bundle):\(app.processIdentifier)"
            var channels = activity[key, default: AudioActivity()]
            channels.input = channels.input || input != 0
            channels.output = channels.output || output != 0
            activity[key] = channels
            names[key] = app.localizedName ?? bundle
        }

        let now = ProcessInfo.processInfo.systemUptime
        let busy = listener.isBusy || listener.isMeetingOpen || isSuspended
        if busy { dismissPrompt() }
        for key in Set(candidates.keys).union(activity.keys).sorted() {
            guard let current = activity[key] else {
                candidates[key]?.overlapSince = nil
                if let candidate = candidates[key], now - candidate.lastActive >= Self.quietDelay {
                    if promptedApp == key { dismissPrompt() }
                    candidates.removeValue(forKey: key)
                }
                continue
            }
            var candidate = candidates[key] ?? Candidate(name: names[key] ?? key, lastActive: now)
            candidate.lastActive = now
            if current.input && current.output {
                candidate.overlapSince = candidate.overlapSince ?? now
            } else {
                candidate.overlapSince = nil
            }
            if !candidate.handled, let since = candidate.overlapSince, now - since >= Self.startDelay {
                if busy {
                    candidate.handled = true
                } else if promptedApp == nil {
                    candidate.handled = true
                    showPrompt(for: key, name: candidate.name)
                }
            }
            candidates[key] = candidate
        }
    }

    private func showPrompt(for key: String, name: String) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 350, height: 150),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "会议语音助手"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: MeetingStartPrompt(
            name: name,
            dismiss: { [weak self] in self?.dismissPrompt() },
            accept: { [weak self] in self?.acceptPrompt(for: key) }
        ))
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 20, y: frame.maxY - 20))
        }
        promptedApp = key
        prompt = panel
        panel.orderFrontRegardless()
    }

    private func acceptPrompt(for key: String) {
        guard promptedApp == key, isEnabled, !isSuspended, !listener.isBusy, !listener.isMeetingOpen else { return }
        dismissPrompt()
        listener.start(source: .both)
        subtitles.show()
    }

    private func dismissPrompt() {
        prompt?.orderOut(nil)
        prompt = nil
        promptedApp = nil
    }

    private func resetObservations() {
        dismissPrompt()
        candidates.removeAll()
    }

    private static func owner(of pid: pid_t, among apps: [NSRunningApplication]) -> NSRunningApplication? {
        let directApp = apps.first(where: { $0.processIdentifier == pid })
        guard let helper = directApp ?? NSRunningApplication(processIdentifier: pid),
              let path = helper.bundleURL?.standardizedFileURL.path else { return nil }
        return apps.filter { app in
            guard let appPath = app.bundleURL?.standardizedFileURL.path else { return false }
            return path.hasPrefix(appPath + "/Contents/")
        }.min { ($0.bundleURL?.path.count ?? 0) < ($1.bundleURL?.path.count ?? 0) } ?? directApp
    }

    private static func processObjects() -> [AudioObjectID]? {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        let stride = MemoryLayout<AudioObjectID>.stride
        guard size % UInt32(stride) == 0 else { return nil }
        guard size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        let status = objects.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr, Int(size) / stride <= objects.count else { return nil }
        return Array(objects.prefix(Int(size) / stride))
    }

    private static func property<T>(_ selector: AudioObjectPropertySelector, on object: AudioObjectID, initial: T) -> T? {
        var address = address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr && size == MemoryLayout<T>.size ? value : nil
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}

@MainActor
private struct MeetingStartPrompt: View {
    let name: String
    let dismiss: () -> Void
    let accept: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("检测到可能的线上会议").font(.headline)
            Text(name).foregroundStyle(.secondary).lineLimit(1)
            HStack {
                Button("忽略", action: dismiss)
                Spacer()
                Button("开启双路字幕", action: accept)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 350)
    }
}
