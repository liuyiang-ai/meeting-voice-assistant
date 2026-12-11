import AppKit
import Combine
import SwiftUI

@MainActor
final class SubtitlePanelController: ObservableObject {
    @Published private(set) var isVisible = false

    private let store: SubtitleStore
    private var panel: NonActivatingSubtitlePanel?
    private var placementScreen: NSScreen?
    private var screenObserver: AnyCancellable?
    private var preferredSize = NSSize(width: SubtitleOverlayView.defaultWidth, height: 360)
    private var resizeStartFrame: NSRect?
    private var resizeStartMouse: NSPoint?

    init(store: SubtitleStore) {
        self.store = store
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        let panel = makePanelIfNeeded()
        constrainPanelToScreen()
        panel.orderFrontRegardless()
        isVisible = panel.isVisible
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    private func makePanelIfNeeded() -> NonActivatingSubtitlePanel {
        if let panel { return panel }

        let screen = initialScreen
        placementScreen = screen
        let size = clampedSize(preferredSize, to: screen?.visibleFrame)
        preferredSize = size
        let panel = NonActivatingSubtitlePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "悬浮字幕"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let hostingView = NSHostingView(rootView: SubtitleOverlayView(
            store: store,
            hide: { [weak self] in self?.hide() },
            resizeBy: { [weak self] translation, ended in
                self?.resizePanel(by: translation, ended: ended)
            },
            contentWidth: size.width,
            contentHeight: size.height
        ))
        hostingView.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hostingView
        if let screen {
            let visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: visible.midX - panel.frame.width / 2, y: visible.minY + 28))
        }
        self.panel = panel
        screenObserver = NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification, object: panel)
            .sink { [weak self] _ in self?.constrainPanelToScreen() }
        return panel
    }

    private var initialScreen: NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    }

    private func resizePanel(by translation: CGSize, ended: Bool) {
        guard let panel else { return }
        if resizeStartFrame == nil, !ended {
            resizeStartFrame = panel.frame
            let pointer = NSEvent.mouseLocation
            resizeStartMouse = NSPoint(x: pointer.x - translation.width, y: pointer.y + translation.height)
        }
        let start = resizeStartFrame ?? panel.frame
        let pointer = NSEvent.mouseLocation
        let change = resizeStartMouse.map { CGSize(width: pointer.x - $0.x, height: $0.y - pointer.y) } ?? translation
        let screen = activeScreen(for: panel)?.visibleFrame

        let requestedSize = clampedSize(NSSize(width: start.width + change.width,
                                              height: start.height + change.height), to: screen)
        var frame = NSRect(x: start.minX, y: start.maxY - requestedSize.height,
                           width: requestedSize.width, height: requestedSize.height)
        frame = clampedFrame(frame, to: screen)
        preferredSize = frame.size
        panel.setFrame(frame, display: panel.isVisible, animate: false)
        updateContentSize()
        if ended {
            resizeStartFrame = nil
            resizeStartMouse = nil
        }
    }

    private func constrainPanelToScreen() {
        guard let panel else { return }
        let frame = clampedFrame(panel.frame, to: activeScreen(for: panel)?.visibleFrame)
        preferredSize = frame.size
        if frame != panel.frame { panel.setFrame(frame, display: panel.isVisible, animate: false) }
        updateContentSize()
    }

    private func activeScreen(for panel: NSPanel) -> NSScreen? {
        panel.screen ?? placementScreen ?? NSScreen.main
    }

    private func clampedSize(_ size: NSSize, to visibleFrame: NSRect?) -> NSSize {
        guard let visibleFrame else { return size }
        let minWidth = min(320, visibleFrame.width)
        let minHeight = min(180, visibleFrame.height)
        return NSSize(width: min(max(size.width, minWidth), visibleFrame.width),
                      height: min(max(size.height, minHeight), visibleFrame.height))
    }

    private func clampedFrame(_ frame: NSRect, to visibleFrame: NSRect?) -> NSRect {
        guard let visibleFrame else { return frame }
        let size = clampedSize(frame.size, to: visibleFrame)
        var result = NSRect(origin: frame.origin, size: size)
        result.origin.x = min(max(result.origin.x, visibleFrame.minX), visibleFrame.maxX - result.width)
        result.origin.y = min(max(result.origin.y, visibleFrame.minY), visibleFrame.maxY - result.height)
        return result
    }

    private func updateContentSize() {
        guard let panel, let hostingView = panel.contentView as? NSHostingView<SubtitleOverlayView> else { return }
        var overlay = hostingView.rootView
        guard overlay.contentWidth != preferredSize.width || overlay.contentHeight != preferredSize.height else { return }
        overlay.contentWidth = preferredSize.width
        overlay.contentHeight = preferredSize.height
        hostingView.rootView = overlay
    }
}

@MainActor
private final class NonActivatingSubtitlePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
