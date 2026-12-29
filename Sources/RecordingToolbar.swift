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
    private var tipPanel: HoverTipPanel?
    private weak var hoveredButton: NSView?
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
        let height: CGFloat = 38
        let width: CGFloat = 148
        let size = NSSize(width: width, height: height)
        let origin = NSPoint(
            x: screen.frame.midX - width / 2,
            y: screen.visibleFrame.minY + 20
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

        let close = ToolbarIconButton(
            symbolNames: ["xmark.circle.fill", "xmark.circle", "xmark"],
            tooltip: "取消（Esc）",
            isSecondary: true
        )
        close.frame = NSRect(x: 8, y: (height - 24) / 2, width: 24, height: 24)
        close.target = self
        close.action = #selector(cancelled)
        close.onHoverChange = { [weak self, weak close] inside in
            guard let self, let close else { return }
            self.handleHover(inside: inside, button: close, text: "取消（Esc）")
        }
        glass.addSubview(close)

        let items: [([String], String, Selector)] = [
            (["display", "macwindow.on.rectangle", "desktopcomputer"], "录制整块屏幕", #selector(choseDisplay)),
            (["macwindow", "rectangle.inset.filled"], "录制所选窗口", #selector(choseWindow)),
            (["viewfinder", "rectangle.dashed"], "录制所选区域", #selector(choseRegion)),
        ]
        let buttonWidth: CGFloat = 32
        let buttonHeight: CGFloat = 28
        var x: CGFloat = 38
        for (symbols, tip, action) in items {
            let button = ToolbarIconButton(symbolNames: symbols, tooltip: tip, isSecondary: false)
            button.frame = NSRect(x: x, y: (height - buttonHeight) / 2, width: buttonWidth, height: buttonHeight)
            button.target = self
            button.action = action
            button.onHoverChange = { [weak self, weak button] inside in
                guard let self, let button else { return }
                self.handleHover(inside: inside, button: button, text: tip)
            }
            glass.addSubview(button)
            x += buttonWidth + 3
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

    private func handleHover(inside: Bool, button: NSView, text: String) {
        if !inside {
            guard hoveredButton === button else { return }
            hoveredButton = nil
            tipPanel?.hideTip()
            return
        }
        guard let panel else { return }
        hoveredButton = button
        let rectInWindow = button.convert(button.bounds, to: nil)
        let screenRect = panel.convertToScreen(rectInWindow)
        if tipPanel == nil {
            tipPanel = HoverTipPanel()
        }
        tipPanel?.showTip(text, above: screenRect, barTopY: panel.frame.maxY)
    }

    private func finish(_ choice: Choice?) {
        let callback = completion
        completion = nil
        hoveredButton = nil
        for observer in observers {
            NSEvent.removeMonitor(observer)
        }
        observers.removeAll()
        tipPanel?.hideTip()
        tipPanel?.close()
        tipPanel = nil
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

@MainActor
private final class HoverTipPanel: NSPanel {
    private let glass = NSVisualEffectView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false

        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 7
        glass.layer?.masksToBounds = true
        glass.layer?.borderWidth = 0.5
        glass.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor

        label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .labelColor
        glass.addSubview(label)
        contentView = glass
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func showTip(_ text: String, above buttonScreenRect: NSRect, barTopY: CGFloat) {
        label.stringValue = text
        label.sizeToFit()
        let width = ceil(label.frame.width) + 16
        let height: CGFloat = 24
        label.frame = NSRect(x: 8, y: (height - label.frame.height) / 2, width: ceil(label.frame.width), height: ceil(label.frame.height))
        glass.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: buttonScreenRect.midX, y: buttonScreenRect.midY)) }
            ?? NSScreen.main
        var x = (buttonScreenRect.midX - width / 2).rounded()
        var y = (barTopY + 6).rounded()
        if let visible = screen?.visibleFrame {
            x = min(max(visible.minX + 8, x), visible.maxX - width - 8)
            y = min(max(visible.minY + 8, y), visible.maxY - height - 8)
        }
        setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        orderFrontRegardless()
    }

    func hideTip() {
        orderOut(nil)
    }
}

private final class ToolbarPassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class ToolbarIconButton: NSButton {
    var onHoverChange: ((Bool) -> Void)?

    private let symbolNames: [String]
    private let tooltipText: String
    private let isSecondary: Bool
    private let iconView = ToolbarPassthroughImageView()
    private var hovering = false
    private var hoverArea: NSTrackingArea?

    init(symbolNames: [String], tooltip: String, isSecondary: Bool) {
        self.symbolNames = symbolNames
        self.tooltipText = tooltip
        self.isSecondary = isSecondary
        super.init(frame: .zero)
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)

        iconView.imageAlignment = .alignCenter
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -4),
            iconView.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, constant: -4),
        ])
        refreshIcon()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshIcon()
    }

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
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
        onHoverChange?(false)
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
    }

    private func refreshIcon() {
        let tint: NSColor = isSecondary ? .secondaryLabelColor : .labelColor
        let pointSize: CGFloat = isSecondary ? 13 : 15
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        var resolved: NSImage?
        for name in symbolNames {
            if let base = NSImage(systemSymbolName: name, accessibilityDescription: tooltipText) {
                let configured = base.withSymbolConfiguration(configuration) ?? base
                configured.isTemplate = true
                resolved = configured
                break
            }
        }
        iconView.image = resolved ?? fallbackVectorImage()
        iconView.contentTintColor = tint
    }

    private func fallbackVectorImage() -> NSImage {
        let size = NSSize(width: 18, height: 14)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            let primary = self.symbolNames.first ?? ""
            if primary.contains("xmark") {
                let path = NSBezierPath()
                path.lineWidth = 1.6
                path.move(to: NSPoint(x: 5, y: 3))
                path.line(to: NSPoint(x: 13, y: 11))
                path.move(to: NSPoint(x: 13, y: 3))
                path.line(to: NSPoint(x: 5, y: 11))
                path.stroke()
            } else if primary == "display" {
                let screenRect = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 3.5, width: 15, height: 9.5), xRadius: 2, yRadius: 2)
                screenRect.lineWidth = 1.5
                screenRect.stroke()
                let stand = NSBezierPath()
                stand.lineWidth = 1.5
                stand.move(to: NSPoint(x: 9, y: 3.5))
                stand.line(to: NSPoint(x: 9, y: 1.2))
                stand.move(to: NSPoint(x: 6, y: 1.2))
                stand.line(to: NSPoint(x: 12, y: 1.2))
                stand.stroke()
            } else {
                let rect = NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: 14, height: 10), xRadius: 2, yRadius: 2)
                rect.lineWidth = 1.5
                rect.stroke()
            }
            return true
        }
        img.isTemplate = true
        return img
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovering || isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
    }
}
