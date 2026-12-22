import AppKit
import QuartzCore

/// 截图后打开的编辑窗口：框选、箭头、画笔、文字都画在原图的像素坐标上，最后合成整张图片。
@MainActor
final class ScreenshotEditor {
    static let shared = ScreenshotEditor()
    private var controllers: [ScreenshotEditorController] = []

    func open(cgImage: CGImage) {
        let controller = ScreenshotEditorController(cgImage: cgImage)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.controllers.removeAll { $0 === controller }
        }
        controllers.append(controller)
        controller.show()
    }
}

enum ScreenshotMarkup {
    enum ShapeKind {
        case rectangle
        case ellipse
        case arrow
        case pen
        case text
    }

    struct Annotation {
        var kind: ShapeKind
        var color: NSColor
        var lineWidth: CGFloat
        var start: CGPoint
        var end: CGPoint
        var points: [CGPoint] = []
        var text: String = ""
        var fontSize: CGFloat = 36
    }

    static func staticColor(_ color: NSColor) -> NSColor {
        color.usingColorSpace(.sRGB) ?? color
    }

    static func draw(_ annotation: Annotation, in ctx: CGContext, scale: CGFloat) {
        let color = staticColor(annotation.color)
        let lineWidth = max(1, annotation.lineWidth * scale)
        let start = CGPoint(x: annotation.start.x * scale, y: annotation.start.y * scale)
        let end = CGPoint(x: annotation.end.x * scale, y: annotation.end.y * scale)

        switch annotation.kind {
        case .rectangle, .ellipse:
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            ctx.saveGState()
            ctx.setFillColor(color.withAlphaComponent(0.16).cgColor)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            if annotation.kind == .rectangle {
                ctx.addRect(rect)
            } else {
                ctx.addEllipse(in: rect)
            }
            ctx.drawPath(using: .fillStroke)
            ctx.restoreGState()

        case .arrow:
            let dx = end.x - start.x
            let dy = end.y - start.y
            guard hypot(dx, dy) > 0.5 else { return }
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: start)
            ctx.addLine(to: end)
            let angle = atan2(dy, dx)
            let head = max(lineWidth * 3.4, 11)
            let spread: CGFloat = 0.5
            ctx.move(to: end)
            ctx.addLine(to: CGPoint(x: end.x - head * cos(angle - spread), y: end.y - head * sin(angle - spread)))
            ctx.move(to: end)
            ctx.addLine(to: CGPoint(x: end.x - head * cos(angle + spread), y: end.y - head * sin(angle + spread)))
            ctx.strokePath()
            ctx.restoreGState()

        case .pen:
            guard let first = annotation.points.first else { return }
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: first.x * scale, y: first.y * scale))
            for point in annotation.points.dropFirst() {
                ctx.addLine(to: CGPoint(x: point.x * scale, y: point.y * scale))
            }
            ctx.strokePath()
            ctx.restoreGState()

        case .text:
            guard !annotation.text.isEmpty else { return }
            let font = NSFont.systemFont(ofSize: annotation.fontSize * scale, weight: .semibold)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
            shadow.shadowBlurRadius = max(1.5, 2.5 * scale)
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .shadow: shadow,
            ]
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            (annotation.text as NSString).draw(at: start, withAttributes: attributes)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static func flatten(cgImage: CGImage, annotations: [Annotation]) -> CGImage? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        for annotation in annotations {
            draw(annotation, in: ctx, scale: 1)
        }
        return ctx.makeImage()
    }
}

enum EditorTool: Int, CaseIterable {
    case rectangle
    case ellipse
    case arrow
    case pen
    case text

    var symbolName: String {
        switch self {
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .text: return "textformat"
        }
    }

    var title: String {
        switch self {
        case .rectangle: return "矩形框选 (R)"
        case .ellipse: return "椭圆框选 (O)"
        case .arrow: return "箭头 (A)"
        case .pen: return "画笔 (P)"
        case .text: return "文字 (T)"
        }
    }

    var shortcut: String {
        switch self {
        case .rectangle: return "r"
        case .ellipse: return "o"
        case .arrow: return "a"
        case .pen: return "p"
        case .text: return "t"
        }
    }

    var shapeKind: ScreenshotMarkup.ShapeKind {
        switch self {
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .arrow: return .arrow
        case .pen: return .pen
        case .text: return .text
        }
    }
}

@MainActor
final class ScreenshotEditorController: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?

    private let cgImage: CGImage
    private let window: NSWindow
    private let toolbar: EditorToolbarView
    private let container: CanvasContainerView
    private let canvas: AnnotationCanvasView
    private var keyMonitor: Any?

    private let palette: [NSColor] = [
        .systemRed, .systemOrange, .systemYellow, .systemGreen,
        .systemBlue, .systemPurple, .white, .black,
    ]
    private var swatches: [ColorSwatchButton] = []
    private var toolButtons: [EditorIconButton] = []
    private var undoButton: EditorIconButton!
    private var colorWell: NSColorWell!
    private var savedURL: URL?

    init(cgImage: CGImage) {
        self.cgImage = cgImage
        let pixelSize = NSSize(width: cgImage.width, height: cgImage.height)
        let screen = ScreenLocator.underMouse() ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let toolbarHeight: CGFloat = 54
        let chromeHeight = toolbarHeight + 1 + 28
        let maxCanvasWidth = max(320, visible.width - 72)
        let maxCanvasHeight = max(240, visible.height - chromeHeight - 96)
        let backing = max(1, screen.backingScaleFactor)
        let fit = min(1 / backing, maxCanvasWidth / pixelSize.width, maxCanvasHeight / pixelSize.height)
        let shown = NSSize(width: pixelSize.width * fit, height: pixelSize.height * fit)
        let windowWidth = min(max(820, shown.width + 56), visible.width - 32)
        let contentHeight = toolbarHeight + 1 + max(shown.height + 56, 200)
        let contentRect = NSRect(x: 0, y: 0, width: windowWidth, height: contentHeight)

        window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "编辑截图"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 820, height: toolbarHeight + 1 + 140)

        toolbar = EditorToolbarView(frame: NSRect(x: 0, y: contentHeight - toolbarHeight, width: windowWidth, height: toolbarHeight))
        container = CanvasContainerView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: contentHeight - toolbarHeight - 1))
        canvas = AnnotationCanvasView(cgImage: cgImage, frame: .zero)
        super.init()

        window.delegate = self
        let root = EditorRootView(frame: contentRect)
        root.toolbar = toolbar
        root.container = container
        root.addSubview(container)
        root.addSubview(toolbar)
        window.contentView = root

        container.maxScale = 1 / backing
        container.canvas = canvas
        container.addSubview(canvas)
        canvas.currentColor = ScreenshotMarkup.staticColor(palette[0])
        canvas.onChange = { [weak self] in
            self?.refreshControls()
        }
        canvas.onClose = { [weak self] in
            self?.close()
        }
        buildToolbar()
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()

        let origin = NSPoint(
            x: visible.midX - windowWidth / 2,
            y: visible.midY - (contentHeight + 28) / 2
        )
        window.setFrameOrigin(NSPoint(x: origin.x.rounded(), y: origin.y.rounded()))
    }

    func show() {
        activateApp()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        installKeyMonitor()
        refreshControls()
    }

    func close() {
        window.close()
    }

    func windowDidResignKey(_ notification: Notification) {
        canvas.commitText()
    }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        canvas.commitText()
        onClose?()
    }

    private func buildToolbar() {
        for tool in EditorTool.allCases {
            let button = EditorIconButton(symbolName: tool.symbolName, tooltip: tool.title)
            button.tag = tool.rawValue
            button.target = self
            button.action = #selector(toolClicked(_:))
            toolButtons.append(button)
        }
        for (index, color) in palette.enumerated() {
            let swatch = ColorSwatchButton(color: ScreenshotMarkup.staticColor(color), tooltip: "颜色")
            swatch.tag = index
            swatch.target = self
            swatch.action = #selector(swatchClicked(_:))
            swatches.append(swatch)
        }
        let well = NSColorWell()
        well.color = ScreenshotMarkup.staticColor(palette[0])
        well.colorWellStyle = .minimal
        well.toolTip = "自定义颜色"
        well.target = self
        well.action = #selector(colorWellChanged(_:))
        colorWell = well

        let widthControl = NSSegmentedControl(labels: ["细", "中", "粗"], trackingMode: .selectOne, target: self, action: #selector(widthChanged(_:)))
        widthControl.selectedSegment = 1
        widthControl.segmentStyle = .rounded
        widthControl.controlSize = .small
        widthControl.toolTip = "线条粗细"

        let undo = EditorIconButton(symbolName: "arrow.uturn.backward", tooltip: "撤销 (⌘Z)")
        undo.target = self
        undo.action = #selector(undoClicked)
        undoButton = undo

        let copy = EditorIconButton(symbolName: "doc.on.doc", tooltip: "复制图片 (⌘C)")
        copy.target = self
        copy.action = #selector(copyClicked)

        let pin = EditorIconButton(symbolName: "pin", tooltip: "贴到屏幕上")
        pin.target = self
        pin.action = #selector(pinClicked)

        let save = EditorIconButton(symbolName: "square.and.arrow.down", tooltip: "保存到「图片/贴图工具」(⌘S)")
        save.target = self
        save.action = #selector(saveClicked)

        let closeButton = EditorIconButton(symbolName: "xmark", tooltip: "关闭（Esc）", isSecondary: true)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)

        toolbar.configure(
            tools: toolButtons,
            swatches: swatches,
            colorWell: colorWell,
            widthControl: widthControl,
            undo: undo,
            copy: copy,
            pin: pin,
            save: save,
            close: closeButton
        )
    }

    private func installKeyMonitor() {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return event }
                return self.handleKey(event)
            }
        }
        if let monitor { keyMonitor = monitor }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        if canvas.isEditingText {
            if event.keyCode == 53 {
                canvas.cancelText()
                return nil
            }
            return event
        }
        if event.keyCode == 53 {
            close()
            return nil
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                copyImage()
                return nil
            case "s":
                saveImage()
                return nil
            case "z":
                if flags == .command {
                    canvas.undo()
                    return nil
                }
                return event
            default:
                return event
            }
        }
        if flags.isEmpty, let key = event.charactersIgnoringModifiers?.lowercased(),
           let tool = EditorTool.allCases.first(where: { $0.shortcut == key }) {
            select(tool: tool)
            return nil
        }
        if flags.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
            canvas.deleteLast()
            return nil
        }
        return event
    }

    private func select(tool: EditorTool) {
        canvas.commitText()
        canvas.tool = tool
        window.makeFirstResponder(canvas)
        refreshControls()
    }

    private func setColor(_ color: NSColor) {
        let value = ScreenshotMarkup.staticColor(color)
        canvas.currentColor = value
        colorWell.color = value
        canvas.updateActiveTextColor(value)
        refreshControls()
    }

    private func refreshControls() {
        for button in toolButtons {
            button.selected = button.tag == canvas.tool.rawValue
        }
        for swatch in swatches {
            swatch.selected = swatch.color == canvas.currentColor
        }
        undoButton.isEnabled = canvas.canUndo
    }

    @objc private func toolClicked(_ sender: EditorIconButton) {
        guard let tool = EditorTool(rawValue: sender.tag) else { return }
        select(tool: tool)
    }

    @objc private func swatchClicked(_ sender: ColorSwatchButton) {
        setColor(sender.color)
        window.makeFirstResponder(canvas)
    }

    @objc private func colorWellChanged(_ sender: NSColorWell) {
        setColor(sender.color)
    }

    @objc private func widthChanged(_ sender: NSSegmentedControl) {
        let widths: [CGFloat] = [2.5, 4.5, 8]
        let index = max(0, min(widths.count - 1, sender.selectedSegment))
        canvas.currentLineWidth = widths[index]
        window.makeFirstResponder(canvas)
    }

    @objc private func undoClicked() {
        canvas.commitText()
        canvas.undo()
    }

    @objc private func copyClicked() {
        copyImage()
    }

    @objc private func pinClicked() {
        pinImage()
    }

    @objc private func saveClicked() {
        saveImage()
    }

    @objc private func closeClicked() {
        close()
    }

    private func flattenedImage() -> NSImage? {
        canvas.commitText()
        guard let flat = ScreenshotMarkup.flatten(cgImage: cgImage, annotations: canvas.annotations) else {
            return nil
        }
        return ImageDecoding.stableImage(cgImage: flat)
    }

    private func rememberEdited(_ image: NSImage, title: String) -> CaptureHub.Item? {
        CaptureHub.shared.remember(image: image, title: title, source: .screenshot, date: Date())
    }

    private func copyImage() {
        guard let image = flattenedImage() else {
            HUD.shared.show("无法生成图片")
            return
        }
        CaptureHub.shared.suppressNextClipboardImage = true
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        _ = rememberEdited(image, title: "编辑后的截图")
        HUD.shared.show("已复制编辑后的图片")
    }

    private func pinImage() {
        guard let image = flattenedImage() else {
            HUD.shared.show("无法生成图片")
            return
        }
        guard let item = rememberEdited(image, title: "编辑后的截图") else {
            HUD.shared.show("无法生成图片")
            return
        }
        PinManager.shared.pin(item, automatic: false)
        HUD.shared.show("已贴到屏幕上")
    }

    private func saveImage() {
        guard let image = flattenedImage(),
              let cg = ImageDecoding.cgImage(from: image) else {
            HUD.shared.show("无法生成图片")
            return
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            HUD.shared.show("无法保存图片")
            return
        }
        let folder = CaptureHub.mediaFolder(pictures: true)
        let url = savedURL ?? uniqueSaveURL(in: folder)
        do {
            try data.write(to: url)
        } catch {
            HUD.shared.show("无法保存图片")
            return
        }
        savedURL = url
        _ = rememberEdited(image, title: url.lastPathComponent)
        HUD.shared.show("已保存到「图片/贴图工具」")
    }

    private func uniqueSaveURL(in folder: URL) -> URL {
        let stamp = CaptureHub.mediaStamp()
        var candidate = folder.appendingPathComponent("截图 \(stamp).png")
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("截图 \(stamp)-\(index).png")
            index += 1
        }
        return candidate
    }
}

private final class EditorRootView: NSView {
    weak var toolbar: EditorToolbarView?
    weak var container: CanvasContainerView?

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let toolbar, let container else { return }
        let height = toolbar.bounds.height
        toolbar.frame = NSRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
        container.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - height - 1)
        toolbar.needsLayout = true
        container.needsLayout = true
        toolbar.layoutSubtreeIfNeeded()
        container.layoutSubtreeIfNeeded()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.underPageBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        let height = toolbar?.bounds.height ?? 54
        NSRect(x: 0, y: bounds.height - height - 1, width: bounds.width, height: 1).fill()
    }
}

@MainActor
final class EditorToolbarView: NSVisualEffectView {
    private var tools: [NSView] = []
    private var swatches: [NSView] = []
    private var colorWell: NSColorWell?
    private var widthControl: NSSegmentedControl?
    private var undoButton: NSView?
    private var copyButton: NSView?
    private var pinButton: NSView?
    private var saveButton: NSView?
    private var closeButton: NSView?
    private var separators: [EditorSeparatorLine] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .headerView
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        for _ in 0..<3 {
            let line = EditorSeparatorLine()
            separators.append(line)
            super.addSubview(line)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        tools: [NSView],
        swatches: [NSView],
        colorWell: NSColorWell,
        widthControl: NSSegmentedControl,
        undo: NSView,
        copy: NSView,
        pin: NSView,
        save: NSView,
        close: NSView
    ) {
        self.tools = tools
        self.swatches = swatches
        self.colorWell = colorWell
        self.widthControl = widthControl
        self.undoButton = undo
        self.copyButton = copy
        self.pinButton = pin
        self.saveButton = save
        self.closeButton = close
        for view in tools + swatches + [colorWell, widthControl, undo, copy, pin, save, close] {
            super.addSubview(view)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let centerY = bounds.height / 2
        var x: CGFloat = 14
        for button in tools {
            button.frame = NSRect(x: x, y: centerY - 16, width: 32, height: 32)
            x += 36
        }
        x += 3
        separators[0].frame = NSRect(x: x, y: 14, width: 1, height: bounds.height - 28)
        x += 13
        for swatch in swatches {
            swatch.frame = NSRect(x: x, y: centerY - 11, width: 22, height: 22)
            x += 25
        }
        if let colorWell {
            colorWell.frame = NSRect(x: x + 2, y: centerY - 12, width: 30, height: 24)
            x += 42
        }
        separators[1].frame = NSRect(x: x, y: 14, width: 1, height: bounds.height - 28)
        x += 13
        widthControl?.frame = NSRect(x: x, y: centerY - 11, width: 104, height: 22)

        var right = bounds.width - 14
        for button in [closeButton, saveButton, pinButton, copyButton].compactMap({ $0 }) {
            button.frame = NSRect(x: right - 32, y: centerY - 16, width: 32, height: 32)
            right -= 36
        }
        right -= 4
        undoButton?.frame = NSRect(x: right - 32, y: centerY - 16, width: 32, height: 32)
        separators[2].frame = NSRect(x: right - 44, y: 14, width: 1, height: bounds.height - 28)
    }
}

private final class EditorSeparatorLine: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }
}

private final class CanvasContainerView: NSView {
    weak var canvas: AnnotationCanvasView?
    var maxScale: CGFloat = 1

    override var isOpaque: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let canvas else { return }
        let padding: CGFloat = 24
        let availableWidth = max(1, bounds.width - padding * 2)
        let availableHeight = max(1, bounds.height - padding * 2)
        let pixelWidth = CGFloat(canvas.cgImage.width)
        let pixelHeight = CGFloat(canvas.cgImage.height)
        let scale = min(availableWidth / pixelWidth, availableHeight / pixelHeight, maxScale)
        let size = NSSize(width: pixelWidth * scale, height: pixelHeight * scale)
        canvas.frame = NSRect(
            x: ((bounds.width - size.width) / 2).rounded(),
            y: ((bounds.height - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        canvas.displayScale = scale
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

@MainActor
final class AnnotationCanvasView: NSView, NSTextFieldDelegate {
    let cgImage: CGImage
    var annotations: [ScreenshotMarkup.Annotation] = [] {
        didSet { onChange?() }
    }
    var tool: EditorTool = .rectangle {
        didSet { needsDisplay = true }
    }
    var currentColor: NSColor = .systemRed
    var currentLineWidth: CGFloat = 4.5
    var onChange: (() -> Void)?
    var onClose: (() -> Void)?
    var displayScale: CGFloat = 1 {
        didSet { needsDisplay = true }
    }

    private var undoStack: [[ScreenshotMarkup.Annotation]] = []
    private var draft: ScreenshotMarkup.Annotation?
    private var activeField: NSTextField?
    private var textAnchor: CGPoint?
    private var textFontPx: CGFloat = 36
    private let textFieldFontSize: CGFloat = 18

    var isEditingText: Bool { activeField != nil }
    var canUndo: Bool { !undoStack.isEmpty }

    init(cgImage: CGImage, frame: NSRect) {
        self.cgImage = cgImage
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: bounds)
        ctx.restoreGState()
        for annotation in annotations {
            ScreenshotMarkup.draw(annotation, in: ctx, scale: displayScale)
        }
        if let draft {
            ScreenshotMarkup.draw(draft, in: ctx, scale: displayScale)
        }
    }

    private func imagePoint(for event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        let scale = max(0.0001, displayScale)
        return CGPoint(x: point.x / scale, y: point.y / scale)
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(0, point.x), CGFloat(cgImage.width)),
            y: min(max(0, point.y), CGFloat(cgImage.height))
        )
    }

    override func mouseDown(with event: NSEvent) {
        if activeField != nil {
            window?.makeFirstResponder(self)
            commitText()
            return
        }
        window?.makeFirstResponder(self)
        let anchorPoint = clamped(imagePoint(for: event))
        if tool == .text {
            beginText(at: anchorPoint)
            return
        }
        let lineWidth = max(1.2, currentLineWidth / max(0.0001, displayScale))
        var annotation = ScreenshotMarkup.Annotation(
            kind: tool.shapeKind,
            color: ScreenshotMarkup.staticColor(currentColor),
            lineWidth: lineWidth,
            start: anchorPoint,
            end: anchorPoint
        )
        undoStack.append(annotations)
        if tool == .pen {
            annotation.points = [anchorPoint]
        }
        draft = annotation
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard var annotation = draft else { return }
        let point = clamped(imagePoint(for: event))
        if annotation.kind == .pen {
            if let last = annotation.points.last, hypot(point.x - last.x, point.y - last.y) * displayScale < 1.2 {
                return
            }
            annotation.points.append(point)
        } else {
            annotation.end = point
        }
        draft = annotation
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard var annotation = draft else { return }
        let point = clamped(imagePoint(for: event))
        if annotation.kind == .pen {
            annotation.points.append(point)
        } else {
            annotation.end = point
        }
        draft = nil
        let valid: Bool
        let scale = max(0.0001, displayScale)
        switch annotation.kind {
        case .pen:
            valid = annotation.points.count >= 2
        case .arrow:
            valid = hypot(annotation.end.x - annotation.start.x, annotation.end.y - annotation.start.y) * scale >= 6
        case .rectangle, .ellipse:
            valid = abs(annotation.end.x - annotation.start.x) * scale >= 5
                && abs(annotation.end.y - annotation.start.y) * scale >= 5
        case .text:
            valid = false
        }
        if valid {
            annotations.append(annotation)
        } else if !undoStack.isEmpty {
            undoStack.removeLast()
            onChange?()
        }
        needsDisplay = true
    }

    private func beginText(at imagePoint: CGPoint) {
        commitText()
        textAnchor = imagePoint
        textFontPx = textFieldFontSize / max(0.0001, displayScale)
        let originX = imagePoint.x * displayScale
        let originY = imagePoint.y * displayScale
        let width = max(90, min(260, bounds.width - originX - 4))
        let height = ceil(textFieldFontSize * 1.5)
        let field = NSTextField(frame: NSRect(x: max(0, originX), y: max(0, originY - 2), width: width, height: height))
        field.isBordered = false
        field.drawsBackground = false
        field.isEditable = true
        field.isSelectable = true
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: textFieldFontSize, weight: .semibold)
        field.textColor = ScreenshotMarkup.staticColor(currentColor)
        field.placeholderString = "输入文字"
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        addSubview(field)
        activeField = field
        window?.makeFirstResponder(field)
    }

    func commitText() {
        guard let field = activeField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = textAnchor
        let fontPx = textFontPx
        let color = ScreenshotMarkup.staticColor(field.textColor ?? currentColor)
        activeField = nil
        textAnchor = nil
        field.delegate = nil
        field.removeFromSuperview()
        if !text.isEmpty, let anchor {
            undoStack.append(annotations)
            let annotation = ScreenshotMarkup.Annotation(
                kind: .text,
                color: color,
                lineWidth: max(1, fontPx * 0.12),
                start: anchor,
                end: anchor,
                text: text,
                fontSize: fontPx
            )
            annotations.append(annotation)
        } else {
            onChange?()
        }
        needsDisplay = true
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
    }

    func cancelText() {
        guard let field = activeField else { return }
        activeField = nil
        textAnchor = nil
        field.delegate = nil
        field.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitText()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelText()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitText()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        annotations = previous
        needsDisplay = true
        onChange?()
    }

    func deleteLast() {
        guard !annotations.isEmpty else { return }
        undoStack.append(annotations)
        annotations.removeLast()
        needsDisplay = true
        onChange?()
    }

    func updateActiveTextColor(_ color: NSColor) {
        activeField?.textColor = ScreenshotMarkup.staticColor(color)
    }

    override func cancelOperation(_ sender: Any?) {
        if activeField != nil {
            cancelText()
        } else {
            onClose?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            cancelOperation(nil)
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class EditorIconButton: NSButton {
    private let symbolName: String
    private let tooltipText: String
    private let secondary: Bool
    private var hovering = false
    private var tracking: NSTrackingArea?
    var selected = false {
        didSet { needsDisplay = true }
    }

    init(symbolName: String, tooltip: String, isSecondary: Bool = false) {
        self.symbolName = symbolName
        self.tooltipText = tooltip
        self.secondary = isSecondary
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
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if selected {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        } else if hovering || isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
        guard let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltipText) else { return }
        let tint: NSColor
        if !isEnabled {
            tint = NSColor.secondaryLabelColor.withAlphaComponent(0.45)
        } else if selected {
            tint = .controlAccentColor
        } else if secondary {
            tint = .secondaryLabelColor
        } else {
            tint = .labelColor
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        let image = base.withSymbolConfiguration(configuration) ?? base
        let size = image.size
        let rect = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        image.draw(in: rect)
    }
}

@MainActor
final class ColorSwatchButton: NSButton {
    let color: NSColor
    private var hovering = false
    private var tracking: NSTrackingArea?
    var selected = false {
        didSet { needsDisplay = true }
    }

    init(color: NSColor, tooltip: String) {
        self.color = color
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
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius: CGFloat = 8
        if selected || hovering {
            let ring = NSBezierPath(ovalIn: NSRect(x: center.x - radius - 3, y: center.y - radius - 3, width: (radius + 3) * 2, height: (radius + 3) * 2))
            (selected ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.22)).setStroke()
            ring.lineWidth = selected ? 2 : 1.2
            ring.stroke()
        }
        let circle = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        color.setFill()
        circle.fill()
        NSColor.labelColor.withAlphaComponent(0.25).setStroke()
        circle.lineWidth = 0.75
        circle.stroke()
    }
}
