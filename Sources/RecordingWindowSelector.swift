import AppKit
import ScreenCaptureKit

/// 屏幕坐标换算。AppKit 的全局屏幕坐标以主屏左下角为原点、y 向上；
/// CGWindowList 里的窗口边界以主屏左上角为原点、y 向下。
enum ScreenGeometry {
    static var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    static func cgPoint(fromAppKit point: NSPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    static func cgRect(fromAppKit rect: NSRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func appKitRect(fromCG rect: CGRect) -> NSRect {
        NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

/// 像系统自带的窗口截图和录制一样选窗口：整个屏幕变暗，鼠标移到哪个窗口就高亮哪个窗口，单击选中，按 Esc 或右键取消。
@MainActor
final class RecordingWindowSelector: NSObject {
    struct Candidate {
        let window: SCWindow
        /// CG 全局坐标（主屏左上角为原点）。
        let frame: CGRect
        let title: String
    }

    private static var active: RecordingWindowSelector?

    private var panel: WindowPickerPanel?
    private var keyMonitor: Any?
    private var completion: (@MainActor (SCWindow?) -> Void)?

    static func select(candidates: [Candidate], completion: @escaping @MainActor (SCWindow?) -> Void) {
        let selector = RecordingWindowSelector()
        active = selector
        selector.begin(candidates: candidates, completion: completion)
    }

    private func begin(candidates: [Candidate], completion: @escaping @MainActor (SCWindow?) -> Void) {
        self.completion = completion
        let cgBounds = NSScreen.screens.reduce(CGRect.null) { $0.union(ScreenGeometry.cgRect(fromAppKit: $1.frame)) }
        let frame = ScreenGeometry.appKitRect(fromCG: cgBounds)

        let panel = WindowPickerPanel(
            contentRect: frame,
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

        let view = WindowPickerView(
            frame: NSRect(origin: .zero, size: frame.size),
            candidates: candidates,
            contentOrigin: cgBounds.origin
        )
        view.onPick = { [weak self] window in self?.finish(window) }
        view.onCancel = { [weak self] in self?.finish(nil) }
        panel.contentView = view
        self.panel = panel

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self?.finish(nil) }
                return nil
            }
            return event
        }

        activateApp()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(view)
        view.refreshHover()
    }

    private func finish(_ window: SCWindow?) {
        let callback = completion
        completion = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        RecordingWindowSelector.active = nil
        callback?(window)
    }
}

private final class WindowPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class WindowPickerView: NSView {
    var onPick: ((SCWindow) -> Void)?
    var onCancel: (() -> Void)?

    private let candidates: [RecordingWindowSelector.Candidate]
    private let contentOrigin: CGPoint
    private var hovered: RecordingWindowSelector.Candidate?
    private var trackingAreaRef: NSTrackingArea?

    init(frame: NSRect, candidates: [RecordingWindowSelector.Candidate], contentOrigin: CGPoint) {
        self.candidates = candidates
        self.contentOrigin = contentOrigin
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    func refreshHover() {
        hovered = candidate(at: ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation))
        needsDisplay = true
    }

    private func candidate(at cgPoint: CGPoint) -> RecordingWindowSelector.Candidate? {
        candidates.first { $0.frame.contains(cgPoint) }
    }

    private func candidate(at event: NSEvent) -> RecordingWindowSelector.Candidate? {
        let local = convert(event.locationInWindow, from: nil)
        return candidate(at: CGPoint(x: local.x + contentOrigin.x, y: local.y + contentOrigin.y))
    }

    private func viewRect(for cgRect: CGRect) -> NSRect {
        NSRect(
            x: cgRect.minX - contentOrigin.x,
            y: cgRect.minY - contentOrigin.y,
            width: cgRect.width,
            height: cgRect.height
        ).integral
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
        context.fill(bounds)

        if let hovered {
            let rect = viewRect(for: hovered.frame)
            if !rect.isEmpty {
                context.saveGState()
                context.setBlendMode(.clear)
                context.fill(rect)
                context.restoreGState()

                // 外面一圈白线，深色窗口上也能看清
                context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
                context.setLineWidth(4)
                context.stroke(rect.insetBy(dx: -2, dy: -2))
                context.setStrokeColor(NSColor.controlAccentColor.cgColor)
                context.setLineWidth(2.5)
                context.stroke(rect.insetBy(dx: -1.25, dy: -1.25))

                drawTitle(hovered.title, above: rect)
            }
        }
        drawHint()
    }

    private func drawTitle(_ title: String, above rect: NSRect) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: style,
        ]
        let text = title as NSString
        let measured = text.size(withAttributes: attributes)
        let textWidth = min(ceil(measured.width), max(80, bounds.width - 48))
        let height = ceil(measured.height) + 8
        var origin = NSPoint(x: rect.minX, y: rect.minY - height - 6)
        if origin.y < 8 {
            // 窗口贴着屏幕顶部时，标签放到窗口左上角里面
            origin = NSPoint(x: rect.minX + 6, y: rect.minY + 6)
        }
        origin.x = max(8, min(origin.x, bounds.width - textWidth - 24))
        let background = NSRect(x: origin.x - 8, y: origin.y, width: textWidth + 16, height: height)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: background, xRadius: 6, yRadius: 6).fill()
        text.draw(
            in: NSRect(x: origin.x, y: origin.y + 4, width: textWidth, height: height - 8),
            withAttributes: attributes
        )
    }

    private func drawHint() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: style,
        ]
        let text = "单击要录制的窗口 · 按 Esc 取消" as NSString
        let size = text.size(withAttributes: attributes)
        let pill = NSRect(x: bounds.midX - size.width / 2 - 16, y: 20, width: size.width + 32, height: size.height + 12)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        text.draw(
            in: NSRect(x: pill.minX + 16, y: pill.minY + 6, width: size.width, height: size.height),
            withAttributes: attributes
        )
    }

    override func mouseMoved(with event: NSEvent) {
        let next = candidate(at: event)
        if next?.window.windowID != hovered?.window.windowID {
            hovered = next
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hovered != nil {
            hovered = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let target = candidate(at: event) else { return }
        onPick?(target.window)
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
