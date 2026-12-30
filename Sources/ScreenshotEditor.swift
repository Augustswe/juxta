import AppKit
import QuartzCore

/// 截图完成后把图片直接浮在屏幕上，旁边跟一条小工具栏，直接在图上标注。
@MainActor
final class ScreenshotEditor {
    static let shared = ScreenshotEditor()
    private var controllers: [ScreenshotOverlayController] = []

    var hasOpenEditor: Bool { !controllers.isEmpty }

    func focusOpenEditor() {
        controllers.last?.bringToFront()
    }

    func open(cgImage: CGImage, fullScreen: Bool = false, anchorFrame: NSRect? = nil, initialCrop: CGRect? = nil) {
        for existing in controllers {
            existing.close()
        }
        controllers.removeAll()
        let controller = ScreenshotOverlayController(
            cgImage: cgImage,
            fullScreen: fullScreen,
            anchorFrame: anchorFrame,
            initialCrop: initialCrop
        )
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

    enum LabelAnchor: Int, CaseIterable {
        case top = 0
        case inside = 1
        case bottom = 2

        var next: LabelAnchor {
            switch self {
            case .top: return .inside
            case .inside: return .bottom
            case .bottom: return .top
            }
        }

        var menuTitle: String {
            switch self {
            case .top: return "框上方"
            case .inside: return "框内居中"
            case .bottom: return "框下方"
            }
        }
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
        var filled: Bool = true
        var maxWidth: CGFloat = 0
        var id: UUID = UUID()
        var attachedId: UUID? = nil
        var anchor: LabelAnchor = .top
    }

    static func staticColor(_ color: NSColor) -> NSColor {
        color.usingColorSpace(.sRGB) ?? color
    }

    static func textLayout(
        text: String,
        fontSize: CGFloat,
        maxWidth: CGFloat = 0,
        color: NSColor = .black,
        weight: NSFont.Weight = .semibold
    ) -> (storage: NSTextStorage, layoutManager: NSLayoutManager, container: NSTextContainer, size: CGSize) {
        let font = NSFont.systemFont(ofSize: max(4, fontSize), weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let storage = NSTextStorage(string: text, attributes: attrs)
        let lm = NSLayoutManager()
        let limit = maxWidth > 0 ? maxWidth : CGFloat.greatestFiniteMagnitude
        let tc = NSTextContainer(size: NSSize(width: limit, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let minHeight = ceil(lm.defaultLineHeight(for: font))
        let size = CGSize(width: max(1, ceil(used.width)), height: max(minHeight, ceil(used.height)))
        return (storage, lm, tc, size)
    }

    static func textSize(for text: String, fontSize: CGFloat, maxWidth: CGFloat = 0, weight: NSFont.Weight = .semibold) -> CGSize {
        textLayout(text: text.isEmpty ? " " : text, fontSize: fontSize, maxWidth: maxWidth, weight: weight).size
    }

    struct AttachedLabelPlacement {
        let origin: CGPoint
        let size: CGSize
        let maxWidth: CGFloat
        let badgeRect: CGRect
    }

    /// 依附说明底牌内边距（图像像素，随字号比例固定，缩放画布时不漂移）。
    static func attachedLabelPadding(fontSize: CGFloat) -> (x: CGFloat, y: CGFloat) {
        (max(2, fontSize * 0.42), max(1, fontSize * 0.2))
    }

    /// 依附说明在图像像素坐标（左下角原点）下的落位：底牌实色填充并连住框线，文字居中绘制在底牌内。
    static func attachedLabelPlacement(
        text: String,
        fontSize: CGFloat,
        anchor: LabelAnchor,
        box: CGRect,
        boxLineWidth: CGFloat,
        imageSize: CGSize,
        displayScale: CGFloat
    ) -> AttachedLabelPlacement {
        let scale = max(0.0001, displayScale)
        let (padX, padY) = attachedLabelPadding(fontSize: fontSize)
        let maxWidth: CGFloat
        switch anchor {
        case .top, .bottom:
            maxWidth = min(max(1, imageSize.width - 2 * padX), max(box.width - 2 * padX, 96 / scale))
        case .inside:
            maxWidth = min(max(1, imageSize.width - 2 * padX), max(24 / scale, box.width - 2 * padX - 12 / scale))
        }
        let sample = text.trimmingCharacters(in: .newlines).isEmpty ? "输入文字" : text
        let size = textSize(for: sample, fontSize: fontSize, maxWidth: maxWidth, weight: .regular)
        let badgeW = size.width + padX * 2
        let badgeH = size.height + padY * 2
        var badgeOrigin: CGPoint
        switch anchor {
        case .top:
            // 底牌置于上框线正上方外侧、左端与左框线外缘对齐；仅 0.5px 轻贴上框线外缘相连，不骑线也不进框
            badgeOrigin = CGPoint(x: box.minX - boxLineWidth / 2, y: box.maxY + boxLineWidth / 2 - 0.5)
        case .bottom:
            badgeOrigin = CGPoint(x: box.minX - boxLineWidth / 2, y: box.minY - boxLineWidth / 2 + 0.5 - badgeH)
        case .inside:
            badgeOrigin = CGPoint(x: box.midX - badgeW / 2, y: box.midY - badgeH / 2)
        }
        let bx = min(max(0, badgeOrigin.x), max(0, imageSize.width - badgeW))
        let by = min(max(0, badgeOrigin.y), max(0, imageSize.height - badgeH))
        badgeOrigin = CGPoint(x: bx, y: by)
        let textOrigin = CGPoint(x: bx + padX, y: by + padY)
        return AttachedLabelPlacement(
            origin: textOrigin,
            size: size,
            maxWidth: maxWidth,
            badgeRect: CGRect(x: bx, y: by, width: badgeW, height: badgeH)
        )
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
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            if annotation.kind == .rectangle {
                ctx.addRect(rect)
            } else {
                ctx.addEllipse(in: rect)
            }
            if annotation.filled {
                ctx.setFillColor(color.withAlphaComponent(0.16).cgColor)
                ctx.drawPath(using: .fillStroke)
            } else {
                ctx.strokePath()
            }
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
            let isAttached = annotation.attachedId != nil
            let layout = textLayout(
                text: annotation.text,
                fontSize: annotation.fontSize * scale,
                maxWidth: annotation.maxWidth > 0 ? annotation.maxWidth * scale : 0,
                color: isAttached ? NSColor.white : color,
                weight: isAttached ? NSFont.Weight.regular : NSFont.Weight.semibold
            )
            let lm = layout.layoutManager
            let tc = layout.container
            let size = layout.size
            ctx.saveGState()
            if isAttached {
                // 与框线同色的实色底牌，白色文字绘制其上
                let pad = attachedLabelPadding(fontSize: annotation.fontSize)
                let badgeRect = CGRect(
                    x: start.x - pad.x * scale,
                    y: start.y - pad.y * scale,
                    width: size.width + pad.x * 2 * scale,
                    height: size.height + pad.y * 2 * scale
                )
                let radius = min(4 * scale, badgeRect.height / 3)
                ctx.addPath(CGPath(roundedRect: badgeRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.setFillColor(color.cgColor)
                ctx.fillPath()
            }
            ctx.translateBy(x: start.x, y: start.y + size.height)
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            // NSLayoutManager.textStorage 是弱引用，必须显式延长 storage 生命周期直到 drawGlyphs 完成
            withExtendedLifetime(layout.storage) {
                lm.drawGlyphs(forGlyphRange: lm.glyphRange(for: tc), at: .zero)
            }
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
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

enum EditorPreferences {
    private static let lineWidthKey = "editorLineWidth"
    private static let fillKey = "editorFillEnabled"

    static var lineWidth: CGFloat {
        get {
            let value = UserDefaults.standard.double(forKey: lineWidthKey)
            return value > 0 ? CGFloat(min(max(value, 1), 24)) : 4.5
        }
        set {
            UserDefaults.standard.set(Double(min(max(newValue, 1), 24)), forKey: lineWidthKey)
        }
    }

    static var fillEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: fillKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: fillKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: fillKey)
        }
    }
}

struct TranslationBubble {
    let box: CGRect
    let text: String
    let sourceText: String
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
final class ScreenshotOverlayController: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?

    private let cgImage: CGImage
    private let fullScreen: Bool
    private let panel: OverlayPanel
    private let root: OverlayRootView
    private let canvas: AnnotationCanvasView
    private let bar: CompactBarView
    private var keyMonitor: Any?
    private var magnifyMonitor: Any?
    private var scrollMonitor: Any?
    private var previousApp: NSRunningApplication?

    private let palette: [NSColor] = [
        .systemRed, .systemOrange, .systemYellow, .systemGreen,
        .systemBlue, .systemPurple, .white, .black,
    ]
    private var swatches: [ColorSwatchButton] = []
    private var toolButtons: [EditorIconButton] = []
    private var fillButton: EditorIconButton!
    private var undoButton: EditorIconButton!
    private var ocrButton: EditorIconButton!
    private var translateButton: EditorIconButton!
    private var cropButton: EditorIconButton!
    private var colorPaletteButton: EditorIconButton!
    private var colorPopover: NSPopover?
    private var ocrCache: [OCRLine] = []
    private var ocrDidLoad = false
    private var ocrLoading = false
    private var ocrGeneration = 0
    private var ocrSidePanel: OCRSidePanelController?
    private var translationTask: Task<Void, Never>?
    private var translationGeneration = 0
    private var translationRunning = false
    private var translationBaseLayout: (panel: NSRect, canvas: NSRect, bar: NSRect, imageOrigin: CGPoint, scale: CGFloat)?

    private var barColors: [NSColor] {
        [palette[0], palette[2], palette[4]]
    }

    private static let barSize = NSSize(width: 600, height: 38)
    private static let barGap: CGFloat = 6

    init(cgImage: CGImage, fullScreen: Bool, anchorFrame: NSRect? = nil, initialCrop: CGRect? = nil) {
        self.cgImage = cgImage
        self.fullScreen = fullScreen
        let screen: NSScreen
        if !fullScreen, let anchorFrame, let matched = Self.screen(containing: anchorFrame) {
            screen = matched
        } else {
            screen = ScreenLocator.underMouse() ?? NSScreen.main ?? NSScreen.screens[0]
        }
        let backing = max(1, screen.backingScaleFactor)
        let visible = screen.visibleFrame
        let barSize = Self.barSize
        let gap = Self.barGap
        let pixelWidth = max(1, CGFloat(cgImage.width))
        let pixelHeight = max(1, CGFloat(cgImage.height))

        let panelFrame: NSRect
        let canvasFrame: NSRect
        let barFrame: NSRect
        let displayScale: CGFloat
        if fullScreen {
            panelFrame = screen.frame
            canvasFrame = NSRect(origin: .zero, size: panelFrame.size)
            barFrame = NSRect(
                x: ((panelFrame.width - barSize.width) / 2).rounded(),
                y: 28,
                width: barSize.width,
                height: barSize.height
            )
            displayScale = min(panelFrame.width / pixelWidth, panelFrame.height / pixelHeight)
        } else {
            let maxWidth = max(200, visible.width - 80)
            let maxHeight = max(160, visible.height - barSize.height - gap - 96)
            let fit = min(1, maxWidth / (pixelWidth / backing), maxHeight / (pixelHeight / backing))
            let shown = NSSize(width: (pixelWidth * fit / backing).rounded(), height: (pixelHeight * fit / backing).rounded())
            let panelWidth = max(shown.width, barSize.width)
            let panelHeight = shown.height + gap + barSize.height
            let desiredX: CGFloat
            let desiredY: CGFloat
            if let anchorFrame {
                desiredX = anchorFrame.midX - panelWidth / 2
                desiredY = anchorFrame.midY - (barSize.height + gap + shown.height / 2)
            } else {
                desiredX = visible.midX - panelWidth / 2
                desiredY = visible.midY - panelHeight / 2
            }
            let originX = min(max(visible.minX + 8, desiredX), visible.maxX - panelWidth - 8)
            let originY = min(max(visible.minY + 8, desiredY), visible.maxY - panelHeight - 8)
            panelFrame = NSRect(x: originX.rounded(), y: originY.rounded(), width: panelWidth, height: panelHeight)
            canvasFrame = NSRect(
                x: ((panelWidth - shown.width) / 2).rounded(),
                y: barSize.height + gap,
                width: shown.width,
                height: shown.height
            )
            barFrame = NSRect(
                x: ((panelWidth - barSize.width) / 2).rounded(),
                y: 0,
                width: barSize.width,
                height: barSize.height
            )
            displayScale = fit / backing
        }

        panel = OverlayPanel(
            contentRect: panelFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        root = OverlayRootView(frame: NSRect(origin: .zero, size: panelFrame.size))
        canvas = AnnotationCanvasView(cgImage: cgImage, frame: canvasFrame)
        canvas.configureCropRect(initialCrop)
        canvas.configureZoom(baseScale: displayScale)
        canvas.currentLineWidth = EditorPreferences.lineWidth
        canvas.fillEnabled = EditorPreferences.fillEnabled
        bar = CompactBarView(frame: barFrame)
        super.init()

        previousApp = NSWorkspace.shared.frontmostApplication
        panel.delegate = self
        panel.contentView = root
        root.addSubview(canvas)
        root.addSubview(bar)

        canvas.wantsLayer = true
        canvas.layer?.borderWidth = 0
        canvas.shadow = nil
        canvas.allowsWindowDrag = true
        bar.allowsWindowDrag = true
        root.allowsWindowDrag = true
        canvas.currentColor = ScreenshotMarkup.staticColor(palette[0])
        canvas.onChange = { [weak self] in
            self?.refreshControls()
        }
        canvas.onCropChange = { [weak self] in
            guard let self else { return }
            self.ocrDidLoad = false
            self.ocrCache = []
            if self.canvas.ocrMode {
                self.exitOCRMode()
            }
            if self.canvas.hasTranslations {
                self.clearTranslationBubbles()
            }
        }
        canvas.onClose = { [weak self] in
            self?.close()
        }
        canvas.onHoverOCRLine = { [weak self] lineID in
            self?.ocrSidePanel?.highlightFromCanvas(lineID: lineID)
        }
        canvas.onFocusOCRLine = { [weak self] lineID in
            self?.ocrSidePanel?.focusFromCanvas(lineID: lineID)
        }
        canvas.onCopyTranslation = { [weak self] text in
            self?.copyTranslationText(text)
        }
        canvas.onBubbleRightClick = { [weak self] event, placement in
            self?.showBubbleMenu(event: event, text: placement.text, sourceText: placement.sourceText)
        }
        buildBar()
        bar.needsLayout = true
        bar.layoutSubtreeIfNeeded()
    }

    private static func screen(containing rect: NSRect) -> NSScreen? {
        var best: (screen: NSScreen, area: CGFloat)?
        for candidate in NSScreen.screens {
            let overlap = candidate.frame.intersection(rect)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if best == nil || area > best!.area {
                best = (candidate, area)
            }
        }
        return best?.screen
    }

    func show() {
        activateApp()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(canvas)
        installKeyMonitor()
        refreshControls()
    }

    func bringToFront() {
        activateApp()
        panel.makeKeyAndOrderFront(nil)
        ocrSidePanel?.panel.orderFrontRegardless()
    }

    func close() {
        panel.close()
    }

    func windowDidResignKey(_ notification: Notification) {
        canvas.commitText()
    }

    func windowWillClose(_ notification: Notification) {
        for monitor in [keyMonitor, magnifyMonitor, scrollMonitor].compactMap({ $0 }) {
            NSEvent.removeMonitor(monitor)
        }
        keyMonitor = nil
        magnifyMonitor = nil
        scrollMonitor = nil
        ocrGeneration += 1
        translationGeneration += 1
        translationTask?.cancel()
        translationTask = nil
        SpeechService.shared.stop()
        closeOCRSidePanel()
        canvas.cancelText()
        restorePreviousApp()
        onClose?()
    }

    private func restorePreviousApp() {
        guard let app = previousApp else { return }
        previousApp = nil
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier, !app.isTerminated else { return }
        if #available(macOS 14.0, *) {
            app.activate()
        } else {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    private func buildBar() {
        for tool in EditorTool.allCases {
            let button = EditorIconButton(symbolName: tool.symbolName, tooltip: tool.title)
            button.tag = tool.rawValue
            button.target = self
            button.action = #selector(toolClicked(_:))
            toolButtons.append(button)
        }
        for color in barColors {
            let swatch = ColorSwatchButton(color: ScreenshotMarkup.staticColor(color), tooltip: "颜色")
            swatch.target = self
            swatch.action = #selector(swatchClicked(_:))
            swatches.append(swatch)
        }
        let paletteButton = EditorIconButton(symbolName: "paintpalette", tooltip: "更多颜色")
        paletteButton.target = self
        paletteButton.action = #selector(paletteClicked)
        colorPaletteButton = paletteButton

        let widthSlider = NSSlider(
            value: Double(canvas.currentLineWidth),
            minValue: 1,
            maxValue: 24,
            target: self,
            action: #selector(widthChanged(_:))
        )
        widthSlider.isContinuous = true
        widthSlider.controlSize = .small
        widthSlider.toolTip = "线条粗细：\(String(format: "%.1f", canvas.currentLineWidth))"

        let fill = EditorIconButton(symbolName: "square.fill", tooltip: "框线填充：有填充（点击改为无填充）(F)")
        fill.target = self
        fill.action = #selector(fillClicked)
        fillButton = fill

        let crop = EditorIconButton(symbolName: "crop", tooltip: "调整裁剪范围 (C)：在图上拖拽手柄或边框")
        crop.target = self
        crop.action = #selector(cropClicked)
        cropButton = crop

        let undo = EditorIconButton(symbolName: "arrow.uturn.backward", tooltip: "撤销 (⌘Z)")
        undo.target = self
        undo.action = #selector(undoClicked)
        undoButton = undo

        let ocr = EditorIconButton(symbolName: "text.viewfinder", tooltip: "识别文字并打开侧边窗 (⌘T)")
        ocr.target = self
        ocr.action = #selector(ocrClicked)
        ocrButton = ocr

        let translate = EditorIconButton(symbolName: "translate", tooltip: "翻译截图中的文字（右键选语言或打开翻译面板）")
        translate.target = self
        translate.action = #selector(translateClicked)
        translate.onRightClick = { [weak self] event in
            self?.showTranslationMenu(event)
        }
        translateButton = translate

        let pin = EditorIconButton(symbolName: "pin", tooltip: "贴到屏幕上")
        pin.target = self
        pin.action = #selector(pinClicked)

        let closeButton = EditorIconButton(symbolName: "xmark", tooltip: "放弃编辑（Esc）", isSecondary: true)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)

        let confirmButton = EditorIconButton(symbolName: "checkmark", tooltip: "确认编辑（Enter）", primary: true)
        confirmButton.target = self
        confirmButton.action = #selector(confirmClicked)

        bar.configure(
            tools: toolButtons,
            swatches: swatches,
            palette: paletteButton,
            widthSlider: widthSlider,
            fill: fill,
            crop: crop,
            undo: undo,
            ocr: ocr,
            translate: translate,
            pin: pin,
            close: closeButton,
            confirm: confirmButton
        )
    }

    private func installKeyMonitor() {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return event }
                if event.window === self.panel || event.window === self.ocrSidePanel?.panel {
                    return self.handleKey(event)
                }
                return event
            }
        }
        if let monitor { keyMonitor = monitor }

        let magnify = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.panel else { return event }
                let factor = max(0.5, min(2, 1 + event.magnification))
                if self.canvas.hasEditableText,
                   let size = self.canvas.adjustTextSize(by: max(0.8, min(1.25, factor))) {
                    HUD.shared.show("字号 \(Int(size.rounded()))")
                    return nil
                }
                let anchor = self.canvas.convert(event.locationInWindow, from: nil)
                self.performZoom(factor: factor, anchor: anchor)
                return nil
            }
        }
        if let magnify { magnifyMonitor = magnify }

        let scroll = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.panel else { return event }
                let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
                if event.modifierFlags.contains(.control) {
                    let anchor = self.canvas.convert(event.locationInWindow, from: nil)
                    self.performZoom(factor: exp(rawDelta * 0.015), anchor: anchor)
                } else if self.canvas.hasEditableText {
                    let factor = max(0.75, min(1.3, exp(rawDelta * 0.008)))
                    if let size = self.canvas.adjustTextSize(by: factor) {
                        HUD.shared.show("字号 \(Int(size.rounded()))")
                    }
                } else {
                    self.canvas.pan(by: CGSize(width: event.scrollingDeltaX, height: -event.scrollingDeltaY))
                }
                return nil
            }
        }
        if let scroll { scrollMonitor = scroll }
    }

    private func zoomCanvas(by factor: CGFloat) {
        performZoom(factor: factor, anchor: nil)
    }

    private func performZoom(factor: CGFloat, anchor: CGPoint?) {
        guard factor.isFinite, factor > 0 else { return }
        canvas.commitText()
        let oldScale = canvas.currentScale
        let base = canvas.zoomBaseScale
        let newScale = min(max(oldScale * factor, base * 0.2), base * 10)
        guard abs(newScale - oldScale) > 0.0001 else { return }
        if fullScreen {
            let point = anchor ?? CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
            canvas.zoom(by: factor, anchor: point)
            showZoomHUD()
            return
        }
        let hadTranslations = canvas.hasTranslations
        if translationBaseLayout != nil {
            collapseCanvasForTranslations()
        }
        let oldPanel = panel.frame
        let oldCanvas = canvas.frame
        let oldOrigin = canvas.currentImageOrigin
        let oldDisplayWidth = CGFloat(cgImage.width) * oldScale
        let oldDisplayHeight = CGFloat(cgImage.height) * oldScale
        let imageCenterScreen = CGPoint(
            x: oldPanel.minX + oldCanvas.minX + oldOrigin.x + oldDisplayWidth / 2,
            y: oldPanel.minY + oldCanvas.minY + oldOrigin.y + oldDisplayHeight / 2
        )
        let visible = (Self.screen(containing: oldPanel) ?? NSScreen.main)?.visibleFrame ?? oldPanel
        let barSize = Self.barSize
        let gap = Self.barGap
        let maxViewportWidth = max(200, visible.width - 80)
        let maxViewportHeight = max(160, visible.height - barSize.height - gap - 96)
        let displayWidth = CGFloat(cgImage.width) * newScale
        let displayHeight = CGFloat(cgImage.height) * newScale
        let canvasWidth = min(max(displayWidth, 1), maxViewportWidth)
        let canvasHeight = min(max(displayHeight, 1), maxViewportHeight)
        let panelWidth = max(canvasWidth, barSize.width)
        let panelHeight = canvasHeight + gap + barSize.height
        let canvasX = ((panelWidth - canvasWidth) / 2).rounded()
        let canvasY = barSize.height + gap
        let imageOrigin = CGPoint(
            x: (canvasWidth - displayWidth) / 2,
            y: (canvasHeight - displayHeight) / 2
        )
        var originX = imageCenterScreen.x - canvasX - canvasWidth / 2
        var originY = imageCenterScreen.y - canvasY - canvasHeight / 2
        originX = min(max(originX, visible.minX + 8), max(visible.minX + 8, visible.maxX - panelWidth - 8))
        originY = min(max(originY, visible.minY + 8), max(visible.minY + 8, visible.maxY - panelHeight - 8))
        panel.setFrame(
            NSRect(x: originX.rounded(), y: originY.rounded(), width: panelWidth, height: panelHeight),
            display: true
        )
        canvas.frame = NSRect(x: canvasX, y: canvasY, width: canvasWidth, height: canvasHeight)
        canvas.restoreView(scale: newScale, origin: imageOrigin)
        bar.frame = NSRect(
            x: ((panelWidth - barSize.width) / 2).rounded(),
            y: 0,
            width: barSize.width,
            height: barSize.height
        )
        bar.needsLayout = true
        bar.layoutSubtreeIfNeeded()
        if hadTranslations {
            let bubbles = canvas.translationData
            let margins = canvas.requiredTranslationMargins(for: bubbles)
            expandCanvasForTranslations(side: margins.side, top: margins.top)
        }
        showZoomHUD()
    }

    private func showZoomHUD() {
        HUD.shared.show("缩放 \(canvas.zoomPercent)%")
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        if let side = ocrSidePanel, event.window === side.panel {
            if event.keyCode == 53 {
                exitOCRMode()
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command), let key = event.charactersIgnoringModifiers?.lowercased() {
                if key == "t" {
                    exitOCRMode()
                    return nil
                }
                if key == "c", side.copySelectionOrAll() {
                    return nil
                }
            }
            return event
        }
        if canvas.isEditingText {
            return event
        }
        if event.keyCode == 53 {
            if canvas.ocrMode {
                exitOCRMode()
            } else if canvas.hasTranslations {
                clearTranslationBubbles()
            } else if canvas.hasActiveCrop {
                toggleCropMode()
            } else {
                close()
            }
            return nil
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            if canvas.ocrMode {
                exitOCRMode()
            } else {
                confirmEdit()
            }
            return nil
        }
        if flags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                if let side = ocrSidePanel, side.copySelectionIfNonEmpty() {
                    return nil
                }
                copyImage()
                return nil
            case "s":
                saveImage()
                return nil
            case "t":
                toggleOCRMode()
                return nil
            case "z":
                if flags == .command {
                    canvas.undo()
                    return nil
                }
                return event
            case "=", "+":
                zoomCanvas(by: 1.25)
                return nil
            case "-", "_":
                zoomCanvas(by: 0.8)
                return nil
            case "0":
                performZoom(factor: canvas.zoomBaseScale / max(0.0001, canvas.currentScale), anchor: nil)
                return nil
            default:
                return event
            }
        }
        if flags.isEmpty, let key = event.charactersIgnoringModifiers?.lowercased() {
            if key == "v" {
                select(tool: nil)
                return nil
            }
            if key == "f" {
                toggleFill()
                return nil
            }
            if key == "c" {
                toggleCropMode()
                return nil
            }
            if let tool = EditorTool.allCases.first(where: { $0.shortcut == key }) {
                select(tool: tool)
                return nil
            }
        }
        if flags.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
            canvas.deleteLast()
            return nil
        }
        return event
    }

    private func select(tool: EditorTool?) {
        canvas.commitText()
        if canvas.ocrMode {
            exitOCRMode()
        }
        canvas.tool = tool
        panel.makeFirstResponder(canvas)
        refreshControls()
    }

    private func setColor(_ color: NSColor) {
        let value = ScreenshotMarkup.staticColor(color)
        canvas.currentColor = value
        canvas.updateActiveTextColor(value)
        refreshControls()
    }

    private func refreshControls() {
        for button in toolButtons {
            button.selected = canvas.tool.map { button.tag == $0.rawValue } ?? false
        }
        for swatch in swatches {
            swatch.selected = swatch.color == canvas.currentColor
        }
        colorPaletteButton.selected = !swatches.contains { $0.color == canvas.currentColor }
        fillButton.selected = canvas.fillEnabled
        fillButton.update(
            symbolName: canvas.fillEnabled ? "square.fill" : "square",
            tooltip: canvas.fillEnabled ? "框线填充：有填充（点击改为无填充）(F)" : "框线填充：无填充（点击改为有填充）(F)"
        )
        cropButton.selected = canvas.cropEditing || canvas.hasActiveCrop
        cropButton.update(
            symbolName: "crop",
            tooltip: canvas.cropEditing
                ? "完成裁剪调整 (C / Esc)：收起框线并按调整后的范围导出"
                : (canvas.hasActiveCrop
                    ? "当前按调整后范围导出，点击继续调整 (C)"
                    : "调整裁剪范围 (C)：在图上拖拽手柄或边框")
        )
        ocrButton.selected = canvas.ocrMode
        ocrButton.update(
            symbolName: "text.viewfinder",
            tooltip: canvas.ocrMode ? "关闭文字识别侧边窗 (⌘T)" : "识别文字并打开侧边窗 (⌘T)"
        )
        translateButton.selected = canvas.hasTranslations || translationRunning
        let translateTip: String
        if translationRunning {
            translateTip = "取消翻译（右键选语言/打开翻译面板）"
        } else if canvas.hasTranslations {
            translateTip = "取消翻译（右键选语言/打开翻译面板）"
        } else {
            translateTip = "翻译截图中的文字（右键选语言/打开翻译面板）"
        }
        translateButton.update(symbolName: "translate", tooltip: translateTip)
        undoButton.isEnabled = canvas.canUndo
    }

    private func toggleFill() {
        canvas.commitText()
        canvas.fillEnabled.toggle()
        EditorPreferences.fillEnabled = canvas.fillEnabled
        refreshControls()
    }

    @objc private func fillClicked() {
        toggleFill()
        panel.makeFirstResponder(canvas)
    }

    private func toggleCropMode() {
        canvas.commitText()
        canvas.toggleCropRect()
        refreshControls()
        panel.makeFirstResponder(canvas)
    }

    @objc private func cropClicked() {
        toggleCropMode()
    }

    @objc private func toolClicked(_ sender: EditorIconButton) {
        guard let tool = EditorTool(rawValue: sender.tag) else { return }
        if tool == canvas.tool {
            select(tool: nil)
        } else {
            select(tool: tool)
        }
    }

    @objc private func swatchClicked(_ sender: ColorSwatchButton) {
        setColor(sender.color)
        panel.makeFirstResponder(canvas)
    }

    @objc private func paletteClicked() {
        if let popover = colorPopover, popover.isShown {
            popover.performClose(nil)
            colorPopover = nil
            return
        }
        let controller = ColorPalettePopoverController(
            colors: palette.map(ScreenshotMarkup.staticColor),
            current: canvas.currentColor
        )
        controller.onSelect = { [weak self] color in
            guard let self else { return }
            self.setColor(color)
            self.colorPopover?.performClose(nil)
            self.colorPopover = nil
            self.panel.makeKeyAndOrderFront(nil)
            self.panel.makeFirstResponder(self.canvas)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = controller
        popover.show(relativeTo: colorPaletteButton.bounds, of: colorPaletteButton, preferredEdge: .minY)
        colorPopover = popover
    }

    @objc private func widthChanged(_ sender: NSSlider) {
        let value = CGFloat(sender.doubleValue)
        canvas.currentLineWidth = value
        EditorPreferences.lineWidth = value
        sender.toolTip = "线条粗细：\(String(format: "%.1f", value))"
    }

    @objc private func undoClicked() {
        canvas.commitText()
        canvas.undo()
    }

    @objc private func ocrClicked() {
        toggleOCRMode()
    }

    private func toggleOCRMode() {
        if canvas.ocrMode {
            exitOCRMode()
            return
        }
        guard !ocrLoading else {
            HUD.shared.show("正在识别文字…")
            return
        }
        canvas.commitText()
        if ocrDidLoad {
            guard !ocrCache.isEmpty else {
                HUD.shared.show("没有识别到文字")
                return
            }
            openOCRMode(with: ocrCache)
            return
        }
        ocrLoading = true
        ocrGeneration += 1
        let generation = ocrGeneration
        HUD.shared.show("正在识别文字…")
        let image = cgImage
        let activeCrop = canvas.cropRectInBottomLeftPixels()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ocrInput: CGImage
            if let activeCrop {
                let topY = max(0, min(CGFloat(image.height) - activeCrop.height, CGFloat(image.height) - activeCrop.maxY))
                let px = CGRect(x: activeCrop.minX, y: topY, width: activeCrop.width, height: activeCrop.height).integral
                ocrInput = image.cropping(to: px) ?? image
            } else {
                ocrInput = image
            }
            var lines = OCRService.recognize(cgImage: ocrInput)
            if let activeCrop {
                let fullW = max(1, CGFloat(image.width))
                let fullH = max(1, CGFloat(image.height))
                lines = lines.map { line in
                    let mappedBox = CGRect(
                        x: (activeCrop.minX + line.box.minX * activeCrop.width) / fullW,
                        y: (activeCrop.minY + line.box.minY * activeCrop.height) / fullH,
                        width: line.box.width * activeCrop.width / fullW,
                        height: line.box.height * activeCrop.height / fullH
                    )
                    return OCRLine(text: line.text, box: mappedBox)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.ocrGeneration else { return }
                self.ocrLoading = false
                self.ocrDidLoad = true
                self.ocrCache = lines
                guard !lines.isEmpty else {
                    HUD.shared.show("没有识别到文字")
                    return
                }
                self.openOCRMode(with: lines)
            }
        }
    }

    private func openOCRMode(with lines: [OCRLine]) {
        canvas.enterOCRMode(lines: lines)
        canvas.tool = nil
        showOCRSidePanel(lines: lines)
        refreshControls()
        HUD.shared.show("侧边窗已打开：点段落或划选即可复制")
    }

    private func exitOCRMode() {
        closeOCRSidePanel()
        canvas.exitOCRMode()
        panel.makeFirstResponder(canvas)
        refreshControls()
    }

    private func showOCRSidePanel(lines: [OCRLine]) {
        closeOCRSidePanel()
        let document = OCRService.formattedDocument(from: lines)
        let side = OCRSidePanelController(document: document, lineCount: lines.count)
        side.onClose = { [weak self] in
            self?.exitOCRMode()
        }
        side.onCopyText = { [weak self] text, html, notice in
            self?.copyTextToPasteboard(text: text, html: html, notice: notice)
        }
        side.onHighlightLines = { [weak self] selectedIDs, hoveredIDs in
            self?.canvas.setOCRHighlights(selectedIDs: selectedIDs, hoveredIDs: hoveredIDs)
        }
        let sideFrame = preferredSidePanelFrame()
        side.panel.setFrame(sideFrame, display: false)
        panel.addChildWindow(side.panel, ordered: .above)
        side.panel.makeKeyAndOrderFront(nil)
        side.focusTextView()
        ocrSidePanel = side
    }

    private func closeOCRSidePanel() {
        guard let side = ocrSidePanel else { return }
        ocrSidePanel = nil
        panel.removeChildWindow(side.panel)
        side.panel.orderOut(nil)
        side.panel.close()
    }

    private func preferredSidePanelFrame() -> NSRect {
        let visible = (Self.screen(containing: panel.frame) ?? NSScreen.main)?.visibleFrame ?? panel.frame
        let width = min(380, max(290, (visible.width - 48) * 0.34)).rounded()
        let canvasScreenFrame = NSRect(
            x: panel.frame.minX + canvas.frame.minX,
            y: panel.frame.minY + canvas.frame.minY,
            width: canvas.frame.width,
            height: canvas.frame.height
        )
        let height = min(max(280, canvasScreenFrame.height), max(280, visible.height - 40)).rounded()
        let gap: CGFloat = 10

        var originX: CGFloat
        if panel.frame.maxX + gap + width <= visible.maxX - 8 {
            originX = panel.frame.maxX + gap
        } else if panel.frame.minX - gap - width >= visible.minX + 8 {
            originX = panel.frame.minX - gap - width
        } else if !fullScreen, panel.frame.width + gap + width <= visible.width - 16 {
            let shiftedX = max(visible.minX + 8, visible.maxX - width - gap - panel.frame.width - 8).rounded()
            panel.setFrameOrigin(NSPoint(x: shiftedX, y: panel.frame.minY))
            originX = shiftedX + panel.frame.width + gap
        } else {
            originX = visible.maxX - width - 16
        }

        let desiredY = canvasScreenFrame.maxY - height
        let originY = min(max(visible.minY + 8, desiredY), max(visible.minY + 8, visible.maxY - height - 8)).rounded()
        return NSRect(x: originX.rounded(), y: originY, width: width, height: height)
    }

    private func copyTextToPasteboard(text: String, html: String?, notice: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            HUD.shared.show("没有可复制的文字")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
        if let html {
            pasteboard.setString(html, forType: .html)
        }
        HUD.shared.show(notice)
    }

    @objc private func translateClicked() {
        if translationRunning {
            cancelTranslation()
            return
        }
        if canvas.hasTranslations {
            clearTranslationBubbles()
            HUD.shared.show("已取消翻译")
            return
        }
        translateScreenshot()
    }

    private func cancelTranslation() {
        translationTask?.cancel()
        translationTask = nil
        translationGeneration += 1
        ocrGeneration += 1
        ocrLoading = false
        translationRunning = false
        clearTranslationBubbles()
        refreshControls()
        HUD.shared.show("已取消翻译")
    }

    private static let commonTargetIDs = [
        "zh-Hans", "zh-Hant", "en", "ja", "ko", "fr", "de", "es", "ru", "pt", "it", "ar", "th", "vi",
    ]

    private func showTranslationMenu(_ event: NSEvent) {
        let menu = NSMenu()
        let isAuto = TranslationLanguage.isAutoTarget
        let current = TranslationLanguage.savedTarget
        let header = NSMenuItem(title: "翻译成", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let autoItem = NSMenuItem(title: TranslationLanguage.autoTargetTitle, action: #selector(translationTargetChosen(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.representedObject = TranslationLanguage.autoTargetTitle
        autoItem.state = isAuto ? .on : .off
        menu.addItem(autoItem)
        menu.addItem(.separator())

        let common = Self.commonTargetIDs.compactMap { id in
            TranslationLanguage.all.first { $0.id == id }
        }
        for language in common {
            let item = NSMenuItem(title: language.title, action: #selector(translationTargetChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.title
            item.state = (!isAuto && language.id == current.id) ? .on : .off
            menu.addItem(item)
        }

        let moreItem = NSMenuItem(title: "更多语言", action: nil, keyEquivalent: "")
        let moreMenu = NSMenu()
        for language in TranslationLanguage.all where !common.contains(where: { $0.id == language.id }) {
            let item = NSMenuItem(title: language.title, action: #selector(translationTargetChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.title
            item.state = (!isAuto && language.id == current.id) ? .on : .off
            moreMenu.addItem(item)
        }
        moreItem.submenu = moreMenu
        menu.addItem(moreItem)

        menu.addItem(.separator())
        if translationRunning || canvas.hasTranslations {
            let clear = NSMenuItem(title: translationRunning ? "取消翻译" : "清除译文", action: #selector(clearTranslationClicked), keyEquivalent: "")
            clear.target = self
            menu.addItem(clear)
        }
        let panelItem = NSMenuItem(title: "打开翻译面板…", action: #selector(openTranslationPanelMenuItem), keyEquivalent: "")
        panelItem.target = self
        menu.addItem(panelItem)
        NSMenu.popUpContextMenu(menu, with: event, for: translateButton)
    }

    @objc private func translationTargetChosen(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        if title == TranslationLanguage.autoTargetTitle {
            TranslationLanguage.savedTargetTitle = TranslationLanguage.autoTargetTitle
        } else if let language = TranslationLanguage.resolve(title: title) {
            TranslationLanguage.savedTarget = language
        } else {
            return
        }
        TranslationPanelController.shared.syncTargetLanguage()
        if translationRunning {
            translationTask?.cancel()
            translationTask = nil
            translationGeneration += 1
            ocrGeneration += 1
            ocrLoading = false
            translationRunning = false
        }
        if canvas.hasTranslations {
            clearTranslationBubbles()
        }
        translateScreenshot()
    }

    @objc private func clearTranslationClicked() {
        if translationRunning {
            cancelTranslation()
        } else {
            clearTranslationBubbles()
            HUD.shared.show("已取消翻译")
        }
    }

    @objc private func openTranslationPanelMenuItem() {
        TranslationPanelController.shared.show()
    }

    private func showTranslationBubbles(_ bubbles: [TranslationBubble]) {
        guard !bubbles.isEmpty else {
            clearTranslationBubbles()
            return
        }
        let margins = canvas.requiredTranslationMargins(for: bubbles)
        expandCanvasForTranslations(side: margins.side, top: margins.top)
        canvas.setTranslationBubbles(bubbles)
        refreshControls()
    }

    private func clearTranslationBubbles() {
        SpeechService.shared.stop()
        canvas.clearTranslations()
        collapseCanvasForTranslations()
        refreshControls()
    }

    private func expandCanvasForTranslations(side: CGFloat, top: CGFloat) {
        guard !fullScreen, translationBaseLayout == nil, side > 0 || top > 0 else { return }
        let oldPanelFrame = panel.frame
        let oldCanvasFrame = canvas.frame
        let oldBarFrame = bar.frame
        let oldImageOrigin = canvas.currentImageOrigin
        let oldScale = canvas.currentScale
        let visible = (Self.screen(containing: oldPanelFrame) ?? NSScreen.main)?.visibleFrame ?? oldPanelFrame
        let imageWidth = CGFloat(cgImage.width) * oldScale
        let imageHeight = CGFloat(cgImage.height) * oldScale
        let oldImageCenterX = oldPanelFrame.minX + oldCanvasFrame.minX + oldImageOrigin.x + imageWidth / 2
        let oldImageBottomY = oldPanelFrame.minY + oldCanvasFrame.minY + oldImageOrigin.y
        let maxViewportWidth = max(200, visible.width - 80)
        let maxViewportHeight = max(160, visible.height - Self.barSize.height - Self.barGap - 96)
        let availableX = max(0, floor((visible.width - oldCanvasFrame.width) / 2) - 12)
        let marginX = min(max(0, side), availableX)
        let availableTop = max(0, visible.maxY - (oldPanelFrame.minY + oldPanelFrame.height) - 8)
        let topMargin = min(max(0, top), availableTop)
        guard marginX > 0 || topMargin > 0 else { return }
        let newCanvasWidth = min(maxViewportWidth, oldCanvasFrame.width + marginX * 2)
        let newCanvasHeight = min(maxViewportHeight, oldCanvasFrame.height + topMargin)
        let newPanelWidth = max(newCanvasWidth, Self.barSize.width)
        let newPanelHeight = newCanvasHeight + Self.barGap + Self.barSize.height
        let newCanvasX = ((newPanelWidth - newCanvasWidth) / 2).rounded()
        let newCanvasY = Self.barSize.height + Self.barGap
        let newImageOrigin = CGPoint(
            x: (newCanvasWidth - imageWidth) / 2,
            y: oldImageOrigin.y
        )
        var newPanelOrigin = CGPoint(
            x: oldImageCenterX - newCanvasX - newImageOrigin.x - imageWidth / 2,
            y: oldImageBottomY - newCanvasY - newImageOrigin.y
        )
        newPanelOrigin.x = min(max(newPanelOrigin.x, visible.minX + 8), max(visible.minX + 8, visible.maxX - newPanelWidth - 8))
        newPanelOrigin.y = min(max(newPanelOrigin.y, visible.minY + 8), max(visible.minY + 8, visible.maxY - newPanelHeight - 8))
        translationBaseLayout = (oldPanelFrame, oldCanvasFrame, oldBarFrame, oldImageOrigin, oldScale)
        panel.setFrame(NSRect(origin: newPanelOrigin, size: NSSize(width: newPanelWidth, height: newPanelHeight)), display: true)
        canvas.frame = NSRect(x: newCanvasX, y: newCanvasY, width: newCanvasWidth, height: newCanvasHeight)
        canvas.restoreView(scale: oldScale, origin: newImageOrigin)
        bar.frame = NSRect(
            x: ((newPanelWidth - Self.barSize.width) / 2).rounded(),
            y: 0,
            width: Self.barSize.width,
            height: Self.barSize.height
        )
        bar.needsLayout = true
        bar.layoutSubtreeIfNeeded()
    }

    private func collapseCanvasForTranslations() {
        guard let base = translationBaseLayout else { return }
        translationBaseLayout = nil
        panel.setFrame(base.panel, display: true)
        canvas.frame = base.canvas
        canvas.restoreView(scale: base.scale, origin: base.imageOrigin)
        bar.frame = base.bar
        bar.needsLayout = true
        bar.layoutSubtreeIfNeeded()
    }

    private func translateScreenshot() {
        guard TranslationSettings.isAnyTranslationConfigured else {
            showAISettingsAlert()
            return
        }
        let selected = canvas.selectedOCRLines()
        if !selected.isEmpty {
            startTranslation(lines: selected)
            return
        }
        if ocrDidLoad {
            guard !ocrCache.isEmpty else {
                HUD.shared.show("没有识别到文字")
                return
            }
            startTranslation(lines: ocrCache)
            return
        }
        guard !ocrLoading else {
            HUD.shared.show("正在识别文字…")
            return
        }
        ocrLoading = true
        ocrGeneration += 1
        let generation = ocrGeneration
        translationRunning = true
        refreshControls()
        HUD.shared.show("正在识别文字…")
        let image = cgImage
        let activeCrop = canvas.cropRectInBottomLeftPixels()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ocrInput: CGImage
            if let activeCrop {
                let topY = max(0, min(CGFloat(image.height) - activeCrop.height, CGFloat(image.height) - activeCrop.maxY))
                let px = CGRect(x: activeCrop.minX, y: topY, width: activeCrop.width, height: activeCrop.height).integral
                ocrInput = image.cropping(to: px) ?? image
            } else {
                ocrInput = image
            }
            var lines = OCRService.recognize(cgImage: ocrInput)
            if let activeCrop {
                let fullW = max(1, CGFloat(image.width))
                let fullH = max(1, CGFloat(image.height))
                lines = lines.map { line in
                    let mappedBox = CGRect(
                        x: (activeCrop.minX + line.box.minX * activeCrop.width) / fullW,
                        y: (activeCrop.minY + line.box.minY * activeCrop.height) / fullH,
                        width: line.box.width * activeCrop.width / fullW,
                        height: line.box.height * activeCrop.height / fullH
                    )
                    return OCRLine(text: line.text, box: mappedBox)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.ocrGeneration else { return }
                self.ocrLoading = false
                self.ocrDidLoad = true
                self.ocrCache = lines
                guard !lines.isEmpty else {
                    self.translationRunning = false
                    self.refreshControls()
                    HUD.shared.show("没有识别到文字")
                    return
                }
                if self.canvas.ocrMode {
                    self.canvas.enterOCRMode(lines: lines)
                }
                self.startTranslation(lines: lines)
            }
        }
    }

    private func startTranslation(lines: [OCRLine]) {
        guard let backend = TranslationSettings.activeBackend else {
            showAISettingsAlert()
            return
        }
        let blocks = OCRService.textBlocks(from: lines)
        guard !blocks.isEmpty else {
            HUD.shared.show("没有可翻译的文字")
            return
        }
        let joinedSample = blocks.map(\.text).joined(separator: "\n")
        let target = TranslationLanguage.effectiveTarget(for: joinedSample)
        translationTask?.cancel()
        translationGeneration += 1
        let generation = translationGeneration
        translationRunning = true
        refreshControls()
        HUD.shared.show("正在翻译成\(target.title)…")
        translationTask = Task { @MainActor [weak self] in
            do {
                let bubbles = try await Self.makeTranslationBubbles(blocks: blocks, target: target, backend: backend)
                guard let self, !Task.isCancelled, generation == self.translationGeneration else { return }
                self.translationTask = nil
                self.translationRunning = false
                if self.canvas.ocrMode {
                    self.exitOCRMode()
                }
                self.showTranslationBubbles(bubbles)
                HUD.shared.show("翻译完成（\(target.title)）")
            } catch {
                guard let self, !Task.isCancelled, generation == self.translationGeneration else { return }
                self.translationTask = nil
                self.translationRunning = false
                self.refreshControls()
                HUD.shared.show("翻译失败：\(error.localizedDescription)")
            }
        }
    }

    private static func makeTranslationBubbles(blocks: [OCRService.TextBlock], target: TranslationLanguage, backend: TranslationBackend) async throws -> [TranslationBubble] {
        switch backend {
        case .machine(let config):
            let translated = try await TranslationClient.translateBatch(
                texts: blocks.map(\.text),
                source: nil,
                target: target,
                config: config
            )
            return zip(blocks, translated).compactMap { block, text in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : TranslationBubble(box: block.box, text: trimmed, sourceText: block.text)
            }

        case .openAI(let endpoint, let allowHTTP, _):
            if blocks.count == 1 {
                let output = try await AIClient.complete(
                    endpoint: endpoint,
                    messages: [
                        .system("你是翻译助手。请把用户提供的文字翻译成\(target.prompt)，只输出译文，不要解释。"),
                        .user([.text(blocks[0].text)]),
                    ],
                    allowHTTP: allowHTTP
                )
                let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? [] : [TranslationBubble(box: blocks[0].box, text: text, sourceText: blocks[0].text)]
            }
            let input = blocks.enumerated().map { "[\($0.offset + 1)]\n\($0.element.text)" }.joined(separator: "\n\n")
            let output = try await AIClient.complete(
                endpoint: endpoint,
                messages: [
                    .system("你是翻译助手。请把每个编号段落分别翻译成\(target.prompt)，按相同编号输出，格式为：[1]\n译文1\n[2]\n译文2。编号数量与输入一致，只输出编号和译文，不要解释。"),
                    .user([.text(input)]),
                ],
                allowHTTP: allowHTTP
            )
            let parsed = parseNumberedTranslations(output, count: blocks.count)
            if parsed.count == blocks.count {
                return zip(blocks, parsed).map { TranslationBubble(box: $0.0.box, text: $0.1, sourceText: $0.0.text) }
            }
            let lines = output
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if lines.count == blocks.count {
                return zip(blocks, lines).map { TranslationBubble(box: $0.0.box, text: $0.1, sourceText: $0.0.text) }
            }
            let union = blocks.dropFirst().reduce(blocks[0].box) { $0.union($1.box) }
            let whole = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let joinedSource = blocks.map(\.text).joined(separator: "\n")
            return whole.isEmpty ? [] : [TranslationBubble(box: union, text: whole, sourceText: joinedSource)]
        }
    }

    private static func parseNumberedTranslations(_ output: String, count: Int) -> [String] {
        let pattern = "\\[(\\d+)\\]\\s*(.*?)(?=\\s*\\[\\d+\\]|$)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let ns = output as NSString
        var map: [Int: String] = [:]
        for match in regex.matches(in: output, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges >= 3,
                  let index = Int(ns.substring(with: match.range(at: 1))),
                  index >= 1, index <= count else { continue }
            let text = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                map[index] = text
            }
        }
        return (1...count).compactMap { map[$0] }
    }

    private func copyTranslationText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
        if let html = OCRService.htmlTable(fromText: trimmed) {
            pasteboard.setString(html, forType: .html)
        }
        HUD.shared.show("已复制译文")
    }

    private func showBubbleMenu(event: NSEvent, text: String, sourceText: String) {
        let menu = NSMenu()
        let isSpeaking = SpeechService.shared.activeRole == .editorBubble
        let speakTargetItem = NSMenuItem(
            title: isSpeaking ? "停止朗读" : "朗读译文",
            action: #selector(bubbleMenuSpeakTarget(_:)),
            keyEquivalent: ""
        )
        speakTargetItem.target = self
        speakTargetItem.representedObject = text
        menu.addItem(speakTargetItem)

        let srcTrimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !srcTrimmed.isEmpty {
            let speakSrcItem = NSMenuItem(
                title: "朗读原文",
                action: #selector(bubbleMenuSpeakSource(_:)),
                keyEquivalent: ""
            )
            speakSrcItem.target = self
            speakSrcItem.representedObject = srcTrimmed
            menu.addItem(speakSrcItem)
        }

        let phoneticCandidate = PhoneticService.isShortEnglishLookup(srcTrimmed) ? srcTrimmed : text
        let phoneticLang: TranslationLanguage? = PhoneticService.isShortEnglishLookup(srcTrimmed)
            ? TranslationLanguage.resolve(title: "en")
            : TranslationLanguage.effectiveTarget(for: srcTrimmed)
        let phoneticItem = NSMenuItem(
            title: "查看音标 / 注音",
            action: #selector(bubbleMenuShowPhonetic(_:)),
            keyEquivalent: ""
        )
        phoneticItem.target = self
        phoneticItem.representedObject = (phoneticCandidate, phoneticLang)
        menu.addItem(phoneticItem)

        let sendPanelItem = NSMenuItem(
            title: "发送到翻译面板精查…",
            action: #selector(bubbleMenuOpenInPanel(_:)),
            keyEquivalent: ""
        )
        sendPanelItem.target = self
        sendPanelItem.representedObject = srcTrimmed.isEmpty ? text : srcTrimmed
        menu.addItem(sendPanelItem)

        menu.addItem(.separator())
        let copyItem = NSMenuItem(title: "复制译文", action: #selector(bubbleMenuCopyText(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.representedObject = text
        menu.addItem(copyItem)

        NSMenu.popUpContextMenu(menu, with: event, for: canvas)
    }

    @objc private func bubbleMenuSpeakTarget(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        SpeechService.shared.toggle(text: text, language: nil, role: .editorBubble)
    }

    @objc private func bubbleMenuSpeakSource(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        SpeechService.shared.speak(text: text, language: nil, role: .editorBubble)
    }

    @objc private func bubbleMenuShowPhonetic(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? (String, TranslationLanguage?) else { return }
        let (text, lang) = pair
        HUD.shared.show("正在查询音标…")
        Task { @MainActor in
            do {
                if let info = try await PhoneticService.lookupExplicit(text: text, languageHint: lang) {
                    HUD.shared.show("\(info.sourceLabel)：\(info.displaySummary)")
                } else {
                    HUD.shared.show("暂未查到该内容的音标或注音")
                }
            } catch {
                HUD.shared.show("查询音标失败：\(error.localizedDescription)")
            }
        }
    }

    @objc private func bubbleMenuOpenInPanel(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        TranslationPanelController.shared.showWithText(text)
    }

    @objc private func bubbleMenuCopyText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        copyTranslationText(text)
    }

    private func showAISettingsAlert() {
        activateApp()
        let alert = NSAlert()
        alert.messageText = "需要先配置翻译或 AI 接口"
        alert.informativeText = "可以在「翻译接口」单独配置 DeepL / Azure / Google / 百度 / 有道 / DeepLX / 独立模型，也可以在「AI 接口与整理」配置通用大模型（配置任意一个即可使用翻译）。"
        alert.addButton(withTitle: "前往配置…")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            NoteCenter.shared.showAISettings(tab: .translation)
        }
    }

    @objc private func pinClicked() {
        pinImage()
    }

    @objc private func closeClicked() {
        close()
    }

    @objc private func confirmClicked() {
        confirmEdit()
    }

    private func confirmEdit() {
        canvas.commitText()
        guard !canvas.annotations.isEmpty else {
            writeToPasteboard(ImageDecoding.stableImage(cgImage: cgImage))
            HUD.shared.show("已确认并复制截图")
            close()
            return
        }
        guard let image = flattenedImage() else {
            HUD.shared.show("无法生成图片")
            return
        }
        guard rememberEdited(image, title: "编辑后的截图") != nil else {
            HUD.shared.show("无法保存编辑后的图片")
            return
        }
        writeToPasteboard(image)
        let pin = HotkeyCenter.shared.symbol(for: .pin)
        if pin == "未设置" {
            HUD.shared.show("已确认并复制编辑后的图片，可从菜单贴上")
        } else {
            HUD.shared.show("已确认并复制编辑后的图片，按 \(pin) 贴上")
        }
        close()
    }

    private func flattenedImage() -> NSImage? {
        canvas.commitText()
        guard let flat = ScreenshotMarkup.flatten(cgImage: cgImage, annotations: canvas.annotations) else {
            return nil
        }
        if let crop = canvas.exportCropTopLeftPixels(imageWidth: flat.width, imageHeight: flat.height),
           let cropped = flat.cropping(to: crop) {
            return ImageDecoding.stableImage(cgImage: cropped)
        }
        return ImageDecoding.stableImage(cgImage: flat)
    }

    private func rememberEdited(_ image: NSImage, title: String) -> CaptureHub.Item? {
        CaptureHub.shared.remember(image: image, title: title, source: .screenshot, date: Date())
    }

    private func writeToPasteboard(_ image: NSImage) {
        CaptureHub.shared.suppressNextClipboardImage = true
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    private func copyImage() {
        guard let image = flattenedImage() else {
            HUD.shared.show("无法生成图片")
            return
        }
        writeToPasteboard(image)
        _ = rememberEdited(image, title: "编辑后的截图")
        HUD.shared.show("已复制编辑后的图片")
        close()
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
        close()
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
        let url = uniqueSaveURL(in: folder)
        do {
            try data.write(to: url)
        } catch {
            HUD.shared.show("无法保存图片")
            return
        }
        _ = rememberEdited(image, title: url.lastPathComponent)
        HUD.shared.show("已保存到「图片/\(AppInfo.name)」")
        close()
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

@MainActor
private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private func dragOverlayWindow(_ window: NSWindow, from mouseStart: NSPoint, originStart: NSPoint) {
    let now = NSEvent.mouseLocation
    var origin = NSPoint(
        x: originStart.x + now.x - mouseStart.x,
        y: originStart.y + now.y - mouseStart.y
    )
    if !NSScreen.screens.isEmpty {
        let union = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        let frame = window.frame
        let keep: CGFloat = 80
        origin.x = min(max(origin.x, union.minX - frame.width + keep), union.maxX - keep)
        origin.y = min(max(origin.y, union.minY - frame.height + keep), union.maxY - keep)
    }
    window.setFrameOrigin(origin)
}

@MainActor
private final class OverlayRootView: NSView {
    var allowsWindowDrag = false
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    override var isOpaque: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard allowsWindowDrag, let window else { return }
        dragStart = (NSEvent.mouseLocation, window.frame.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag = dragStart, let window else { return }
        dragOverlayWindow(window, from: drag.mouse, originStart: drag.origin)
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
    }
}

@MainActor
final class CompactBarView: NSVisualEffectView {
    private var tools: [NSView] = []
    private var swatches: [NSView] = []
    private var paletteButton: NSView?
    private var widthSlider: NSSlider?
    private var fillButton: NSView?
    private var cropButton: NSView?
    private var undoButton: NSView?
    private var ocrButton: NSView?
    private var translateButton: NSView?
    private var pinButton: NSView?
    private var closeButton: NSView?
    private var confirmButton: NSView?
    private var separators: [EditorSeparatorLine] = []
    var allowsWindowDrag = false
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    override func mouseDown(with event: NSEvent) {
        guard allowsWindowDrag, let window else { return }
        dragStart = (NSEvent.mouseLocation, window.frame.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag = dragStart, let window else { return }
        dragOverlayWindow(window, from: drag.mouse, originStart: drag.origin)
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = frame.height / 2
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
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
        palette: NSView,
        widthSlider: NSSlider,
        fill: NSView,
        crop: NSView,
        undo: NSView,
        ocr: NSView,
        translate: NSView,
        pin: NSView,
        close: NSView,
        confirm: NSView
    ) {
        self.tools = tools
        self.swatches = swatches
        self.paletteButton = palette
        self.widthSlider = widthSlider
        self.fillButton = fill
        self.cropButton = crop
        self.undoButton = undo
        self.ocrButton = ocr
        self.translateButton = translate
        self.pinButton = pin
        self.closeButton = close
        self.confirmButton = confirm
        for view in tools + swatches + [palette, widthSlider, fill, crop, undo, ocr, translate, pin, close, confirm] {
            super.addSubview(view)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let centerY = bounds.height / 2
        var x: CGFloat = 10
        for button in tools {
            button.frame = NSRect(x: x, y: centerY - 14, width: 28, height: 28)
            x += 30
        }
        x += 1
        separators[0].frame = NSRect(x: x, y: 10, width: 1, height: bounds.height - 20)
        x += 9
        for swatch in swatches {
            swatch.frame = NSRect(x: x, y: centerY - 8, width: 16, height: 16)
            x += 18
        }
        paletteButton?.frame = NSRect(x: x + 1, y: centerY - 14, width: 28, height: 28)
        x += 31
        separators[1].frame = NSRect(x: x, y: 10, width: 1, height: bounds.height - 20)
        x += 9
        widthSlider?.frame = NSRect(x: x, y: centerY - 10, width: 64, height: 20)
        fillButton?.frame = NSRect(x: x + 64 + 6, y: centerY - 14, width: 28, height: 28)
        if let fillFrame = fillButton?.frame {
            cropButton?.frame = NSRect(x: fillFrame.maxX + 4, y: centerY - 14, width: 28, height: 28)
        }

        var right = bounds.width - 10
        for button in [confirmButton, closeButton, pinButton, ocrButton, translateButton].compactMap({ $0 }) {
            button.frame = NSRect(x: right - 28, y: centerY - 14, width: 28, height: 28)
            right -= 30
        }
        right -= 2
        undoButton?.frame = NSRect(x: right - 28, y: centerY - 14, width: 28, height: 28)
        right -= 36
        separators[2].frame = NSRect(x: right, y: 10, width: 1, height: bounds.height - 20)
    }
}

private final class EditorSeparatorLine: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }
}

private enum ResizeHandleKind {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    case arrowStart, arrowEnd
}

private struct ResizeHandlePoint {
    let kind: ResizeHandleKind
    let point: CGPoint
}

private final class EditorTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onResign: (() -> Void)?
    var onTabCycle: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty, let font {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: (textColor ?? .labelColor).withAlphaComponent(0.45),
            ]
            ("输入文字" as NSString).draw(at: .zero, withAttributes: attrs)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 48, !hasMarkedText(), let onTabCycle {
            onTabCycle()
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76), !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if !flags.contains(.shift) && !flags.contains(.option) {
                onCommit?()
                return
            }
        }
        if event.keyCode == 53, !hasMarkedText() {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            onResign?()
        }
        return ok
    }
}

@MainActor
final class AnnotationCanvasView: NSView, NSTextViewDelegate {
    let cgImage: CGImage
    var annotations: [ScreenshotMarkup.Annotation] = [] {
        didSet { onChange?() }
    }
    var tool: EditorTool? {
        didSet {
            if tool != nil { selectedIndex = nil }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    var currentColor: NSColor = .systemRed
    var currentLineWidth: CGFloat = 4.5
    var fillEnabled = true
    var allowsWindowDrag = false
    var onChange: (() -> Void)?
    var onCropChange: (() -> Void)?
    var onClose: (() -> Void)?
    var displayScale: CGFloat = 1 {
        didSet { needsDisplay = true }
    }
    private var baseScale: CGFloat = 1
    private var imageOrigin: CGPoint = .zero

    var cropEditing = false
    private var cropRect: CGRect?
    private var cropDragHandle: ResizeHandleKind?
    private var cropDragOriginal: CGRect?
    private var cropMoveStart: CGPoint?
    private var cropDidChange = false

    private var undoStack: [[ScreenshotMarkup.Annotation]] = []
    private var draft: ScreenshotMarkup.Annotation?
    private var activeTextView: EditorTextView?
    private var activeTextShapeId: UUID?
    private var activeTextAnchor: ScreenshotMarkup.LabelAnchor = .top
    private var activeTextBadgeColor: NSColor?
    private var textTopAnchor: CGPoint?
    private var textMaxWidthPx: CGFloat = 0
    private var textFontPx: CGFloat = 36
    private var currentTextFontSize: CGFloat = 18
    private var editingTextIndex: Int?
    private var pendingTextEditIndex: Int?
    private var textResizeUndoAt: Date?
    private var selectedIndex: Int?
    private var moveIndex: Int?
    private var moveStart: CGPoint?
    private var moveOriginal: ScreenshotMarkup.Annotation?
    private var moveSnapshot: [ScreenshotMarkup.Annotation]?
    private var moveChanged = false
    private var resizeIndex: Int?
    private var resizeHandle: ResizeHandleKind?
    private var resizeOriginal: ScreenshotMarkup.Annotation?
    private var resizeSnapshot: [ScreenshotMarkup.Annotation]?
    private var resizeChanged = false
    private var windowDragStart: (mouse: NSPoint, origin: NSPoint)?

    private(set) var ocrMode = false
    private var ocrLines: [OCRLine] = []
    private var selectedOCRIDs: Set<UUID> = []
    private var hoveredOCRIDs: Set<UUID> = []
    private var hoverOCRID: UUID?
    private var ocrTracking: NSTrackingArea?
    var onHoverOCRLine: ((UUID?) -> Void)?
    var onFocusOCRLine: ((UUID) -> Void)?

    struct TranslationPlacement {
        let rect: NSRect
        let text: String
        let sourceText: String
    }
    private var translationBubbles: [TranslationBubble] = []
    private var translationPlacements: [TranslationPlacement] = []
    var hasTranslations: Bool { !translationBubbles.isEmpty }
    var translationData: [TranslationBubble] { translationBubbles }
    var onCopyTranslation: ((String) -> Void)?
    var onBubbleRightClick: ((NSEvent, TranslationPlacement) -> Void)?

    var isEditingText: Bool { activeTextView != nil }
    var hasEditableText: Bool {
        if activeTextView != nil { return true }
        guard let index = selectedIndex, annotations.indices.contains(index) else { return false }
        return annotations[index].kind == .text
    }
    var canUndo: Bool { !undoStack.isEmpty }
    var zoomPercent: Int { Int(((displayScale / max(0.0001, baseScale)) * 100).rounded()) }

    var currentScale: CGFloat { displayScale }
    var zoomBaseScale: CGFloat { baseScale }
    var currentImageOrigin: CGPoint { imageOrigin }

    var hasActiveCrop: Bool {
        guard let cropRect else { return false }
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        return cropRect.minX > 0.5 || cropRect.minY > 0.5 || cropRect.maxX < imgW - 0.5 || cropRect.maxY < imgH - 0.5
    }

    var activeTextViewForTest: NSTextView? { activeTextView }

    func cropRectForTest(_ rect: CGRect) {
        cropRect = rect
    }

    func toggleCropRect() {
        commitText()
        cropEditing.toggle()
        if cropEditing, cropRect == nil {
            cropRect = CGRect(x: 0, y: 0, width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        }
        cropDragHandle = nil
        cropDragOriginal = nil
        cropMoveStart = nil
        cropDidChange = false
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func configureCropRect(_ rect: CGRect?) {
        guard let rect else {
            cropRect = nil
            return
        }
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        let clamped = rect.intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        guard !clamped.isNull, clamped.width >= 12, clamped.height >= 12 else {
            cropRect = nil
            return
        }
        if clamped.width >= imgW - 2 && clamped.height >= imgH - 2 {
            cropRect = nil
        } else {
            cropRect = clamped
        }
        needsDisplay = true
    }

    func cropRectInBottomLeftPixels() -> CGRect? {
        guard let cropRect else { return nil }
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        if cropRect.minX <= 0.5, cropRect.minY <= 0.5, cropRect.maxX >= imgW - 0.5, cropRect.maxY >= imgH - 0.5 {
            return nil
        }
        return cropRect
    }

    func exportCropTopLeftPixels(imageWidth: Int, imageHeight: Int) -> CGRect? {
        guard let cropRect else { return nil }
        let imgW = CGFloat(imageWidth)
        let imgH = CGFloat(imageHeight)
        if cropRect.minX <= 0.5, cropRect.minY <= 0.5, cropRect.maxX >= imgW - 0.5, cropRect.maxY >= imgH - 0.5 {
            return nil
        }
        let x = max(0, min(CGFloat(imageWidth - 1), cropRect.minX.rounded()))
        let w = max(1, min(CGFloat(imageWidth) - x, cropRect.width.rounded()))
        let h = max(1, min(CGFloat(imageHeight), cropRect.height.rounded()))
        let topY = max(0, min(CGFloat(imageHeight) - h, (CGFloat(imageHeight) - cropRect.maxY).rounded()))
        return CGRect(x: x, y: topY, width: w, height: h)
    }

    func configureZoom(baseScale: CGFloat) {
        self.baseScale = max(0.0001, baseScale)
        displayScale = self.baseScale
        centerImage()
    }

    func restoreView(scale: CGFloat, origin: CGPoint) {
        displayScale = max(0.0001, scale)
        imageOrigin = origin
        needsDisplay = true
    }

    func zoom(by factor: CGFloat, anchor: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        commitText()
        let scale = max(0.0001, displayScale)
        let newScale = min(max(scale * factor, baseScale * 0.2), baseScale * 10)
        let imageX = (anchor.x - imageOrigin.x) / scale
        let imageY = (anchor.y - imageOrigin.y) / scale
        displayScale = newScale
        imageOrigin = CGPoint(x: anchor.x - imageX * newScale, y: anchor.y - imageY * newScale)
        clampOrigin()
        needsDisplay = true
    }

    func resetZoom() {
        commitText()
        displayScale = baseScale
        centerImage()
        needsDisplay = true
    }

    func adjustTextSize(by factor: CGFloat) -> CGFloat? {
        guard factor.isFinite, factor > 0 else { return nil }
        let scale = max(0.0001, displayScale)
        if let tv = activeTextView {
            let currentView = tv.font?.pointSize ?? currentTextFontSize
            let nextView = min(max(currentView * factor, 10), 240)
            textFontPx = nextView / scale
            let fontWeight: NSFont.Weight = activeTextShapeId != nil ? .regular : .semibold
            let font = NSFont.systemFont(ofSize: nextView, weight: fontWeight)
            tv.font = font
            tv.typingAttributes[.font] = font
            if let storage = tv.textStorage, storage.length > 0 {
                storage.addAttribute(.font, value: font, range: NSRange(location: 0, length: storage.length))
            }
            relayoutActiveTextView()
            if editingTextIndex == nil, activeTextShapeId == nil {
                currentTextFontSize = nextView
            }
            needsDisplay = true
            return nextView
        }
        if let index = selectedIndex, annotations.indices.contains(index), annotations[index].kind == .text {
            let original = annotations[index]
            let currentView = original.fontSize * scale
            let nextView = min(max(currentView * factor, 10), 240)
            let now = Date()
            if textResizeUndoAt == nil || now.timeIntervalSince(textResizeUndoAt!) > 0.6 {
                undoStack.append(annotations)
                textResizeUndoAt = now
            }
            annotations[index].fontSize = nextView / scale
            if annotations[index].attachedId != nil {
                repositionSingleAttachedLabel(at: index)
            }
            currentTextFontSize = nextView
            needsDisplay = true
            onChange?()
            return nextView
        }
        return nil
    }

    func pan(by delta: CGSize) {
        imageOrigin.x += delta.width
        imageOrigin.y += delta.height
        clampOrigin()
        needsDisplay = true
    }

    private func centerImage() {
        let width = CGFloat(cgImage.width) * displayScale
        let height = CGFloat(cgImage.height) * displayScale
        imageOrigin = CGPoint(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2)
    }

    private func clampOrigin() {
        let width = CGFloat(cgImage.width) * displayScale
        let height = CGFloat(cgImage.height) * displayScale
        if width <= bounds.width {
            imageOrigin.x = (bounds.width - width) / 2
        } else {
            imageOrigin.x = min(0, max(bounds.width - width, imageOrigin.x))
        }
        if height <= bounds.height {
            imageOrigin.y = (bounds.height - height) / 2
        } else {
            imageOrigin.y = min(0, max(bounds.height - height, imageOrigin.y))
        }
    }

    init(cgImage: CGImage, frame: NSRect) {
        self.cgImage = cgImage
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }

    override func resetCursorRects() {
        if ocrMode {
            addCursorRect(bounds, cursor: .arrow)
            return
        }
        let baseCursor: NSCursor = tool == nil ? .arrow : .crosshair
        addCursorRect(bounds, cursor: baseCursor)
        guard cropEditing, let crop = cropRect else { return }
        let viewCrop = NSRect(
            x: imageOrigin.x + crop.minX * displayScale,
            y: imageOrigin.y + crop.minY * displayScale,
            width: crop.width * displayScale,
            height: crop.height * displayScale
        ).intersection(bounds)
        guard !viewCrop.isNull else { return }
        if tool == nil {
            addCursorRect(viewCrop, cursor: .openHand)
            let topEdge = NSRect(x: viewCrop.minX, y: viewCrop.maxY - 5, width: viewCrop.width, height: 10).intersection(bounds)
            let botEdge = NSRect(x: viewCrop.minX, y: viewCrop.minY - 5, width: viewCrop.width, height: 10).intersection(bounds)
            let leftEdge = NSRect(x: viewCrop.minX - 5, y: viewCrop.minY, width: 10, height: viewCrop.height).intersection(bounds)
            let rightEdge = NSRect(x: viewCrop.maxX - 5, y: viewCrop.minY, width: 10, height: viewCrop.height).intersection(bounds)
            if !topEdge.isNull { addCursorRect(topEdge, cursor: .resizeUpDown) }
            if !botEdge.isNull { addCursorRect(botEdge, cursor: .resizeUpDown) }
            if !leftEdge.isNull { addCursorRect(leftEdge, cursor: .resizeLeftRight) }
            if !rightEdge.isNull { addCursorRect(rightEdge, cursor: .resizeLeftRight) }
        }
        for handle in cropHandles(for: crop) {
            let hx = imageOrigin.x + handle.point.x * displayScale
            let hy = imageOrigin.y + handle.point.y * displayScale
            let rect = NSRect(x: hx - 8, y: hy - 8, width: 16, height: 16).intersection(bounds)
            guard !rect.isNull else { continue }
            let cursor: NSCursor = switch handle.kind {
            case .left, .right: .resizeLeftRight
            case .top, .bottom: .resizeUpDown
            default: .crosshair
            }
            addCursorRect(rect, cursor: cursor)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ocrTracking { removeTrackingArea(ocrTracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        ocrTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard ocrMode else { return }
        let point = convert(event.locationInWindow, from: nil)
        let next = ocrLineID(at: point)
        if next != hoverOCRID {
            hoverOCRID = next
            hoveredOCRIDs = next.map { [$0] } ?? []
            onHoverOCRLine?(next)
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard hoverOCRID != nil || !hoveredOCRIDs.isEmpty else { return }
        hoverOCRID = nil
        hoveredOCRIDs.removeAll()
        onHoverOCRLine?(nil)
        needsDisplay = true
    }

    func enterOCRMode(lines: [OCRLine]) {
        commitText()
        ocrLines = lines
        ocrMode = true
        selectedOCRIDs.removeAll()
        hoveredOCRIDs.removeAll()
        hoverOCRID = nil
        window?.acceptsMouseMovedEvents = true
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    func exitOCRMode() {
        guard ocrMode else { return }
        ocrMode = false
        ocrLines = []
        selectedOCRIDs.removeAll()
        hoveredOCRIDs.removeAll()
        hoverOCRID = nil
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    func setOCRHighlights(selectedIDs: Set<UUID>, hoveredIDs: Set<UUID>) {
        guard ocrMode else { return }
        selectedOCRIDs = selectedIDs
        hoveredOCRIDs = hoveredIDs
        needsDisplay = true
    }

    func selectedOCRLines() -> [OCRLine] {
        guard ocrMode, !selectedOCRIDs.isEmpty else { return [] }
        return ocrLines.filter { selectedOCRIDs.contains($0.id) }
    }

    func setTranslationBubbles(_ bubbles: [TranslationBubble]) {
        translationBubbles = bubbles
        translationPlacements = []
        needsDisplay = true
    }

    func clearTranslations() {
        translationBubbles = []
        translationPlacements = []
        needsDisplay = true
    }

    private func ocrViewRect(for box: CGRect) -> NSRect {
        let width = CGFloat(cgImage.width) * displayScale
        let height = CGFloat(cgImage.height) * displayScale
        return NSRect(
            x: imageOrigin.x + box.minX * width,
            y: imageOrigin.y + box.minY * height,
            width: box.width * width,
            height: box.height * height
        )
    }

    private func ocrLineID(at point: NSPoint) -> UUID? {
        var best: UUID?
        var bestArea = CGFloat.greatestFiniteMagnitude
        for line in ocrLines {
            let rect = ocrViewRect(for: line.box).insetBy(dx: -3, dy: -2)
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

    private func drawOCROverlay() {
        guard ocrMode else { return }
        for line in ocrLines {
            let selected = selectedOCRIDs.contains(line.id)
            let hovered = hoveredOCRIDs.contains(line.id) || hoverOCRID == line.id
            guard selected || hovered else { continue }
            let rect = ocrViewRect(for: line.box).insetBy(dx: -2, dy: -1.5)
            guard rect.width > 1, rect.height > 1 else { continue }
            let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            if selected {
                NSColor.controlAccentColor.withAlphaComponent(0.22).setFill()
                NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
                path.fill()
                path.lineWidth = 1.25
                path.stroke()
            } else {
                NSColor.controlAccentColor.withAlphaComponent(0.13).setFill()
                NSColor.controlAccentColor.withAlphaComponent(0.60).setStroke()
                path.fill()
                path.lineWidth = 1.0
                path.stroke()
            }
        }
    }

    private func layoutTranslationPlacements(areaOverride: NSRect? = nil, requireCleanFit: Bool = false) -> [TranslationPlacement] {
        guard !translationBubbles.isEmpty else { return [] }
        let area = areaOverride ?? bounds
        let safeRect = area.insetBy(dx: 4, dy: 4)
        guard safeRect.width > 20, safeRect.height > 20 else { return [] }
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let paddingX: CGFloat = 8
        let paddingY: CGFloat = 5
        let gap: CGFloat = 5
        let maxBubbleWidth = min(320, max(160, area.width - 16))
        var occupied: [NSRect] = translationBubbles.map { ocrViewRect(for: $0.box).insetBy(dx: -2, dy: -2) }
        var placements: [TranslationPlacement] = []

        for bubble in translationBubbles {
            let attributed = NSAttributedString(
                string: bubble.text,
                attributes: [.font: font, .foregroundColor: NSColor.labelColor]
            )
            let naturalWidth = attributed.boundingRect(
                with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).width
            let sourceRect = ocrViewRect(for: bubble.box)
            let width = max(60, min(max(sourceRect.width, ceil(naturalWidth) + paddingX * 2), maxBubbleWidth))
            let textWidth = max(20, width - paddingX * 2)
            let textHeight = ceil(attributed.boundingRect(
                with: NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).height)
            let height = textHeight + paddingY * 2

            let candidates: [NSRect] = [
                NSRect(x: sourceRect.minX, y: sourceRect.minY - height - gap, width: width, height: height),
                NSRect(x: sourceRect.minX, y: sourceRect.maxY + gap, width: width, height: height),
                NSRect(x: sourceRect.maxX + gap, y: sourceRect.midY - height / 2, width: width, height: height),
                NSRect(x: sourceRect.minX - width - gap, y: sourceRect.midY - height / 2, width: width, height: height),
            ]
            func fits(_ rect: NSRect) -> Bool {
                guard safeRect.contains(rect) else { return false }
                return !occupied.contains { $0.intersects(rect.insetBy(dx: -1, dy: -1)) }
            }
            var chosen = candidates.first(where: fits)
            if chosen == nil {
                if requireCleanFit { return [] }
                var best = candidates[0]
                var bestScore = CGFloat.greatestFiniteMagnitude
                for candidate in candidates {
                    var rect = candidate
                    rect.origin.x = min(max(rect.origin.x, safeRect.minX), max(safeRect.minX, safeRect.maxX - rect.width))
                    rect.origin.y = min(max(rect.origin.y, safeRect.minY), max(safeRect.minY, safeRect.maxY - rect.height))
                    var score: CGFloat = safeRect.contains(rect) ? 0 : 10_000
                    for existing in occupied {
                        let overlap = existing.intersection(rect)
                        if !overlap.isNull {
                            score += overlap.width * overlap.height
                        }
                    }
                    if score < bestScore {
                        bestScore = score
                        best = rect
                    }
                }
                chosen = best
            }
            guard let rect = chosen else { continue }
            placements.append(TranslationPlacement(rect: rect, text: bubble.text, sourceText: bubble.sourceText))
            occupied.append(rect)
        }
        return placements
    }

    func requiredTranslationMargins(for bubbles: [TranslationBubble]) -> (side: CGFloat, top: CGFloat) {
        let saved = translationBubbles
        translationBubbles = bubbles
        defer { translationBubbles = saved }
        let candidates: [(CGFloat, CGFloat)] = [
            (0, 0), (0, 32), (0, 64), (0, 96),
            (32, 64), (64, 64), (64, 96), (96, 96),
            (120, 96), (160, 120), (200, 120),
        ]
        for (side, top) in candidates {
            let area = NSRect(
                x: bounds.minX - side,
                y: bounds.minY,
                width: bounds.width + side * 2,
                height: bounds.height + top
            )
            let placements = layoutTranslationPlacements(areaOverride: area, requireCleanFit: true)
            if placements.count == bubbles.count {
                return (side, top)
            }
        }
        return (200, 120)
    }

    private func drawTranslationBubbles() {
        let placements = layoutTranslationPlacements()
        translationPlacements = placements
        guard !placements.isEmpty else { return }
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        for placement in placements {
            let rect = placement.rect
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = 4
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.controlAccentColor.withAlphaComponent(0.65).setStroke()
            path.lineWidth = 1
            path.stroke()
            let attributed = NSAttributedString(
                string: placement.text,
                attributes: [.font: font, .foregroundColor: NSColor.labelColor]
            )
            let textRect = NSRect(x: rect.minX + 8, y: rect.minY + 5, width: rect.width - 16, height: rect.height - 10)
            attributed.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }

    private func translationBubble(at point: NSPoint) -> String? {
        translationPlacement(at: point)?.text
    }

    private func translationPlacement(at point: NSPoint) -> TranslationPlacement? {
        let placements = layoutTranslationPlacements()
        translationPlacements = placements
        return placements.last { $0.rect.contains(point) }
    }

    override func rightMouseDown(with event: NSEvent) {
        if showAnnotationMenu(event: event) {
            return
        }
        if tool == nil, !translationBubbles.isEmpty {
            let point = convert(event.locationInWindow, from: nil)
            if let placement = translationPlacement(at: point) {
                onBubbleRightClick?(event, placement)
                return
            }
        }
        super.rightMouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clip(to: bounds)
        ctx.translateBy(x: imageOrigin.x, y: imageOrigin.y)
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(
            x: 0,
            y: 0,
            width: CGFloat(cgImage.width) * displayScale,
            height: CGFloat(cgImage.height) * displayScale
        ))
        for (index, annotation) in annotations.enumerated() {
            if editingTextIndex == index { continue }
            ScreenshotMarkup.draw(annotation, in: ctx, scale: displayScale)
        }
        if let draft {
            ScreenshotMarkup.draw(draft, in: ctx, scale: displayScale)
        }
        if cropEditing, let cropRect {
            drawCropOverlay(cropRect, in: ctx)
        } else {
            drawImageBoundary(in: ctx)
        }
        if let selectedIndex {
            drawSelectionOutline(index: selectedIndex, in: ctx)
        }
        ctx.restoreGState()
        if ocrMode {
            drawOCROverlay()
        }
        if !translationBubbles.isEmpty {
            drawTranslationBubbles()
        }
    }

    private func drawCropOverlay(_ crop: CGRect, in ctx: CGContext) {
        let imgRect = CGRect(
            x: 0,
            y: 0,
            width: CGFloat(cgImage.width) * displayScale,
            height: CGFloat(cgImage.height) * displayScale
        )
        let viewCrop = CGRect(
            x: crop.minX * displayScale,
            y: crop.minY * displayScale,
            width: crop.width * displayScale,
            height: crop.height * displayScale
        )
        ctx.saveGState()
        ctx.beginPath()
        ctx.addRect(imgRect)
        ctx.addRect(viewCrop)
        ctx.clip(using: .evenOdd)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.58).cgColor)
        ctx.fill(imgRect)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(2)
        ctx.stroke(viewCrop)
        let handlePts = [
            CGPoint(x: viewCrop.minX, y: viewCrop.maxY),
            CGPoint(x: viewCrop.midX, y: viewCrop.maxY),
            CGPoint(x: viewCrop.maxX, y: viewCrop.maxY),
            CGPoint(x: viewCrop.maxX, y: viewCrop.midY),
            CGPoint(x: viewCrop.maxX, y: viewCrop.minY),
            CGPoint(x: viewCrop.midX, y: viewCrop.minY),
            CGPoint(x: viewCrop.minX, y: viewCrop.minY),
            CGPoint(x: viewCrop.minX, y: viewCrop.midY),
        ]
        for pt in handlePts {
            let dot = CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: dot)
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: dot)
        }
        if cropDragHandle != nil || cropMoveStart != nil {
            let sizeText = "\(Int(crop.width.rounded())) × \(Int(crop.height.rounded()))"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let ts = (sizeText as NSString).size(withAttributes: attrs)
            let lx = min(max(4, viewCrop.minX), max(4, imgRect.maxX - ts.width - 14))
            let ly = viewCrop.maxY + ts.height + 10 <= imgRect.maxY
                ? viewCrop.maxY + 6
                : max(4, viewCrop.maxY - ts.height - 8)
            let pill = CGRect(x: lx, y: ly, width: ts.width + 10, height: ts.height + 4)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
            ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 4, cornerHeight: 4, transform: nil))
            ctx.fillPath()
            (sizeText as NSString).draw(at: NSPoint(x: pill.minX + 5, y: pill.minY + 2), withAttributes: attrs)
        }
        ctx.restoreGState()
    }

    private func cropHandles(for crop: CGRect) -> [ResizeHandlePoint] {
        [
            ResizeHandlePoint(kind: .topLeft, point: CGPoint(x: crop.minX, y: crop.maxY)),
            ResizeHandlePoint(kind: .top, point: CGPoint(x: crop.midX, y: crop.maxY)),
            ResizeHandlePoint(kind: .topRight, point: CGPoint(x: crop.maxX, y: crop.maxY)),
            ResizeHandlePoint(kind: .right, point: CGPoint(x: crop.maxX, y: crop.midY)),
            ResizeHandlePoint(kind: .bottomRight, point: CGPoint(x: crop.maxX, y: crop.minY)),
            ResizeHandlePoint(kind: .bottom, point: CGPoint(x: crop.midX, y: crop.minY)),
            ResizeHandlePoint(kind: .bottomLeft, point: CGPoint(x: crop.minX, y: crop.minY)),
            ResizeHandlePoint(kind: .left, point: CGPoint(x: crop.minX, y: crop.midY)),
        ]
    }

    private func cropHandleHit(at point: CGPoint, allowEdges: Bool) -> ResizeHandleKind? {
        guard let crop = cropRect else { return nil }
        let scale = max(0.0001, displayScale)
        let radius = 10 / scale
        var best: (kind: ResizeHandleKind, distance: CGFloat)?
        for handle in cropHandles(for: crop) {
            let d = hypot(point.x - handle.point.x, point.y - handle.point.y)
            if d <= radius, best == nil || d < best!.distance {
                best = (handle.kind, d)
            }
        }
        if let best { return best.kind }
        guard allowEdges else { return nil }
        let edgeSlop = 6 / scale
        let withinX = point.x >= crop.minX - edgeSlop && point.x <= crop.maxX + edgeSlop
        let withinY = point.y >= crop.minY - edgeSlop && point.y <= crop.maxY + edgeSlop
        if withinX && abs(point.y - crop.maxY) <= edgeSlop { return .top }
        if withinX && abs(point.y - crop.minY) <= edgeSlop { return .bottom }
        if withinY && abs(point.x - crop.minX) <= edgeSlop { return .left }
        if withinY && abs(point.x - crop.maxX) <= edgeSlop { return .right }
        return nil
    }

    private func drawImageBoundary(in ctx: CGContext) {
        let rect = CGRect(
            x: 0,
            y: 0,
            width: CGFloat(cgImage.width) * displayScale,
            height: CGFloat(cgImage.height) * displayScale
        )
        let lineWidth: CGFloat = 1.25
        let inset = rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        guard inset.width > 1, inset.height > 1 else { return }
        let colors = [
            NSColor(calibratedRed: 0.0, green: 0.78, blue: 1.0, alpha: 1).cgColor,
            NSColor(calibratedRed: 0.48, green: 0.36, blue: 1.0, alpha: 1).cgColor,
            NSColor(calibratedRed: 1.0, green: 0.27, blue: 0.72, alpha: 1).cgColor,
            NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.2, alpha: 1).cgColor,
            NSColor(calibratedRed: 0.0, green: 0.78, blue: 1.0, alpha: 1).cgColor,
        ] as CFArray
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.25, 0.5, 0.75, 1]) else {
            return
        }
        ctx.saveGState()
        ctx.setShadow(
            offset: .zero,
            blur: 5,
            color: NSColor(calibratedRed: 0.55, green: 0.35, blue: 1.0, alpha: 0.35).cgColor
        )
        ctx.setStrokeColor(NSColor(calibratedRed: 0.42, green: 0.52, blue: 1.0, alpha: 0.75).cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.stroke(inset)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addRect(inset)
        ctx.setLineWidth(lineWidth)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
        ctx.restoreGState()
    }

    private func imagePoint(for event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        let scale = max(0.0001, displayScale)
        return CGPoint(
            x: (point.x - imageOrigin.x) / scale,
            y: (point.y - imageOrigin.y) / scale
        )
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(0, point.x), CGFloat(cgImage.width)),
            y: min(max(0, point.y), CGFloat(cgImage.height))
        )
    }

    override func mouseDown(with event: NSEvent) {
        if ocrMode {
            let point = convert(event.locationInWindow, from: nil)
            if let id = ocrLineID(at: point) {
                onFocusOCRLine?(id)
                return
            }
            if allowsWindowDrag, let window {
                windowDragStart = (NSEvent.mouseLocation, window.frame.origin)
            }
            return
        }
        if activeTextView != nil {
            window?.makeFirstResponder(self)
            commitText()
            return
        }
        if tool == nil, !translationBubbles.isEmpty {
            let point = convert(event.locationInWindow, from: nil)
            if let text = translationBubble(at: point) {
                onCopyTranslation?(text)
                return
            }
        }
        window?.makeFirstResponder(self)
        pendingTextEditIndex = nil
        textResizeUndoAt = nil
        let anchorPoint = clamped(imagePoint(for: event))
        if event.clickCount == 2, let hit = hitIndex(at: anchorPoint) {
            let hitAnnotation = annotations[hit]
            if isAttachableShape(hitAnnotation.kind) {
                beginAttachedLabel(forShapeAt: hit)
                return
            }
            if hitAnnotation.kind == .text, hitAnnotation.attachedId != nil {
                beginEditingText(index: hit)
                return
            }
        }
        if let handle = handleHit(at: anchorPoint), let index = selectedIndex {
            startResizing(index: index, handle: handle)
            return
        }
        if cropEditing, let cropHandle = cropHandleHit(at: anchorPoint, allowEdges: tool == nil), let crop = cropRect {
            selectedIndex = nil
            cropDragHandle = cropHandle
            cropDragOriginal = crop
            cropMoveStart = nil
            cropDidChange = false
            needsDisplay = true
            return
        }
        if let index = hitIndex(at: anchorPoint) {
            var moveTarget = index
            var labelEditIndex: Int? = nil
            if annotations[index].kind == .text,
               let attachedId = annotations[index].attachedId,
               let parentIndex = shapeIndex(forId: attachedId) {
                moveTarget = parentIndex
                labelEditIndex = index
            } else if selectedIndex == index, annotations[index].kind == .text {
                labelEditIndex = index
            }
            startMoving(index: moveTarget, at: anchorPoint, selection: labelEditIndex ?? moveTarget)
            pendingTextEditIndex = labelEditIndex
            return
        }
        selectedIndex = nil
        activeResizeCleanup()
        if cropEditing, tool == nil, let crop = cropRect, crop.contains(anchorPoint) {
            cropDragHandle = nil
            cropDragOriginal = crop
            cropMoveStart = anchorPoint
            cropDidChange = false
            needsDisplay = true
            return
        }
        guard let activeTool = tool else {
            needsDisplay = true
            if allowsWindowDrag, let window {
                windowDragStart = (NSEvent.mouseLocation, window.frame.origin)
            }
            return
        }
        if activeTool == .text {
            beginText(at: anchorPoint)
            return
        }
        let lineWidth = max(1.2, currentLineWidth / max(0.0001, displayScale))
        var annotation = ScreenshotMarkup.Annotation(
            kind: activeTool.shapeKind,
            color: ScreenshotMarkup.staticColor(currentColor),
            lineWidth: lineWidth,
            start: anchorPoint,
            end: anchorPoint
        )
        annotation.filled = fillEnabled
        undoStack.append(annotations)
        if activeTool == .pen {
            annotation.points = [anchorPoint]
        }
        draft = annotation
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if let drag = windowDragStart, let window {
            dragOverlayWindow(window, from: drag.mouse, originStart: drag.origin)
            return
        }
        if let handle = cropDragHandle, let orig = cropDragOriginal {
            let point = clamped(imagePoint(for: event))
            let minSide = max(12, 12 / max(0.0001, displayScale))
            var left = orig.minX
            var right = orig.maxX
            var bottom = orig.minY
            var top = orig.maxY
            switch handle {
            case .topLeft:
                left = min(point.x, right - minSide)
                top = max(point.y, bottom + minSide)
            case .top:
                top = max(point.y, bottom + minSide)
            case .topRight:
                right = max(point.x, left + minSide)
                top = max(point.y, bottom + minSide)
            case .right:
                right = max(point.x, left + minSide)
            case .bottomRight:
                right = max(point.x, left + minSide)
                bottom = min(point.y, top - minSide)
            case .bottom:
                bottom = min(point.y, top - minSide)
            case .bottomLeft:
                left = min(point.x, right - minSide)
                bottom = min(point.y, top - minSide)
            case .left:
                left = min(point.x, right - minSide)
            case .arrowStart, .arrowEnd:
                break
            }
            cropRect = CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
            cropDidChange = true
            needsDisplay = true
            return
        }
        if let start = cropMoveStart, let orig = cropDragOriginal {
            let point = clamped(imagePoint(for: event))
            let dx = min(max(point.x - start.x, -orig.minX), CGFloat(cgImage.width) - orig.maxX)
            let dy = min(max(point.y - start.y, -orig.minY), CGFloat(cgImage.height) - orig.maxY)
            cropRect = orig.offsetBy(dx: dx, dy: dy)
            cropDidChange = true
            needsDisplay = true
            return
        }
        if resizeIndex != nil {
            guard let index = resizeIndex, let handle = resizeHandle, let original = resizeOriginal else { return }
            let point = clamped(imagePoint(for: event))
            if !resizeChanged {
                if let snapshot = resizeSnapshot {
                    undoStack.append(snapshot)
                }
                resizeChanged = true
            }
            annotations[index] = resized(original, handle: handle, to: point)
            repositionAttachedLabels(forItemAt: index)
            needsDisplay = true
            return
        }
        if moveIndex != nil {
            guard let index = moveIndex, let start = moveStart, let original = moveOriginal else { return }
            let point = clamped(imagePoint(for: event))
            var dx = point.x - start.x
            var dy = point.y - start.y
            let scale = max(0.0001, displayScale)
            if !moveChanged {
                guard hypot(dx, dy) * scale >= 1.5 else { return }
                pendingTextEditIndex = nil
                if let snapshot = moveSnapshot {
                    undoStack.append(snapshot)
                }
                moveChanged = true
            }
            var box = boundingBox(of: original)
            if isAttachableShape(original.kind) {
                for label in annotations where label.kind == .text && label.attachedId == original.id {
                    box = box.union(boundingBox(of: label))
                }
            }
            let minDx = -box.minX
            let maxDx = max(minDx, CGFloat(cgImage.width) - box.maxX)
            dx = min(max(dx, minDx), maxDx)
            let minDy = -box.minY
            let maxDy = max(minDy, CGFloat(cgImage.height) - box.maxY)
            dy = min(max(dy, minDy), maxDy)
            annotations[index] = translated(original, dx: dx, dy: dy)
            repositionAttachedLabels(forItemAt: index)
            needsDisplay = true
            return
        }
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
        if windowDragStart != nil {
            windowDragStart = nil
            return
        }
        if cropDragHandle != nil || cropMoveStart != nil {
            cropDragHandle = nil
            cropDragOriginal = nil
            cropMoveStart = nil
            if cropDidChange {
                cropDidChange = false
                window?.invalidateCursorRects(for: self)
                onCropChange?()
            }
            needsDisplay = true
            return
        }
        if resizeIndex != nil {
            activeResizeCleanup()
            needsDisplay = true
            return
        }
        if moveIndex != nil {
            let pendingEdit = pendingTextEditIndex
            let moved = moveChanged
            moveIndex = nil
            moveStart = nil
            moveOriginal = nil
            moveSnapshot = nil
            moveChanged = false
            pendingTextEditIndex = nil
            if !moved, let pendingEdit, annotations.indices.contains(pendingEdit), annotations[pendingEdit].kind == .text {
                beginEditingText(index: pendingEdit)
                return
            }
            needsDisplay = true
            return
        }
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

    private func startMoving(index: Int, at point: CGPoint, selection: Int? = nil) {
        activeResizeCleanup()
        selectedIndex = selection ?? index
        moveIndex = index
        moveStart = point
        moveOriginal = annotations[index]
        moveSnapshot = annotations
        moveChanged = false
        needsDisplay = true
    }

    private func startResizing(index: Int, handle: ResizeHandleKind) {
        moveIndex = nil
        moveStart = nil
        moveOriginal = nil
        moveSnapshot = nil
        moveChanged = false
        selectedIndex = index
        resizeIndex = index
        resizeHandle = handle
        resizeOriginal = annotations[index]
        resizeSnapshot = annotations
        resizeChanged = false
        needsDisplay = true
    }

    private func activeResizeCleanup() {
        resizeIndex = nil
        resizeHandle = nil
        resizeOriginal = nil
        resizeSnapshot = nil
        resizeChanged = false
    }

    private func resizeHandles(for annotation: ScreenshotMarkup.Annotation) -> [ResizeHandlePoint] {
        switch annotation.kind {
        case .rectangle, .ellipse:
            let rect = rectBetween(annotation.start, annotation.end)
            let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
            let midX = rect.midX, midY = rect.midY
            return [
                ResizeHandlePoint(kind: .topLeft, point: CGPoint(x: minX, y: maxY)),
                ResizeHandlePoint(kind: .top, point: CGPoint(x: midX, y: maxY)),
                ResizeHandlePoint(kind: .topRight, point: CGPoint(x: maxX, y: maxY)),
                ResizeHandlePoint(kind: .right, point: CGPoint(x: maxX, y: midY)),
                ResizeHandlePoint(kind: .bottomRight, point: CGPoint(x: maxX, y: minY)),
                ResizeHandlePoint(kind: .bottom, point: CGPoint(x: midX, y: minY)),
                ResizeHandlePoint(kind: .bottomLeft, point: CGPoint(x: minX, y: minY)),
                ResizeHandlePoint(kind: .left, point: CGPoint(x: minX, y: midY)),
            ]
        case .arrow:
            return [
                ResizeHandlePoint(kind: .arrowStart, point: annotation.start),
                ResizeHandlePoint(kind: .arrowEnd, point: annotation.end),
            ]
        case .text:
            let rect = boundingBox(of: annotation)
            let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
            let midX = rect.midX, midY = rect.midY
            return [
                ResizeHandlePoint(kind: .topLeft, point: CGPoint(x: minX, y: maxY)),
                ResizeHandlePoint(kind: .top, point: CGPoint(x: midX, y: maxY)),
                ResizeHandlePoint(kind: .topRight, point: CGPoint(x: maxX, y: maxY)),
                ResizeHandlePoint(kind: .right, point: CGPoint(x: maxX, y: midY)),
                ResizeHandlePoint(kind: .bottomRight, point: CGPoint(x: maxX, y: minY)),
                ResizeHandlePoint(kind: .bottom, point: CGPoint(x: midX, y: minY)),
                ResizeHandlePoint(kind: .bottomLeft, point: CGPoint(x: minX, y: minY)),
                ResizeHandlePoint(kind: .left, point: CGPoint(x: minX, y: midY)),
            ]
        case .pen:
            return []
        }
    }

    private func handleHit(at point: CGPoint) -> ResizeHandleKind? {
        guard let index = selectedIndex, annotations.indices.contains(index) else { return nil }
        let scale = max(0.0001, displayScale)
        let radius = 9 / scale
        var best: (kind: ResizeHandleKind, distance: CGFloat)?
        for handle in resizeHandles(for: annotations[index]) {
            let distance = hypot(point.x - handle.point.x, point.y - handle.point.y)
            if distance <= radius, best == nil || distance < best!.distance {
                best = (handle.kind, distance)
            }
        }
        return best?.kind
    }

    private func resized(_ annotation: ScreenshotMarkup.Annotation, handle: ResizeHandleKind, to point: CGPoint) -> ScreenshotMarkup.Annotation {
        var copy = annotation
        let scale = max(0.0001, displayScale)
        if annotation.kind == .text, handle != .arrowStart, handle != .arrowEnd {
            let box = boundingBox(of: annotation)
            let minSide = max(4, 12 / scale)
            var left = box.minX
            var right = box.maxX
            var bottom = box.minY
            var top = box.maxY
            let x = min(max(0, point.x), CGFloat(cgImage.width))
            let y = min(max(0, point.y), CGFloat(cgImage.height))
            switch handle {
            case .topLeft:
                left = min(x, right - minSide)
                top = max(y, bottom + minSide)
            case .top:
                top = max(y, bottom + minSide)
            case .topRight:
                right = max(x, left + minSide)
                top = max(y, bottom + minSide)
            case .right:
                right = max(x, left + minSide)
            case .bottomRight:
                right = max(x, left + minSide)
                bottom = min(y, top - minSide)
            case .bottom:
                bottom = min(y, top - minSide)
            case .bottomLeft:
                left = min(x, right - minSide)
                bottom = min(y, top - minSide)
            case .left:
                left = min(x, right - minSide)
            default:
                break
            }
            let widthRatio = max(minSide, right - left) / max(0.001, box.width)
            let heightRatio = max(minSide, top - bottom) / max(0.001, box.height)
            let factor: CGFloat
            switch handle {
            case .left, .right:
                factor = widthRatio
            case .top, .bottom:
                factor = heightRatio
            default:
                factor = (widthRatio + heightRatio) / 2
            }
            let minFont = 10 / scale
            let maxFont = 240 / scale
            let newFont = min(max(annotation.fontSize * factor, minFont), maxFont)
            let actual = newFont / max(0.001, annotation.fontSize)
            let scaledWidth = box.width * actual
            let scaledHeight = box.height * actual
            var newLeft = box.minX
            var newBottom = box.minY
            switch handle {
            case .left, .topLeft, .bottomLeft:
                newLeft = box.maxX - scaledWidth
            default:
                break
            }
            switch handle {
            case .bottom, .bottomLeft, .bottomRight:
                newBottom = box.maxY - scaledHeight
            default:
                break
            }
            copy.fontSize = newFont
            if copy.maxWidth > 0 {
                copy.maxWidth *= actual
            }
            copy.start = CGPoint(x: newLeft, y: newBottom)
            return copy
        }
        let minSide = max(2, 6 / scale)
        switch handle {
        case .arrowStart:
            copy.start = point
        case .arrowEnd:
            copy.end = point
        default:
            let rect = rectBetween(annotation.start, annotation.end)
            var left = rect.minX
            var right = rect.maxX
            var bottom = rect.minY
            var top = rect.maxY
            let x = min(max(0, point.x), CGFloat(cgImage.width))
            let y = min(max(0, point.y), CGFloat(cgImage.height))
            switch handle {
            case .topLeft:
                left = min(x, right - minSide)
                top = max(y, bottom + minSide)
            case .top:
                top = max(y, bottom + minSide)
            case .topRight:
                right = max(x, left + minSide)
                top = max(y, bottom + minSide)
            case .right:
                right = max(x, left + minSide)
            case .bottomRight:
                right = max(x, left + minSide)
                bottom = min(y, top - minSide)
            case .bottom:
                bottom = min(y, top - minSide)
            case .bottomLeft:
                left = min(x, right - minSide)
                bottom = min(y, top - minSide)
            case .left:
                left = min(x, right - minSide)
            case .arrowStart, .arrowEnd:
                break
            }
            copy.start = CGPoint(x: left, y: bottom)
            copy.end = CGPoint(x: right, y: top)
        }
        return copy
    }

    private func rectBetween(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    private func textAttributes(fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)]
    }

    private func boundingBox(of annotation: ScreenshotMarkup.Annotation) -> CGRect {
        let scale = max(0.0001, displayScale)
        switch annotation.kind {
        case .rectangle, .ellipse:
            return rectBetween(annotation.start, annotation.end)
                .insetBy(dx: -annotation.lineWidth / 2, dy: -annotation.lineWidth / 2)
        case .arrow:
            let head = max(annotation.lineWidth * 3.4, 11 / scale)
            let pad = max(annotation.lineWidth / 2, head * 0.6)
            return rectBetween(annotation.start, annotation.end).insetBy(dx: -pad, dy: -pad)
        case .pen:
            guard let first = annotation.points.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for point in annotation.points {
                minX = min(minX, point.x)
                maxX = max(maxX, point.x)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
            }
            let pad = annotation.lineWidth / 2
            return CGRect(x: minX - pad, y: minY - pad, width: maxX - minX + pad * 2, height: maxY - minY + pad * 2)
        case .text:
            let weight: NSFont.Weight = annotation.attachedId != nil ? .regular : .semibold
            let size = ScreenshotMarkup.textSize(for: annotation.text, fontSize: annotation.fontSize, maxWidth: annotation.maxWidth, weight: weight)
            if annotation.attachedId != nil {
                let pad = ScreenshotMarkup.attachedLabelPadding(fontSize: annotation.fontSize)
                return CGRect(x: annotation.start.x - pad.x, y: annotation.start.y - pad.y, width: size.width + pad.x * 2, height: size.height + pad.y * 2)
            }
            return CGRect(origin: annotation.start, size: size)
        }
    }

    private func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        if lengthSquared <= 0.0001 {
            return hypot(point.x - a.x, point.y - a.y)
        }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        let projected = CGPoint(x: a.x + dx * t, y: a.y + dy * t)
        return hypot(point.x - projected.x, point.y - projected.y)
    }

    private func hitIndex(at point: CGPoint) -> Int? {
        let scale = max(0.0001, displayScale)
        let slop = 9 / scale
        for index in annotations.indices.reversed() {
            let annotation = annotations[index]
            switch annotation.kind {
            case .rectangle, .ellipse:
                let rect = rectBetween(annotation.start, annotation.end)
                let tolerance = max(slop, annotation.lineWidth / 2 + 5 / scale)
                let distanceToOutline: CGFloat
                if annotation.kind == .ellipse {
                    let rx = max(rect.width / 2, 0.001)
                    let ry = max(rect.height / 2, 0.001)
                    let nx = (point.x - rect.midX) / rx
                    let ny = (point.y - rect.midY) / ry
                    distanceToOutline = abs(sqrt(nx * nx + ny * ny) - 1) * min(rx, ry)
                } else {
                    let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
                    let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
                    let outside = hypot(dx, dy)
                    if outside > 0 {
                        distanceToOutline = outside
                    } else {
                        distanceToOutline = min(
                            point.x - rect.minX,
                            rect.maxX - point.x,
                            point.y - rect.minY,
                            rect.maxY - point.y
                        )
                    }
                }
                if distanceToOutline <= tolerance { return index }
            case .arrow:
                let tolerance = max(slop, annotation.lineWidth / 2 + 4 / scale)
                let head = max(annotation.lineWidth * 3.4, 11 / scale)
                let angle = atan2(annotation.end.y - annotation.start.y, annotation.end.x - annotation.start.x)
                let left = CGPoint(x: annotation.end.x - head * cos(angle - 0.5), y: annotation.end.y - head * sin(angle - 0.5))
                let right = CGPoint(x: annotation.end.x - head * cos(angle + 0.5), y: annotation.end.y - head * sin(angle + 0.5))
                if distance(from: point, toSegment: annotation.start, annotation.end) <= tolerance
                    || distance(from: point, toSegment: annotation.end, left) <= tolerance
                    || distance(from: point, toSegment: annotation.end, right) <= tolerance {
                    return index
                }
            case .pen:
                guard let first = annotation.points.first else { continue }
                let tolerance = max(slop, annotation.lineWidth / 2 + 3 / scale)
                if annotation.points.count == 1 {
                    if hypot(point.x - first.x, point.y - first.y) <= tolerance { return index }
                } else {
                    for i in 0..<(annotation.points.count - 1) {
                        if distance(from: point, toSegment: annotation.points[i], annotation.points[i + 1]) <= tolerance {
                            return index
                        }
                    }
                }
            case .text:
                let box = boundingBox(of: annotation).insetBy(dx: -6 / scale, dy: -6 / scale)
                if box.contains(point) { return index }
            }
        }
        return nil
    }

    private func translated(_ annotation: ScreenshotMarkup.Annotation, dx: CGFloat, dy: CGFloat) -> ScreenshotMarkup.Annotation {
        var copy = annotation
        copy.start.x += dx
        copy.start.y += dy
        copy.end.x += dx
        copy.end.y += dy
        if !copy.points.isEmpty {
            copy.points = copy.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        }
        return copy
    }

    private func drawSelectionOutline(index: Int, in ctx: CGContext) {
        guard annotations.indices.contains(index) else { return }
        let annotation = annotations[index]
        let box = boundingBox(of: annotation)
        let scale = max(0.0001, displayScale)
        let rect = CGRect(
            x: box.minX * scale,
            y: box.minY * scale,
            width: box.width * scale,
            height: box.height * scale
        ).insetBy(dx: -4, dy: -4)
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [5, 4])
        ctx.stroke(rect)
        ctx.restoreGState()

        let handles = resizeHandles(for: annotation)
        guard !handles.isEmpty else { return }
        ctx.saveGState()
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(1.5)
        let size: CGFloat = 8
        for handle in handles {
            let point = CGPoint(x: handle.point.x * scale, y: handle.point.y * scale)
            let handleRect = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
            ctx.addPath(CGPath(roundedRect: handleRect, cornerWidth: 2, cornerHeight: 2, transform: nil))
            ctx.drawPath(using: .fillStroke)
        }
        ctx.restoreGState()
    }

    // MARK: - Attached label helpers & context menu

    private func isAttachableShape(_ kind: ScreenshotMarkup.ShapeKind) -> Bool {
        kind == .rectangle || kind == .ellipse
    }

    private func shapeIndex(forId id: UUID) -> Int? {
        annotations.firstIndex { $0.id == id && isAttachableShape($0.kind) }
    }

    private func shapeIndexFromToken(_ token: Any?) -> Int? {
        guard let raw = token as? String, let uuid = UUID(uuidString: raw) else { return nil }
        return shapeIndex(forId: uuid)
    }

    private func annotationIndexFromToken(_ token: Any?) -> Int? {
        guard let raw = token as? String, let uuid = UUID(uuidString: raw) else { return nil }
        return annotations.firstIndex { $0.id == uuid }
    }

    private func anchorFromPayload(_ token: Any?) -> (uuid: UUID, anchor: ScreenshotMarkup.LabelAnchor)? {
        guard let raw = token as? String else { return nil }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2, let uuid = UUID(uuidString: String(parts[0])),
              let rawValue = Int(parts[1]), let anchor = ScreenshotMarkup.LabelAnchor(rawValue: rawValue) else { return nil }
        return (uuid, anchor)
    }

    private func shapeBoxRect(_ shape: ScreenshotMarkup.Annotation) -> CGRect {
        rectBetween(shape.start, shape.end)
    }

    private func attachedLabelIndex(forShapeId id: UUID) -> Int? {
        annotations.firstIndex { $0.kind == .text && $0.attachedId == id }
    }

    private func repositionSingleAttachedLabel(at index: Int) {
        guard annotations.indices.contains(index),
              annotations[index].kind == .text,
              let attachedId = annotations[index].attachedId,
              let sIdx = shapeIndex(forId: attachedId) else { return }
        let shape = annotations[sIdx]
        let label = annotations[index]
        let placement = ScreenshotMarkup.attachedLabelPlacement(
            text: label.text,
            fontSize: label.fontSize,
            anchor: label.anchor,
            box: shapeBoxRect(shape),
            boxLineWidth: shape.lineWidth,
            imageSize: CGSize(width: cgImage.width, height: cgImage.height),
            displayScale: displayScale
        )
        annotations[index].start = placement.origin
        annotations[index].end = placement.origin
        annotations[index].maxWidth = placement.maxWidth
    }

    private func repositionAttachedLabels(forItemAt index: Int) {
        guard annotations.indices.contains(index) else { return }
        if annotations[index].kind == .text {
            repositionSingleAttachedLabel(at: index)
            return
        }
        guard isAttachableShape(annotations[index].kind) else { return }
        let shape = annotations[index]
        let box = shapeBoxRect(shape)
        for i in annotations.indices {
            let label = annotations[i]
            guard label.kind == .text, label.attachedId == shape.id else { continue }
            let placement = ScreenshotMarkup.attachedLabelPlacement(
                text: label.text,
                fontSize: label.fontSize,
                anchor: label.anchor,
                box: box,
                boxLineWidth: shape.lineWidth,
                imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                displayScale: displayScale
            )
            annotations[i].start = placement.origin
            annotations[i].end = placement.origin
            annotations[i].maxWidth = placement.maxWidth
        }
    }

    func beginAttachedLabel(forShapeAt shapeIndex: Int) {
        commitText()
        guard annotations.indices.contains(shapeIndex), isAttachableShape(annotations[shapeIndex].kind) else { return }
        let shape = annotations[shapeIndex]
        if let labelIndex = attachedLabelIndex(forShapeId: shape.id) {
            beginEditingText(index: labelIndex)
            return
        }
        let scale = max(0.0001, displayScale)
        let fontPx = currentTextFontSize / scale
        let placement = ScreenshotMarkup.attachedLabelPlacement(
            text: "",
            fontSize: fontPx,
            anchor: .top,
            box: shapeBoxRect(shape),
            boxLineWidth: shape.lineWidth,
            imageSize: CGSize(width: cgImage.width, height: cgImage.height),
            displayScale: scale
        )
        presentTextEditor(
            topAnchor: CGPoint(x: placement.origin.x, y: placement.origin.y + placement.size.height),
            initial: "",
            fontPx: fontPx,
            fieldFontSize: currentTextFontSize,
            color: ScreenshotMarkup.staticColor(shape.color),
            editingIndex: nil,
            attachedShapeId: shape.id,
            labelAnchor: .top
        )
    }

    private func cycleActiveTextAnchor() {
        activeTextAnchor = activeTextAnchor.next
        relayoutActiveTextView()
        needsDisplay = true
    }

    private func deleteAnnotationWithDependents(at index: Int) {
        guard annotations.indices.contains(index) else { return }
        let target = annotations[index]
        undoStack.append(annotations)
        if isAttachableShape(target.kind) {
            let shapeId = target.id
            annotations.removeAll { $0.id == shapeId || $0.attachedId == shapeId }
        } else {
            let targetId = target.id
            annotations.removeAll { $0.id == targetId }
        }
        selectedIndex = nil
        moveIndex = nil
        activeResizeCleanup()
        needsDisplay = true
        onChange?()
    }

    private func deleteLabelOnly(id: UUID) {
        guard let index = annotations.firstIndex(where: { $0.id == id && $0.kind == .text }) else { return }
        undoStack.append(annotations)
        annotations.remove(at: index)
        selectedIndex = nil
        needsDisplay = true
        onChange?()
    }

    private func setLabelAnchor(id: UUID, anchor: ScreenshotMarkup.LabelAnchor) {
        guard let index = annotations.firstIndex(where: { $0.id == id && $0.kind == .text }),
              annotations[index].anchor != anchor else { return }
        undoStack.append(annotations)
        annotations[index].anchor = anchor
        repositionSingleAttachedLabel(at: index)
        needsDisplay = true
        onChange?()
    }

    private func detachLabel(id: UUID) {
        guard let index = annotations.firstIndex(where: { $0.id == id && $0.attachedId != nil }) else { return }
        undoStack.append(annotations)
        annotations[index].attachedId = nil
        needsDisplay = true
        onChange?()
    }

    private func attachLabelToNearestShape(id: UUID) {
        guard let index = annotations.firstIndex(where: { $0.id == id && $0.kind == .text && $0.attachedId == nil }) else { return }
        let textBox = boundingBox(of: annotations[index])
        let textCenter = CGPoint(x: textBox.midX, y: textBox.midY)
        var best: (index: Int, distance: CGFloat)?
        for (i, item) in annotations.enumerated() where isAttachableShape(item.kind) {
            let r = shapeBoxRect(item)
            let dx = max(r.minX - textCenter.x, 0, textCenter.x - r.maxX)
            let dy = max(r.minY - textCenter.y, 0, textCenter.y - r.maxY)
            let dist = hypot(dx, dy)
            if best == nil || dist < best!.distance {
                best = (i, dist)
            }
        }
        guard let target = best else { return }
        let shape = annotations[target.index]
        let box = shapeBoxRect(shape)
        let anchor: ScreenshotMarkup.LabelAnchor
        if textCenter.x >= box.minX && textCenter.x <= box.maxX && textCenter.y >= box.minY && textCenter.y <= box.maxY {
            anchor = .inside
        } else if textCenter.y >= box.midY {
            anchor = .top
        } else {
            anchor = .bottom
        }

        undoStack.append(annotations)
        // 一个框只保留一条依附说明；原依附说明自动转为独立文字
        for j in annotations.indices where j != index && annotations[j].attachedId == shape.id {
            annotations[j].attachedId = nil
        }
        annotations[index].attachedId = shape.id
        annotations[index].anchor = anchor
        repositionSingleAttachedLabel(at: index)
        selectedIndex = index
        needsDisplay = true
        onChange?()
    }

    private func makeMenuItem(_ title: String, _ selector: Selector, token: Any? = nil, checked: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.representedObject = token
        item.state = checked ? .on : .off
        return item
    }

    private func makeAnchorSubmenu(labelId: UUID, current: ScreenshotMarkup.LabelAnchor) -> NSMenu {
        let menu = NSMenu()
        for anchor in ScreenshotMarkup.LabelAnchor.allCases {
            let token = "\(labelId.uuidString)|\(anchor.rawValue)"
            menu.addItem(makeMenuItem(anchor.menuTitle, #selector(menuSetAnchor(_:)), token: token, checked: current == anchor))
        }
        return menu
    }

    private func showAnnotationMenu(event: NSEvent) -> Bool {
        guard !ocrMode else { return false }
        let point = imagePoint(for: event)
        guard let hit = hitIndex(at: point) else { return false }
        if activeTextView != nil {
            commitText()
        }
        selectedIndex = hit
        needsDisplay = true

        let item = annotations[hit]
        let menu = NSMenu()
        let uuidToken = item.id.uuidString

        if isAttachableShape(item.kind) {
            let existingLabelIndex = attachedLabelIndex(forShapeId: item.id)
            if let labelIndex = existingLabelIndex {
                let label = annotations[labelIndex]
                menu.addItem(makeMenuItem("编辑依附说明", #selector(menuEditTextById(_:)), token: label.id.uuidString))
                let anchorItem = NSMenuItem(title: "依附说明位置", action: nil, keyEquivalent: "")
                anchorItem.submenu = makeAnchorSubmenu(labelId: label.id, current: label.anchor)
                menu.addItem(anchorItem)
                menu.addItem(makeMenuItem("说明转为独立文字", #selector(menuDetachLabel(_:)), token: label.id.uuidString))
                menu.addItem(makeMenuItem("删除依附说明", #selector(menuDeleteLabelOnly(_:)), token: label.id.uuidString))
            } else {
                menu.addItem(makeMenuItem("添加依附说明（双击框线也可以）", #selector(menuBeginAttachedLabel(_:)), token: uuidToken))
            }
            menu.addItem(.separator())
            let deleteTitle = existingLabelIndex != nil ? "删除框线及其依附说明" : "删除框线"
            menu.addItem(makeMenuItem(deleteTitle, #selector(menuDeleteWithDependents(_:)), token: uuidToken))
        } else if item.kind == .text {
            if item.attachedId != nil {
                menu.addItem(makeMenuItem("编辑依附说明", #selector(menuEditTextById(_:)), token: uuidToken))
                let anchorItem = NSMenuItem(title: "依附位置", action: nil, keyEquivalent: "")
                anchorItem.submenu = makeAnchorSubmenu(labelId: item.id, current: item.anchor)
                menu.addItem(anchorItem)
                menu.addItem(makeMenuItem("解除依附，转为独立文字", #selector(menuDetachLabel(_:)), token: uuidToken))
            } else {
                menu.addItem(makeMenuItem("编辑文字", #selector(menuEditTextById(_:)), token: uuidToken))
                let hasShape = annotations.contains { isAttachableShape($0.kind) }
                if hasShape {
                    menu.addItem(makeMenuItem("依附到最近的框线", #selector(menuAttachToNearestShape(_:)), token: uuidToken))
                }
            }
            menu.addItem(.separator())
            menu.addItem(makeMenuItem(item.attachedId != nil ? "删除依附说明" : "删除文字", #selector(menuDeleteLabelOnly(_:)), token: uuidToken))
        } else {
            menu.addItem(makeMenuItem("删除标注", #selector(menuDeleteWithDependents(_:)), token: uuidToken))
        }

        NSMenu.popUpContextMenu(menu, with: event, for: self)
        return true
    }

    @objc private func menuBeginAttachedLabel(_ sender: NSMenuItem) {
        if let index = shapeIndexFromToken(sender.representedObject) {
            beginAttachedLabel(forShapeAt: index)
        }
    }

    @objc private func menuEditTextById(_ sender: NSMenuItem) {
        if let index = annotationIndexFromToken(sender.representedObject) {
            beginEditingText(index: index)
        }
    }

    @objc private func menuSetAnchor(_ sender: NSMenuItem) {
        guard let payload = anchorFromPayload(sender.representedObject) else { return }
        setLabelAnchor(id: payload.uuid, anchor: payload.anchor)
    }

    @objc private func menuDetachLabel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let uuid = UUID(uuidString: raw) else { return }
        detachLabel(id: uuid)
    }

    @objc private func menuAttachToNearestShape(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let uuid = UUID(uuidString: raw) else { return }
        attachLabelToNearestShape(id: uuid)
    }

    @objc private func menuDeleteLabelOnly(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let uuid = UUID(uuidString: raw) else { return }
        deleteLabelOnly(id: uuid)
    }

    @objc private func menuDeleteWithDependents(_ sender: NSMenuItem) {
        if let index = annotationIndexFromToken(sender.representedObject) {
            deleteAnnotationWithDependents(at: index)
        }
    }

    private func beginText(at imagePoint: CGPoint) {
        commitText()
        let scale = max(0.0001, displayScale)
        let fontPx = currentTextFontSize / scale
        let lineH = ScreenshotMarkup.textSize(for: " ", fontSize: fontPx, maxWidth: 0).height
        presentTextEditor(
            topAnchor: CGPoint(x: imagePoint.x, y: imagePoint.y + lineH),
            initial: "",
            fontPx: fontPx,
            fieldFontSize: currentTextFontSize,
            color: ScreenshotMarkup.staticColor(currentColor),
            editingIndex: nil
        )
    }

    private func beginEditingText(index: Int) {
        commitText()
        guard annotations.indices.contains(index), annotations[index].kind == .text else { return }
        let annotation = annotations[index]
        let scale = max(0.0001, displayScale)
        if let attachedId = annotation.attachedId, let sIdx = shapeIndex(forId: attachedId) {
            let shape = annotations[sIdx]
            let placement = ScreenshotMarkup.attachedLabelPlacement(
                text: annotation.text,
                fontSize: annotation.fontSize,
                anchor: annotation.anchor,
                box: shapeBoxRect(shape),
                boxLineWidth: shape.lineWidth,
                imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                displayScale: scale
            )
            presentTextEditor(
                topAnchor: CGPoint(x: placement.origin.x, y: placement.origin.y + placement.size.height),
                initial: annotation.text,
                fontPx: annotation.fontSize,
                fieldFontSize: max(10, annotation.fontSize * scale),
                color: ScreenshotMarkup.staticColor(annotation.color),
                editingIndex: index,
                attachedShapeId: attachedId,
                labelAnchor: annotation.anchor
            )
            return
        }
        let box = boundingBox(of: annotation)
        let fieldFontSize = max(10, annotation.fontSize * displayScale)
        presentTextEditor(
            topAnchor: CGPoint(x: annotation.start.x, y: annotation.start.y + box.height),
            initial: annotation.text,
            fontPx: annotation.fontSize,
            fieldFontSize: fieldFontSize,
            color: ScreenshotMarkup.staticColor(annotation.color),
            editingIndex: index
        )
    }

    private func presentTextEditor(
        topAnchor: CGPoint,
        initial: String,
        fontPx: CGFloat,
        fieldFontSize: CGFloat,
        color: NSColor,
        editingIndex: Int?,
        attachedShapeId: UUID? = nil,
        labelAnchor: ScreenshotMarkup.LabelAnchor = .top
    ) {
        let scale = max(0.0001, displayScale)
        let viewX = min(max(4, imageOrigin.x + topAnchor.x * scale), max(4, bounds.width - 70))
        let adjustedAnchorX = (viewX - imageOrigin.x) / scale
        textTopAnchor = attachedShapeId == nil ? CGPoint(x: adjustedAnchorX, y: topAnchor.y) : topAnchor
        textFontPx = fontPx
        activeTextShapeId = attachedShapeId
        activeTextAnchor = labelAnchor
        activeTextBadgeColor = attachedShapeId != nil ? ScreenshotMarkup.staticColor(color) : nil
        moveIndex = nil
        moveStart = nil
        moveOriginal = nil
        moveSnapshot = nil
        moveChanged = false
        activeResizeCleanup()
        draft = nil
        editingTextIndex = editingIndex
        textMaxWidthPx = 0

        let fontWeight: NSFont.Weight = attachedShapeId != nil ? .regular : .semibold
        let font = NSFont.systemFont(ofSize: fieldFontSize, weight: fontWeight)
        let tv = EditorTextView(frame: NSRect(x: viewX, y: 0, width: 80, height: 24))
        tv.isRichText = false
        tv.importsGraphics = false
        if attachedShapeId != nil {
            tv.drawsBackground = false
            tv.wantsLayer = true
            tv.layer?.backgroundColor = ScreenshotMarkup.staticColor(color).cgColor
            tv.layer?.cornerRadius = 4
            tv.layer?.masksToBounds = true
        } else {
            tv.drawsBackground = false
            tv.backgroundColor = .clear
            tv.layer?.backgroundColor = nil
        }
        tv.isEditable = true
        tv.isSelectable = true
        tv.allowsUndo = true
        tv.usesFontPanel = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        tv.font = font
        tv.textColor = attachedShapeId != nil ? NSColor.white : color
        tv.insertionPointColor = attachedShapeId != nil ? NSColor.white : color
        tv.typingAttributes = [
            .font: font,
            .foregroundColor: attachedShapeId != nil ? NSColor.white : color,
        ]
        tv.string = initial
        tv.delegate = self
        tv.onCommit = { [weak self] in self?.commitText() }
        tv.onCancel = { [weak self] in self?.cancelText() }
        tv.onResign = { [weak self] in self?.commitText() }
        if attachedShapeId != nil {
            tv.onTabCycle = { [weak self] in self?.cycleActiveTextAnchor() }
        }

        addSubview(tv)
        activeTextView = tv
        relayoutActiveTextView()
        needsDisplay = true
        displayIfNeeded()
        window?.makeFirstResponder(tv)
        let length = (initial as NSString).length
        tv.setSelectedRange(NSRange(location: length, length: 0))
    }

    private func relayoutActiveTextView() {
        guard let tv = activeTextView, let topAnchor = textTopAnchor else { return }
        let scale = max(0.0001, displayScale)
        let fieldFontSize = max(10, textFontPx * scale)
        if let shapeId = activeTextShapeId, let sIdx = shapeIndex(forId: shapeId) {
            let shape = annotations[sIdx]
            let placement = ScreenshotMarkup.attachedLabelPlacement(
                text: tv.string,
                fontSize: textFontPx,
                anchor: activeTextAnchor,
                box: shapeBoxRect(shape),
                boxLineWidth: shape.lineWidth,
                imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                displayScale: scale
            )
            textMaxWidthPx = placement.maxWidth
            let insetX = max(0, placement.origin.x - placement.badgeRect.minX)
            let insetY = max(0, placement.origin.y - placement.badgeRect.minY)
            tv.textContainerInset = NSSize(width: insetX * scale, height: insetY * scale)
            tv.textContainer?.lineFragmentPadding = 0
            tv.textContainer?.widthTracksTextView = false
            tv.textContainer?.containerSize = NSSize(width: max(1, placement.maxWidth * scale), height: CGFloat.greatestFiniteMagnitude)
            let w = max(30, ceil(placement.badgeRect.width * scale))
            let h = max(24, ceil(placement.badgeRect.height * scale))
            let fx = imageOrigin.x + placement.badgeRect.minX * scale
            let fy = imageOrigin.y + placement.badgeRect.minY * scale
            tv.frame = NSRect(x: fx, y: fy, width: w, height: h)
            tv.layer?.cornerRadius = min(4 * scale, h / 3)
            tv.layer?.backgroundColor = (activeTextBadgeColor ?? annotations[sIdx].color).cgColor
            tv.needsDisplay = true
            return
        }
        let viewX = imageOrigin.x + topAnchor.x * scale
        let viewTopY = imageOrigin.y + topAnchor.y * scale
        let availableWidth = max(60, bounds.width - viewX - 6)
        let placeholderMin = ScreenshotMarkup.textSize(for: "输入文字", fontSize: fieldFontSize, maxWidth: 0).width + 8
        let text = tv.string
        let unwrapped = ScreenshotMarkup.textSize(for: text.isEmpty ? " " : text, fontSize: fieldFontSize, maxWidth: 0)

        let boxWidth: CGFloat
        let boxHeight: CGFloat
        if unwrapped.width + 6 <= availableWidth {
            textMaxWidthPx = 0
            tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            boxWidth = ceil(max(placeholderMin, unwrapped.width + 6))
            boxHeight = unwrapped.height
        } else {
            textMaxWidthPx = availableWidth / scale
            tv.textContainer?.containerSize = NSSize(width: availableWidth, height: CGFloat.greatestFiniteMagnitude)
            let wrapped = ScreenshotMarkup.textSize(for: text, fontSize: fieldFontSize, maxWidth: availableWidth)
            boxWidth = ceil(availableWidth)
            boxHeight = wrapped.height
        }
        let frameY = max(2, viewTopY - boxHeight)
        tv.frame = NSRect(x: viewX, y: frameY, width: boxWidth, height: boxHeight)
        tv.needsDisplay = true
    }

    func textDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTextView, tv === activeTextView else { return }
        relayoutActiveTextView()
    }

    func commitText() {
        guard let tv = activeTextView else { return }
        let rawText = tv.string
        let isEmpty = rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let scale = max(0.0001, displayScale)
        let start = CGPoint(
            x: (tv.frame.minX - imageOrigin.x) / scale,
            y: (tv.frame.minY - imageOrigin.y) / scale
        )
        let fontPx = textFontPx
        let maxW = textMaxWidthPx
        let color = ScreenshotMarkup.staticColor(tv.textColor ?? currentColor)
        let editingIndex = editingTextIndex
        let attachedShapeId = activeTextShapeId
        let committedAnchor = activeTextAnchor
        let committedBadgeColor = activeTextBadgeColor
        activeTextView = nil
        textTopAnchor = nil
        textMaxWidthPx = 0
        editingTextIndex = nil
        activeTextShapeId = nil
        activeTextAnchor = .top
        activeTextBadgeColor = nil
        tv.onCommit = nil
        tv.onCancel = nil
        tv.onResign = nil
        tv.onTabCycle = nil
        tv.delegate = nil
        tv.removeFromSuperview()

        if let index = editingIndex, annotations.indices.contains(index) {
            let original = annotations[index]
            if isEmpty {
                undoStack.append(annotations)
                annotations.remove(at: index)
                selectedIndex = nil
            } else if let shapeId = attachedShapeId,
                      let sIdx = shapeIndex(forId: shapeId),
                      sIdx != index {
                let shape = annotations[sIdx]
                let placement = ScreenshotMarkup.attachedLabelPlacement(
                    text: rawText,
                    fontSize: fontPx,
                    anchor: committedAnchor,
                    box: shapeBoxRect(shape),
                    boxLineWidth: shape.lineWidth,
                    imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                    displayScale: scale
                )
                let badgeColor = committedBadgeColor ?? ScreenshotMarkup.staticColor(shape.color)
                if rawText != original.text
                    || badgeColor != original.color
                    || abs(fontPx - original.fontSize) > 0.001
                    || original.anchor != committedAnchor
                    || abs(placement.origin.x - original.start.x) > 0.1
                    || abs(placement.origin.y - original.start.y) > 0.1 {
                    undoStack.append(annotations)
                    annotations[index].text = rawText
                    annotations[index].color = badgeColor
                    annotations[index].fontSize = fontPx
                    annotations[index].maxWidth = placement.maxWidth
                    annotations[index].start = placement.origin
                    annotations[index].end = placement.origin
                    annotations[index].anchor = committedAnchor
                    annotations[index].attachedId = shapeId
                    selectedIndex = index
                } else {
                    onChange?()
                }
            } else if rawText != original.text
                || color != original.color
                || abs(fontPx - original.fontSize) > 0.001
                || abs(maxW - original.maxWidth) > 0.5
                || abs(start.x - original.start.x) > 0.1
                || abs(start.y - original.start.y) > 0.1 {
                undoStack.append(annotations)
                annotations[index].text = rawText
                annotations[index].color = color
                annotations[index].fontSize = fontPx
                annotations[index].maxWidth = maxW
                annotations[index].start = start
                annotations[index].end = start
            } else {
                onChange?()
            }
        } else if !isEmpty, let shapeId = attachedShapeId, let sIdx = shapeIndex(forId: shapeId) {
            let shape = annotations[sIdx]
            let placement = ScreenshotMarkup.attachedLabelPlacement(
                text: rawText,
                fontSize: fontPx,
                anchor: committedAnchor,
                box: shapeBoxRect(shape),
                boxLineWidth: shape.lineWidth,
                imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                displayScale: scale
            )
            undoStack.append(annotations)
            let badgeColor = committedBadgeColor ?? ScreenshotMarkup.staticColor(shape.color)
            if let existingIdx = attachedLabelIndex(forShapeId: shapeId) {
                annotations[existingIdx].text = rawText
                annotations[existingIdx].color = badgeColor
                annotations[existingIdx].fontSize = fontPx
                annotations[existingIdx].maxWidth = placement.maxWidth
                annotations[existingIdx].start = placement.origin
                annotations[existingIdx].end = placement.origin
                annotations[existingIdx].anchor = committedAnchor
                selectedIndex = existingIdx
            } else {
                let annotation = ScreenshotMarkup.Annotation(
                    kind: .text,
                    color: badgeColor,
                    lineWidth: max(1, fontPx * 0.12),
                    start: placement.origin,
                    end: placement.origin,
                    text: rawText,
                    fontSize: fontPx,
                    maxWidth: placement.maxWidth,
                    attachedId: shapeId,
                    anchor: committedAnchor
                )
                annotations.append(annotation)
                selectedIndex = annotations.count - 1
            }
        } else if !isEmpty {
            undoStack.append(annotations)
            let annotation = ScreenshotMarkup.Annotation(
                kind: .text,
                color: color,
                lineWidth: max(1, fontPx * 0.12),
                start: start,
                end: start,
                text: rawText,
                fontSize: fontPx,
                maxWidth: maxW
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
        guard let tv = activeTextView else { return }
        activeTextView = nil
        textTopAnchor = nil
        textMaxWidthPx = 0
        editingTextIndex = nil
        activeTextShapeId = nil
        activeTextAnchor = .top
        activeTextBadgeColor = nil
        tv.onCommit = nil
        tv.onCancel = nil
        tv.onResign = nil
        tv.onTabCycle = nil
        tv.delegate = nil
        tv.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        annotations = previous
        selectedIndex = nil
        moveIndex = nil
        moveStart = nil
        moveOriginal = nil
        moveSnapshot = nil
        moveChanged = false
        textResizeUndoAt = nil
        activeResizeCleanup()
        needsDisplay = true
        onChange?()
    }

    func deleteLast() {
        let targetIndex: Int? = {
            if let index = selectedIndex, annotations.indices.contains(index) { return index }
            return annotations.indices.last
        }()
        guard let index = targetIndex else { return }
        let target = annotations[index]
        undoStack.append(annotations)
        if isAttachableShape(target.kind) {
            let shapeId = target.id
            annotations.removeAll { $0.id == shapeId || $0.attachedId == shapeId }
        } else {
            let targetId = target.id
            annotations.removeAll { $0.id == targetId }
        }
        selectedIndex = nil
        moveIndex = nil
        activeResizeCleanup()
        needsDisplay = true
        onChange?()
    }

    func updateActiveTextColor(_ color: NSColor) {
        guard let tv = activeTextView else { return }
        let resolved = ScreenshotMarkup.staticColor(color)
        if activeTextShapeId != nil {
            // 依附说明始终白字，调色板切换的是底牌颜色
            activeTextBadgeColor = resolved
            tv.layer?.backgroundColor = resolved.cgColor
            tv.textColor = .white
            tv.typingAttributes[.foregroundColor] = NSColor.white
            return
        }
        tv.textColor = resolved
        tv.insertionPointColor = resolved
        tv.typingAttributes[.foregroundColor] = resolved
        if let storage = tv.textStorage, storage.length > 0 {
            storage.addAttribute(.foregroundColor, value: resolved, range: NSRange(location: 0, length: storage.length))
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if activeTextView != nil {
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

private final class EditorPassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class EditorIconButton: NSButton {
    private var symbolName: String
    private var tooltipText: String
    private let secondary: Bool
    private let primary: Bool
    private let iconView = EditorPassthroughImageView()
    private var hovering = false
    private var tracking: NSTrackingArea?
    var selected = false {
        didSet {
            needsDisplay = true
            refreshIcon()
        }
    }
    override var isEnabled: Bool {
        didSet {
            needsDisplay = true
            refreshIcon()
        }
    }
    var onRightClick: ((NSEvent) -> Void)?

    init(symbolName: String, tooltip: String, isSecondary: Bool = false, primary: Bool = false) {
        self.symbolName = symbolName
        self.tooltipText = tooltip
        self.secondary = isSecondary
        self.primary = primary
        super.init(frame: .zero)
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
        toolTip = tooltip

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

    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick {
            onRightClick(event)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    func update(symbolName: String, tooltip: String) {
        guard self.symbolName != symbolName || tooltipText != tooltip else { return }
        self.symbolName = symbolName
        tooltipText = tooltip
        toolTip = tooltip
        refreshIcon()
    }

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

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
    }

    private func candidateSymbolNames(for name: String) -> [String] {
        switch name {
        case "arrow.uturn.backward":
            return ["arrow.uturn.backward", "arrow.counterclockwise"]
        case "translate":
            return ["translate", "character.bubble", "globe"]
        case "text.viewfinder":
            return ["text.viewfinder", "doc.text.viewfinder", "text.magnifyingglass"]
        default:
            return [name]
        }
    }

    private func refreshIcon() {
        let tint: NSColor
        if primary {
            tint = .white
        } else if !isEnabled {
            tint = NSColor.labelColor.withAlphaComponent(0.36)
        } else if selected {
            tint = .controlAccentColor
        } else if secondary {
            tint = .secondaryLabelColor
        } else {
            tint = .labelColor
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: primary ? .semibold : .medium)
        var resolved: NSImage?
        for name in candidateSymbolNames(for: symbolName) {
            if let base = NSImage(systemSymbolName: name, accessibilityDescription: tooltipText) {
                let configured = base.withSymbolConfiguration(configuration) ?? base
                configured.isTemplate = true
                resolved = configured
                break
            }
        }
        iconView.image = resolved
        iconView.contentTintColor = tint
    }

    override func draw(_ dirtyRect: NSRect) {
        if primary {
            let color = isHighlighted ? NSColor.controlAccentColor.withAlphaComponent(0.85) : NSColor.controlAccentColor
            color.setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2)).fill()
        } else if selected {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        } else if hovering || isHighlighted {
            NSColor.labelColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
    }
}

@MainActor
final class ColorPalettePopoverController: NSViewController {
    var onSelect: ((NSColor) -> Void)?
    private let colors: [NSColor]
    private let current: NSColor

    init(colors: [NSColor], current: NSColor) {
        self.colors = colors
        self.current = current
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 180, height: 176)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 176))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "选择颜色")
        title.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor
        stack.addArrangedSubview(title)

        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 8
        for row in 0..<2 {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.alignment = .centerY
            rowStack.spacing = 8
            for column in 0..<4 {
                let index = row * 4 + column
                guard colors.indices.contains(index) else { continue }
                let color = colors[index]
                let swatch = ColorSwatchButton(color: color, tooltip: "颜色")
                swatch.tag = index
                swatch.selected = color == current
                swatch.target = self
                swatch.action = #selector(swatchClicked(_:))
                swatch.translatesAutoresizingMaskIntoConstraints = false
                swatch.widthAnchor.constraint(equalToConstant: 28).isActive = true
                swatch.heightAnchor.constraint(equalToConstant: 28).isActive = true
                rowStack.addArrangedSubview(swatch)
            }
            grid.addArrangedSubview(rowStack)
        }
        stack.addArrangedSubview(grid)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalToConstant: 152).isActive = true

        let customRow = NSStackView()
        customRow.orientation = .horizontal
        customRow.alignment = .centerY
        customRow.spacing = 10
        let customLabel = NSTextField(labelWithString: "自定义颜色")
        customLabel.font = NSFont.systemFont(ofSize: 12)
        let well = NSColorWell()
        well.color = current
        well.colorWellStyle = .minimal
        well.target = self
        well.action = #selector(colorWellChanged(_:))
        well.translatesAutoresizingMaskIntoConstraints = false
        well.widthAnchor.constraint(equalToConstant: 36).isActive = true
        well.heightAnchor.constraint(equalToConstant: 24).isActive = true
        customRow.addArrangedSubview(customLabel)
        customRow.addArrangedSubview(well)
        stack.addArrangedSubview(customRow)

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -14),
        ])
        self.view = root
    }

    @objc private func swatchClicked(_ sender: ColorSwatchButton) {
        onSelect?(ScreenshotMarkup.staticColor(sender.color))
    }

    @objc private func colorWellChanged(_ sender: NSColorWell) {
        onSelect?(ScreenshotMarkup.staticColor(sender.color))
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
        let radius = max(4, min(bounds.width, bounds.height) / 2 - 3)
        if selected || hovering {
            let ringRadius = radius + 2
            let ring = NSBezierPath(ovalIn: NSRect(x: center.x - ringRadius, y: center.y - ringRadius, width: ringRadius * 2, height: ringRadius * 2))
            (selected ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.22)).setStroke()
            ring.lineWidth = selected ? 1.6 : 1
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

@MainActor
private final class OCRSidePanelController: NSObject, NSTextViewDelegate {
    let panel: OverlayPanel
    var onClose: (() -> Void)?
    var onCopyText: ((String, String?, String) -> Void)?
    var onHighlightLines: ((Set<UUID>, Set<UUID>) -> Void)?

    private let document: OCRService.FormattedDocument
    private let textView: OCRSideTextView
    private let copySelectedButton: OCRSidePillButton
    private let copyAllButton: OCRSidePillButton
    private let hintLabel: NSTextField
    private var hintResetWork: DispatchWorkItem?
    private var hoveredLineIDs: Set<UUID> = []
    private var selectedLineIDs: Set<UUID> = []

    init(document: OCRService.FormattedDocument, lineCount: Int) {
        self.document = document
        panel = OverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        textView = OCRSideTextView(frame: NSRect(x: 0, y: 0, width: 310, height: 320))
        copySelectedButton = OCRSidePillButton(title: "复制选中", primary: false)
        copyAllButton = OCRSidePillButton(title: "全部复制", primary: true)
        hintLabel = NSTextField(labelWithString: "点段或划选复制 · ⌘C")
        super.init()

        let glass = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 340, height: 420))
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 12
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        glass.layer?.borderWidth = 0.5
        glass.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        glass.autoresizingMask = [.width, .height]
        panel.contentView = glass

        let titleLabel = NSTextField(labelWithString: "识别文字")
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor

        let metaLabel = NSTextField(labelWithString: "\(document.paragraphs.count) 段 · \(lineCount) 行")
        metaLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        metaLabel.textColor = .secondaryLabelColor

        let titleStack = NSStackView(views: [titleLabel, metaLabel])
        titleStack.orientation = .horizontal
        titleStack.alignment = .firstBaseline
        titleStack.spacing = 6
        titleStack.translatesAutoresizingMaskIntoConstraints = false

        let closeButton = OCRSideCloseButton(toolTip: "关闭 (Esc)", target: self, action: #selector(closeClicked))

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleStack)
        header.addSubview(closeButton)

        let card = OCRSideGlassCard()
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        configureTextView()
        scrollView.documentView = textView
        card.addSubview(scrollView)

        copySelectedButton.isEnabled = false
        copySelectedButton.target = self
        copySelectedButton.action = #selector(copySelectedClicked)

        copyAllButton.target = self
        copyAllButton.action = #selector(copyAllClicked)

        let bottomActions = NSStackView(views: [copySelectedButton, copyAllButton])
        bottomActions.orientation = .horizontal
        bottomActions.alignment = .centerY
        bottomActions.spacing = 6
        bottomActions.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        glass.addSubview(header)
        glass.addSubview(card)
        glass.addSubview(hintLabel)
        glass.addSubview(bottomActions)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: glass.topAnchor),
            header.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 38),

            titleStack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            titleStack.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -8),
            closeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            card.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            card.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: bottomActions.topAnchor, constant: -8),

            scrollView.topAnchor.constraint(equalTo: card.topAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -2),

            bottomActions.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -12),
            bottomActions.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -9),

            hintLabel.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 14),
            hintLabel.centerYAnchor.constraint(equalTo: bottomActions.centerYAnchor),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: bottomActions.leadingAnchor, constant: -8),
        ])
    }

    private func configureTextView() {
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = true
        textView.usesFindBar = true
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 300, height: CGFloat.greatestFiniteMagnitude)
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.18),
            .foregroundColor: NSColor.labelColor,
        ]
        textView.delegate = self
        textView.paragraphs = document.paragraphs

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 3.5
        paragraphStyle.paragraphSpacing = 4
        paragraphStyle.tabStops = stride(from: 72.0, through: 504.0, by: 72.0).map {
            NSTextTab(textAlignment: .left, location: $0)
        }
        paragraphStyle.defaultTabInterval = 72
        let attributed = NSAttributedString(
            string: document.text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle,
            ]
        )
        textView.textStorage?.setAttributedString(attributed)

        textView.onHoverParagraph = { [weak self] idx in
            guard let self else { return }
            if let idx, self.document.paragraphs.indices.contains(idx) {
                self.hoveredLineIDs = Set(self.document.paragraphs[idx].lineIDs)
            } else {
                self.hoveredLineIDs.removeAll()
            }
            self.onHighlightLines?(self.selectedLineIDs, self.hoveredLineIDs)
        }
        textView.onParagraphClicked = { [weak self] idx in
            guard let self, self.document.paragraphs.indices.contains(idx) else { return }
            let para = self.document.paragraphs[idx]
            let html = para.isTable ? OCRService.htmlTable(fromText: para.text) : nil
            let notice = "已复制第 \(idx + 1) 段"
            self.flashHint(notice)
            self.onCopyText?(para.text, html, notice)
        }
        textView.onSelectionCompletedCopy = { [weak self] range in
            self?.copyRange(range, notice: "已复制选中文字")
        }
    }

    private func flashHint(_ text: String) {
        hintResetWork?.cancel()
        hintLabel.stringValue = text
        hintLabel.textColor = .controlAccentColor
        let work = DispatchWorkItem { [weak self] in
            self?.hintLabel.stringValue = "点段或划选复制 · ⌘C"
            self?.hintLabel.textColor = .secondaryLabelColor
        }
        hintResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    func focusTextView() {
        panel.makeFirstResponder(textView)
    }

    func highlightFromCanvas(lineID: UUID?) {
        guard let lineID else {
            hoveredLineIDs.removeAll()
            textView.hoveredParagraphIndex = nil
            onHighlightLines?(selectedLineIDs, hoveredLineIDs)
            return
        }
        if let idx = document.paragraphs.firstIndex(where: { $0.lineIDs.contains(lineID) }) {
            textView.hoveredParagraphIndex = idx
            hoveredLineIDs = [lineID]
        } else {
            textView.hoveredParagraphIndex = nil
            hoveredLineIDs = [lineID]
        }
        onHighlightLines?(selectedLineIDs, hoveredLineIDs)
    }

    func focusFromCanvas(lineID: UUID) {
        guard let idx = document.paragraphs.firstIndex(where: { $0.lineIDs.contains(lineID) }) else { return }
        let para = document.paragraphs[idx]
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
        textView.setSelectedRange(para.range)
        textView.scrollRangeToVisible(para.range)
        syncSelectionHighlight(for: para.range)
    }

    func copySelectionIfNonEmpty() -> Bool {
        let range = textView.selectedRange()
        guard range.length > 0 else { return false }
        copyRange(range, notice: "已复制选中文字")
        return true
    }

    func copySelectionOrAll() -> Bool {
        if copySelectionIfNonEmpty() {
            return true
        }
        copyAll()
        return true
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        let range = textView.selectedRange()
        copySelectedButton.isEnabled = range.length > 0
        syncSelectionHighlight(for: range)
    }

    private func syncSelectionHighlight(for range: NSRange) {
        if range.length == 0 {
            selectedLineIDs.removeAll()
        } else {
            selectedLineIDs = Set(document.lineSpans.compactMap { span in
                NSIntersectionRange(span.range, range).length > 0 ? span.lineID : nil
            })
        }
        onHighlightLines?(selectedLineIDs, hoveredLineIDs)
    }

    private func copyRange(_ range: NSRange, notice: String) {
        let ns = document.text as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= ns.length, range.length > 0 else { return }
        let selected = ns.substring(with: range)
        let html = OCRService.htmlTable(fromText: selected)
        flashHint(notice)
        onCopyText?(selected, html, notice)
    }

    private func copyAll() {
        let length = (document.text as NSString).length
        if length > 0 {
            textView.setSelectedRange(NSRange(location: 0, length: length))
        }
        flashHint("已复制全部文字")
        onCopyText?(document.text, document.html, "已复制全部文字")
    }

    @objc private func copySelectedClicked() {
        _ = copySelectionIfNonEmpty()
    }

    @objc private func copyAllClicked() {
        copyAll()
    }

    @objc private func closeClicked() {
        onClose?()
    }
}

@MainActor
private final class OCRSideGlassCard: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.065)
                : NSColor.white.withAlphaComponent(0.84)).cgColor
            layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.11)
                : NSColor.black.withAlphaComponent(0.07)).cgColor
            layer?.borderWidth = 1
            layer?.cornerRadius = 10
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class OCRSideTextView: NSTextView {
    var paragraphs: [OCRService.FormattedParagraph] = []
    var onHoverParagraph: ((Int?) -> Void)?
    var onParagraphClicked: ((Int) -> Void)?
    var onSelectionCompletedCopy: ((NSRange) -> Void)?
    private var hoverArea: NSTrackingArea?

    var hoveredParagraphIndex: Int? {
        didSet {
            if oldValue != hoveredParagraphIndex {
                needsDisplay = true
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let next = paragraphIndex(at: point)
        if next != hoveredParagraphIndex {
            hoveredParagraphIndex = next
            onHoverParagraph?(next)
        }
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredParagraphIndex != nil {
            hoveredParagraphIndex = nil
            onHoverParagraph?(nil)
        }
        super.mouseExited(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let downPoint = convert(event.locationInWindow, from: nil)
        let downParagraph = paragraphIndex(at: downPoint)
        super.mouseDown(with: event)

        let releaseWindowPoint = window?.mouseLocationOutsideOfEventStream ?? event.locationInWindow
        let upPoint = convert(releaseWindowPoint, from: nil)
        let distance = hypot(upPoint.x - downPoint.x, upPoint.y - downPoint.y)
        let selection = selectedRange()

        if distance >= 4, selection.length > 0 {
            onSelectionCompletedCopy?(selection)
        } else if distance < 4, event.clickCount == 1, !event.modifierFlags.contains(.shift),
                  let idx = downParagraph, paragraphs.indices.contains(idx) {
            setSelectedRange(paragraphs[idx].range)
            onParagraphClicked?(idx)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let idx = hoveredParagraphIndex, paragraphs.indices.contains(idx),
              let layoutManager, let textContainer else { return }
        let glyphRange = layoutManager.glyphRange(forCharacterRange: paragraphs[idx].range, actualCharacterRange: nil)
        var bounding = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        bounding.origin.y += textContainerOrigin.y
        let highlightRect = NSRect(
            x: 6,
            y: bounding.minY - 3,
            width: max(20, bounds.width - 12),
            height: bounding.height + 6
        )
        guard highlightRect.intersects(rect) else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.055)).setFill()
        NSBezierPath(roundedRect: highlightRect, xRadius: 7, yRadius: 7).fill()
    }

    private func paragraphIndex(at point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer else { return nil }
        let adjusted = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyphIndex = layoutManager.glyphIndex(for: adjusted, in: textContainer, fractionOfDistanceThroughGlyph: nil)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        guard glyphRect.insetBy(dx: -8, dy: -4).contains(adjusted) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        return paragraphs.firstIndex { NSLocationInRange(charIndex, $0.range) }
    }
}

@MainActor
private final class OCRSideCloseButton: NSButton {
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(toolTip: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        let img = NSImage(systemSymbolName: "xmark", accessibilityDescription: toolTip)?.withSymbolConfiguration(config)
        img?.isTemplate = true
        image = img
        imagePosition = .imageOnly
        contentTintColor = .secondaryLabelColor
        self.toolTip = toolTip
        self.target = target
        self.action = action
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let bgAlpha: CGFloat = hovered ? (isDark ? 0.16 : 0.10) : (isDark ? 0.08 : 0.05)
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(bgAlpha).cgColor
            layer?.cornerRadius = 12
            layer?.cornerCurve = .continuous
            contentTintColor = hovered ? .labelColor : .secondaryLabelColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class OCRSidePillButton: NSButton {
    private let isPrimary: Bool
    private let rawTitle: String
    private var hovered = false
    private var tracking: NSTrackingArea?

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled ? 1 : 0.6
            refreshTitle()
            needsDisplay = true
        }
    }

    init(title: String, primary: Bool) {
        self.isPrimary = primary
        self.rawTitle = title
        super.init(frame: .zero)
        isBordered = false
        self.title = title
        setButtonType(.momentaryChange)
        font = NSFont.systemFont(ofSize: 11.5, weight: primary ? .semibold : .medium)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
        ])
        refreshTitle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let size = (rawTitle as NSString).size(withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: 11.5, weight: isPrimary ? .semibold : .medium),
        ])
        return NSSize(width: ceil(size.width) + 22, height: 26)
    }

    override var wantsUpdateLayer: Bool { true }

    private func refreshTitle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let textColor: NSColor
            if isPrimary {
                textColor = .white
            } else {
                textColor = isEnabled ? .labelColor : .secondaryLabelColor
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            attributedTitle = NSAttributedString(
                string: rawTitle,
                attributes: [
                    .font: font ?? NSFont.systemFont(ofSize: 11.5, weight: isPrimary ? .semibold : .medium),
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraph,
                ]
            )
        }
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if isPrimary {
                let bg = isHighlighted
                    ? NSColor.controlAccentColor.withAlphaComponent(0.82)
                    : (hovered ? NSColor.controlAccentColor.withAlphaComponent(0.92) : NSColor.controlAccentColor)
                layer?.backgroundColor = bg.cgColor
                layer?.borderWidth = 0
            } else {
                if isDark {
                    let alpha: CGFloat = isHighlighted ? 0.22 : (hovered && isEnabled ? 0.17 : 0.11)
                    layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
                } else {
                    let alpha: CGFloat = isHighlighted ? 0.90 : (hovered && isEnabled ? 1.0 : 0.92)
                    layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
                    layer?.borderColor = NSColor.black.withAlphaComponent(0.16).cgColor
                }
                layer?.borderWidth = 0.75
            }
            layer?.cornerRadius = 7
            layer?.cornerCurve = .continuous
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshTitle()
        needsDisplay = true
    }
}
