import AppKit

/// 模仿 macOS 自带截屏/录屏的悬浮工具条：出现在鼠标所在屏幕底部中央，点图标选择要录制的屏幕、窗口或区域。
@MainActor
final class RecordingToolbar: NSObject {
    enum Choice {
        case display
        case window
        case region
    }

    private static var active: RecordingToolbar?

    private var panel: NSPanel?
    private var observers: [Any] = []
    private var completion: (@MainActor (Choice?) -> Void)?

    static func show(on screen: NSScreen, completion: @escaping @MainActor (Choice?) -> Void) {
        active?.finish(nil)
        let toolbar = RecordingToolbar()
        active = toolbar
        toolbar.begin(on: screen, completion: completion)
    }

    /// 关闭正在显示的工具条；返回是否真的有关闭了一个。
    @discardableResult
    static func cancelActive() -> Bool {
        guard let active else { return false }
        active.finish(nil)
        return true
    }

    private func begin(on screen: NSScreen, completion: @escaping @MainActor (Choice?) -> Void) {
        self.completion = completion
        let height: CGFloat = 58
        let width: CGFloat = 212
        let size = NSSize(width: width, height: height)
        let origin = NSPoint(
            x: screen.frame.midX - width / 2,
            y: screen.visibleFrame.minY + 24
        )

        let panel = ToolbarPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        self.panel = panel

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        panel.contentView = root

        let glass = NSVisualEffectView(frame: root.bounds)
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = height / 2
        glass.layer?.masksToBounds = true
        glass.layer?.borderWidth = 0.5
        glass.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        glass.autoresizingMask = [.width, .height]
        root.addSubview(glass)

        let close = ToolbarIconButton(symbolName: "xmark.circle.fill", tooltip: "取消（Esc）", isSecondary: true)
        close.frame = NSRect(x: 12, y: (height - 30) / 2, width: 26, height: 30)
        close.target = self
        close.action = #selector(cancelled)
        glass.addSubview(close)

        let items: [(String, String, Selector)] = [
            ("display", "录制整块屏幕", #selector(choseDisplay)),
            ("macwindow", "录制所选窗口", #selector(choseWindow)),
            ("viewfinder", "录制所选区域", #selector(choseRegion)),
        ]
        let buttonWidth: CGFloat = 50
        var x: CGFloat = 46
        for (symbol, tip, action) in items {
            let button = ToolbarIconButton(symbolName: symbol, tooltip: tip, isSecondary: false)
            button.frame = NSRect(x: x, y: (height - 42) / 2, width: buttonWidth, height: 42)
            button.target = self
            button.action = action
            glass.addSubview(button)
            x += buttonWidth + 2
        }

        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self?.finish(nil) }
                return nil
            }
            return event
        }
        let clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(nil) }
        }
        if let keyMonitor { observers.append(keyMonitor) }
        if let clickMonitor { observers.append(clickMonitor) }

        activateApp()
        panel.makeKeyAndOrderFront(nil)
    }

    private func finish(_ choice: Choice?) {
        let callback = completion
        completion = nil
        for observer in observers {
            NSEvent.removeMonitor(observer)
        }
        observers.removeAll()
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        RecordingToolbar.active = nil
        callback?(choice)
    }

    @objc private func cancelled() { finish(nil) }
    @objc private func choseDisplay() { finish(.display) }
    @objc private func choseWindow() { finish(.window) }
    @objc private func choseRegion() { finish(.region) }
}

private final class ToolbarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class ToolbarIconButton: NSButton {
    private let symbolName: String
    private let tooltipText: String
    private let isSecondary: Bool
    private var hovering = false
    private var hoverArea: NSTrackingArea?

    init(symbolName: String, tooltip: String, isSecondary: Bool) {
        self.symbolName = symbolName
        self.tooltipText = tooltip
        self.isSecondary = isSecondary
        super.init(frame: .zero)
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
        toolTip = tooltip
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovering || isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9).fill()
        }
        guard let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltipText) else { return }
        let tint: NSColor = isSecondary ? .secondaryLabelColor : .labelColor
        let configuration = NSImage.SymbolConfiguration(pointSize: 19, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        let image = base.withSymbolConfiguration(configuration) ?? base
        let size = image.size
        let rect = NSRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
        image.draw(in: rect)
    }
}
