import AppKit

/// 在所有屏幕上覆盖半透明遮罩，在任意屏幕拖动框选录制区域；Esc 或右键取消。
@MainActor
final class RecordingRegionSelector: NSObject {
    private static var active: RecordingRegionSelector?

    private var panels: [SelectionPanel] = []
    private var selectionViews: [RegionSelectionView] = []
    private var keyMonitor: Any?
    private var completion: (@MainActor ((NSScreen, CGRect)?) -> Void)?

    static func select(completion: @escaping @MainActor ((NSScreen, CGRect)?) -> Void) {
        active?.finish(nil)
        let selector = RecordingRegionSelector()
        active = selector
        selector.begin(completion: completion)
    }

    /// 关闭正在显示的框选界面；返回是否真的有关闭了一个。
    @discardableResult
    static func cancelActive() -> Bool {
        guard let active else { return false }
        active.finish(nil)
        return true
    }

    private func begin(completion: @escaping @MainActor ((NSScreen, CGRect)?) -> Void) {
        guard !NSScreen.screens.isEmpty else {
            completion(nil)
            RecordingRegionSelector.active = nil
            return
        }
        self.completion = completion
        let mouse = NSEvent.mouseLocation
        var createdPanels: [SelectionPanel] = []
        var createdViews: [RegionSelectionView] = []

        for screen in NSScreen.screens {
            let panel = SelectionPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isReleasedWhenClosed = false
            panel.setFrame(screen.frame, display: false)

            let view = RegionSelectionView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                screen: screen
            )
            view.onFinish = { [weak self] pickedScreen, rect in self?.finish((pickedScreen, rect)) }
            view.onCancel = { [weak self] in self?.finish(nil) }
            panel.contentView = view
            createdPanels.append(panel)
            createdViews.append(view)
        }

        panels = createdPanels
        selectionViews = createdViews

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self?.finish(nil) }
                return nil
            }
            return event
        }

        for panel in panels {
            panel.orderFrontRegardless()
        }
        activateApp()
        if let idx = NSScreen.screens.firstIndex(where: { $0.frame.contains(mouse) }), panels.indices.contains(idx) {
            panels[idx].makeKeyAndOrderFront(nil)
            panels[idx].makeFirstResponder(selectionViews[idx])
        } else if let firstPanel = panels.first, let firstView = selectionViews.first {
            firstPanel.makeKeyAndOrderFront(nil)
            firstPanel.makeFirstResponder(firstView)
        }
    }

    private func finish(_ result: (NSScreen, CGRect)?) {
        let callback = completion
        completion = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        selectionViews.removeAll()
        RecordingRegionSelector.active = nil
        callback?(result)
    }
}

private final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class RegionSelectionView: NSView {
    var onFinish: ((NSScreen, CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private let screen: NSScreen
    private var anchor: NSPoint?
    private var selectionRect = NSRect.zero
    private var trackingAreaRef: NSTrackingArea?

    init(frame: NSRect, screen: NSScreen) {
        self.screen = screen
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseEntered(with event: NSEvent) {
        if window?.isKeyWindow == false {
            window?.makeKey()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor.black.withAlphaComponent(0.32).cgColor)
        context.fill(bounds)

        let selection = selectionRect.intersection(bounds)
        if selection.width > 1, selection.height > 1 {
            context.saveGState()
            context.setBlendMode(.clear)
            context.fill(selection)
            context.restoreGState()

            context.setStrokeColor(NSColor.white.cgColor)
            context.setLineWidth(1.5)
            context.stroke(selection.insetBy(dx: 0.75, dy: 0.75))

            let size = "\(Int(selection.width.rounded())) × \(Int(selection.height.rounded()))"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let textSize = (size as NSString).size(withAttributes: attributes)
            let labelOrigin = NSPoint(
                x: min(bounds.maxX - textSize.width - 8, selection.minX + 8),
                y: max(8, selection.minY - textSize.height - 8)
            )
            let background = NSRect(origin: labelOrigin, size: textSize).insetBy(dx: -6, dy: -3)
            context.setFillColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            context.fill(background)
            (size as NSString).draw(at: labelOrigin, withAttributes: attributes)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        anchor = convert(event.locationInWindow, from: nil)
        selectionRect = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let point = convert(event.locationInWindow, from: nil)
        selectionRect = NSRect(
            x: min(anchor.x, point.x),
            y: min(anchor.y, point.y),
            width: abs(point.x - anchor.x),
            height: abs(point.y - anchor.y)
        )
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard anchor != nil else { return }
        anchor = nil
        let rect = selectionRect.intersection(bounds).integral
        selectionRect = .zero
        needsDisplay = true
        if rect.width >= 8, rect.height >= 8 {
            onFinish?(screen, rect)
        } else {
            onCancel?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}
