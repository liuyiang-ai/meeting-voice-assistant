import AppKit
import Combine
import MeetingCore
import SwiftUI

@MainActor
struct SubtitleOverlayView: View {
    @ObservedObject var store: SubtitleStore
    let hide: () -> Void
    let resizeBy: (CGSize, Bool) -> Void
    var contentWidth: CGFloat = 720
    var contentHeight: CGFloat = 360

    static let defaultWidth: CGFloat = 720

    @AppStorage("subtitleOverlay.displayMode") private var displayModeRawValue = CaptionDisplayMode.bilingual.rawValue
    @AppStorage("subtitleOverlay.backgroundOpacity") private var backgroundOpacity = 0.74
    @State private var isSettingsExpanded = false
    @State private var reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency

    private var displayMode: CaptionDisplayMode {
        CaptionDisplayMode(rawValue: displayModeRawValue) ?? .bilingual
    }

    private var targetLanguage: SubtitleLanguage? {
        store.state.translationMode.targetLanguage
    }

    private var languageDescription: String {
        switch targetLanguage {
        case .english:
            "普通话 → English"
        case .mandarinChinese:
            "English → 普通话"
        case nil:
            "翻译未开启"
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            card
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if isSettingsExpanded {
                settings
            }
        }
        .frame(width: contentWidth, height: contentHeight, alignment: .top)
        .overlay(alignment: .bottomTrailing) {
            resizeHandle
        }
        .clipped()
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(
            for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        )) { _ in
            reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        }
        .accessibilityElement(children: .contain)
    }

    private var card: some View {
        VStack(spacing: 0) {
            toolbar
            caption.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
            ZStack {
                SubtitleOverlayBackdrop(reduceTransparency: reduceTransparency)
                    .clipShape(shape)
                Self.cardTint
                    .opacity(reduceTransparency ? 1 : backgroundOpacity)
                    .clipShape(shape)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            ZStack {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.20, green: 0.43, blue: 0.29))
                    .accessibilityHidden(true)
                PanelDragHandle()
            }
            .frame(width: 22, height: 27)
            .accessibilityLabel("拖动字幕窗口")
            .help("拖动字幕窗口")

            Image(systemName: "waveform")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(red: 0.10, green: 0.39, blue: 0.22))
                .accessibilityHidden(true)
            Text("实时字幕")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(red: 0.16, green: 0.37, blue: 0.23))
                .fixedSize()

            Text(languageDescription)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color(red: 0.16, green: 0.37, blue: 0.23))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                .accessibilityLabel("语言方向：\(languageDescription)")

            Spacer(minLength: 4)

            Button {
                isSettingsExpanded.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(red: 0.16, green: 0.37, blue: 0.23))
            .accessibilityLabel("字幕设置")
            .accessibilityValue(isSettingsExpanded ? "已展开" : "已收起")
            .help("字幕设置")

            Button(action: hide) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(red: 0.16, green: 0.37, blue: 0.23))
            .accessibilityLabel("隐藏悬浮字幕")
            .help("隐藏悬浮字幕")
        }
        .padding(.horizontal, 9)
        .frame(height: 39)
        .background(Color.black.opacity(0.025))
        .overlay(alignment: .bottom) {
            Color.white.opacity(0.12).frame(height: 0.5)
                .allowsHitTesting(false)
        }
    }

    private var caption: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                let captions = recentPairs
                if displayMode == .translation && targetLanguage == nil {
                    Text("翻译未开启").foregroundStyle(Self.translationTextColor)
                } else if captions.isEmpty {
                    Text("等待字幕…").foregroundStyle(Self.translationTextColor)
                } else {
                    ForEach(captions) { item in
                        captionPair(original: item.original, translation: item.translation)
                    }
                }
            }
            .font(.system(size: 17, weight: .medium))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 17)
            .padding(.vertical, 12)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("连续滚动字幕")
    }

    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .background {
                PanelResizeCursorArea()
                    .allowsHitTesting(false)
            }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { resizeBy($0.translation, false) }
                .onEnded { resizeBy($0.translation, true) })
            .accessibilityElement()
            .accessibilityLabel("调整字幕窗口大小")
            .accessibilityHint("向右下方拖动可扩大窗口")
            .accessibilityAdjustableAction { direction in
                let translation: CGFloat = direction == .increment ? 24 : -24
                resizeBy(CGSize(width: translation, height: translation), true)
            }
            .help("拖动调整窗口大小")
    }

    private struct Pair: Identifiable {
        let id: CaptionReadingRow.ID
        let original: String
        let translation: String?
    }

    private var recentPairs: [Pair] {
        var candidates = store.state.committedSubtitles.suffix(6).flatMap { item in
            let rows = CaptionReadingRows.make(text: item.originalText, segment: item.identity)
            let translation = item.translation.flatMap { $0.targetLanguage == targetLanguage ? $0.text : nil }
                ?? store.translationDraft(for: item.identity)
            let lines = translation?.components(separatedBy: .newlines) ?? []
            if lines.count == rows.count {
                return zip(rows, lines).map { Pair(id: $0.id, original: $0.text, translation: $1) }
            }
            return [Pair(id: .init(segment: item.identity, index: 0),
                         original: item.originalText, translation: translation)]
        }
        if let draft = store.state.temporarySubtitle {
            candidates += CaptionReadingRows.make(text: draft.text, segment: draft.identity).map {
                Pair(id: $0.id, original: $0.text, translation: store.liveTranslation(for: $0))
            }
        }
        var remaining = displayMode == .bilingual && targetLanguage != nil ? 12 : 6
        var selected: [Pair] = []
        for item in candidates.reversed() {
            var lines = displayMode == .translation ? 0 : Self.visualLines(item.original, weight: .medium, width: contentWidth - 34)
            if displayMode != .original, targetLanguage != nil {
                lines += Self.visualLines(item.translation ?? "等待译文…", weight: .regular, width: contentWidth - 34)
            }
            guard selected.isEmpty || remaining >= lines else { break }
            selected.append(item)
            remaining -= lines
        }
        return Array(selected.reversed())
    }

    private static func visualLines(_ text: String, weight: NSFont.Weight, width: CGFloat) -> Int {
        let key = "\(weight.rawValue):\(width):\(text)" as NSString
        if let cached = lineCounts.object(forKey: key) { return cached.intValue }
        let font = NSFont.systemFont(ofSize: 17, weight: weight)
        let layout = NSLayoutManager()
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let container = NSTextContainer(size: .init(width: max(1, width), height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        var lines = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, _, _ in
            lines += 1
        }
        let count = max(1, lines)
        lineCounts.setObject(NSNumber(value: count), forKey: key)
        return count
    }

    private static let lineCounts: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 128
        return cache
    }()

    private func captionPair(original: String, translation: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if displayMode != .translation {
                Text(original)
                    .foregroundStyle(Self.originalTextColor)
            }
            if displayMode != .original, targetLanguage != nil {
                Text(translation ?? "等待译文…")
                    .font(.system(size: 17))
                    .foregroundStyle(Self.translationTextColor)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("字幕显示")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)

            SegmentedButtonPicker(
                "显示内容",
                selection: Binding(
                    get: { displayMode },
                    set: { displayModeRawValue = $0.rawValue }
                ),
                options: CaptionDisplayMode.allCases.map { ($0.label, $0) }
            )

            HStack {
                Text("背景透明度")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(opacityPercent)%")
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }
            .font(.system(size: 11))
            .padding(.top, 2)

            Slider(value: $backgroundOpacity, in: 0.30...0.92, step: 0.01)
                .tint(Color(red: 0.70, green: 0.96, blue: 0.81))
                .accessibilityLabel("背景透明度")
                .accessibilityValue("\(opacityPercent)%")

            HStack {
                Text("更透明")
                Spacer()
                Text("更实")
            }
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(width: 270, alignment: .leading)
        .background(Color(red: 0.114, green: 0.133, blue: 0.157).opacity(0.98), in: RoundedRectangle(cornerRadius: 11))
        .colorScheme(.dark)
        .accessibilityElement(children: .contain)
    }

    private var opacityPercent: Int {
        Int((backgroundOpacity * 100).rounded())
    }

    private static let cardTint = Color(
        .sRGB,
        red: 52.0 / 255,
        green: 184.0 / 255,
        blue: 94.0 / 255,
        opacity: 1
    )
    private static let originalTextColor = Color(.sRGB, red: 17.0 / 255, green: 21.0 / 255, blue: 17.0 / 255, opacity: 1)
    private static let translationTextColor = Color(.sRGB, red: 36.0 / 255, green: 42.0 / 255, blue: 37.0 / 255, opacity: 1)
}

private enum CaptionDisplayMode: String, CaseIterable {
    case bilingual
    case original
    case translation

    var label: String {
        switch self {
        case .bilingual: "双语"
        case .original: "原文"
        case .translation: "译文"
        }
    }
}

private struct SubtitleOverlayBackdrop: NSViewRepresentable {
    var reduceTransparency: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.maskImage = Self.roundedMaskImage()
        view.state = reduceTransparency ? .inactive : .active
        view.isHidden = reduceTransparency
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.state = reduceTransparency ? .inactive : .active
        view.isHidden = reduceTransparency
    }

    private static func roundedMaskImage() -> NSImage {
        let cornerRadius: CGFloat = 13
        let size = NSSize(width: 27, height: 27)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSBezierPath(
            roundedRect: NSRect(origin: .zero, size: size),
            xRadius: cornerRadius,
            yRadius: cornerRadius
        ).fill()
        image.unlockFocus()
        image.capInsets = NSEdgeInsets(
            top: cornerRadius,
            left: cornerRadius,
            bottom: cornerRadius,
            right: cornerRadius
        )
        image.resizingMode = .stretch
        return image
    }
}

private struct PanelDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        MovablePanelDragView()
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private struct PanelResizeCursorArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        PanelResizeCursorView()
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private final class PanelResizeCursorView: NSView {
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: NSCursor.frameResize(position: .bottomRight, directions: .all))
    }
}

private final class MovablePanelDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
}

#if DEBUG
@MainActor
private struct SubtitleOverlayPreview: PreviewProvider {
    static var previews: some View {
        SubtitleOverlayView(store: SubtitleStore(), hide: {}, resizeBy: { _, _ in })
            .padding()
            .background(Color.black.opacity(0.72))
            .previewDisplayName("双语悬浮字幕")
    }
}
#endif
