import AppKit
import SwiftUI

@MainActor
struct ResearchSelectableText: NSViewRepresentable {
    let text: String
    let size: CGFloat
    let original: Bool
    var mutedSuffixAfter: Int? = nil
    var correct: ((String, NSRange, String) -> Void)? = nil
    let add: (String) -> Void

    func makeNSView(context: Context) -> SelectionTextView {
        let view = SelectionTextView()
        view.delegate = view
        view.isRichText = false
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: SelectionTextView, context: Context) {
        view.add = add
        view.correct = correct
        view.update(text: text, size: size, original: original, mutedSuffixAfter: mutedSuffixAfter)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SelectionTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: nsView.measuredHeight(width: width))
    }

    final class SelectionTextView: NSTextView, NSTextViewDelegate {
        var add: ((String) -> Void)?
        var correct: ((String, NSRange, String) -> Void)?
        private weak var selectionActionBar: SelectionActionBarHost?
        private var styleSize: CGFloat = 0
        private var styleOriginal = false
        private var needsAppearanceUpdate = false
        private var incoming = ""
        private var mutedSuffixAfter: Int?
        private var measured: (width: CGFloat, height: CGFloat)?
        private var measuringContainer = NSTextContainer(size: .zero)
        private let measuringManager = NSLayoutManager()
        private let measuringStorage = NSTextStorage()
        private var trackingMouseSelection = false
        private var presentedRange: NSRange?

        override func mouseDown(with event: NSEvent) {
            trackingMouseSelection = true
            super.mouseDown(with: event)
            trackingMouseSelection = false
            selectionDidSettle()
        }

        func update(text: String, size: CGFloat, original: Bool, mutedSuffixAfter: Int?) {
            if styleSize != size || styleOriginal != original {
                styleSize = size
                styleOriginal = original
                needsAppearanceUpdate = true
                measured = nil
            }
            if self.mutedSuffixAfter != mutedSuffixAfter { needsAppearanceUpdate = true }
            self.mutedSuffixAfter = mutedSuffixAfter
            incoming = text
            applyIncomingIfUnselected()
        }

        private var captionFont: NSFont {
            NSFont.systemFont(ofSize: styleSize, weight: styleOriginal ? .medium : .regular)
        }

        private func applyIncomingIfUnselected() {
            guard selectedRange().length == 0, needsAppearanceUpdate || string != incoming,
                  let textStorage else { return }
            textStorage.beginEditing()
            defer {
                needsAppearanceUpdate = false
                textStorage.endEditing()
            }
            if textStorage.string != incoming {
                let previous = string
                var commonCharacters = 0
                for (old, new) in zip(previous, incoming) {
                    guard old == new else { break }
                    commonCharacters += 1
                }
                let commonPrefix = String(previous.prefix(commonCharacters))
                let prefixLength = (commonPrefix as NSString).length
                let oldLength = (previous as NSString).length - prefixLength
                let newSuffix = String(incoming.dropFirst(commonCharacters))
                textStorage.replaceCharacters(in: NSRange(location: prefixLength, length: oldLength), with: newSuffix)
                measured = nil
            }
            let length = textStorage.length
            guard length > 0 else { return }
            textStorage.addAttributes([.font: captionFont,
                                       .foregroundColor: styleOriginal ? NSColor.labelColor : NSColor.secondaryLabelColor],
                                      range: NSRange(location: 0, length: length))
            if let offset = mutedSuffixAfter, offset >= 0, offset < length {
                textStorage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor,
                                         range: NSRange(location: offset, length: length - offset))
            }
        }

        func measuredHeight(width: CGFloat) -> CGFloat {
            if let measured, measured.width == width { return measured.height }
            if measuringContainer.layoutManager == nil {
                measuringStorage.addLayoutManager(measuringManager)
                measuringContainer.lineFragmentPadding = 0
                measuringManager.addTextContainer(measuringContainer)
            }
            let attributes: [NSAttributedString.Key: Any] = [.font: captionFont]
            measuringStorage.setAttributedString(NSAttributedString(string: string, attributes: attributes))
            measuringContainer.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            measuringManager.ensureLayout(for: measuringContainer)
            let height = ceil(measuringManager.usedRect(for: measuringContainer).height)
            measured = (width, height)
            return height
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            if !trackingMouseSelection { selectionDidSettle() }
        }

        private func selectionDidSettle() {
            let range = selectedRange()
            if range.length == 0 {
                if NSApp.currentEvent?.type == .keyDown {
                    closeSelectionActionBar()
                }
                applyIncomingIfUnselected()
            } else if range != presentedRange || selectionActionBar?.window?.isVisible != true {
                showSelection()
            }
        }

        private var selectedText: String? {
            let selection = selectedRange()
            let contents = string as NSString
            guard selection.length > 0, NSMaxRange(selection) <= contents.length else { return nil }
            return contents.substring(with: selection)
        }

        private func showSelection() {
            closeSelectionActionBar()
            guard let selectedText, let window, let contentView = window.contentView else { return }
            let range = selectedRange()
            let displayedText = string
            guard let visibleAnchor = visibleSelectionAnchor(for: range) else { return }
            let anchor = contentView.convert(convert(visibleAnchor, to: nil), from: nil)

            closeSelectionActionBars(in: window)
            let viewportInWindow = subtitleViewportRectInWindow()
            let viewport = contentView.convert(viewportInWindow, from: nil).intersection(contentView.bounds)
            guard !viewport.isEmpty else { return }

            let addSelectedText = add
            let correctSelectedText = correct
            let hostReference = SelectionActionBarHostReference()
            let actionBar = SelectionActionBar(
                onAdd: {
                    hostReference.value?.close()
                    addSelectedText?(selectedText)
                },
                onCorrect: correctSelectedText.map { correction in
                    {
                        hostReference.value?.close()
                        correction(selectedText, range, displayedText)
                    }
                }
            )
            let host = SelectionActionBarHost(window: window, rootView: actionBar)
            hostReference.value = host
            host.layoutSubtreeIfNeeded()
            let fittingSize = host.fittingSize
            host.frame.size = NSSize(
                width: min(fittingSize.width, viewport.width),
                height: min(fittingSize.height, viewport.height)
            )
            host.layoutSubtreeIfNeeded()

            let gap: CGFloat = 7
            let spaceAbove = contentView.isFlipped ? anchor.minY - viewport.minY : viewport.maxY - anchor.maxY
            let spaceBelow = contentView.isFlipped ? viewport.maxY - anchor.maxY : anchor.minY - viewport.minY
            let placeAbove = spaceAbove >= host.frame.height + gap || spaceAbove >= spaceBelow
            let y: CGFloat
            if contentView.isFlipped {
                y = placeAbove ? anchor.minY - gap - host.frame.height : anchor.maxY + gap
            } else {
                y = placeAbove ? anchor.maxY + gap : anchor.minY - gap - host.frame.height
            }
            let x = min(max(anchor.minX, viewport.minX), viewport.maxX - host.frame.width)
            host.frame.origin = NSPoint(x: x, y: min(max(y, viewport.minY), viewport.maxY - host.frame.height))
            let windowRect = contentView.convert(host.frame, to: nil)
            host.present(at: window.convertToScreen(windowRect))
            selectionActionBar = host
            presentedRange = range
        }

        private func visibleSelectionAnchor(for range: NSRange) -> NSRect? {
            guard let window else { return nil }
            let text = string as NSString
            let last = text.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1)
            let mouse = NSEvent.mouseLocation
            let candidates = [range, last].compactMap { lookup -> NSRect? in
                let screenRect = firstRect(forCharacterRange: lookup, actualRange: nil)
                guard !screenRect.isEmpty else { return nil }
                let local = convert(window.convertFromScreen(screenRect), from: nil).intersection(visibleRect)
                return local.isEmpty ? nil : local
            }
            let localMouse = convert(window.convertPoint(fromScreen: mouse), from: nil)
            return candidates.min {
                hypot($0.midX - localMouse.x, $0.midY - localMouse.y)
                    < hypot($1.midX - localMouse.x, $1.midY - localMouse.y)
            }
        }

        private func subtitleViewportRectInWindow() -> NSRect {
            var ancestor: NSView? = self
            while let view = ancestor {
                if let clipView = view as? NSClipView {
                    return clipView.convert(clipView.bounds, to: nil)
                }
                ancestor = view.superview
            }
            guard let content = window?.contentView else { return convert(visibleRect, to: nil) }
            return content.convert(content.bounds, to: nil)
        }

        private func closeSelectionActionBar() {
            selectionActionBar?.close()
            selectionActionBar = nil
            presentedRange = nil
        }

        private func closeSelectionActionBars(in owner: NSWindow) {
            for child in owner.childWindows ?? [] {
                (child.contentView as? SelectionActionBarHost)?.close()
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = super.menu(for: event) ?? NSMenu()
            guard selectedText != nil else { return menu }
            let action = NSMenuItem(title: "加入研究", action: #selector(addSelection), keyEquivalent: "")
            action.target = self
            menu.insertItem(action, at: 0)
            if correct != nil {
                let correction = NSMenuItem(title: "更正术语", action: #selector(correctSelection), keyEquivalent: "")
                correction.target = self
                menu.insertItem(correction, at: 1)
            }
            return menu
        }

        @objc private func addSelection() {
            guard let selectedText else { return }
            closeSelectionActionBar()
            add?(selectedText)
        }

        @objc private func correctSelection() {
            guard let selectedText else { return }
            let range = selectedRange()
            let displayedText = string
            closeSelectionActionBar()
            correct?(selectedText, range, displayedText)
        }
    }

    private struct SelectionActionBar: View {
        let onAdd: () -> Void
        let onCorrect: (() -> Void)?

        var body: some View {
            HStack(spacing: 6) {
                Button(action: onAdd) {
                    Label("加入研究", systemImage: "plus")
                }
                .buttonStyle(.bordered)

                if let onCorrect {
                    Button(action: onCorrect) {
                        Label("更正术语", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
            .padding(6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.18), radius: 9, y: 4)
        }
    }

    @MainActor
    private final class SelectionActionBarHost: NSHostingView<SelectionActionBar> {
        private weak var ownerWindow: NSWindow?
        private var outsideClickMonitor: Any?
        private var escapeMonitor: Any?
        private var closeObserver: NSObjectProtocol?
        private var isClosed = false

        func present(at screenRect: NSRect) {
            guard let ownerWindow else { return }
            let panel = NSPanel(contentRect: screenRect, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hidesOnDeactivate = false
            panel.contentView = self
            ownerWindow.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
        }

        init(window: NSWindow, rootView: SelectionActionBar) {
            ownerWindow = window
            super.init(rootView: rootView)
            outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                self?.closeIfClickedOutside(event)
                return event
            }
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.keyCode == 53,
                      ownerWindow === event.window || window === event.window else { return event }
                close()
                return nil
            }
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.close() }
            }
        }

        required init(rootView: SelectionActionBar) {
            super.init(rootView: rootView)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            outsideClickMonitor = nil
            escapeMonitor = nil
            closeObserver = nil
            if let panel = window as? NSPanel {
                ownerWindow?.removeChildWindow(panel)
                panel.orderOut(nil)
                panel.close()
            }
        }

        private func closeIfClickedOutside(_ event: NSEvent) {
            if event.window !== window { close() }
        }
    }

    @MainActor
    private final class SelectionActionBarHostReference {
        weak var value: SelectionActionBarHost?
    }
}
