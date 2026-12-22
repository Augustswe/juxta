import AppKit

/// 在指定屏幕上全屏覆盖一层半透明遮罩，拖动框选录制区域；Esc 或右键取消。
@MainActor
final class RecordingRegionSelector: NSObject {
    private static var active: RecordingRegionSelector?

    private var panel: SelectionPanel?
    private var completion: (@MainActor (CGRect?) -> Void)?

    static func select(on screen: NSScreen, completion: @escaping @MainActor (CGRect?) -> Void) {
        let selector = RecordingRegionSelector()
        active = selector
        selector.begin(on: screen, completion: completion)
    }

    private func begin(on screen: NSScreen, completion: @escaping @MainActor (CGRect?) -> Void) {
        self.completion = completion
        let panel = SelectionPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isReleasedWhenClosed = false

        let view = RegionSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.onFinish = { [weak self] rect in self?.finish(rect) }
        view.onCancel = { [weak self] in self?.finish(nil) }
        panel.contentView = view
        self.panel = panel

        activateApp()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(view)
    }

    private func finish(_ rect: CGRect?) {
        let callback = completion
        completion = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        RecordingRegionSelector.active = nil
        callback?(rect)
    }
}

private final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class RegionSelectionView: NSView {
    var onFinish: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var anchor: NSPoint?
    private var selectionRect = NSRect.zero

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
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
        } else {
            let hint = "拖动选择要录制的区域，按 Esc 取消"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
            let textSize = (hint as NSString).size(withAttributes: attributes)
            let origin = NSPoint(x: bounds.midX - textSize.width / 2, y: bounds.maxY - 72)
            let background = NSRect(origin: origin, size: textSize).insetBy(dx: -12, dy: -7)
            context.setFillColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            context.fill(background)
            (hint as NSString).draw(at: origin, withAttributes: attributes)
        }
    }

    override func mouseDown(with event: NSEvent) {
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
        let rect = selectionRect.integral
        selectionRect = .zero
        needsDisplay = true
        if rect.width >= 8, rect.height >= 8 {
            onFinish?(rect)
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
