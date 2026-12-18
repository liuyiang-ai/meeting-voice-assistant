import AppKit
import MeetingCore
import SwiftUI

struct MeetingResearchSidebar: View {
    @ObservedObject var store: MeetingResearchStore
    @ObservedObject private var quota = DoubaoBudget.shared
    @Binding var selectedID: UUID?
    let revealRequest: UUID?
    let jumpToSubtitle: (MeetingResearchStore.Candidate) -> Void
    @State private var newTopic = ""
    @State private var newTopicKind = "手动添加"
    @State private var candidateSearch = ""
    @State private var drafts: [UUID: ResearchDraft] = [:]

    private var filteredCandidates: [MeetingResearchStore.Candidate] {
        filtered(store.visibleCandidates)
    }

    private func filtered(_ candidates: [MeetingResearchStore.Candidate]) -> [MeetingResearchStore.Candidate] {
        let query = candidateSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return candidates }
        return candidates.filter {
            [$0.topic, $0.topicZH, $0.kind, $0.reason, $0.actor, $0.counterparty, $0.stage, $0.original]
                .compactMap { $0 }
                .contains { $0.range(of: query, options: .caseInsensitive) != nil }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            candidateList
                .task(id: revealRequest) {
                    guard revealRequest != nil, let id = selectedID else { return }
                    if !filteredCandidates.contains(where: { $0.id == id }) { candidateSearch = "" }
                    await Task.yield()
                    guard !Task.isCancelled, selectedID == id else { return }
                    proxy.scrollTo(id, anchor: .top)
                }
        }
        .font(MeetingTypography.body)
        .onChange(of: store.meetingID) {
            selectedID = nil
            newTopic = ""
            newTopicKind = "手动添加"
            candidateSearch = ""
            drafts.removeAll()
        }
    }

    private var usage: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let calls = quota.state.calls.filter { $0.meeting == store.meetingID }
            let batches = calls.filter { $0.research == nil }
            let remaining = max(0, 20 - quota.today(context.date).count)
            DisclosureGroup("豆包 · 本场 \(calls.count) 次 · 今日剩余 \(remaining) 次") {
                VStack(alignment: .leading, spacing: 5) {
                    Text("后台校名 \(batches.count)/8 批 · 提交 \(batches.reduce(0) { $0 + $1.items }) 项 · 采纳 \(batches.reduce(0) { $0 + $1.accepted }) 项建议")
                    Text("本次过滤称呼 \(store.filteredAddresses) 次 · 缓存命中 \(store.lookupCacheHits) 次")
                    Text("本场限流 \(calls.filter { $0.outcome == "rate_limited" }.count) 次")
                    if quota.unavailable { Text("预算记录不可用，已暂停豆包。") }
                    if quota.state.stopped.contains(store.meetingID) { Text("本场后台校名已停止使用豆包。") }
                    if quota.state.until > context.date {
                        Text("冷却至 \(quota.state.until.formatted(date: .abbreviated, time: .standard))")
                    }
                    if quota.state.needsLogin {
                        Button("已完成登录或验证，恢复豆包") { quota.resumeAfterLogin() }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.font(MeetingTypography.caption).foregroundStyle(.secondary)
    }

    private var candidateList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                usage
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("搜索候选", text: $candidateSearch)
                        .textFieldStyle(.plain)
                    if !candidateSearch.isEmpty {
                        Button {
                            candidateSearch = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help("清除搜索")
                    }
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))

                HStack {
                    TextField("添加候选主题", text: $newTopic)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(add)
                    Menu {
                        Button("未分类") { newTopicKind = "手动添加" }
                        ForEach(MeetingResearchStore.nameKinds + ["事件"], id: \.self) { kind in
                            Button(kind) { newTopicKind = kind }
                        }
                    } label: {
                        Label(newTopicKind == "手动添加" ? "未分类" : newTopicKind, systemImage: "tag")
                    }
                    .menuStyle(.borderlessButton)
                    .help("选择候选类别")
                    Button("添加", action: add)
                        .tint(.green)
                        .disabled(newTopic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if filteredCandidates.isEmpty {
                    Text(candidateSearch.isEmpty
                         ? "字幕中的公司、组织、人物、事件和术语会出现在这里。"
                         : "没有匹配的候选。")
                        .font(MeetingTypography.body)
                        .foregroundStyle(.secondary)
                }
                ForEach(filteredCandidates) { item in
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 8) {
                            Button {
                                selectedID = selectedID == item.id ? nil : item.id
                            } label: {
                                HStack {
                                    Image(systemName: selectedID == item.id ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 10))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.topic).font(MeetingTypography.bodyEmphasis)
                                        Text(store.recommendationReason(for: item))
                                            .font(MeetingTypography.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        if let topicZH = item.topicZH {
                                            Text(topicZH)
                                                .font(MeetingTypography.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text(item.kind).font(MeetingTypography.caption).foregroundStyle(.secondary)
                                        if item.requiresNameVerification {
                                            Text(item.nameCheckSource == nil ? "手动纳入 · 未核实" : "已核实")
                                                .font(MeetingTypography.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            if !item.publicPending && !item.localPending && item.confirmed {
                                if item.publicError != nil || item.localError != nil {
                                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                                        .accessibilityLabel("部分查询失败")
                                } else if item.background != nil || item.local != nil {
                                    Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                                        .accessibilityLabel("已完成")
                                }
                            }
                            Button {
                                submitResearch(for: item)
                            } label: {
                                Text(researchLabel(for: item))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .controlSize(.small)
                            .disabled(!canResearch(item))
                            .help("研究此候选")
                            Button("忽略") {
                                store.dismiss(item.id)
                                if selectedID == item.id { selectedID = nil }
                            }
                            .controlSize(.small)
                        }
                        if selectedID == item.id { detail(item) }
                    }
                    .padding(11)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.green.opacity(selectedID == item.id ? 0.26 : 0.11), lineWidth: 1)
                    }
                    .onAppear { synchronizeDraft(for: item) }
                    .onChange(of: item.topic) { _, _ in synchronizeDraft(for: item) }
                    .id(item.id)
                }
            }
            .padding(16)
        }
    }

    private func add() {
        if let id = store.add(topic: newTopic, kind: newTopicKind) {
            selectedID = id
            candidateSearch = ""
            newTopic = ""
        }
    }

    private func draft(for item: MeetingResearchStore.Candidate) -> ResearchDraft {
        guard var draft = drafts[item.id] else {
            return ResearchDraft(topic: item.topic, note: item.note)
        }
        if !draft.subjectEdited {
            draft.topic = item.topic
        }
        return draft
    }

    private func topicBinding(for item: MeetingResearchStore.Candidate) -> Binding<String> {
        Binding(
            get: { draft(for: item).topic },
            set: { topic in
                var draft = draft(for: item)
                if topic != draft.topic { draft.subjectEdited = true }
                draft.topic = topic
                drafts[item.id] = draft
            }
        )
    }

    private func noteBinding(for item: MeetingResearchStore.Candidate) -> Binding<String> {
        Binding(
            get: { draft(for: item).note },
            set: { note in
                var draft = draft(for: item)
                draft.note = note
                drafts[item.id] = draft
            }
        )
    }

    private func directionBinding(for item: MeetingResearchStore.Candidate) -> Binding<String> {
        Binding(get: { draft(for: item).direction }, set: { direction in
            var edited = draft(for: item)
            edited.direction = direction
            drafts[item.id] = edited
        })
    }

    private func synchronizeDraft(for item: MeetingResearchStore.Candidate) {
        guard var draft = drafts[item.id], !draft.subjectEdited else { return }
        draft.topic = item.topic
        drafts[item.id] = draft
    }

    private func canResearch(_ item: MeetingResearchStore.Candidate) -> Bool {
        let draft = draft(for: item)
        return Self.canResearch(item, topic: draft.topic, subjectEdited: draft.subjectEdited)
    }

    static func canResearch(_ item: MeetingResearchStore.Candidate, topic: String, subjectEdited: Bool) -> Bool {
        return (!item.needsReview || subjectEdited)
            && !topic.hasSuffix(" · 待补充主体")
            && !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !item.publicPending
            && !item.localPending
            && item.publicQueuePosition == nil
            && item.localQueuePosition == nil
    }

    private func submitResearch(for item: MeetingResearchStore.Candidate) {
        guard canResearch(item) else { return }
        let draft = draft(for: item)
        store.edit(item.id, topic: draft.topic, note: draft.note)
        store.lookup(item.id, direction: draft.direction.isEmpty ? nil : draft.direction)
    }

    private func researchLabel(for item: MeetingResearchStore.Candidate) -> String {
        if item.publicQueuePosition != nil || item.localQueuePosition != nil { return "排队中" }
        if item.publicPending { return "研究中…" }
        if item.localPending { return "本地查询中…" }
        return "研究"
    }

    @ViewBuilder
    private func detail(_ item: MeetingResearchStore.Candidate) -> some View {
        if item.origin != nil {
            Button { jumpToSubtitle(item) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("会议提及 · \(item.observedAt.formatted(date: .omitted, time: .shortened))")
                        .font(MeetingTypography.caption)
                    Text(item.original).font(MeetingTypography.caption).lineLimit(2)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("定位到触发字幕")
        }
        if let nameCheck = item.nameCheckSource, let source = nameCheck.source {
            Link("名称来源 · " + nameCheck.citationTitle, destination: source)
                .font(MeetingTypography.caption)
            ForEach(item.verifiedMentions.keys.sorted().filter { $0 != item.topic }, id: \.self) { spoken in
                if let evidence = item.verifiedMentions[spoken]?.source {
                    Link("更正建议 · " + spoken + " → " + item.topic, destination: evidence)
                        .font(MeetingTypography.caption)
                }
            }
        } else if let suggestion = item.suggestedName {
            Text("名称建议 · \(suggestion)（待核实）").font(MeetingTypography.caption).foregroundStyle(.secondary)
        } else if item.nameCheckPending {
            progress("正在核对名称…")
        } else if MeetingResearchStore.nameKinds.contains(item.kind) {
            Text("名称待确认").font(MeetingTypography.caption).foregroundStyle(.secondary)
        }
        if item.publicPending || item.localPending {
            Button("取消查询") { store.cancel(item.id) }.controlSize(.small)
        } else {
            InlineResearchInput(item: item, topic: topicBinding(for: item), note: noteBinding(for: item),
                                direction: directionBinding(for: item), canSubmit: canResearch(item)) {
                submitResearch(for: item)
            }
            .id(item.id)
        }
        if let position = item.publicQueuePosition {
            progress("公开资料排队 · 第 \(position) 项")
        } else if item.publicPending {
            progress(item.publicDirection.map { "正在研究 · \($0)" } ?? "正在查询公开资料…")
        }
        if !item.needsReview {
            if let error = item.publicError {
                errorText(error)
                Button("重试公开资料") { store.retryPublic(item.id) }
                    .controlSize(.small)
            }
            if let background = item.background {
                report(background, heading: "公开资料简报")
            }
            if let position = item.localQueuePosition {
                progress("本地资料排队 · 第 \(position) 项")
            } else if item.localPending { progress("正在查找本地资料…") }
            if let error = item.localError {
                errorText(error)
                Button("重试本地资料") { store.lookupLocally(item.id) }
                    .controlSize(.small)
            }
            if let matches = item.local {
                Text("本地资料").font(MeetingTypography.controlEmphasis)
                if matches.isEmpty { Text("未找到匹配内容。").font(MeetingTypography.caption).foregroundStyle(.secondary) }
                ForEach(matches) { match in
                    DisclosureGroup(match.title) {
                        selectableResult(match.excerpt ?? match.file, size: 14)
                    }
                    .font(MeetingTypography.caption)
                    .help(match.file)
                }
            }
            if item.confirmed && (item.background != nil || item.local != nil || item.publicError != nil) {
                Divider()
                Text("继续研究").font(MeetingTypography.controlEmphasis)
                ForEach(Array(Set(item.background?.directions ?? [])).sorted().prefix(3), id: \.self) { direction in
                    let work = direction.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !work.isEmpty, !work.contains("企查查") {
                        Button(work) { store.deepen(item.id, direction: work) }.disabled(item.publicPending)
                    }
                }
                if item.localError == nil {
                    Button("回看本地资料") { store.lookupLocally(item.id) }.disabled(item.localPending)
                }
                if let url = qccURL(item.topic) { Link("打开企查查搜索", destination: url) }
            }
            if let deepReport = item.deepReport {
                report(deepReport, heading: item.deepReportDirection ?? "深查结果")
            }
        }
    }

    private func report(_ result: MeetingResearchReport, heading: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(heading).font(MeetingTypography.controlEmphasis)
            ResearchMarkdownView(markdown: ReportLinks.removingSourceSections(result.summary))
            let structured = result.sources.compactMap { source -> ReportLinks.Source? in
                guard let url = URL(string: source.url), ReportLinks.isPublicLink(url) else { return nil }
                return .init(url: url, title: source.title.isEmpty || source.title == source.url ? (url.host ?? "来源") : source.title)
            }
            let sources = ReportLinks.unique(structured + ReportLinks.sources(in: result.summary))
            if !sources.isEmpty {
                ReportSourcesView(sources: sources)
            }
        }
    }

    private func selectableResult(_ text: String, size: CGFloat) -> some View {
        ResearchSelectableText(text: text, size: size, original: false) { selected in
            selectedID = store.add(topic: selected)
        }
    }

    private func progress(_ label: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(label).font(MeetingTypography.caption).foregroundStyle(.secondary)
        }
    }

    private func errorText(_ error: String) -> some View {
        Text(error).font(MeetingTypography.caption).foregroundStyle(.orange)
    }

    private func qccURL(_ topic: String) -> URL? {
        var url = URLComponents(string: "https://www.qcc.com/web/search")
        url?.queryItems = [URLQueryItem(name: "key", value: topic.components(separatedBy: " · ").first ?? topic)]
        return url?.url
    }
}

struct ReportSourcesView: View {
    let sources: [ReportLinks.Source]

    var body: some View {
        DisclosureGroup("来源 · \(sources.count) 项") {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(sources) { source in
                    Link(source.title, destination: source.url)
                }
            }
            .padding(.top, 5)
        }
        .font(MeetingTypography.control)
        .environment(\.openURL, OpenURLAction { url in
            ReportLinks.isPublicLink(url) ? .systemAction : .discarded
        })
    }
}

private struct InlineResearchInput: View {
    let item: MeetingResearchStore.Candidate
    @Binding var topic: String
    @Binding var note: String
    @Binding var direction: String
    let canSubmit: Bool
    let research: () -> Void

    init(item: MeetingResearchStore.Candidate, topic: Binding<String>, note: Binding<String>, direction: Binding<String>,
         canSubmit: Bool, research: @escaping () -> Void) {
        self.item = item
        _topic = topic
        _note = note
        _direction = direction
        self.canSubmit = canSubmit
        self.research = research
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("研究对象", text: $topic)
            if !item.subjectOptions.isEmpty {
                Menu("选择主体") {
                    ForEach(item.subjectOptions, id: \.self) { subject in
                        Button(subject) {
                            let label = item.topic.replacingOccurrences(of: " · 待补充主体", with: "")
                            topic = ([subject, label] + item.subjectOptions.filter { $0 != subject })
                                .joined(separator: " · ")
                        }
                    }
                }
            }
            TextField("关键词或研究方向（可选）", text: $direction)
            TextField("研究要求（可选）", text: $note, axis: .vertical)
                .lineLimit(1...4)
            HStack {
                Button("研究", action: research)
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(!canSubmit
                              || topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || topic.hasSuffix(" · 待补充主体")
                              || (item.needsReview && topic == item.topic)
                              || item.publicPending
                              || item.localPending
                              || item.publicQueuePosition != nil
                              || item.localQueuePosition != nil)
                    .help("将研究对象和填写的要求发给 Pi")
            }
            .controlSize(.small)
        }
        .textFieldStyle(.roundedBorder)
    }
}

private struct ResearchDraft {
    var topic: String
    var note: String
    var subjectEdited = false
    var direction = ""
}
