import AppKit
import SwiftUI

struct SegmentedButtonPicker<Selection: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    let accessibilityLabel: String
    @Binding var selection: Selection
    let options: [(String, Selection)]

    init(
        _ accessibilityLabel: String,
        selection: Binding<Selection>,
        options: [(String, Selection)]
    ) {
        self.accessibilityLabel = accessibilityLabel
        self._selection = selection
        self.options = options
    }

    var body: some View {
        let selectionColor = colorScheme == .dark
            ? Color(red: 0.52, green: 0.86, blue: 0.65)
            : Color(red: 0.09, green: 0.42, blue: 0.22)
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let isSelected = selection == option.1

                Button {
                    selection = option.1
                } label: {
                    Text(option.0)
                        .font(isSelected ? MeetingTypography.controlEmphasis : MeetingTypography.control)
                        .foregroundStyle(isSelected ? selectionColor : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 27)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(selectionColor.opacity(0.12))
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .opacity(isEnabled ? 1 : 0.55)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}

struct MeetingFunctionRail: View {
    let isQuitting: Bool
    let archiveIsAvailable: Bool
    let translationEnabled: Bool
    let subtitlesAreVisible: Bool
    let toggleTranslation: () -> Void
    let toggleSubtitles: () -> Void
    let openArchive: () -> Void

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: "waveform")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.green)
                .frame(width: 36, height: 36)
                .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                .help("当前会议")
                .accessibilityLabel("当前会议")

            actionButton(
                symbol: "character.bubble",
                title: translationEnabled ? "停止翻译" : "开始翻译",
                isSelected: translationEnabled,
                action: toggleTranslation
            )
            .disabled(isQuitting)

            actionButton(
                symbol: subtitlesAreVisible ? "rectangle.slash" : "rectangle",
                title: subtitlesAreVisible ? "隐藏悬浮字幕" : "显示悬浮字幕",
                isSelected: subtitlesAreVisible,
                action: toggleSubtitles
            )
            .disabled(isQuitting)

            Spacer(minLength: 12)

            actionButton(
                symbol: "folder",
                title: "打开会议记录",
                action: openArchive
            )
            .disabled(isQuitting || !archiveIsAvailable)

            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 15))
                    .frame(width: 36, height: 36)
                    .contentShape(RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("设置")
            .accessibilityLabel("设置")
            .disabled(isQuitting)
        }
        .padding(.vertical, 12)
        .frame(width: 54)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func actionButton(
        symbol: String,
        title: String,
        isSelected: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .frame(width: 36, height: 36)
                .contentShape(RoundedRectangle(cornerRadius: 9))
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 9)
                            .fill(Color.green.opacity(0.1))
                    }
                }
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? Color.green : Color.secondary)
        .help(title)
        .accessibilityLabel(title)
    }
}

struct MeetingAgentComposer: View {
    @ObservedObject var agent: MeetingAgentStore
    @State private var message = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if let target = agent.target, let title = agent.cardTitle(target) {
                    Text("回复：\(title)").lineLimit(1)
                    Button("新任务", systemImage: "plus") { agent.target = nil }
                        .buttonStyle(.plain)
                } else {
                    Label("会议 Agent · Pi", systemImage: "sparkles")
                }
                Spacer()
                Menu(agent.selectedTools.isEmpty ? "研究工具 · 自动" : "研究工具 · \(agent.selectedTools.count) 项") {
                    Button("自动选择") { agent.selectedTools.removeAll() }
                    Divider()
                    ForEach(MeetingAgentStore.Tool.allCases) { tool in
                        Toggle(tool.title, isOn: Binding(get: { agent.selectedTools.contains(tool) }, set: {
                            if $0 { agent.selectedTools.insert(tool) } else { agent.selectedTools.remove(tool) }
                        }))
                    }
                }
                .disabled(!agent.canSubmit)
            }
            .font(MeetingTypography.control)
            HStack {
                TextField(agent.canSubmit ? "研究、追问或纠正本场字幕" : "开始会议后可向 Pi 提问", text: $message)
                    .focused($focused)
                    .onSubmit(send)
                    .textFieldStyle(.plain)
                    .disabled(!agent.canSubmit)
                Button("发送", systemImage: "arrow.up", action: send)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!agent.acceptsMessage || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 10)
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: agent.target) { _, target in if target != nil { focused = true } }
    }

    private func send() {
        guard agent.acceptsMessage, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        agent.submit(message)
        message = ""
    }
}

struct MeetingAgentTaskPane: View {
    @ObservedObject var agent: MeetingAgentStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !agent.canSubmit {
                Button("恢复最近会议任务") { Task { await agent.restoreRecent() } }
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .controlSize(.small)
                    .padding(.horizontal, 16)
            }

            if agent.cards.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checklist")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("暂无会中任务")
                        .font(MeetingTypography.body)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                MeetingAgentCards(agent: agent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
