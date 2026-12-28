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

/// 像系统自带的窗口截图和录制一样选窗口：鼠标变成相机，移到哪个窗口就高亮哪个窗口，单击选中，按 Esc 或右键取消。
@MainActor
final class RecordingWindowSelector: NSObject {
    struct Candidate {
        let window: SCWindow
        /// CG 全局坐标（主屏左上角为原点）。
        let frame: CGRect
        let title: String
    }

    private static var active: RecordingWindowSelector?

    private var panels: [WindowPickerPanel] = []
    private var pickerViews: [WindowPickerView] = []
    private var keyMonitor: Any?
    private var completion: (@MainActor (SCWindow?) -> Void)?

    static func select(candidates: [Candidate], completion: @escaping @MainActor (SCWindow?) -> Void) {
        active?.finish(nil)
        let selector = RecordingWindowSelector()
        active = selector
        selector.begin(candidates: candidates, completion: completion)
    }

    /// 关闭正在显示的选窗口界面；返回是否真的有关闭了一个。
    @discardableResult
    static func cancelActive() -> Bool {
        guard let active else { return false }
        active.finish(nil)
        return true
    }

    private func begin(candidates: [Candidate], completion: @escaping @MainActor (SCWindow?) -> Void) {
        self.completion = completion
        let mouseCG = ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation)
        var createdPanels: [WindowPickerPanel] = []
        var createdViews: [WindowPickerView] = []

        for screen in NSScreen.screens {
            let screenCG = ScreenGeometry.cgRect(fromAppKit: screen.frame)
            let frame = screen.frame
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
            panel.setFrame(frame, display: false)

            let view = WindowPickerView(
                frame: NSRect(origin: .zero, size: frame.size),
                candidates: candidates,
                screenCGFrame: screenCG
            )
            view.onPick = { [weak self] window in self?.finish(window) }
            view.onCancel = { [weak self] in self?.finish(nil) }
            panel.contentView = view

            createdPanels.append(panel)
            createdViews.append(view)
        }

        panels = createdPanels
        pickerViews = createdViews

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self?.finish(nil) }
                return nil
            }
            return event
        }

        for view in pickerViews {
            view.refreshHover()
        }
        for panel in panels {
            panel.orderFrontRegardless()
        }
        activateApp()
        if let idx = pickerViews.firstIndex(where: { $0.containsCGPoint(mouseCG) }) {
            panels[idx].makeKeyAndOrderFront(nil)
            panels[idx].makeFirstResponder(pickerViews[idx])
        } else if let firstPanel = panels.first, let firstView = pickerViews.first {
            firstPanel.makeKeyAndOrderFront(nil)
            firstPanel.makeFirstResponder(firstView)
        }
    }

    private func finish(_ window: SCWindow?) {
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
        pickerViews.removeAll()
        RecordingWindowSelector.active = nil
        callback?(window)
    }
}

private final class WindowPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class WindowPickerView: NSView {
    var onPick: ((SCWindow) -> Void)?
    var onCancel: (() -> Void)?

    private let candidates: [RecordingWindowSelector.Candidate]
    private let screenCGFrame: CGRect
    private var contentOrigin: CGPoint { screenCGFrame.origin }
    private var hovered: RecordingWindowSelector.Candidate?
    private var trackingAreaRef: NSTrackingArea?

    private static let cameraCursor: NSCursor = {
        let size = NSSize(width: 28, height: 28)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let base = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: nil) else { return false }
            let configuration = NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            let black = base.withSymbolConfiguration(configuration.applying(NSImage.SymbolConfiguration(paletteColors: [.black]))) ?? base
            let white = base.withSymbolConfiguration(configuration.applying(NSImage.SymbolConfiguration(paletteColors: [.white]))) ?? base
            let symbolSize = white.size
            let origin = NSPoint(x: (rect.width - symbolSize.width) / 2, y: (rect.height - symbolSize.height) / 2)
            for dx in [-1.5, 0, 1.5] {
                for dy in [-1.5, 0, 1.5] where dx != 0 || dy != 0 {
                    black.draw(at: NSPoint(x: origin.x + dx, y: origin.y + dy), from: .zero, operation: .sourceOver, fraction: 1)
                }
            }
            white.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 14, y: 12))
    }()

    init(frame: NSRect, candidates: [RecordingWindowSelector.Candidate], screenCGFrame: CGRect) {
        self.candidates = candidates
        self.screenCGFrame = screenCGFrame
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
        addCursorRect(bounds, cursor: Self.cameraCursor)
    }

    func containsCGPoint(_ cg: CGPoint) -> Bool {
        screenCGFrame.contains(cg)
    }

    func refreshHover() {
        let cg = ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation)
        hovered = containsCGPoint(cg) ? candidate(at: cg) : nil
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
        context.setFillColor(NSColor.black.withAlphaComponent(0.18).cgColor)
        context.fill(bounds)

        if let hovered {
            let rect = viewRect(for: hovered.frame)
            if !rect.isEmpty {
                context.saveGState()
                context.setBlendMode(.clear)
                context.fill(rect)
                context.restoreGState()

                context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor)
                context.fill(rect)
                context.setStrokeColor(NSColor.controlAccentColor.cgColor)
                context.setLineWidth(3)
                context.stroke(rect.insetBy(dx: 1.5, dy: 1.5))
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if window?.isKeyWindow == false {
            window?.makeKey()
        }
        let next = candidate(at: event)
        if next?.window.windowID != hovered?.window.windowID {
            hovered = next
            needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if window?.isKeyWindow == false {
            window?.makeKey()
        }
        refreshHover()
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
