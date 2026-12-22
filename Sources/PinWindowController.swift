import AppKit
import QuartzCore

@MainActor
final class PinManager {
    static let shared = PinManager()

    private(set) var pins: [PinWindowController] = []
    weak var active: PinWindowController?
    private(set) var allHidden = false
    private var magnifyMonitors: [Any] = []
    private var cursorWatch: Timer?
    private var gestureFocusApp: NSRunningApplication?
    private var holdingGestureFocus = false
    private var lastMagnifyAt = Date.distantPast
    private var lastMagnifyFactor: CGFloat = 0

    private init() {
        installMagnifyMonitors()
    }

    func pin(_ item: CaptureHub.Item, automatic: Bool) {
        if allHidden {
            allHidden = false
            for existing in pins {
                existing.setGloballyHidden(false)
            }
        }
        if automatic,
           let last = pins.last,
           last.wasAutomatic,
           last.fingerprint == item.fingerprint,
           ProcessInfo.processInfo.systemUptime - last.createdAt < 2 {
            return
        }

        let controller = PinWindowController(item: item, automatic: automatic)
        controller.onClosed = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.pins.removeAll { $0 === controller }
            if self.active === controller {
                self.active = self.pins.last
            }
        }
        controller.onBecameActive = { [weak self, weak controller] in
            self?.active = controller
        }
        pins.append(controller)
        active = controller
        controller.show()
    }

    func adjustOpacity(by delta: CGFloat) {
        guard let pin = active ?? pins.last else {
            HUD.shared.show("还没有贴图")
            return
        }
        pin.setOpacity(pin.opacity + delta, source: nil)
        pin.toast("透明度 \(Int((pin.opacity * 100).rounded()))%")
    }

    func togglePassThrough() {
        guard let pin = active ?? pins.last else {
            HUD.shared.show("还没有贴图")
            return
        }
        pin.togglePassThrough()
    }

    func toggleHidden() {
        guard !pins.isEmpty else {
            HUD.shared.show("还没有贴图")
            return
        }
        allHidden.toggle()
        for pin in pins {
            pin.setGloballyHidden(allHidden)
        }
        if allHidden {
            let key = HotkeyCenter.shared.symbol(for: .toggleHidden)
            HUD.shared.show(key == "未设置" ? "贴图已隐藏，可从菜单再次显示" : "贴图已隐藏，按 \(key) 再显示")
        } else {
            HUD.shared.show("贴图已显示")
        }
    }

    /// 捏合只发给当前应用的关键窗口。光标在贴图上时临时把贴图变成关键窗口，离开后把原来的应用激活回来。
    private func installMagnifyMonitors() {
        let global = NSEvent.addGlobalMonitorForEvents(matching: .magnify) { event in
            let factor = 1 + event.magnification
            let point = NSEvent.mouseLocation
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    PinManager.shared.applyMagnify(at: point, factor: factor)
                }
            }
        }
        if let global { magnifyMonitors.append(global) }
        let local = NSEvent.addLocalMonitorForEvents(matching: .magnify) { event in
            let factor = 1 + event.magnification
            let point = NSEvent.mouseLocation
            let consumed = MainActor.assumeIsolated {
                PinManager.shared.applyMagnify(at: point, factor: factor)
            }
            return consumed ? nil : event
        }
        if let local { magnifyMonitors.append(local) }
        let keys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            let forwardPID = MainActor.assumeIsolated { () -> pid_t? in
                PinManager.shared.keyForwardTarget(for: event)
            }
            if let forwardPID, let cgEvent = event.cgEvent {
                cgEvent.postToPid(forwardPID)
                return nil
            }
            return event
        }
        if let keys { magnifyMonitors.append(keys) }
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                PinManager.shared.trackCursorForGesture()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorWatch = timer
    }

    fileprivate func trackCursorForGesture() {
        if let key = NSApp.keyWindow, !(key is KeyPanel) {
            // 速记、设置这类普通窗口正在用键盘时，不抢焦点，也不把按键转给别的应用。
            holdingGestureFocus = false
            gestureFocusApp = nil
            return
        }
        guard !pins.isEmpty else {
            releaseGestureFocus()
            return
        }
        let point = NSEvent.mouseLocation
        guard let pin = pins.first(where: { $0.containsCursor(point) }) else {
            if NSEvent.pressedMouseButtons == 0 {
                releaseGestureFocus()
            }
            return
        }
        acquireGestureFocus(for: pin)
    }

    private func acquireGestureFocus(for pin: PinWindowController) {
        let ours = NSRunningApplication.current.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        if !holdingGestureFocus {
            if let front, front.processIdentifier != ours {
                gestureFocusApp = front
            }
            holdingGestureFocus = true
        } else if let front, front.processIdentifier != ours, front.processIdentifier != gestureFocusApp?.processIdentifier {
            holdingGestureFocus = false
            gestureFocusApp = nil
            return
        }
        if !NSApp.isActive {
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        if pin.containsImage(NSEvent.mouseLocation) {
            pin.makeKeyForGesture()
        }
    }

    private func releaseGestureFocus() {
        guard holdingGestureFocus else { return }
        holdingGestureFocus = false
        let app = gestureFocusApp
        gestureFocusApp = nil
        guard NSApp.isActive, let app, !app.isTerminated else { return }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    fileprivate func keyForwardTarget(for event: NSEvent) -> pid_t? {
        guard holdingGestureFocus, let app = gestureFocusApp, !app.isTerminated else { return nil }
        if let key = NSApp.keyWindow, !(key is KeyPanel) { return nil }
        if event.type == .keyDown, event.keyCode == 53 { return nil }
        if (123...126).contains(event.keyCode) { return nil }
        if pins.contains(where: \.textMode) { return nil }
        return app.processIdentifier
    }

    @discardableResult
    func applyMagnify(at point: NSPoint, factor: CGFloat) -> Bool {
        guard factor.isFinite, abs(factor - 1) > 0.0001 else { return false }
        if let key = NSApp.keyWindow, key.isVisible, !(key is KeyPanel) { return false }
        guard let pin = pinAcceptingPinch(at: point) else { return false }
        let now = Date()
        if abs(factor - lastMagnifyFactor) < 0.00001, now.timeIntervalSince(lastMagnifyAt) < 0.012 {
            return true
        }
        lastMagnifyAt = now
        lastMagnifyFactor = factor
        pin.zoom(by: factor, anchorScreen: point)
        return true
    }

    private func pinAcceptingPinch(at point: NSPoint) -> PinWindowController? {
        for window in NSApp.orderedWindows {
            if let pin = pins.first(where: { $0.containsPinchPoint(point, in: window) }) {
                return pin
            }
        }
        return nil
    }

    func closeAll() {
        let snapshot = pins
        for pin in snapshot {
            pin.closePin()
        }
    }
}

@MainActor
final class PinWindowController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    let fingerprint: String
    let wasAutomatic: Bool
    /// 开机以来的秒数，不受改系统时间影响。
    let createdAt = ProcessInfo.processInfo.systemUptime

    var onClosed: (() -> Void)?
    var onBecameActive: (() -> Void)?

    private(set) var opacity: CGFloat
    private(set) var zoom: CGFloat = 1
    private(set) var textMode = false
    private(set) var passThrough = false

    private var cgImage: CGImage
    private let panel: KeyPanel
    private let toolbarPanel: KeyPanel
    private let passPanel: KeyPanel
    private let textPanel: KeyPanel
    private let canvas: CanvasView
    private let imageView: ImageLayerView
    private let toolbarSlider: OpacitySlider
    private let passSlider: OpacitySlider
    private let percentLabel: NSTextField
    private let passPercentLabel: NSTextField
    private let textButton: NSButton
    private let passButton: NSButton
    private let passExitButton: NSButton
    private let textView: NSTextView
    private let statusLabel: NSTextField
    private let copyAllButton: NSButton
    private let spinner: NSProgressIndicator
    private let toastWrap: NSView
    private let toastLabel: NSTextField
    private var hotkeyObserver: NSObjectProtocol?

    private var lines: [OCRLine] = []
    private var fullText = ""
    private var selectedIDs = Set<UUID>()
    private var hoverID: UUID?
    private var rubberBand: NSRect?
    private var ocrReady = false
    private var ocrRunning = false
    private var ocrGeneration = 0
    private var pendingOCR: [() -> Void] = []

    private var toolbarVisible = false
    private var toolbarShownAt = Date.distantPast
    private var toolbarHold: TimeInterval = 0
    private var toolbarInteracting = false
    private var hideWork: DispatchWorkItem?
    private var globallyHidden = false
    private var closed = false
    private var toastToken = 0
    private var moveAnchorMouse = NSPoint.zero
    private var moveAnchorOrigin = NSPoint.zero

    init(item: CaptureHub.Item, automatic: Bool) {
        fingerprint = item.fingerprint
        wasAutomatic = automatic
        cgImage = item.cgImage
        opacity = Self.storedOpacity()

        panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        toolbarPanel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        passPanel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        textPanel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 460),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        canvas = CanvasView(frame: .zero)
        imageView = ImageLayerView(frame: .zero)
        toolbarSlider = OpacitySlider()
        passSlider = OpacitySlider()
        percentLabel = NSTextField(labelWithString: "100%")
        passPercentLabel = NSTextField(labelWithString: "100%")
        textButton = NSButton()
        passButton = NSButton()
        passExitButton = NSButton()
        textView = NSTextView()
        statusLabel = NSTextField(wrappingLabelWithString: "点「文字」后，可以点选图中的文字并复制。")
        copyAllButton = NSButton()
        spinner = NSProgressIndicator()
        toastWrap = NSView()
        toastLabel = NSTextField(labelWithString: "")

        super.init()

        configureFloating(panel, shadow: true)
        panel.becomesKeyOnlyIfNeeded = false
        panel.title = "贴图"
        panel.onCommandW = { [weak self] in self?.closePin() }
        panel.onCommandC = { [weak self] in self?.copyShortcut() }
        panel.onMove = { [weak self] in self?.layoutAttached() }
        panel.delegate = self

        imageView.wantsLayer = true
        imageView.cgImage = cgImage
        imageView.owner = self
        canvas.owner = self
        buildImageContent()
        buildToolbar()
        buildPassPanel()
        buildTextPanel()
        setOpacity(opacity, source: nil)
        panel.hasShadow = opacity > 0.92
        let dismiss: () -> Void = { [weak self] in self?.closePin() }
        panel.onEscape = dismiss
        toolbarPanel.onEscape = dismiss
        passPanel.onEscape = dismiss
        textPanel.onEscape = dismiss
        refreshShortcutHints()
        hotkeyObserver = NotificationCenter.default.addObserver(
            forName: .pinHotkeysChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshShortcutHints() }
        }
    }

    func containsImage(_ point: NSPoint) -> Bool {
        guard !closed, !globallyHidden, panel.isVisible else { return false }
        return panel.frame.contains(point)
    }

    func containsCursor(_ point: NSPoint) -> Bool {
        guard !closed, !globallyHidden else { return false }
        if panel.isVisible, panel.frame.contains(point) { return true }
        if toolbarPanel.isVisible, toolbarPanel.frame.contains(point) { return true }
        if passPanel.isVisible, passPanel.frame.contains(point) { return true }
        if textPanel.isVisible, textPanel.frame.contains(point) { return true }
        return false
    }

    func makeKeyForGesture() {
        guard !closed, !textMode, !panel.isKeyWindow else { return }
        panel.makeKey()
        panel.makeFirstResponder(canvas)
    }

    func containsPinchPoint(_ point: NSPoint, in window: NSWindow) -> Bool {
        guard window === panel else { return false }
        return containsImage(point)
    }

    func show() {
        guard !closed else { return }
        positionInitially()
        panel.layoutIfNeeded()
        imageView.needsDisplay = true
        imageView.displayIfNeeded()
        panel.orderFrontRegardless()
        showToolbar(hold: 2.6)
        onBecameActive?()
    }

    func closePin() {
        guard !closed else { return }
        closed = true
        if let hotkeyObserver {
            NotificationCenter.default.removeObserver(hotkeyObserver)
            self.hotkeyObserver = nil
        }
        hideWork?.cancel()
        pendingOCR.removeAll()
        panel.delegate = nil
        textPanel.delegate = nil
        panel.orderOut(nil)
        toolbarPanel.orderOut(nil)
        passPanel.orderOut(nil)
        textPanel.orderOut(nil)
        let callback = onClosed
        onClosed = nil
        onBecameActive = nil
        callback?()
    }

    func setGloballyHidden(_ hidden: Bool) {
        guard !closed else { return }
        globallyHidden = hidden
        if hidden {
            panel.orderOut(nil)
            toolbarPanel.orderOut(nil)
            passPanel.orderOut(nil)
            textPanel.orderOut(nil)
            return
        }
        panel.orderFrontRegardless()
        if passThrough {
            passPanel.orderFrontRegardless()
        } else {
            showToolbar(hold: 1.2)
        }
        if textMode {
            textPanel.orderFrontRegardless()
        }
        layoutAttached()
    }

    func togglePassThrough() {
        setPassThrough(!passThrough)
    }

    func toast(_ text: String) {
        guard !closed else { return }
        toastLabel.stringValue = text
        toastWrap.isHidden = false
        toastWrap.alphaValue = 1
        toastToken += 1
        let token = toastToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { [weak self] in
            guard let self, token == self.toastToken, !self.closed else { return }
            self.toastWrap.isHidden = true
        }
    }

    // MARK: - Opacity / zoom

    func setOpacity(_ value: CGFloat, source: NSSlider?) {
        opacity = min(1, max(0.12, value))
        UserDefaults.standard.set(Double(opacity), forKey: Self.opacityDefaultsKey)
        if source !== toolbarSlider {
            toolbarSlider.doubleValue = Double(opacity)
        }
        if source !== passSlider {
            passSlider.doubleValue = Double(opacity)
        }
        let text = "\(Int((opacity * 100).rounded()))%"
        percentLabel.stringValue = text
        passPercentLabel.stringValue = text
        imageView.needsDisplay = true
        panel.hasShadow = opacity > 0.92 && !passThrough && !globallyHidden
    }

    func zoom(by factor: CGFloat, anchorScreen: NSPoint) {
        let old = panel.frame
        guard old.width > 1, old.height > 1 else { return }
        let newZoom = clampZoom(zoom * factor)
        let newSize = sizeForZoom(newZoom)
        let scaleX = newSize.width / old.width
        let scaleY = newSize.height / old.height
        zoom = newZoom
        let origin = NSPoint(
            x: anchorScreen.x - (anchorScreen.x - old.minX) * scaleX,
            y: anchorScreen.y - (anchorScreen.y - old.minY) * scaleY
        )
        panel.setFrame(NSRect(origin: origin, size: newSize), display: true)
    }

    func toggleActualAndFit() {
        if abs(zoom - 1) < 0.04 {
            setZoom(fitZoom())
            toast("已适应屏幕")
        } else {
            setZoom(1)
            toast("已回到实际像素")
        }
    }

    func beginMove() {
        moveAnchorMouse = NSEvent.mouseLocation
        moveAnchorOrigin = panel.frame.origin
        onBecameActive?()
    }

    func continueMove() {
        let mouse = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(
            x: moveAnchorOrigin.x + mouse.x - moveAnchorMouse.x,
            y: moveAnchorOrigin.y + mouse.y - moveAnchorMouse.y
        ))
    }

    func resize(width: CGFloat, fixedTopLeft: NSPoint) {
        let native = sizeForZoom(1)
        guard native.width > 1 else { return }
        zoom = clampZoom(width / native.width)
        let size = sizeForZoom(zoom)
        panel.setFrame(NSRect(
            x: fixedTopLeft.x,
            y: fixedTopLeft.y - size.height,
            width: size.width,
            height: size.height
        ), display: true)
    }

    func nudge(dx: CGFloat, dy: CGFloat) {
        var origin = panel.frame.origin
        origin.x += dx
        origin.y += dy
        panel.setFrameOrigin(origin)
    }

    func keyDown(_ event: NSEvent) {
        let scale = (panel.screen ?? ScreenLocator.underMouse())?.backingScaleFactor ?? 2
        let step = (event.modifierFlags.contains(.shift) ? 10 : 1) / scale
        switch event.keyCode {
        case 123: nudge(dx: -step, dy: 0)
        case 124: nudge(dx: step, dy: 0)
        case 125: nudge(dx: 0, dy: -step)
        case 126: nudge(dx: 0, dy: step)
        case 53: escapePressed()
        default:
            handleCharacter(event)
        }
    }

    // MARK: - Text

    func copyShortcut() {
        if textMode, !selectedIDs.isEmpty {
            let text = lines.filter { selectedIDs.contains($0.id) }.map(\.text).joined(separator: "\n")
            copyText(text)
            return
        }
        copyAllText()
    }

    func popMenu(for view: NSView, event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(item("复制图片", action: #selector(copyImageAction)))
        menu.addItem(item("记到速记", action: #selector(sendToNoteAction)))
        menu.addItem(item("复制全部文字", action: #selector(copyAllAction)))
        menu.addItem(item(textMode ? "关闭文字识别" : "识别文字", action: #selector(toggleTextAction)))
        menu.addItem(.separator())
        menu.addItem(item("实际像素 1:1", action: #selector(actualSizeAction)))
        menu.addItem(item("适应屏幕", action: #selector(fitAction)))
        menu.addItem(.separator())
        for value in [1.0, 0.75, 0.5, 0.3] {
            let entry = item("透明度 \(Int(value * 100))%", action: #selector(opacityPresetAction(_:)))
            entry.tag = Int(value * 100)
            entry.state = abs(opacity - value) < 0.03 ? .on : .off
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let pass = item(passThrough ? "退出鼠标穿透" : "鼠标穿透", action: #selector(togglePassAction))
        pass.state = passThrough ? .on : .off
        menu.addItem(pass)
        menu.addItem(item("关闭这张贴图", action: #selector(closeAction)))
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    func notePointer(at point: NSPoint, inside: Bool) {
        guard !closed, !passThrough else { return }
        if !textMode {
            if inside && point.y < 46 {
                showToolbar(hold: 0)
            } else if toolbarVisible {
                kickToolbarAutohide()
            }
        }
        let nextHover: UUID? = (inside && textMode) ? canvas.lineID(at: point) : nil
        if nextHover != hoverID {
            hoverID = nextHover
            canvas.needsDisplay = true
        }
    }

    func lineID(at point: NSPoint) -> UUID? {
        canvas.lineID(at: point)
    }

    func previewSelection(from start: NSPoint, to end: NSPoint) {
        let band = NSRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        rubberBand = band
        selectedIDs = Set(lines.filter { canvas.rect(for: $0.box).intersects(band) }.map(\.id))
        canvas.needsDisplay = true
    }

    func finishSelection(from start: NSPoint, to end: NSPoint) {
        rubberBand = nil
        let distance = hypot(end.x - start.x, end.y - start.y)
        if distance < 4 {
            if let id = canvas.lineID(at: end), let line = lines.first(where: { $0.id == id }) {
                selectedIDs = [id]
                if line.range.location != NSNotFound {
                    textView.setSelectedRange(line.range)
                    textView.scrollRangeToVisible(line.range)
                }
                canvas.needsDisplay = true
                copyText(line.text)
            } else {
                selectedIDs.removeAll()
                canvas.needsDisplay = true
            }
            return
        }
        let hits = lines.filter { selectedIDs.contains($0.id) }
        canvas.needsDisplay = true
        guard !hits.isEmpty else { return }
        if let first = hits.first, let last = hits.last, first.range.location != NSNotFound {
            let range = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
            textView.setSelectedRange(range)
            textView.scrollRangeToVisible(range)
        }
        copyText(hits.map(\.text).joined(separator: "\n"))
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard textMode, let view = notification.object as? NSTextView else { return }
        let selection = view.selectedRange()
        guard selection.length > 0 else { return }
        selectedIDs = Set(lines.compactMap { line in
            NSIntersectionRange(line.range, selection).length > 0 ? line.id : nil
        })
        canvas.needsDisplay = true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === textPanel {
            setTextMode(false)
            return false
        }
        return true
    }

    fileprivate func drawingState() -> CanvasDrawing {
        CanvasDrawing(
            textMode: textMode,
            lines: lines,
            selectedIDs: selectedIDs,
            hoverID: hoverID,
            rubberBand: rubberBand
        )
    }

    // MARK: - Build

    private func buildImageContent() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = root

        imageView.translatesAutoresizingMaskIntoConstraints = false
        canvas.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(imageView)
        root.addSubview(canvas)

        toastWrap.wantsLayer = true
        toastWrap.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        toastWrap.layer?.cornerRadius = 8
        toastWrap.translatesAutoresizingMaskIntoConstraints = false
        toastWrap.isHidden = true
        toastLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastLabel.lineBreakMode = .byTruncatingTail
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastWrap.addSubview(toastLabel)
        root.addSubview(toastWrap)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: root.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: root.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            toastWrap.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            toastWrap.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            toastWrap.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -16),
            toastLabel.leadingAnchor.constraint(equalTo: toastWrap.leadingAnchor, constant: 10),
            toastLabel.trailingAnchor.constraint(equalTo: toastWrap.trailingAnchor, constant: -10),
            toastLabel.topAnchor.constraint(equalTo: toastWrap.topAnchor, constant: 5),
            toastLabel.bottomAnchor.constraint(equalTo: toastWrap.bottomAnchor, constant: -5),
        ])
        canvas.registerForDraggedTypes([
            .fileURL, .png, .tiff, NSPasteboard.PasteboardType("public.jpeg"),
        ])
    }

    private func buildToolbar() {
        configureFloating(toolbarPanel, shadow: true)
        let grip = GripView()
        grip.owner = self
        configureSlider(toolbarSlider)
        toolbarSlider.onTracking = { [weak self] tracking in
            self?.toolbarInteracting = tracking
            if !tracking { self?.kickToolbarAutohide() }
        }
        stylePercent(percentLabel)
        configureIconButton(passButton, title: "穿透", symbol: "cursorarrow.rays", action: #selector(togglePassAction))
        passButton.toolTip = "鼠标穿透。开启后可以直接操作下面的窗口。"
        configureIconButton(textButton, title: "文字", symbol: "text.viewfinder", action: #selector(toggleTextAction))
        textButton.toolTip = "识别图中文字。点一行就复制一行，也可以在旁边自由选择。"
        let actual = NSButton()
        configureIconButton(actual, title: "1:1", symbol: "square.dashed", action: #selector(actualSizeAction))
        actual.toolTip = "按屏幕的实际像素显示"
        let fit = NSButton()
        configureIconButton(fit, title: "适应", symbol: "arrow.up.left.and.arrow.down.right", action: #selector(fitAction))
        let note = NSButton()
        configureIconButton(note, title: "速记", symbol: "square.and.pencil", action: #selector(sendToNoteAction))
        note.toolTip = "把这张图记到速记里"
        let close = NSButton()
        configureIconButton(close, title: "", symbol: "xmark", action: #selector(closeAction))
        close.imagePosition = .imageOnly
        close.toolTip = "关闭这张贴图"
        installBar(toolbarPanel, views: [grip, toolbarSlider, percentLabel, passButton, textButton, actual, fit, note, close])
    }

    private func buildPassPanel() {
        configureFloating(passPanel, shadow: true)
        let grip = GripView()
        grip.owner = self
        let label = DragLabel(frame: .zero)
        label.owner = self
        label.stringValue = "拖动移动"
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        configureSlider(passSlider)
        stylePercent(passPercentLabel)
        configureIconButton(passExitButton, title: "退出穿透", symbol: "xmark.circle", action: #selector(togglePassAction))
        installBar(passPanel, views: [grip, label, passSlider, passPercentLabel, passExitButton])
    }

    private func buildTextPanel() {
        configureFloating(textPanel, shadow: true)
        textPanel.title = "图中文字"
        textPanel.isOpaque = true
        textPanel.backgroundColor = .windowBackgroundColor
        textPanel.isMovable = false
        textPanel.delegate = self
        textPanel.onCommandW = { [weak self] in self?.setTextMode(false) }

        let root = NSView()
        textPanel.contentView = root

        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        configureTextView()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        configureIconButton(copyAllButton, title: "复制全部", symbol: "doc.on.doc", action: #selector(copyAllAction))
        copyAllButton.isEnabled = false
        let rerun = NSButton()
        configureIconButton(rerun, title: "重新识别", symbol: "arrow.clockwise", action: #selector(rerunOCRAction))
        let buttons = NSStackView(views: [copyAllButton, rerun])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(statusLabel)
        root.addSubview(spinner)
        root.addSubview(scroll)
        root.addSubview(buttons)
        NSLayoutConstraint.activate([
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            statusLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: spinner.leadingAnchor, constant: -8),
            spinner.centerYAnchor.constraint(equalTo: statusLabel.centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -8),
            buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
        ])
    }

    private func configureTextView() {
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.allowsUndo = true
        textView.delegate = self
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.string = ""
    }

    private func installBar(_ panel: NSPanel, views: [NSView]) {
        let root = NSView()
        root.appearance = NSAppearance(named: .darkAqua)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.86).cgColor
        root.layer?.cornerRadius = 10
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        panel.contentView = root

        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        for view in views {
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        root.layoutSubtreeIfNeeded()
        let width = max(280, stack.fittingSize.width + 20)
        panel.setContentSize(NSSize(width: width, height: 40))
    }

    private func configureSlider(_ slider: OpacitySlider) {
        slider.minValue = 0.12
        slider.maxValue = 1
        slider.isContinuous = true
        slider.controlSize = .small
        slider.doubleValue = Double(opacity)
        slider.toolTip = "透明度"
        slider.widthAnchor.constraint(equalToConstant: 108).isActive = true
        slider.target = self
        slider.action = #selector(sliderChanged(_:))
    }

    private func stylePercent(_ label: NSTextField) {
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 42).isActive = true
    }

    private func configureIconButton(_ button: NSButton, title: String, symbol: String, action: Selector) {
        button.title = title
        button.bezelStyle = .inline
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        button.target = self
        button.action = action
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title.isEmpty ? "关闭" : title) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            button.image = image.withSymbolConfiguration(config)
            button.image?.isTemplate = true
        }
        button.setContentHuggingPriority(.required, for: .horizontal)
    }

    private func configureFloating(_ panel: NSPanel, shadow: Bool) {
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.hasShadow = shadow
        panel.isMovable = false
        if panel.styleMask.contains(.borderless) {
            panel.isOpaque = false
            panel.backgroundColor = .clear
        }
    }

    // MARK: - Layout

    private func layoutAttached() {
        guard !closed, !globallyHidden else { return }
        if toolbarVisible { place(toolbarPanel) }
        if passThrough { place(passPanel) }
        if textMode { placeText() }
    }

    private func place(_ bar: NSPanel) {
        let frame = panel.frame
        let size = bar.frame.size
        guard size.width > 1, let visible = (panel.screen ?? ScreenLocator.underMouse())?.visibleFrame else { return }
        var x = frame.midX - size.width / 2
        var y = frame.maxY + 8
        if y + size.height > visible.maxY - 2 {
            y = frame.minY - size.height - 8
        }
        x = min(max(x, visible.minX + 4), max(visible.minX + 4, visible.maxX - size.width - 4))
        y = min(max(y, visible.minY + 4), max(visible.minY + 4, visible.maxY - size.height - 4))
        bar.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func placeText() {
        let frame = panel.frame
        guard let visible = (panel.screen ?? ScreenLocator.underMouse())?.visibleFrame else { return }
        let width: CGFloat = 320
        let height = max(280, min(max(frame.height, 320), visible.height - 20))
        var x = frame.maxX + 8
        if x + width > visible.maxX - 4 {
            x = frame.minX - width - 8
        }
        x = min(max(x, visible.minX + 4), max(visible.minX + 4, visible.maxX - width - 4))
        var y = frame.maxY - height
        y = min(max(y, visible.minY + 4), max(visible.minY + 4, visible.maxY - height - 4))
        textPanel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func positionInitially() {
        zoom = fitZoom()
        let size = sizeForZoom(zoom)
        let mouse = NSEvent.mouseLocation
        var origin = NSPoint(x: mouse.x - size.width / 2, y: mouse.y - size.height / 2)
        if let visible = ScreenLocator.underMouse()?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX + 8), max(visible.minX + 8, visible.maxX - size.width - 8))
            origin.y = min(max(origin.y, visible.minY + 8), max(visible.minY + 8, visible.maxY - size.height - 8))
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func sizeForZoom(_ value: CGFloat) -> NSSize {
        let scale = (panel.screen ?? ScreenLocator.underMouse())?.backingScaleFactor ?? 2
        return NSSize(
            width: CGFloat(cgImage.width) / scale * value,
            height: CGFloat(cgImage.height) / scale * value
        )
    }

    private func clampZoom(_ proposed: CGFloat) -> CGFloat {
        var value = min(max(proposed, 0.05), 8)
        let native = sizeForZoom(1)
        let shortest = max(1, min(native.width, native.height))
        if shortest * value < 80 {
            value = min(8, max(value, 80 / shortest))
        }
        return value
    }

    private func fitZoom() -> CGFloat {
        guard let visible = (ScreenLocator.underMouse() ?? panel.screen)?.visibleFrame else { return 1 }
        let native = sizeForZoom(1)
        guard native.width > 1, native.height > 1 else { return 1 }
        let fitted = min(1, (visible.width * 0.64) / native.width, (visible.height * 0.76) / native.height)
        return clampZoom(fitted)
    }

    private func setZoom(_ value: CGFloat) {
        let old = panel.frame
        zoom = clampZoom(value)
        let size = sizeForZoom(zoom)
        panel.setFrame(NSRect(
            x: old.midX - size.width / 2,
            y: old.midY - size.height / 2,
            width: size.width,
            height: size.height
        ), display: true)
    }

    // MARK: - Toolbar visibility

    private func showToolbar(hold: TimeInterval) {
        guard !closed, !passThrough, !globallyHidden else { return }
        if hold > 0 {
            toolbarShownAt = Date()
            toolbarHold = hold
        }
        let wasVisible = toolbarVisible
        toolbarVisible = true
        toolbarPanel.orderFrontRegardless()
        layoutAttached()
        if !wasVisible {
            kickToolbarAutohide()
        }
    }

    private func kickToolbarAutohide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            if self.passThrough || self.globallyHidden {
                self.toolbarVisible = false
                self.toolbarPanel.orderOut(nil)
                return
            }
            let holding = self.toolbarHold > 0 && Date().timeIntervalSince(self.toolbarShownAt) < self.toolbarHold
            if self.textMode || self.toolbarInteracting || holding || self.pointerOverToolbar() || self.pointerInTopBand() {
                self.kickToolbarAutohide()
                return
            }
            self.toolbarVisible = false
            self.toolbarPanel.orderOut(nil)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func pointerOverToolbar() -> Bool {
        guard toolbarPanel.isVisible else { return false }
        return toolbarPanel.frame.insetBy(dx: -28, dy: -24).contains(NSEvent.mouseLocation)
    }

    private func pointerInTopBand() -> Bool {
        let frame = panel.frame
        let band = NSRect(x: frame.minX, y: frame.maxY - 42, width: frame.width, height: 52)
        return band.contains(NSEvent.mouseLocation)
    }

    // MARK: - Actions

    @objc private func sliderChanged(_ sender: NSSlider) {
        setOpacity(CGFloat(sender.doubleValue), source: sender)
    }

    @objc private func togglePassAction() {
        togglePassThrough()
    }

    @objc private func toggleTextAction() {
        setTextMode(!textMode)
    }

    @objc private func actualSizeAction() {
        setZoom(1)
        toast("已回到实际像素")
    }

    @objc private func fitAction() {
        setZoom(fitZoom())
        toast("已适应屏幕")
    }

    @objc private func closeAction() {
        closePin()
    }

    @objc private func copyImageAction() {
        copyImage()
    }

    @objc private func copyAllAction() {
        copyAllText()
    }

    @objc private func sendToNoteAction() {
        let text = ocrReady ? fullText.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        NoteCenter.shared.collect(image: ImageDecoding.stableImage(cgImage: cgImage), ocr: text.isEmpty ? nil : text, announce: false)
        toast("已记到速记")
    }

    @objc private func rerunOCRAction() {
        rerunOCR()
    }

    @objc private func opacityPresetAction(_ sender: NSMenuItem) {
        setOpacity(CGFloat(sender.tag) / 100, source: nil)
        toast("透明度 \(sender.tag)%")
    }

    private func item(_ title: String, action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    private func setPassThrough(_ on: Bool) {
        guard !closed, passThrough != on else { return }
        passThrough = on
        panel.ignoresMouseEvents = on
        if on {
            hideWork?.cancel()
            toolbarVisible = false
            toolbarPanel.orderOut(nil)
            passPanel.orderFrontRegardless()
            panel.hasShadow = false
            toast("穿透已开启，可直接操作下面的窗口")
        } else {
            passPanel.orderOut(nil)
            panel.hasShadow = opacity > 0.92
            showToolbar(hold: 1.5)
            toast("已退出穿透")
        }
        layoutAttached()
        syncButtons()
        canvas.needsDisplay = true
    }

    private func setTextMode(_ on: Bool) {
        guard !closed, textMode != on else { return }
        textMode = on
        if on {
            textPanel.orderFrontRegardless()
            layoutAttached()
            showToolbar(hold: 0)
            kickToolbarAutohide()
            statusLabel.stringValue = ocrReady ? statusLabel.stringValue : "正在识别图中的文字…"
            ensureOCR {}
            textPanel.makeKey()
            textPanel.makeFirstResponder(textView)
        } else {
            hoverID = nil
            rubberBand = nil
            textPanel.orderOut(nil)
            kickToolbarAutohide()
        }
        syncButtons()
        canvas.needsDisplay = true
    }

    private func syncButtons() {
        textButton.contentTintColor = textMode ? .controlAccentColor : .labelColor
        passButton.contentTintColor = passThrough ? .controlAccentColor : .labelColor
    }

    private func ensureOCR(_ done: @escaping () -> Void) {
        if ocrReady {
            done()
            return
        }
        pendingOCR.append(done)
        if !ocrRunning {
            startOCR()
        }
    }

    private func startOCR() {
        let generation = ocrGeneration
        ocrRunning = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        statusLabel.stringValue = "正在识别图中的文字…"
        let image = cgImage
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let recognized = OCRService.recognize(cgImage: image)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.closed, generation == self.ocrGeneration else { return }
                self.ocrRunning = false
                self.applyLines(recognized)
                let callbacks = self.pendingOCR
                self.pendingOCR.removeAll()
                callbacks.forEach { $0() }
            }
        }
    }

    private func rerunOCR() {
        ocrGeneration += 1
        ocrReady = false
        ocrRunning = false
        pendingOCR.removeAll()
        if !textMode {
            textMode = true
            textPanel.orderFrontRegardless()
            layoutAttached()
            showToolbar(hold: 0)
            syncButtons()
            canvas.needsDisplay = true
        }
        startOCR()
    }

    private func applyLines(_ recognized: [OCRLine]) {
        var built = ""
        var next: [OCRLine] = []
        for (index, var line) in recognized.enumerated() {
            if index > 0 { built += "\n" }
            let start = (built as NSString).length
            built += line.text
            line.range = NSRange(location: start, length: (line.text as NSString).length)
            next.append(line)
        }
        lines = next
        fullText = built
        ocrReady = true
        textView.string = built
        statusLabel.stringValue = next.isEmpty
            ? "没有识别到文字。可以换一张更清晰的图，或放大后再识别。"
            : "识别到 \(next.count) 行。点图中的一行就复制，也可以在这里自由选择。"
        copyAllButton.isEnabled = !next.isEmpty
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        canvas.needsDisplay = true
    }

    private func copyAllText() {
        if !textMode {
            setTextMode(true)
        }
        ensureOCR { [weak self] in
            guard let self else { return }
            let length = (self.fullText as NSString).length
            if length > 0 {
                self.textView.setSelectedRange(NSRange(location: 0, length: length))
            }
            self.copyText(self.fullText)
        }
    }

    private func copyText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            toast("没有可复制的文字")
            NSSound.beep()
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
        toast("已复制")
    }

    private func copyImage() {
        CaptureHub.shared.suppressNextClipboardImage = true
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let image = NSImage(size: NSSize(width: rep.pixelsWide, height: rep.pixelsHigh))
        image.addRepresentation(rep)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        toast("已复制图片")
    }

    private func escapePressed() {
        closePin()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            closePin()
            return true
        }
        return false
    }

    private func refreshShortcutHints() {
        let pass = HotkeyCenter.shared.symbol(for: .passThrough)
        let down = HotkeyCenter.shared.symbol(for: .opacityDown)
        let up = HotkeyCenter.shared.symbol(for: .opacityUp)
        passButton.toolTip = pass == "未设置"
            ? "鼠标穿透。开启后可以直接操作下面的窗口。"
            : "鼠标穿透（\(pass)）。开启后可以直接操作下面的窗口。"
        passExitButton.toolTip = pass == "未设置" ? "退出穿透" : "退出穿透（\(pass)）"
        let opacity = (down == "未设置" || up == "未设置") ? "透明度" : "透明度。也可以按 \(down) 和 \(up)"
        toolbarSlider.toolTip = opacity
        passSlider.toolTip = opacity
    }

    private func handleCharacter(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        let characters = event.charactersIgnoringModifiers ?? ""
        if modifiers == .command, characters.caseInsensitiveCompare("w") == .orderedSame {
            closePin()
            return
        }
        if modifiers == .command, characters.caseInsensitiveCompare("c") == .orderedSame {
            copyShortcut()
            return
        }
        guard modifiers.isEmpty || modifiers == .shift else { return }
        switch characters {
        case "=", "+":
            zoom(by: 1.12, anchorScreen: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        case "-", "_":
            zoom(by: 1 / 1.12, anchorScreen: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
        case "0":
            setZoom(fitZoom())
        case "1":
            setZoom(1)
        case "[":
            setOpacity(opacity - 0.05, source: nil)
            toast("透明度 \(Int((opacity * 100).rounded()))%")
        case "]":
            setOpacity(opacity + 0.05, source: nil)
            toast("透明度 \(Int((opacity * 100).rounded()))%")
        default:
            break
        }
    }

    private static let opacityDefaultsKey = "pinOpacity"

    private static func storedOpacity() -> CGFloat {
        guard UserDefaults.standard.object(forKey: opacityDefaultsKey) != nil else { return 1 }
        return CGFloat(min(1, max(0.12, UserDefaults.standard.double(forKey: opacityDefaultsKey))))
    }
}

private struct CanvasDrawing {
    var textMode: Bool
    var lines: [OCRLine]
    var selectedIDs: Set<UUID>
    var hoverID: UUID?
    var rubberBand: NSRect?
}

private final class KeyPanel: NSPanel {
    var onMove: (() -> Void)?
    var onCommandW: (() -> Void)?
    var onCommandC: (() -> Void)?
    private var notifying = false

    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(frameRect, display: flag)
        notifyMove()
    }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        super.setFrame(frameRect, display: displayFlag, animate: animateFlag)
        notifyMove()
    }

    override func setFrameOrigin(_ point: NSPoint) {
        super.setFrameOrigin(point)
        notifyMove()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command, characters == "w" {
            onCommandW?()
            return true
        }
        if modifiers == .command, characters == "c", onCommandC != nil {
            onCommandC?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func notifyMove() {
        guard !notifying else { return }
        notifying = true
        onMove?()
        notifying = false
    }
}

private final class ImageLayerView: NSView {
    weak var owner: PinWindowController?
    var cgImage: CGImage? {
        didSet { needsDisplay = true }
    }

    override var wantsUpdateLayer: Bool { true }
    override var isOpaque: Bool { false }

    override func updateLayer() {
        super.updateLayer()
        layer?.contents = cgImage
        layer?.contentsGravity = .resize
        layer?.contentsScale = window?.backingScaleFactor ?? 2
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        layer?.opacity = Float(owner?.opacity ?? 1)
        let screenScale = window?.backingScaleFactor ?? 2
        let density = bounds.width > 1 ? CGFloat(cgImage?.width ?? 1) / bounds.width : screenScale
        let crisp = density <= screenScale * 1.08
        layer?.magnificationFilter = crisp ? .nearest : .linear
        layer?.minificationFilter = .linear
    }
}

private final class CanvasView: NSView {
    weak var owner: PinWindowController?
    private var drag: Drag = .none
    private var downPoint = NSPoint.zero
    private var didDrag = false
    private var resizeAnchor = NSPoint.zero

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self,
            userInfo: nil
        ))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let state = owner?.drawingState() else { return }
        if state.textMode {
            for line in state.lines {
                let rect = self.rect(for: line.box).insetBy(dx: -1, dy: -1)
                let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
                let selected = state.selectedIDs.contains(line.id)
                let hovered = state.hoverID == line.id
                if selected {
                    NSColor.controlAccentColor.withAlphaComponent(0.32).setFill()
                    NSColor.controlAccentColor.setStroke()
                } else if hovered {
                    NSColor.systemYellow.withAlphaComponent(0.28).setFill()
                    NSColor.systemYellow.setStroke()
                } else {
                    NSColor.white.withAlphaComponent(0.12).setFill()
                    NSColor.black.withAlphaComponent(0.28).setStroke()
                }
                path.fill()
                path.lineWidth = 1
                path.stroke()
            }
        }
        if let band = state.rubberBand, band.width > 1, band.height > 1 {
            let path = NSBezierPath(rect: band)
            NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
            NSColor.controlAccentColor.setStroke()
            path.fill()
            path.lineWidth = 1
            path.stroke()
        }

        NSColor.black.withAlphaComponent(0.72).setStroke()
        let outer = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        outer.lineWidth = 1
        outer.stroke()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let inner = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        inner.lineWidth = 1
        inner.stroke()

        let handle = NSBezierPath()
        handle.move(to: NSPoint(x: bounds.maxX - 11, y: bounds.maxY))
        handle.line(to: NSPoint(x: bounds.maxX, y: bounds.maxY))
        handle.line(to: NSPoint(x: bounds.maxX, y: bounds.maxY - 11))
        handle.close()
        NSColor.white.withAlphaComponent(0.92).setFill()
        handle.fill()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        downPoint = point
        didDrag = false
        window?.makeKey()
        window?.makeFirstResponder(self)
        if isCorner(point) {
            let frame = window?.frame ?? .zero
            resizeAnchor = NSPoint(x: frame.minX, y: frame.maxY)
            drag = .resize
            return
        }
        let commandDrag = event.modifierFlags.contains(.command)
        if owner?.textMode == true, !commandDrag, !isBorder(point) {
            drag = .select
            owner?.previewSelection(from: point, to: point)
            return
        }
        drag = .move
        owner?.beginMove()
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if hypot(point.x - downPoint.x, point.y - downPoint.y) > 3 {
            didDrag = true
        }
        switch drag {
        case .move:
            owner?.continueMove()
        case .resize:
            owner?.resize(width: max(80, NSEvent.mouseLocation.x - resizeAnchor.x), fixedTopLeft: resizeAnchor)
        case .select:
            owner?.previewSelection(from: downPoint, to: point)
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch drag {
        case .select:
            owner?.finishSelection(from: downPoint, to: point)
        case .move where !didDrag && event.clickCount == 2 && owner?.textMode != true:
            owner?.toggleActualAndFit()
        default:
            break
        }
        drag = .none
    }

    override func rightMouseDown(with event: NSEvent) {
        owner?.popMenu(for: self, event: event)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        owner?.notePointer(at: point, inside: true)
        applyCursor(at: point)
        PinManager.shared.trackCursorForGesture()
    }

    override func mouseExited(with event: NSEvent) {
        owner?.notePointer(at: .zero, inside: false)
        NSCursor.arrow.set()
        PinManager.shared.trackCursorForGesture()
    }

    override func cursorUpdate(with event: NSEvent) {
        applyCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        // 触控板双指滑动带有 phase；缩放只留给捏合手势。鼠标滚轮要按住 Control。
        let trackpad = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        guard !trackpad, event.modifierFlags.contains(.control) else { return }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 10
        guard abs(delta) > 0.01 else { return }
        owner?.zoom(by: exp(delta * 0.01), anchorScreen: NSEvent.mouseLocation)
    }

    override func magnify(with event: NSEvent) {
        owner?.zoom(by: 1 + event.magnification, anchorScreen: NSEvent.mouseLocation)
    }

    override func keyDown(with event: NSEvent) {
        owner?.keyDown(event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let images = CaptureHub.readImagesForDrop(sender.draggingPasteboard)
        guard !images.isEmpty else { return false }
        for image in images {
            CaptureHub.shared.pinExternal(image: image, title: "拖入的图片")
        }
        return true
    }

    func lineID(at point: NSPoint) -> UUID? {
        guard let state = owner?.drawingState(), state.textMode else { return nil }
        var best: UUID?
        var bestArea = CGFloat.greatestFiniteMagnitude
        for line in state.lines {
            let rect = self.rect(for: line.box).insetBy(dx: -3, dy: -2)
            if rect.contains(point) {
                let area = max(1, rect.width * rect.height)
                if area < bestArea {
                    best = line.id
                    bestArea = area
                }
            }
        }
        return best
    }

    func rect(for box: CGRect) -> NSRect {
        NSRect(
            x: box.minX * bounds.width,
            y: (1 - box.maxY) * bounds.height,
            width: box.width * bounds.width,
            height: box.height * bounds.height
        )
    }

    private func isCorner(_ point: NSPoint) -> Bool {
        point.x >= bounds.width - 16 && point.y >= bounds.height - 16
    }

    private func isBorder(_ point: NSPoint) -> Bool {
        point.x < 10 || point.y < 10 || point.x > bounds.width - 10 || point.y > bounds.height - 10
    }

    private func applyCursor(at point: NSPoint) {
        if isCorner(point) {
            NSCursor.crosshair.set()
        } else if owner?.textMode == true, !isBorder(point) {
            NSCursor.iBeam.set()
        } else {
            NSCursor.openHand.set()
        }
    }

    private enum Drag {
        case none
        case move
        case resize
        case select
    }
}

private final class GripView: NSView {
    weak var owner: PinWindowController?

    override var intrinsicContentSize: NSSize { NSSize(width: 18, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.75).setFill()
        for row in 0..<3 {
            for column in 0..<2 {
                let dot = NSRect(x: 3 + CGFloat(column) * 6, y: 4 + CGFloat(row) * 6, width: 3, height: 3)
                NSBezierPath(ovalIn: dot).fill()
            }
        }
    }

    override func mouseDown(with event: NSEvent) { owner?.beginMove() }
    override func mouseDragged(with event: NSEvent) { owner?.continueMove() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

private final class DragLabel: NSTextField {
    weak var owner: PinWindowController?

    override func mouseDown(with event: NSEvent) { owner?.beginMove() }
    override func mouseDragged(with event: NSEvent) { owner?.continueMove() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

private final class OpacitySlider: NSSlider {
    var onTracking: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onTracking?(true)
        super.mouseDown(with: event)
        onTracking?(false)
    }
}
