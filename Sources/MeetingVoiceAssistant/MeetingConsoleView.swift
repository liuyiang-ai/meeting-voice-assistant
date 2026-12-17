import AppKit
import Foundation
import MeetingCore
import SwiftUI

private enum CaptionDisplayMode: String, CaseIterable, Identifiable, Hashable {
    case bilingual = "双语"
    case original = "原文"
    case translation = "译文"

    var id: Self { self }
}

private enum MeetingResearchPane: String, Identifiable, Hashable {
    case research = "会中研究"
    case tasks = "会中任务"

    var id: Self { self }
}

@MainActor
struct MeetingConsoleView: View {
    private let captionTextSize = MeetingTypography.transcriptSize

    @ObservedObject var subtitleStore: SubtitleStore
    @ObservedObject var panelController: SubtitlePanelController
    @ObservedObject var listeningController: ListeningController
    @ObservedObject var research: MeetingResearchStore
    @ObservedObject var agent: MeetingAgentStore

    let isProbing: Bool
    let isQuitting: Bool

    @State private var followsLive = true
    @State private var isUserInteracting = false
    @State private var showsRunDetails = false
    @State private var confirmsMeetingEnd = false
    @State private var showsMeetingTitleEditor = false
    @State private var meetingTitleDraft = ""
    @FocusState private var meetingTitleFocused: Bool
    @State private var selectedResearch: UUID?
    @State private var researchRevealRequest: UUID?
    @State private var requestedSubtitle: SubtitleSegmentIdentity?
    @State private var captionDisplayMode: CaptionDisplayMode = .bilingual
    @State private var researchPane: MeetingResearchPane = .research
    @State private var termCorrection: SelectedTermCorrection?
    @State private var correctionError: String?
    @State private var paragraphCache = CaptionParagraphCache()

    private let liveAnchor = "meeting-console-live-anchor"

    private var visibleParagraphs: [[CommittedSubtitle]] {
        paragraphCache.paragraphs(older: subtitleStore.olderSubtitles, current: subtitleStore.state.committedSubtitles)
    }

    private var visibleTemporarySubtitle: TemporarySubtitle? {
        guard let subtitle = subtitleStore.state.temporarySubtitle,
              !subtitle.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return subtitle
    }

    @ToolbarContentBuilder
    private func toolbarItemWithoutSharedBackground<Item: ToolbarContent>(_ item: Item) -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            MeetingFunctionRail(
                isQuitting: isQuitting,
                archiveIsAvailable: FileManager.default.fileExists(atPath: MeetingArchive.root.path),
                translationEnabled: subtitleStore.state.translationMode.targetLanguage != nil,
                subtitlesAreVisible: panelController.isVisible,
                toggleTranslation: {
                    subtitleStore.toggleTranslation()
                },
                toggleSubtitles: {
                    subtitleStore.meetingArchive?.record("uiAction", ["control": "subtitleOverlay"])
                    panelController.toggle()
                },
                openArchive: {
                    subtitleStore.meetingArchive?.record("uiAction", ["control": "meetingArchive"])
                    NSWorkspace.shared.open(MeetingArchive.root)
                }
            )

            Divider()

            VStack(spacing: 0) {
                meetingControlsBar

                HStack(spacing: 0) {
                    captionArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Divider()

                    researchArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                MeetingAgentComposer(agent: agent)
                    .disabled(isQuitting)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .font(MeetingTypography.body)
        .toolbar {
            toolbarItemWithoutSharedBackground(ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(listeningToolbarStatus.tint)
                        .frame(width: 7, height: 7)
                    Text(listeningToolbarStatus.title)
                        .font(MeetingTypography.caption)
                        .foregroundStyle(.secondary)
                }
                .help(listeningController.statusText)
            })

            toolbarItemWithoutSharedBackground(ToolbarItem(placement: .primaryAction) {
                Button(action: toggleListening) {
                    Image(systemName: listeningActionSymbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 42, height: 42)
                        .background(
                            listeningController.isListening || listeningController.isStarting
                                ? Color.red.opacity(0.88)
                                : Color.blue,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(listeningActionTitle)
                .accessibilityLabel(listeningActionTitle)
                .disabled(isProbing || isQuitting || isListeningActionUnavailable)
            })

            if listeningController.isMeetingOpen {
                toolbarItemWithoutSharedBackground(ToolbarItem(placement: .primaryAction) {
                    Button("结束会议", systemImage: "stop.circle") { confirmsMeetingEnd = true }
                        .disabled(isQuitting)
                        .confirmationDialog("结束这场会议？", isPresented: $confirmsMeetingEnd, titleVisibility: .visible) {
                            Button("确认结束", role: .destructive) { listeningController.endMeeting() }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("监听将停止。下次开始监听会开启新会议。")
                        }
                })
            }

            toolbarItemWithoutSharedBackground(ToolbarItem(placement: .primaryAction) {
                Button {
                    subtitleStore.meetingArchive?.record("uiAction", ["control": "runDetails"])
                    showsRunDetails.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                }
                .help("运行详情")
                .accessibilityLabel("运行详情")
                .popover(isPresented: $showsRunDetails, arrowEdge: .bottom) {
                    ScrollView {
                        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                            statusRail(now: ProcessInfo.processInfo.systemUptime)
                        }
                        .padding(16)
                    }
                    .frame(width: 320, height: 450)
                }
            })
        }
        .onChange(of: subtitleStore.meetingID) { _, meetingID in
            showsMeetingTitleEditor = false
            termCorrection = nil
            correctionError = nil
            listeningController.whisperCorrection.resetMeetingStatistics(for: meetingID)
        }
        .sheet(item: $termCorrection) { selection in
            TermCorrectionSheet(selection: selection, aliases: research.verifiedAliases) { after, wholeMeeting, aliases in
                guard agent.correctSelectedTerm(before: selection.text, after: after,
                        meeting: selection.meeting, selection: selection.target, wholeMeeting: wholeMeeting,
                        aliases: aliases) else { return false }
                correctionError = nil
                termCorrection = nil
                return true
            }
        }
        .onChange(of: agent.cards.map(\.id)) { oldIDs, newIDs in
            let previous = Set(oldIDs)
            if newIDs.contains(where: { !previous.contains($0) }) {
                researchPane = .tasks
            }
        }
        .onChange(of: selectedResearch) { _, selected in
            if selected != nil { researchPane = .research }
        }
        .frame(minWidth: 960, minHeight: 600)
    }

    private var meetingControlsBar: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("音频输入")
                    .font(MeetingTypography.caption)
                    .foregroundStyle(.secondary)
                SegmentedButtonPicker("音频输入", selection: Binding(
                    get: { listeningController.requestedSource },
                    set: { listeningController.selectSource($0) }
                ), options: [
                    ("双路", SubtitleAudioSource.both),
                    ("系统音频", SubtitleAudioSource.systemAudio),
                    ("麦克风", SubtitleAudioSource.microphone)
                ])
                .frame(width: 225)
                .disabled(isProbing || isQuitting || listeningController.isStopping)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("识别模式")
                    .font(MeetingTypography.caption)
                    .foregroundStyle(.secondary)
                SegmentedButtonPicker("识别模式", selection: Binding(
                    get: { listeningController.recognitionMode },
                    set: { listeningController.selectRecognitionMode($0) }
                ), options: MeetingRecognitionMode.allCases.map { ($0.title, $0) })
                .frame(width: 180)
                .disabled(isProbing || isQuitting || listeningController.isStopping)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("识别模型").font(MeetingTypography.caption).foregroundStyle(.secondary)
                Picker("识别模型", selection: Binding(
                    get: { listeningController.recognitionModel },
                    set: { listeningController.selectRecognitionModel($0) }
                )) {
                    ForEach(MeetingRecognitionModel.allCases, id: \.self) { model in
                        Text(model.title).tag(model)
                    }
                }
                .labelsHidden()
                .frame(width: 124)
                .disabled(isProbing || isQuitting || listeningController.isStopping)
                .help(listeningController.activeRecognition.isEmpty
                      ? listeningController.selectedRecognitionEngine.title : listeningController.activeRecognition)
            }

            if let target = subtitleStore.state.translationMode.targetLanguage {
                VStack(alignment: .leading, spacing: 4) {
                    Text("翻译方向")
                        .font(MeetingTypography.caption)
                        .foregroundStyle(.secondary)
                    SegmentedButtonPicker("翻译方向", selection: Binding(
                        get: { target },
                        set: { subtitleStore.selectTranslationDirection($0) }
                    ), options: [
                        ("中 → 英", SubtitleLanguage.english),
                        ("英 → 中", SubtitleLanguage.mandarinChinese)
                    ])
                    .frame(width: 112)
                    .disabled(isQuitting)
                }
            }

            if subtitleStore.state.translationMode.targetLanguage == .mandarinChinese,
               listeningController.selectedRecognitionEngine == .qwen {
                Button("切到英语实时") { listeningController.selectEnglishRealtime() }
                    .disabled(isProbing || isQuitting || listeningController.isStopping)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 8)
        .frame(height: 72)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
        }
    }

    private var researchArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                researchTab(.research)
                researchTab(.tasks)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(height: 58)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
            }

            ZStack {
                MeetingResearchSidebar(store: research, selectedID: $selectedResearch, revealRequest: researchRevealRequest) { item in
                    if let origin = item.origin,
                       visibleParagraphs.contains(where: { $0.contains { $0.identity == origin } }) {
                        followsLive = false
                        requestedSubtitle = origin
                    }
                }
                .opacity(researchPane == .research ? 1 : 0)
                .allowsHitTesting(researchPane == .research)
                .disabled(researchPane != .research)
                .accessibilityHidden(researchPane != .research)

                if researchPane == .tasks {
                    MeetingAgentTaskPane(agent: agent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(isQuitting)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ZStack {
                Color(nsColor: .textBackgroundColor)
                Color(red: 0.17, green: 0.68, blue: 0.36).opacity(0.12)
            }
        }
    }

    private func researchTab(_ tab: MeetingResearchPane) -> some View {
        let isSelected = researchPane == tab
        return Button {
            researchPane = tab
        } label: {
            HStack(spacing: 7) {
                Text(tab.rawValue)
                if tab == .tasks {
                    Text("\(agent.cards.count)")
                        .font(MeetingTypography.micro.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .font(MeetingTypography.sectionTitle.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .frame(height: 58)
            .overlay(alignment: .bottom) {
                if isSelected {
                    Capsule().fill(Color.green).frame(height: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var captionArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    if showsMeetingTitleEditor {
                        HStack(spacing: 6) {
                            TextField("会议主题", text: $meetingTitleDraft)
                                .textFieldStyle(.roundedBorder)
                                .focused($meetingTitleFocused)
                                .onSubmit(saveMeetingTitle)
                                .frame(minWidth: 90)
                            Button("保存", action: saveMeetingTitle)
                                .controlSize(.small)
                            Button("取消") { showsMeetingTitleEditor = false }
                                .controlSize(.small)
                        }
                    } else if let title = subtitleStore.meetingTitle {
                        Button(action: editMeetingTitle) {
                            Label(title, systemImage: "pencil")
                                .font(MeetingTypography.sectionTitle)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help("修改会议主题")
                    } else {
                        Text("实时字幕").font(MeetingTypography.sectionTitle)
                    }
                    if let start = subtitleStore.meetingStartedAt {
                        meetingClock(from: start, to: subtitleStore.meetingEndedAt)
                    }
                    if let error = captionError {
                        Text(error)
                            .font(MeetingTypography.caption)
                            .lineLimit(1)
                            .foregroundStyle(.orange)
                            .help(error)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                SegmentedButtonPicker(
                    "字幕显示",
                    selection: $captionDisplayMode,
                    options: CaptionDisplayMode.allCases.map { ($0.rawValue, $0) }
                )
                .frame(width: 164)

                Spacer()
                Menu {
                    if let archive = subtitleStore.meetingArchive {
                        Button("编辑会议主题", action: editMeetingTitle)
                        Button("在 Finder 查看会议文件") {
                            NSWorkspace.shared.activateFileViewerSelecting([archive.directory])
                        }
                        if subtitleStore.meetingEndedAt != nil {
                            if let note = MeetingNoteExport.savedNote(for: archive.directory) {
                                Button("打开本场 Obsidian 笔记") { NSWorkspace.shared.open(note) }
                            } else {
                                Button("重试导出本场会议到 Obsidian") { MeetingNoteExport.enqueue(directory: archive.directory) }
                            }
                            Button("区分本场说话人", systemImage: "person.2.wave.2") {
                                Task { await subtitleStore.separateSpeakers() }
                            }
                            .disabled(subtitleStore.isSeparatingSpeakers)
                        }
                    }
                    Button("打开所有会议记录") { NSWorkspace.shared.open(MeetingArchive.root) }
                        .disabled(!FileManager.default.fileExists(atPath: MeetingArchive.root.path))
                    Button("打开 Obsidian 会议文件夹") { NSWorkspace.shared.open(MeetingNoteExport.folder) }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 28, height: 28)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .help("更多会议选项")
                .accessibilityLabel("更多会议选项")
            }
            .padding(.horizontal, 16)
            .frame(height: 58)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
            }
            if listeningController.isMeetingOpen && listeningController.enableWhisperCorrection {
                WhisperCorrectionStatus(
                    controller: listeningController.whisperCorrection,
                    isListening: listeningController.isListening,
                    isStarting: listeningController.isStarting,
                    isStopping: listeningController.isStopping
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 0.5)
                }
            }
            if let status = subtitleStore.speakerStatus {
                Text(status).font(MeetingTypography.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 6)
            }
            if let correctionError {
                Text(correctionError).font(MeetingTypography.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            } else if let receipt = agent.termReceipt {
                HStack {
                    Text(receipt.text).font(MeetingTypography.caption)
                    Spacer()
                    Button("撤销") {
                        if !agent.restoreEdit(receipt.id) {
                            correctionError = "相关字幕已有新修订，无法安全撤销。"
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(receipt.isUpdatingArchive)
                    Button("关闭提示", systemImage: "xmark") { agent.dismissTermReceipt() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
            }

            let paragraphs = visibleParagraphs
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if !paragraphs.isEmpty, subtitleStore.hasEarlierSubtitles {
                            Button("加载更早的字幕") {
                                followsLive = false
                                Task { await subtitleStore.loadEarlierSubtitles() }
                            }
                            .buttonStyle(.borderless)
                        }
                        if captionDisplayMode == .translation,
                           subtitleStore.state.translationMode.targetLanguage == nil {
                            translationDisabledState
                        } else if paragraphs.isEmpty {
                            emptyState
                        } else {
                            ForEach(paragraphs, id: \.[0].identity) { paragraph in
                                committedCaption(paragraph)
                            }
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(liveAnchor)
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(.horizontal, 17)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(followsLive && !isUserInteracting ? .bottom : nil, for: .sizeChanges)
                .onChange(of: subtitleStore.state.committedSubtitles.last?.identity) { _, _ in
                    guard followsLive, !isUserInteracting else { return }
                    proxy.scrollTo(liveAnchor, anchor: .bottom)
                }
                .onAppear {
                    if followsLive {
                        proxy.scrollTo(liveAnchor, anchor: .bottom)
                    }
                }
                .onChange(of: requestedSubtitle) { _, target in
                    guard let target else { return }
                    if let paragraph = paragraphs.first(where: { $0.contains { $0.identity == target } }) {
                        proxy.scrollTo(paragraph[0].identity, anchor: .center)
                    }
                    requestedSubtitle = nil
                }
                .onScrollGeometryChange(for: ScrollLocation.self) { geometry in
                    ScrollLocation(offset: geometry.contentOffset.y,
                                   distanceFromBottom: geometry.contentSize.height - geometry.visibleRect.maxY)
                } action: { old, new in
                    if isUserInteracting && new.offset < old.offset && new.distanceFromBottom > 48 {
                        followsLive = false
                    }
                }
                .onScrollPhaseChange { _, phase in
                    isUserInteracting = phase == .interacting || phase == .decelerating
                    if phase == .idle && followsLive { proxy.scrollTo(liveAnchor, anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !followsLive {
                        Button {
                            followsLive = true
                            isUserInteracting = false
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(liveAnchor, anchor: .bottom)
                            }
                        } label: {
                            Label("跳至最新", systemImage: "arrow.down.to.line")
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(18)
                    }
                }
            }
            if listeningController.isListening || listeningController.isStarting || visibleTemporarySubtitle != nil {
                liveCaptionDock
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private struct ScrollLocation: Equatable {
        let offset: CGFloat
        let distanceFromBottom: CGFloat
    }

    private var captionError: String? {
        subtitleStore.archiveError ?? listeningController.failureMessage ?? subtitleStore.translationError
    }

    @ViewBuilder
    private func meetingClock(from start: Date, to end: Date?) -> some View {
        if let end {
            meetingClockLabel(from: start, at: end, finished: true)
        } else {
            TimelineView(.periodic(from: start, by: 60)) { timeline in
                meetingClockLabel(from: start, at: timeline.date, finished: false)
            }
        }
    }

    private func meetingClockLabel(from start: Date, at now: Date, finished: Bool) -> some View {
        let minutes = Int(max(0, now.timeIntervalSince(start)) / 60)
        let startText = start.formatted(date: .omitted, time: .shortened)
        let duration = finished ? "总时长 \(minutes) 分钟" : "已进行 \(minutes) 分钟"
        let paused = !finished && !listeningController.isBusy ? " · 已暂停" : ""
        return Text("开始 \(startText) · \(duration)\(paused)")
            .font(MeetingTypography.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text("还没有字幕")
                .font(MeetingTypography.sectionTitle)
            Text("开始监听后，已提交的识别内容会显示在这里。")
                .font(MeetingTypography.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
        .padding(24)
    }

    private var translationDisabledState: some View {
        VStack(spacing: 9) {
            Image(systemName: "character.bubble")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text("尚未启用翻译")
                .font(MeetingTypography.sectionTitle)
            Text("从左侧工具栏开启翻译后，译文会显示在这里。")
                .font(MeetingTypography.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 280)
        .padding(24)
    }

    private func committedCaption(_ paragraph: [CommittedSubtitle]) -> some View {
        let target = subtitleStore.state.translationMode.targetLanguage
        let waiting = subtitleStore.state.pendingTranslationRequests.contains { request in
            paragraph.contains { $0.identity == request.identity }
        }
        let translations = paragraph.compactMap { subtitle -> String? in
            guard let target else { return nil }
            if let draft = subtitleStore.translationDraft(for: subtitle.identity) { return draft }
            return subtitle.translation?.targetLanguage == target ? subtitle.translation?.text : nil
        }
        let original = paragraph.map(\.originalText).joined(separator: " ")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let timing = paragraph.first?.timing {
                    let seconds = Int(timing.elapsedSeconds)
                    let timestamp = String(format: "%02d:%02d", seconds / 60, seconds % 60)
                    Text(timing.isApproximate ? "约 \(timestamp)" : timestamp)
                        .monospacedDigit()
                        .help(timing.isApproximate ? "按字幕提交时刻估算" : "距离会议开始的音频时间")
                }
                if let speaker = paragraph.first?.speaker,
                   let name = captionSpeakerName(speaker) {
                    Text(name)
                }
            }
            .font(MeetingTypography.caption)
            .foregroundStyle(.secondary)
            if captionDisplayMode != .translation {
                researchText(original, size: captionTextSize, original: true, subtitle: paragraph.first, rows: paragraph)
            }
            if captionDisplayMode != .original {
                if !translations.isEmpty {
                    researchText(translations.joined(separator: " ").split(whereSeparator: \.isNewline).joined(separator: " "),
                                 size: captionTextSize,
                                 original: false, subtitle: paragraph.first)
                } else if target != nil && waiting {
                    Text("等待译文…").font(MeetingTypography.caption).foregroundStyle(.secondary)
                } else if captionDisplayMode == .translation {
                    Text("暂无译文").font(MeetingTypography.caption).foregroundStyle(.secondary)
                }
            }
            if paragraph.contains(where: {
                listeningController.whisperCorrection.appliedSubtitleIdentities.contains($0.identity)
            }) {
                Label("已校订", systemImage: "checkmark.circle")
                    .font(MeetingTypography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
        }
        .id(paragraph[0].identity)
    }

    private func researchText(
        _ text: String, size: CGFloat, original: Bool, subtitle: CommittedSubtitle? = nil,
        rows: [CommittedSubtitle] = [], mutedSuffixAfter: Int? = nil,
        draft: (identity: SubtitleSegmentIdentity, text: String, range: NSRange)? = nil
    ) -> some View {
        ResearchSelectableText(text: text, size: size, original: original, mutedSuffixAfter: mutedSuffixAfter,
                               correct: original && subtitleStore.hasOpenMeeting ? { selected, range, displayed in
            guard displayed == text, let local = CaptionReadingRows.characterRange(range, in: text), text[local] == selected else {
                correctionError = "字幕已刷新，请重新选择要更正的文字。"
                return
            }
            let target: MeetingAgentStore.TermSelection
            if let draft, draft.range.location != NSNotFound {
                target = .draft(draft.identity, snapshot: draft.text,
                                range: NSRange(location: draft.range.location + range.location, length: range.length))
            } else if let exact = CaptionReadingRows.selectedCaption(range, text: text, rows: rows) {
                target = .committed(exact.row, exact.range)
            } else {
                correctionError = "请在同一句字幕内选择要更正的文字。"
                return
            }
            correctionError = nil
            termCorrection = SelectedTermCorrection(meeting: subtitleStore.meetingID, text: selected, target: target)
        } : nil) { selected in
            guard let id = research.add(topic: selected, from: subtitle) else { return }
            selectedResearch = id
            researchPane = .research
            researchRevealRequest = UUID()
        }
    }

    private func captionSpeakerName(_ speaker: String) -> String? {
        switch speaker {
        case "系统", "系统音频", "系统音频与麦克风", "麦克风", "本地", "远端", "未确定":
            return nil
        default:
            let parts = speaker.split(separator: " ", maxSplits: 1)
            if parts.count == 2, parts[0] == "远端", parts[1].count == 1,
               let scalar = parts[1].unicodeScalars.first, (65...90).contains(scalar.value) {
                return "发言人 \(parts[1])"
            }
            return speaker
        }
    }

    private var liveCaptionDock: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("识别中 · 内容可能变化", systemImage: "waveform")
                .font(MeetingTypography.controlEmphasis)
                .foregroundStyle(Color.green)
            ScrollViewReader { dock in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let draft = visibleTemporarySubtitle,
                           !(captionDisplayMode == .translation && subtitleStore.state.translationMode.targetLanguage == nil) {
                            draftCaption(identity: draft.identity, text: draft.text)
                        }
                        Color.clear.frame(height: 1).id("draft-bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(.top, for: .alignment)
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, _ in
                    dock.scrollTo("draft-bottom", anchor: .bottom)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: 720, alignment: .topLeading)
        .frame(height: 150, alignment: .topLeading)
        .background(Color.green.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.green.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 17)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    private func draftCaption(identity: SubtitleSegmentIdentity, text: String) -> some View {
        let rows = CaptionReadingRows.make(text: text, segment: identity)
        let ranges = CaptionReadingRows.draftRanges(in: text, rows: rows)
        return VStack(alignment: .leading, spacing: 7) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    if captionDisplayMode != .translation {
                        researchText(row.text, size: captionTextSize, original: true, draft: (identity, text, ranges[row.id.index]))
                    }
                    if captionDisplayMode != .original,
                       subtitleStore.state.translationMode.targetLanguage != nil {
                        if let preview = subtitleStore.liveTranslationPreview(for: row) {
                            researchText(preview.text, size: captionTextSize, original: false,
                                         mutedSuffixAfter: preview.stablePrefix?.utf16.count)
                        } else {
                            Text("等待译文…").font(MeetingTypography.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

    }

    @ViewBuilder
    private func statusRail(now: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("运行状态 · \(listeningController.activeRecognition.isEmpty ? listeningController.recognitionMode.title : listeningController.activeRecognition)")
                .font(MeetingTypography.paneTitle)
                .padding(.bottom, 2)
            Text(listeningController.statusText)
                .font(MeetingTypography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Whisper 后台校订", isOn: $listeningController.enableWhisperCorrection)
                .disabled(isProbing || isQuitting)
            Toggle("会中区分发言人", isOn: Binding(
                get: { subtitleStore.liveSpeakersEnabled },
                set: { subtitleStore.setLiveSpeakersEnabled($0) }
            ))
            if let speakerStatus = subtitleStore.speakerStatus {
                Text(speakerStatus).font(MeetingTypography.caption).foregroundStyle(.secondary)
            }
            Button("重连识别", systemImage: "arrow.clockwise") {
                listeningController.reconnectCaptions()
            }
            .disabled(!listeningController.canReconnectCaptions || isQuitting)
            .help("保持录音，单独重连实时字幕识别。")
            if listeningController.enableWhisperCorrection {
                WhisperCorrectionStatus(
                    controller: listeningController.whisperCorrection,
                    isListening: listeningController.isListening,
                    isStarting: listeningController.isStarting,
                    isStopping: listeningController.isStopping
                )
            }
            Text("本地约每 45–90 秒分组回填校订，暂停后会继续处理尾段。")
                .font(MeetingTypography.caption)
                .foregroundStyle(.secondary)

            if let target = subtitleStore.state.translationMode.targetLanguage {
                Label("译为\(target.displayName)", systemImage: "character.bubble")
                    .font(MeetingTypography.caption)
                if let error = subtitleStore.translationError {
                    Text(error).font(MeetingTypography.caption).foregroundStyle(.secondary)
                } else if let translation = subtitleStore.latestTranslation {
                    let elapsed = translation.elapsed.components
                    let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                    Text("\(translation.model) · \(String(format: "%.1f 秒", seconds))")
                        .font(MeetingTypography.caption)
                        .foregroundStyle(.secondary)
                    if let reason = translation.fallbackReason {
                        Text(reason).font(MeetingTypography.caption).foregroundStyle(.secondary)
                    }
                }
            }

            let audio = audioStatus(now: now)
            statusCard(
                title: "音频输入",
                value: audio.value,
                detail: audio.detail,
                symbol: audio.symbol,
                tint: audio.tint
            )

            let connection = connectionStatus
            statusCard(
                title: "识别连接",
                value: connection.value,
                detail: connection.detail,
                symbol: connection.symbol,
                tint: connection.tint
            )

            let output = subtitleStatus(now: now)
            statusCard(
                title: "字幕输出",
                value: output.value,
                detail: output.detail,
                symbol: output.symbol,
                tint: output.tint
            )

            if let failure = listeningController.failureMessage {
                Label {
                    Text(failure)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .font(MeetingTypography.caption)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var connectionStatus: StatusSummary {
        if listeningController.isReconnectingCaptions && !listeningController.isStopping {
            return StatusSummary(value: "重新连接中", detail: "音频采集继续", symbol: "arrow.clockwise", tint: .orange)
        }
        if listeningController.isStarting {
            return StatusSummary(value: "连接中", detail: "正在建立识别连接", symbol: "arrow.triangle.2.circlepath", tint: .orange)
        }
        if listeningController.isStopping {
            return StatusSummary(value: "正在停止", detail: "正在结束当前会话", symbol: "stop.circle", tint: .secondary)
        }
        if listeningController.isListening {
            return StatusSummary(value: "已连接", detail: listeningController.activeRecognition, symbol: "checkmark.circle.fill", tint: .green)
        }
        if listeningController.failureMessage != nil {
            return StatusSummary(value: "错误", detail: "连接或采集未能继续", symbol: "exclamationmark.triangle.fill", tint: .red)
        }
        return StatusSummary(value: "已停止", detail: "尚未建立识别连接", symbol: "minus.circle", tint: .secondary)
    }

    private func audioStatus(now: TimeInterval) -> StatusSummary {
        guard listeningController.isListening else {
            if listeningController.isStarting {
                return StatusSummary(value: "等待音频帧", detail: "连接后开始接收", symbol: "waveform", tint: .secondary)
            }
            if listeningController.failureMessage != nil {
                return StatusSummary(value: "输入不可用", detail: listeningController.requestedSource.displayName, symbol: "waveform.slash", tint: .red)
            }
            return StatusSummary(value: "已停止", detail: listeningController.requestedSource.displayName, symbol: "waveform.slash", tint: .secondary)
        }

        let telemetry = listeningController.telemetry
        guard telemetry.generation == subtitleStore.state.generation,
              let lastFrameAt = telemetry.lastFrameAt else {
            return StatusSummary(value: "等待音频帧", detail: listeningController.requestedSource.displayName, symbol: "waveform", tint: .secondary)
        }

        let frameAge = max(0, now - lastFrameAt)
        if frameAge > 1.25 {
            return StatusSummary(value: "音频帧已过期", detail: "最近帧 \(ageText(frameAge))", symbol: "waveform.slash", tint: .orange)
        }

        if let lastSignalAt = telemetry.lastSignalAt, now - lastSignalAt <= 1.0 {
            let peak = telemetry.latestPeak.map { String(format: "%.3f", $0) } ?? "—"
            return StatusSummary(value: "检测到音频信号", detail: "\(listeningController.requestedSource.displayName) · 峰值 \(peak)", symbol: "waveform", tint: .green)
        }

        let peak = telemetry.latestPeak.map { String(format: "%.3f", $0) } ?? "—"
        return StatusSummary(value: "有帧 · 信号较低", detail: "\(listeningController.requestedSource.displayName) · 峰值 \(peak)", symbol: "waveform", tint: .orange)
    }

    private func subtitleStatus(now: TimeInterval) -> StatusSummary {
        let telemetry = listeningController.telemetry
        guard telemetry.generation == subtitleStore.state.generation else {
            return StatusSummary(value: "等待首条文本", detail: "当前会话尚无字幕", symbol: "captions.bubble", tint: .secondary)
        }
        guard let lastTranscriptAt = telemetry.lastTranscriptAt else {
            let detail = listeningController.isListening || listeningController.isStarting
                ? "正在等待识别结果"
                : "当前会话尚无字幕"
            return StatusSummary(value: "等待首条文本", detail: detail, symbol: "captions.bubble", tint: .secondary)
        }

        let age = max(0, now - lastTranscriptAt)
        if age <= 15 {
            return StatusSummary(value: "最近有输出", detail: "\(ageText(age)) · \(subtitleStore.state.committedSubtitles.count) 条已提交", symbol: "text.bubble", tint: .green)
        }
        return StatusSummary(value: "字幕输出已过期", detail: "最近文本 \(ageText(age))", symbol: "clock", tint: .orange)
    }

    private func statusCard(title: String, value: String, detail: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(MeetingTypography.caption)
                .foregroundStyle(.secondary)
            Label(value, systemImage: symbol)
                .font(MeetingTypography.bodyEmphasis)
                .foregroundStyle(tint)
            Text(detail)
                .font(MeetingTypography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
    }

    private var listeningActionTitle: String {
        if listeningController.isStopping { return "正在停止" }
        if listeningController.isListening || listeningController.isStarting { return "暂停监听" }
        return listeningController.isMeetingOpen ? "继续监听" : "开始监听"
    }

    private var listeningActionSymbol: String {
        listeningController.isListening || listeningController.isStarting ? "square.fill" : "waveform"
    }

    private var listeningToolbarStatus: (title: String, tint: Color) {
        if listeningController.isStopping && listeningController.isStarting { return ("切换音源", .orange) }
        if listeningController.isStopping { return ("正在停止", .secondary) }
        if listeningController.isStarting { return ("正在连接", .orange) }
        if listeningController.isListening { return ("正在监听", .green) }
        if listeningController.failureMessage != nil { return ("监听异常", .orange) }
        if listeningController.isMeetingOpen { return ("监听已暂停", .secondary) }
        return ("监听已停止", .secondary)
    }

    private var isListeningActionUnavailable: Bool {
        listeningController.isStopping
            || (listeningController.isBusy && !listeningController.isListening && !listeningController.isStarting)
    }

    private func toggleListening() {
        guard !isProbing, !isQuitting else { return }
        if listeningController.isListening || listeningController.isStarting {
            listeningController.stop()
            return
        }
        guard !listeningController.isBusy else { return }
        panelController.show()
        listeningController.start()
    }

    private func ageText(_ age: TimeInterval) -> String {
        age < 1 ? "刚刚" : String(format: "%.1f 秒前", age)
    }

    private func editMeetingTitle() {
        meetingTitleDraft = subtitleStore.meetingTitle ?? ""
        showsMeetingTitleEditor = true
        meetingTitleFocused = true
    }

    private func saveMeetingTitle() {
        subtitleStore.renameMeeting(meetingTitleDraft)
        showsMeetingTitleEditor = false
    }
}

private struct WhisperCorrectionStatus: View {
    @ObservedObject var controller: WhisperCorrectionController
    let isListening: Bool
    let isStarting: Bool
    let isStopping: Bool

    private var statusText: String {
        if let status = controller.status { return status }
        if isStopping { return "监听正在停止" }
        if isStarting { return "监听正在启动" }
        return isListening ? "等待音频样本" : "监听暂停"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(controller.isWorking ? Color.green : Color.secondary)
                .frame(width: 6, height: 6)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 3) {
                Text(statusText)
                    .lineLimit(1)
                    .help(controller.status ?? statusText)
                Text("累计完成 \(controller.completedWindows) 个窗口 · 实际回填 \(controller.appliedCorrections) 条")
                    .monospacedDigit()
                if controller.failedAttempts > 0 || controller.timedOutAttempts > 0 {
                    Text("失败 \(controller.failedAttempts) 次（其中超时 \(controller.timedOutAttempts) 次）")
                        .monospacedDigit()
                }
                if let issue = controller.lastIssueSummary {
                    Text(issue)
                        .lineLimit(1)
                        .help(issue)
                }
            }
        }
        .font(MeetingTypography.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct StatusSummary {
    let value: String
    let detail: String
    let symbol: String
    let tint: Color
}

private struct SelectedTermCorrection: Identifiable {
    let id = UUID()
    let meeting: UUID
    let text: String
    let target: MeetingAgentStore.TermSelection
}

private struct TermCorrectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var replacement = ""
    @State private var wholeMeeting = true
    @State private var failed = false
    @State private var confirmedAliases = Set<String>()

    let selection: SelectedTermCorrection
    let aliases: (String) -> [String]
    let apply: (String, Bool, [String]) -> Bool

    private var replacementText: String { replacement.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var suggestions: [String] { aliases(replacementText).filter { $0 != selection.text } }
    private var appliesToWholeMeeting: Bool { wholeMeeting && selection.text.count >= 2 }
    private var canApply: Bool {
        !replacementText.isEmpty && replacementText.count <= 80 && selection.text.count <= 80
            && replacementText != selection.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("更正术语").font(MeetingTypography.dialogTitle)
            Text(selection.text).textSelection(.enabled).foregroundStyle(.secondary)
            TextField("正确写法", text: $replacement).textFieldStyle(.roundedBorder).focused($focused)
            Toggle("同时应用到本场历史和后续字幕", isOn: Binding(
                get: { appliesToWholeMeeting },
                set: { wholeMeeting = $0 }
            ))
                .disabled(selection.text.count < 2)
            if appliesToWholeMeeting && !suggestions.isEmpty {
                Text("已核对的其他写法").font(MeetingTypography.caption).foregroundStyle(.secondary)
                ForEach(suggestions, id: \.self) { alias in
                    Toggle(alias, isOn: Binding(get: { confirmedAliases.contains(alias) }, set: { enabled in
                        if enabled { confirmedAliases.insert(alias) } else { confirmedAliases.remove(alias) }
                    }))
                }
            }
            if failed {
                Text("字幕或会议已变化，请重新选中后再更正。")
                    .font(MeetingTypography.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("应用") {
                    failed = !apply(replacementText, appliesToWholeMeeting,
                                    suggestions.filter { confirmedAliases.contains($0) })
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canApply)
            }
        }
        .padding(18)
        .frame(width: 365)
        .onAppear { focused = true }
        .onChange(of: replacementText) { confirmedAliases.removeAll() }
    }
}
