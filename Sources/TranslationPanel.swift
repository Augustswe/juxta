import AppKit
import UniformTypeIdentifiers

private final class PassthroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class GlassCardView: NSView {
    private let fillProvider: (Bool) -> NSColor
    private let strokeProvider: (Bool) -> NSColor
    private let radius: CGFloat
    private let elevated: Bool

    init(
        radius: CGFloat = 11,
        elevated: Bool = true,
        fill: @escaping (Bool) -> NSColor,
        stroke: @escaping (Bool) -> NSColor
    ) {
        self.radius = radius
        self.elevated = elevated
        self.fillProvider = fill
        self.strokeProvider = stroke
        super.init(frame: .zero)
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
            layer?.backgroundColor = fillProvider(isDark).cgColor
            layer?.borderColor = strokeProvider(isDark).cgColor
            layer?.borderWidth = 1
            layer?.cornerRadius = radius
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = false
            if elevated {
                layer?.shadowColor = NSColor.black.cgColor
                layer?.shadowOpacity = isDark ? 0.22 : 0.05
                layer?.shadowRadius = isDark ? 8 : 6
                layer?.shadowOffset = NSSize(width: 0, height: -1)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

private final class PillSelectorButton: NSButton {
    var onPress: (() -> Void)?
    private var hovered = false
    private var tracking: NSTrackingArea?
    private let textLabel = PassthroughLabel(labelWithString: "")
    private let chevronView = PassthroughImageView()

    var displayTitle: String = "" {
        didSet { textLabel.stringValue = displayTitle }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        textLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        textLabel.textColor = .labelColor
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.translatesAutoresizingMaskIntoConstraints = false

        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(chevronConfig)
        chevronView.contentTintColor = .secondaryLabelColor
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(textLabel)
        addSubview(chevronView)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            textLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.leadingAnchor.constraint(equalTo: textLabel.trailingAnchor, constant: 4),
            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        target = self
        action = #selector(pressed)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func pressed() {
        onPress?()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let alpha: CGFloat = isDark ? (hovered ? 0.16 : 0.10) : (hovered ? 0.88 : 0.68)
            let base = isDark ? NSColor.white.withAlphaComponent(alpha) : NSColor.white.withAlphaComponent(alpha)
            layer?.backgroundColor = base.cgColor
            layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.black.withAlphaComponent(0.08)).cgColor
            layer?.borderWidth = 1
            layer?.cornerRadius = 7
            layer?.cornerCurve = .continuous
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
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

private final class AccentActionButton: NSButton {
    private var hovered = false
    private var tracking: NSTrackingArea?

    var isCancelling = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        setButtonType(.momentaryChange)
        font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 16, height: 22)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint: NSColor = isCancelling ? .systemRed : .controlAccentColor
            let alpha: CGFloat = hovered ? 0.20 : 0.12
            layer?.backgroundColor = tint.withAlphaComponent(alpha).cgColor
            layer?.cornerRadius = 6
            layer?.cornerCurve = .continuous
            contentTintColor = tint
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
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

private final class SubtleIconButton: NSButton {
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(symbol: String, pointSize: CGFloat = 12.5, toolTip: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?.withSymbolConfiguration(config)
        imagePosition = .imageOnly
        contentTintColor = .secondaryLabelColor
        self.toolTip = toolTip
        self.target = target
        self.action = action
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(_ symbol: String, pointSize: CGFloat = 12.5) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?.withSymbolConfiguration(config)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (hovered && isEnabled
                ? NSColor.labelColor.withAlphaComponent(0.08)
                : NSColor.clear).cgColor
            layer?.cornerRadius = 6
            layer?.cornerCurve = .continuous
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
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

private final class TranslationInputTextView: NSTextView {
    var onPasteAction: (() -> Void)?
    var onPasteImage: ((CGImage) -> Void)?

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        let hasString = (pasteboard.string(forType: .string)?.isEmpty == false)
        if !hasString,
           let image = NSImage(pasteboard: pasteboard),
           let cgImage = ImageDecoding.cgImage(from: image) {
            onPasteImage?(cgImage)
            return
        }
        super.paste(sender)
        onPasteAction?()
    }
}

/// 独立翻译面板：苹果毛玻璃窗体、小巧默认尺寸、尺寸位置记忆、截图粘贴 OCR、粘贴即译与逐块流式译文。
@MainActor
final class TranslationPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate, NSPopoverDelegate {
    static let shared = TranslationPanelController()

    private enum ViewMode: Int {
        case translation = 0
        case bilingual = 1
        case source = 2
    }

    private static let frameAutosaveName = "TranslationPanelWindowV4"
    private static let savedFrameKey = "translationPanelSavedFrameV4"
    private static let compactSize = NSSize(width: 460, height: 350)
    private static let expandedSize = NSSize(width: 660, height: 500)
    private static let minimumSize = NSSize(width: 390, height: 290)
    private static let autoTranslateKey = "translationPanelAutoTranslateOnPaste"
    private static let pinnedKey = "translationPanelPinned"

    private var window: NSWindow?
    private var modeSegment: NSSegmentedControl!
    private var collapseButton: SubtleIconButton!
    private var pinButton: SubtleIconButton!
    private var expandButton: SubtleIconButton!

    private var langButton: PillSelectorButton!
    private var autoTranslateCheckbox: NSButton!
    private var modelPopup: NSPopUpButton!
    private var modelPill: GlassCardView!

    private var cardsStack: NSStackView!
    private var inputCard: GlassCardView!
    private var outputCard: GlassCardView!
    private var inputView: TranslationInputTextView!
    private var outputView: NSTextView!
    private var inputPlaceholder: NSTextField!
    private var outputPlaceholder: NSTextField!

    private var formatPopup: NSPopUpButton!
    private var translateButton: AccentActionButton!
    private var progressIndicator: NSProgressIndicator!

    private var statusLabel: NSTextField!
    private var openButton: SubtleIconButton!
    private var clearButton: SubtleIconButton!
    private var saveButton: SubtleIconButton!
    private var copyButton: SubtleIconButton!

    private var languagePopover: NSPopover?
    private var sourceCombo: NSComboBox?
    private var targetCombo: NSComboBox?
    private var terminateObserver: NSObjectProtocol?

    private var translationTask: Task<Void, Never>?
    private var modelFetchTask: Task<Void, Never>?
    private var ocrTask: Task<Void, Never>?
    private var translationGeneration = 0
    private var running = false
    private var inputCollapsed = false
    private var viewMode: ViewMode = .translation
    private var lastOutputFormat: TranslationFormat = .plain
    private var lastInputText = ""
    private var lastTranslatedText = ""
    private var cachedModels: [String] = []
    private var modelsLoadedBaseURL = ""
    private var restoringFrame = false

    private var isPinned: Bool {
        get { UserDefaults.standard.object(forKey: Self.pinnedKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.pinnedKey) }
    }

    private var autoTranslateOnPaste: Bool {
        get { UserDefaults.standard.object(forKey: Self.autoTranslateKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoTranslateKey) }
    }

    func toggle() {
        if let window, window.isVisible, window.isKeyWindow {
            saveWindowFrame()
            window.orderOut(nil)
        } else {
            show()
        }
    }

    /// 截图工具栏右键菜单切换目标语言后，翻译面板里的目标语言同步更新。
    func syncTargetLanguage() {
        guard langButton != nil else { return }
        targetCombo?.stringValue = TranslationLanguage.savedTarget.title
        refreshLanguageUI()
    }

    func show() {
        let hadSaved = loadSavedFrame() != nil
        let window = ensureWindow()
        refreshLanguageUI()
        refreshModelMenu()
        prefetchModelsIfNeeded()
        activateApp()
        if !window.isVisible && !hadSaved {
            centerWindowOnActiveScreen(window)
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(viewMode == .translation && inputCollapsed ? outputView : inputView)
        updatePlaceholders()
        updateActionStates()
    }

    func windowDidResize(_ notification: Notification) {
        saveWindowFrame()
    }

    func windowDidMove(_ notification: Notification) {
        saveWindowFrame()
    }

    func windowWillClose(_ notification: Notification) {
        saveWindowFrame()
        languagePopover?.close()
        translationTask?.cancel()
        translationTask = nil
        ocrTask?.cancel()
        ocrTask = nil
        translationGeneration += 1
        running = false
        updateRunningUI()
    }

    private func loadSavedFrame() -> NSRect? {
        guard let raw = UserDefaults.standard.string(forKey: Self.savedFrameKey) else { return nil }
        let rect = NSRectFromString(raw)
        guard rect.width >= Self.minimumSize.width, rect.height >= Self.minimumSize.height else { return nil }
        return rect
    }

    private func saveWindowFrame() {
        guard !restoringFrame, let window else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.savedFrameKey)
        window.saveFrame(usingName: Self.frameAutosaveName)
    }

    private func clampedFrame(_ rect: NSRect) -> NSRect {
        let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(rect) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(max(rect.width, Self.minimumSize.width), max(Self.minimumSize.width, visible.width - 24))
        let height = min(max(rect.height, Self.minimumSize.height), max(Self.minimumSize.height, visible.height - 24))
        let x = min(max(visible.minX + 8, rect.origin.x), visible.maxX - width - 8)
        let y = min(max(visible.minY + 8, rect.origin.y), visible.maxY - height - 8)
        return NSRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }

        let visible = activeScreenVisibleFrame()
        let initialWidth = min(Self.compactSize.width, max(Self.minimumSize.width, visible.width - 80))
        let initialHeight = min(Self.compactSize.height, max(Self.minimumSize.height, visible.height - 80))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: initialWidth, height: initialHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "翻译"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = isPinned ? .floating : .normal
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentMinSize = Self.minimumSize

        // Root frosted glass backdrop
        let root = NSVisualEffectView()
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active
        window.contentView = root

        // Row 1: Titlebar controls
        modeSegment = NSSegmentedControl(
            labels: ["译文", "对照", "原文"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(modeChanged)
        )
        modeSegment.segmentStyle = .rounded
        modeSegment.controlSize = .regular
        modeSegment.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        for index in 0..<3 {
            modeSegment.setWidth(44, forSegment: index)
        }
        modeSegment.selectedSegment = 0
        modeSegment.translatesAutoresizingMaskIntoConstraints = false

        collapseButton = SubtleIconButton(
            symbol: "arrow.down.right.and.arrow.up.left",
            pointSize: 12,
            toolTip: "收起/展开原文框",
            target: self,
            action: #selector(toggleCollapseInput)
        )
        pinButton = SubtleIconButton(
            symbol: isPinned ? "pin.fill" : "pin",
            pointSize: 12,
            toolTip: "切换窗口置顶",
            target: self,
            action: #selector(togglePin)
        )
        expandButton = SubtleIconButton(
            symbol: "viewfinder",
            pointSize: 12.5,
            toolTip: "切换紧凑/大尺寸",
            target: self,
            action: #selector(toggleExpandWindow)
        )
        updatePinAppearance()

        let titleTools = NSStackView(views: [collapseButton, pinButton, expandButton])
        titleTools.orientation = .horizontal
        titleTools.alignment = .centerY
        titleTools.spacing = 3
        titleTools.translatesAutoresizingMaskIntoConstraints = false

        // Row 2: Language pill, auto-translate checkbox, model selector
        langButton = PillSelectorButton(frame: .zero)
        langButton.toolTip = "点击切换源语言 / 目标语言或交换语言"
        langButton.onPress = { [weak self] in
            self?.toggleLanguagePopover()
        }

        autoTranslateCheckbox = NSButton(
            checkboxWithTitle: "粘贴即译",
            target: self,
            action: #selector(autoTranslateToggled)
        )
        autoTranslateCheckbox.font = NSFont.systemFont(ofSize: 12)
        autoTranslateCheckbox.state = autoTranslateOnPaste ? .on : .off
        autoTranslateCheckbox.toolTip = "粘贴文本或截图后立即开始翻译"
        autoTranslateCheckbox.translatesAutoresizingMaskIntoConstraints = false

        modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        modelPopup.isBordered = false
        (modelPopup.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        modelPopup.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        modelPopup.lineBreakMode = .byTruncatingTail
        modelPopup.target = self
        modelPopup.action = #selector(modelSelectionChanged)
        modelPopup.toolTip = "切换当前翻译使用的模型"
        modelPopup.translatesAutoresizingMaskIntoConstraints = false
        modelPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let modelChevron = PassthroughImageView()
        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        modelChevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(chevronConfig)
        modelChevron.contentTintColor = .secondaryLabelColor
        modelChevron.translatesAutoresizingMaskIntoConstraints = false

        modelPill = GlassCardView(
            radius: 7,
            elevated: false,
            fill: { isDark in
                isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.68)
            },
            stroke: { isDark in
                isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.08)
            }
        )
        modelPill.addSubview(modelPopup)
        modelPill.addSubview(modelChevron)

        // Row 3 & 4: Luminous translucent glass cards
        let cardFill: (Bool) -> NSColor = { isDark in
            isDark ? NSColor(white: 0.14, alpha: 0.62) : NSColor.white.withAlphaComponent(0.76)
        }
        let cardStroke: (Bool) -> NSColor = { isDark in
            isDark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.07)
        }

        inputCard = GlassCardView(radius: 11, elevated: true, fill: cardFill, stroke: cardStroke)
        outputCard = GlassCardView(radius: 11, elevated: true, fill: cardFill, stroke: cardStroke)

        let inputScroll = makeInputTextView()
        inputView = inputScroll.documentView as? TranslationInputTextView
        inputView.delegate = self
        inputView.onPasteAction = { [weak self] in
            self?.handleAfterPaste()
        }
        inputView.onPasteImage = { [weak self] cgImage in
            self?.recognizePastedImage(cgImage)
        }
        inputScroll.translatesAutoresizingMaskIntoConstraints = false

        let outputScroll = makeOutputTextView()
        outputView = outputScroll.documentView as? NSTextView
        outputScroll.translatesAutoresizingMaskIntoConstraints = false

        inputPlaceholder = PassthroughLabel(labelWithString: "粘贴或输入要翻译的文本，也可以粘贴截图")
        stylePlaceholder(inputPlaceholder)
        outputPlaceholder = PassthroughLabel(labelWithString: "")
        stylePlaceholder(outputPlaceholder)

        formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        formatPopup.isBordered = false
        (formatPopup.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        formatPopup.addItems(withTitles: TranslationFormat.allCases.map(Self.formatInlineTitle))
        let savedFormat = UserDefaults.standard.string(forKey: "translationPanelFormat").flatMap(TranslationFormat.init(rawValue:)) ?? .auto
        formatPopup.selectItem(at: TranslationFormat.allCases.firstIndex(of: savedFormat) ?? 0)
        formatPopup.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        formatPopup.contentTintColor = .secondaryLabelColor
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)
        formatPopup.toolTip = "输入格式：自动检测 / 纯文本 / Markdown / HTML"
        formatPopup.translatesAutoresizingMaskIntoConstraints = false
        formatPopup.setContentHuggingPriority(.required, for: .horizontal)

        progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        progressIndicator.widthAnchor.constraint(equalToConstant: 12).isActive = true
        progressIndicator.heightAnchor.constraint(equalToConstant: 12).isActive = true

        translateButton = AccentActionButton(frame: .zero)
        translateButton.title = "翻译 ⌘↩"
        translateButton.target = self
        translateButton.action = #selector(translateClicked)
        translateButton.keyEquivalent = "\r"
        translateButton.keyEquivalentModifierMask = [.command]
        translateButton.toolTip = "翻译（⌘↩）"
        translateButton.setContentHuggingPriority(.required, for: .horizontal)

        let inputInlineActions = NSStackView(views: [formatPopup, progressIndicator, translateButton])
        inputInlineActions.orientation = .horizontal
        inputInlineActions.alignment = .centerY
        inputInlineActions.spacing = 8
        inputInlineActions.translatesAutoresizingMaskIntoConstraints = false

        inputCard.addSubview(inputScroll)
        inputCard.addSubview(inputPlaceholder)
        inputCard.addSubview(inputInlineActions)

        outputCard.addSubview(outputScroll)
        outputCard.addSubview(outputPlaceholder)

        cardsStack = NSStackView(views: [inputCard, outputCard])
        cardsStack.orientation = .vertical
        cardsStack.alignment = .leading
        cardsStack.spacing = 8
        cardsStack.distribution = .fillEqually
        cardsStack.translatesAutoresizingMaskIntoConstraints = false

        // Row 5: Bottom status & subtle icon actions
        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        openButton = SubtleIconButton(symbol: "folder", pointSize: 12.5, toolTip: "打开 .txt / .md / .html 文件", target: self, action: #selector(openDocument))
        clearButton = SubtleIconButton(symbol: "trash", pointSize: 12, toolTip: "清空内容", target: self, action: #selector(clearAll))
        saveButton = SubtleIconButton(symbol: "square.and.arrow.down", pointSize: 12.5, toolTip: "保存译文…", target: self, action: #selector(saveOutput))
        copyButton = SubtleIconButton(symbol: "doc.on.doc", pointSize: 12.5, toolTip: "复制译文", target: self, action: #selector(copyOutput))

        let bottomIcons = NSStackView(views: [openButton, clearButton, saveButton, copyButton])
        bottomIcons.orientation = .horizontal
        bottomIcons.alignment = .centerY
        bottomIcons.spacing = 4
        bottomIcons.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(modeSegment)
        root.addSubview(titleTools)
        root.addSubview(langButton)
        root.addSubview(autoTranslateCheckbox)
        root.addSubview(modelPill)
        root.addSubview(cardsStack)
        root.addSubview(statusLabel)
        root.addSubview(bottomIcons)

        NSLayoutConstraint.activate([
            modeSegment.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 76),
            modeSegment.topAnchor.constraint(equalTo: root.topAnchor, constant: 7),

            titleTools.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            titleTools.centerYAnchor.constraint(equalTo: modeSegment.centerYAnchor),

            langButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            langButton.topAnchor.constraint(equalTo: modeSegment.bottomAnchor, constant: 10),

            autoTranslateCheckbox.leadingAnchor.constraint(equalTo: langButton.trailingAnchor, constant: 10),
            autoTranslateCheckbox.centerYAnchor.constraint(equalTo: langButton.centerYAnchor),

            modelPill.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            modelPill.centerYAnchor.constraint(equalTo: langButton.centerYAnchor),
            modelPill.heightAnchor.constraint(equalToConstant: 24),
            modelPill.leadingAnchor.constraint(greaterThanOrEqualTo: autoTranslateCheckbox.trailingAnchor, constant: 8),
            modelPill.widthAnchor.constraint(lessThanOrEqualToConstant: 175),
            modelPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),

            modelPopup.leadingAnchor.constraint(equalTo: modelPill.leadingAnchor, constant: 5),
            modelPopup.centerYAnchor.constraint(equalTo: modelPill.centerYAnchor),
            modelChevron.leadingAnchor.constraint(equalTo: modelPopup.trailingAnchor, constant: 2),
            modelChevron.trailingAnchor.constraint(equalTo: modelPill.trailingAnchor, constant: -8),
            modelChevron.centerYAnchor.constraint(equalTo: modelPill.centerYAnchor),

            cardsStack.topAnchor.constraint(equalTo: langButton.bottomAnchor, constant: 8),
            cardsStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            cardsStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            cardsStack.bottomAnchor.constraint(equalTo: bottomIcons.topAnchor, constant: -6),

            inputCard.widthAnchor.constraint(equalTo: cardsStack.widthAnchor),
            outputCard.widthAnchor.constraint(equalTo: cardsStack.widthAnchor),

            inputScroll.topAnchor.constraint(equalTo: inputCard.topAnchor, constant: 2),
            inputScroll.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor),
            inputScroll.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor),
            inputScroll.bottomAnchor.constraint(equalTo: inputInlineActions.topAnchor, constant: -2),

            inputPlaceholder.topAnchor.constraint(equalTo: inputScroll.topAnchor, constant: 10),
            inputPlaceholder.leadingAnchor.constraint(equalTo: inputScroll.leadingAnchor, constant: 12),
            inputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: inputScroll.trailingAnchor, constant: -12),

            inputInlineActions.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: -10),
            inputInlineActions.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: -7),

            outputScroll.topAnchor.constraint(equalTo: outputCard.topAnchor, constant: 2),
            outputScroll.leadingAnchor.constraint(equalTo: outputCard.leadingAnchor),
            outputScroll.trailingAnchor.constraint(equalTo: outputCard.trailingAnchor),
            outputScroll.bottomAnchor.constraint(equalTo: outputCard.bottomAnchor, constant: -2),

            outputPlaceholder.topAnchor.constraint(equalTo: outputScroll.topAnchor, constant: 10),
            outputPlaceholder.leadingAnchor.constraint(equalTo: outputScroll.leadingAnchor, constant: 12),
            outputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: outputScroll.trailingAnchor, constant: -12),

            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            statusLabel.centerYAnchor.constraint(equalTo: bottomIcons.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: bottomIcons.leadingAnchor, constant: -10),

            bottomIcons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            bottomIcons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -7),
        ])

        self.window = window

        restoringFrame = true
        window.setFrameAutosaveName(Self.frameAutosaveName)
        if let saved = loadSavedFrame() {
            window.setFrame(clampedFrame(saved), display: false)
        }
        restoringFrame = false

        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveWindowFrame() }
            }
        }

        refreshLanguageUI()
        refreshModelMenu()
        updatePlaceholders()
        updateActionStates()
        return window
    }

    // MARK: - Language Popover & Display

    private func toggleLanguagePopover() {
        if let popover = languagePopover, popover.isShown {
            popover.close()
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self

        let controller = NSViewController()
        let view = NSView()

        let srcCombo = makeCombo(items: TranslationLanguage.sourceTitles, value: TranslationLanguage.savedSourceTitle)
        srcCombo.placeholderString = "源语言"
        srcCombo.target = self
        srcCombo.action = #selector(sourceComboChanged(_:))

        let tgtCombo = makeCombo(items: TranslationLanguage.targetTitles, value: TranslationLanguage.savedTarget.title)
        tgtCombo.placeholderString = "目标语言"
        tgtCombo.target = self
        tgtCombo.action = #selector(targetComboChanged(_:))

        self.sourceCombo = srcCombo
        self.targetCombo = tgtCombo

        let swap = NSButton()
        swap.isBordered = false
        swap.setButtonType(.momentaryChange)
        swap.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "交换语言")
        swap.contentTintColor = .controlAccentColor
        swap.toolTip = "交换源语言和目标语言"
        swap.target = self
        swap.action = #selector(swapLanguages)
        swap.translatesAutoresizingMaskIntoConstraints = false
        swap.widthAnchor.constraint(equalToConstant: 26).isActive = true
        swap.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let row = NSStackView(views: [srcCombo, swap, tgtCombo])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false

        let presets: [(String, String, String)] = [
            ("自动 → 中", TranslationLanguage.autoTitle, "简体中文"),
            ("EN → 中", "英语（English）", "简体中文"),
            ("中 → EN", "简体中文", "英语（English）"),
            ("日 → 中", "日语（日本語）", "简体中文"),
        ]
        let presetButtons = presets.enumerated().map { index, item -> NSButton in
            let btn = NSButton(title: item.0, target: self, action: #selector(presetPairClicked(_:)))
            btn.tag = index
            btn.bezelStyle = .inline
            btn.controlSize = .small
            btn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            return btn
        }
        let presetRow = NSStackView(views: presetButtons)
        presetRow.orientation = .horizontal
        presetRow.alignment = .centerY
        presetRow.spacing = 6
        presetRow.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(row)
        view.addSubview(presetRow)
        NSLayoutConstraint.activate([
            srcCombo.widthAnchor.constraint(equalToConstant: 148),
            tgtCombo.widthAnchor.constraint(equalToConstant: 148),
            row.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            row.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            presetRow.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 10),
            presetRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            presetRow.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
            presetRow.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
        ])

        controller.view = view
        popover.contentViewController = controller
        self.languagePopover = popover
        popover.show(relativeTo: langButton.bounds, of: langButton, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        if let src = sourceCombo?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) {
            TranslationLanguage.savedSourceTitle = src.isEmpty ? TranslationLanguage.autoTitle : src
        }
        if let tgt = targetCombo?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
           let resolved = TranslationLanguage.resolve(title: tgt) {
            TranslationLanguage.savedTarget = resolved
        }
        refreshLanguageUI()
    }

    @objc private func presetPairClicked(_ sender: NSButton) {
        let presets: [(String, String)] = [
            (TranslationLanguage.autoTitle, "简体中文"),
            ("英语（English）", "简体中文"),
            ("简体中文", "英语（English）"),
            ("日语（日本語）", "简体中文"),
        ]
        guard presets.indices.contains(sender.tag) else { return }
        let pair = presets[sender.tag]
        TranslationLanguage.savedSourceTitle = pair.0
        if let target = TranslationLanguage.resolve(title: pair.1) {
            TranslationLanguage.savedTarget = target
        }
        sourceCombo?.stringValue = pair.0
        targetCombo?.stringValue = TranslationLanguage.savedTarget.title
        refreshLanguageUI()
        languagePopover?.close()
    }

    @objc private func sourceComboChanged(_ sender: NSComboBox) {
        let title = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        TranslationLanguage.savedSourceTitle = title.isEmpty ? TranslationLanguage.autoTitle : title
        refreshLanguageUI()
    }

    @objc private func targetComboChanged(_ sender: NSComboBox) {
        if let target = TranslationLanguage.resolve(title: sender.stringValue) {
            TranslationLanguage.savedTarget = target
        }
        refreshLanguageUI()
    }

    @objc private func swapLanguages() {
        let source = (sourceCombo?.stringValue ?? TranslationLanguage.savedSourceTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        let target = TranslationLanguage.resolve(title: targetCombo?.stringValue ?? TranslationLanguage.savedTarget.title) ?? TranslationLanguage.savedTarget
        let nextSource: String
        let nextTargetTitle: String
        if source.isEmpty || source == TranslationLanguage.autoTitle {
            nextSource = target.title
            let fallbackID = target.id == TranslationLanguage.defaultTargetID ? "en" : TranslationLanguage.defaultTargetID
            nextTargetTitle = TranslationLanguage.all.first { $0.id == fallbackID }?.title ?? target.title
        } else {
            nextSource = target.title
            nextTargetTitle = source
        }
        TranslationLanguage.savedSourceTitle = nextSource
        if let resolved = TranslationLanguage.resolve(title: nextTargetTitle) {
            TranslationLanguage.savedTarget = resolved
        }
        sourceCombo?.stringValue = nextSource
        targetCombo?.stringValue = TranslationLanguage.savedTarget.title
        refreshLanguageUI()
    }

    private func refreshLanguageUI() {
        let sourceTitle = TranslationLanguage.savedSourceTitle
        let targetTitle = TranslationLanguage.savedTarget.title
        langButton?.displayTitle = "\(Self.shortLanguageCode(sourceTitle)) → \(Self.shortLanguageCode(targetTitle))"
        updatePlaceholders()
    }

    private static func shortLanguageCode(_ title: String) -> String {
        switch title {
        case TranslationLanguage.autoTitle: return "自动"
        case "简体中文": return "中"
        case "繁體中文": return "繁"
        case "英语（English）": return "EN"
        case "日语（日本語）": return "日"
        case "韩语（한국어）": return "韩"
        case "法语（Français）": return "法"
        case "德语（Deutsch）": return "德"
        case "西班牙语（Español）": return "西"
        case "葡萄牙语（Português）": return "葡"
        case "俄语（Русский）": return "俄"
        default:
            if let paren = title.firstIndex(of: "（") {
                return String(title[..<paren])
            }
            return title
        }
    }

    private static func displayLanguageName(_ title: String) -> String {
        if title == TranslationLanguage.autoTitle { return "自动检测" }
        if let paren = title.firstIndex(of: "（") {
            return String(title[..<paren])
        }
        return title
    }

    // MARK: - Model Menu

    func refreshBackendUI() {
        cachedModels = []
        modelsLoadedBaseURL = ""
        refreshModelMenu()
        prefetchModelsIfNeeded()
    }

    private func refreshModelMenu() {
        guard modelPopup != nil else { return }
        modelPopup.removeAllItems()
        switch TranslationSettings.activeBackend {
        case .machine(let config):
            modelPopup.addItem(withTitle: "翻译：\(config.provider.shortTitle)")
            modelPopup.menu?.addItem(.separator())
            if AISettings.isConfigured {
                modelPopup.menu?.addItem(withTitle: "改用 AI 接口翻译", action: nil, keyEquivalent: "")
            }
            modelPopup.menu?.addItem(withTitle: "翻译接口设置…", action: nil, keyEquivalent: "")
            modelPopup.menu?.addItem(withTitle: "AI 接口与整理设置…", action: nil, keyEquivalent: "")
            modelPopup.selectItem(at: 0)

        case .openAI(let endpoint, _, let isDedicated):
            let currentModel = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines)
            var titles: [String] = []
            if !currentModel.isEmpty {
                titles.append(currentModel)
            }
            for model in cachedModels where !model.isEmpty && !titles.contains(model) {
                titles.append(model)
            }
            if titles.isEmpty {
                modelPopup.addItem(withTitle: "选择模型")
            } else {
                modelPopup.addItems(withTitles: titles)
                modelPopup.selectItem(withTitle: currentModel)
            }
            modelPopup.menu?.addItem(.separator())
            modelPopup.menu?.addItem(withTitle: "刷新模型列表", action: nil, keyEquivalent: "")
            if isDedicated && AISettings.isConfigured {
                modelPopup.menu?.addItem(withTitle: "改用 AI 接口翻译", action: nil, keyEquivalent: "")
            }
            modelPopup.menu?.addItem(withTitle: "翻译接口设置…", action: nil, keyEquivalent: "")
            modelPopup.menu?.addItem(withTitle: "AI 接口与整理设置…", action: nil, keyEquivalent: "")
            if !titles.isEmpty {
                modelPopup.selectItem(at: 0)
            }

        case nil:
            modelPopup.addItem(withTitle: "配置翻译/AI 接口…")
            modelPopup.menu?.addItem(.separator())
            modelPopup.menu?.addItem(withTitle: "翻译接口设置…", action: nil, keyEquivalent: "")
            modelPopup.menu?.addItem(withTitle: "AI 接口与整理设置…", action: nil, keyEquivalent: "")
            modelPopup.selectItem(at: 0)
        }
    }

    private func prefetchModelsIfNeeded() {
        guard case .openAI(let endpoint, let allowHTTP, _) = TranslationSettings.activeBackend else { return }
        let base = endpoint.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base != modelsLoadedBaseURL || cachedModels.isEmpty else { return }
        modelFetchTask?.cancel()
        modelFetchTask = Task { @MainActor [weak self] in
            do {
                let models = try await AIClient.listModels(endpoint: endpoint, allowHTTP: allowHTTP)
                guard let self, !Task.isCancelled else { return }
                self.cachedModels = models
                self.modelsLoadedBaseURL = base
                self.refreshModelMenu()
            } catch {
                // 静默忽略后台拉取失败，用户可在设置中测试。
            }
        }
    }

    @objc private func modelSelectionChanged() {
        guard let title = modelPopup.selectedItem?.title else { return }
        if title == "翻译接口设置…" || title == "配置翻译/AI 接口…" {
            refreshModelMenu()
            NoteCenter.shared.showAISettings(tab: .translation)
            return
        }
        if title == "AI 接口与整理设置…" {
            refreshModelMenu()
            NoteCenter.shared.showAISettings(tab: .ai)
            return
        }
        if title == "改用 AI 接口翻译" {
            TranslationSettings.enabled = false
            refreshBackendUI()
            showStatus("已切换为使用 AI 接口翻译", error: false)
            return
        }
        if title == "刷新模型列表" {
            refreshModelMenu()
            modelsLoadedBaseURL = ""
            prefetchModelsIfNeeded()
            showStatus("正在刷新模型列表…", error: false)
            return
        }
        if title.hasPrefix("翻译：") || title == "选择模型" {
            refreshModelMenu()
            return
        }
        if case .openAI(_, _, let isDedicated) = TranslationSettings.activeBackend, isDedicated {
            TranslationSettings.model = title
        } else {
            AISettings.model = title
        }
        refreshModelMenu()
        showStatus("已切换模型：\(title)", error: false)
    }

    // MARK: - Window Modes & Top-right Actions

    @objc private func modeChanged() {
        viewMode = ViewMode(rawValue: modeSegment.selectedSegment) ?? .translation
        if viewMode != .translation {
            inputCollapsed = false
        }
        applyViewModeLayout()
        renderOutputForCurrentMode()
    }

    @objc private func toggleCollapseInput() {
        if viewMode != .translation {
            viewMode = .translation
            modeSegment.selectedSegment = 0
            inputCollapsed = true
        } else {
            inputCollapsed.toggle()
        }
        applyViewModeLayout()
        renderOutputForCurrentMode()
    }

    @objc private func togglePin() {
        isPinned.toggle()
        window?.level = isPinned ? .floating : .normal
        updatePinAppearance()
    }

    @objc private func toggleExpandWindow() {
        guard let window else { return }
        let visible = activeScreenVisibleFrame()
        let isCurrentlyExpanded = window.frame.width >= 560 || window.frame.height >= 430
        let target = isCurrentlyExpanded ? Self.compactSize : Self.expandedSize
        let newWidth = min(target.width, max(Self.minimumSize.width, visible.width - 60))
        let newHeight = min(target.height, max(Self.minimumSize.height, visible.height - 60))
        var frame = window.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = NSSize(width: newWidth, height: newHeight)
        frame.origin.x = min(max(visible.minX + 12, center.x - newWidth / 2), visible.maxX - newWidth - 12).rounded()
        frame.origin.y = min(max(visible.minY + 12, center.y - newHeight / 2), visible.maxY - newHeight - 12).rounded()
        window.setFrame(frame, display: true, animate: true)
        saveWindowFrame()
    }

    private func updatePinAppearance() {
        pinButton?.setSymbol(isPinned ? "pin.fill" : "pin", pointSize: 12)
        pinButton?.contentTintColor = isPinned ? .controlAccentColor : .secondaryLabelColor
    }

    private func applyViewModeLayout() {
        switch viewMode {
        case .translation:
            inputCard.isHidden = inputCollapsed
            outputCard.isHidden = false
            collapseButton.setSymbol(
                inputCollapsed ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                pointSize: 12
            )
        case .bilingual:
            inputCard.isHidden = false
            outputCard.isHidden = false
            collapseButton.setSymbol("arrow.down.right.and.arrow.up.left", pointSize: 12)
        case .source:
            inputCard.isHidden = false
            outputCard.isHidden = true
            collapseButton.setSymbol("arrow.down.right.and.arrow.up.left", pointSize: 12)
        }
    }

    @objc private func autoTranslateToggled() {
        autoTranslateOnPaste = autoTranslateCheckbox.state == .on
    }

    @objc private func formatChanged() {
        let format = currentFormatOption()
        UserDefaults.standard.set(format.rawValue, forKey: "translationPanelFormat")
    }

    // MARK: - Translation & OCR

    private func handleAfterPaste() {
        updatePlaceholders()
        updateActionStates()
        if autoTranslateOnPaste, !running {
            let trimmed = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                startTranslation()
            }
        }
    }

    private func recognizePastedImage(_ cgImage: CGImage) {
        ocrTask?.cancel()
        showStatus("正在识别截图中的文字…", error: false)
        ocrTask = Task { @MainActor [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                let lines = OCRService.recognize(cgImage: cgImage)
                return OCRService.formattedText(from: lines).text
            }.value
            guard let self, !Task.isCancelled else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                self.showStatus("未在粘贴的截图中识别出文字", error: true)
                return
            }
            self.inputView.string = trimmed
            self.updatePlaceholders()
            self.updateActionStates()
            self.showStatus("已识别截图文字 · \(trimmed.count) 字", error: false)
            if self.autoTranslateOnPaste, !self.running {
                self.startTranslation()
            }
        }
    }

    @objc private func translateClicked() {
        if running {
            cancelTranslation()
        } else {
            startTranslation()
        }
    }

    private func startTranslation() {
        let text = inputView.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showStatus("先输入或粘贴要翻译的内容", error: true)
            window?.makeFirstResponder(inputView)
            return
        }
        guard let backend = TranslationSettings.activeBackend else {
            showAISettingsAlert()
            return
        }

        let target = TranslationLanguage.savedTarget
        let source = TranslationLanguage.savedSource
        let option = currentFormatOption()
        let resolvedFormat: TranslationFormat = option == .auto ? TranslationFormat.detect(text) : option
        lastOutputFormat = resolvedFormat
        lastInputText = text
        lastTranslatedText = ""

        if viewMode == .source {
            viewMode = .translation
            modeSegment.selectedSegment = 0
            applyViewModeLayout()
        }

        translationTask?.cancel()
        translationGeneration += 1
        let generation = translationGeneration
        running = true
        outputView.string = ""
        updateRunningUI()
        showStatus("正在翻译…", error: false)

        translationTask = Task { @MainActor [weak self] in
            do {
                let result = try await DocumentTranslator.translate(
                    text: text,
                    source: source,
                    target: target,
                    format: resolvedFormat,
                    backend: backend,
                    onProgress: { [weak self] current, total in
                        guard let self, self.running, generation == self.translationGeneration else { return }
                        let message = total > 1 ? "正在翻译 \(current)/\(total) 段…" : "正在翻译…"
                        self.showStatus(message, error: false)
                    },
                    onPartial: { [weak self] partial in
                        guard let self, self.running, generation == self.translationGeneration else { return }
                        self.lastTranslatedText = partial
                        self.renderOutputForCurrentMode()
                        self.updatePlaceholders()
                        self.outputView.scrollToEndOfDocument(nil)
                    }
                )
                guard let self, !Task.isCancelled, generation == self.translationGeneration else { return }
                self.translationTask = nil
                self.running = false
                self.lastTranslatedText = result
                self.renderOutputForCurrentMode()
                self.updateRunningUI()
                self.showStatus("翻译完成 · \(Self.formatTitle(resolvedFormat)) · \(result.count) 字", error: false)
                HUD.shared.show("翻译完成")
            } catch {
                guard let self, generation == self.translationGeneration, !Task.isCancelled else { return }
                self.translationTask = nil
                self.running = false
                self.updateRunningUI()
                self.showStatus("翻译失败：\(error.localizedDescription)", error: true)
                HUD.shared.show("翻译失败")
            }
        }
    }

    private func cancelTranslation() {
        translationTask?.cancel()
        translationTask = nil
        translationGeneration += 1
        running = false
        updateRunningUI()
        showStatus("已取消翻译", error: false)
        HUD.shared.show("已取消翻译")
    }

    private func renderOutputForCurrentMode() {
        guard outputView != nil else { return }
        if lastTranslatedText.isEmpty {
            outputView.string = ""
            updatePlaceholders()
            updateActionStates()
            return
        }
        if viewMode == .bilingual, !lastInputText.isEmpty {
            outputView.textStorage?.setAttributedString(makeBilingualAttributedString(source: lastInputText, translated: lastTranslatedText))
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3.5
            paragraph.paragraphSpacing = 3.5
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
            outputView.textStorage?.setAttributedString(NSAttributedString(string: lastTranslatedText, attributes: attrs))
        }
        updatePlaceholders()
        updateActionStates()
    }

    private func makeBilingualAttributedString(source: String, translated: String) -> NSAttributedString {
        let splitParagraphs: (String) -> [String] = { text in
            let blocks = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if blocks.count > 1 { return blocks }
            let lines = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return lines.isEmpty ? [text.trimmingCharacters(in: .whitespacesAndNewlines)] : lines
        }

        let srcParts = splitParagraphs(source)
        let tgtParts = splitParagraphs(translated)
        let result = NSMutableAttributedString()

        let srcPara = NSMutableParagraphStyle()
        srcPara.lineSpacing = 3
        srcPara.paragraphSpacing = 3
        let tgtPara = NSMutableParagraphStyle()
        tgtPara.lineSpacing = 3.5
        tgtPara.paragraphSpacing = 10

        let srcAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: srcPara,
        ]
        let tgtAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: tgtPara,
        ]

        if srcParts.count == tgtParts.count {
            for index in srcParts.indices {
                result.append(NSAttributedString(string: srcParts[index] + "\n", attributes: srcAttrs))
                let suffix = index == srcParts.count - 1 ? "" : "\n"
                result.append(NSAttributedString(string: tgtParts[index] + suffix, attributes: tgtAttrs))
            }
        } else {
            result.append(NSAttributedString(string: source.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n", attributes: srcAttrs))
            result.append(NSAttributedString(string: translated.trimmingCharacters(in: .whitespacesAndNewlines), attributes: tgtAttrs))
        }
        return result
    }

    // MARK: - Bottom Bar Actions

    @objc private func clearAll() {
        if running { cancelTranslation() }
        ocrTask?.cancel()
        inputView.string = ""
        outputView.string = ""
        lastInputText = ""
        lastTranslatedText = ""
        showStatus("", error: false)
        updatePlaceholders()
        updateActionStates()
        window?.makeFirstResponder(inputView)
    }

    @objc private func copyOutput() {
        let text = viewMode == .bilingual ? outputView.string : (lastTranslatedText.isEmpty ? outputView.string : lastTranslatedText)
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if lastOutputFormat == .html, viewMode != .bilingual {
            pasteboard.setString(text, forType: .html)
        }
        showStatus("已复制译文", error: false)
        HUD.shared.show("已复制译文")
    }

    @objc private func openDocument() {
        let panel = NSOpenPanel()
        var types: [UTType] = [.plainText, .html]
        for ext in ["md", "markdown"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "打开文档"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
                throw NSError(domain: "TranslationPanel", code: 1, userInfo: [NSLocalizedDescriptionKey: "文件不是 UTF-8 / UTF-16 文本"])
            }
            inputView.string = text
            outputView.string = ""
            lastInputText = text
            lastTranslatedText = ""
            let ext = url.pathExtension.lowercased()
            let selected: TranslationFormat
            if ext == "md" || ext == "markdown" {
                selected = .markdown
            } else if ext == "html" || ext == "htm" {
                selected = .html
            } else {
                selected = .auto
            }
            formatPopup.selectItem(at: TranslationFormat.allCases.firstIndex(of: selected) ?? 0)
            UserDefaults.standard.set(selected.rawValue, forKey: "translationPanelFormat")
            showStatus("已打开 \(url.lastPathComponent) · \(text.count) 字", error: false)
            updatePlaceholders()
            updateActionStates()
            window?.makeFirstResponder(inputView)
        } catch {
            showStatus("打开失败：\(error.localizedDescription)", error: true)
        }
    }

    @objc private func saveOutput() {
        let text = lastTranslatedText.isEmpty ? outputView.string : lastTranslatedText
        guard !text.isEmpty else { return }
        let panel = NSSavePanel()
        let ext = lastOutputFormat.fileExtension
        if lastOutputFormat == .html {
            panel.allowedContentTypes = [.html]
        } else if lastOutputFormat == .markdown, let type = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [type]
        } else {
            panel.allowedContentTypes = [.plainText]
        }
        panel.nameFieldStringValue = "译文.\(ext)"
        panel.title = "保存译文"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            showStatus("已保存到 \(url.lastPathComponent)", error: false)
        } catch {
            showStatus("保存失败：\(error.localizedDescription)", error: true)
        }
    }

    // MARK: - Helpers

    private func activeScreenVisibleFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func centerWindowOnActiveScreen(_ window: NSWindow) {
        let visible = activeScreenVisibleFrame()
        let size = window.frame.size
        let x = visible.midX - size.width / 2
        let y = visible.midY - size.height / 2
        window.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }

    private func makeCombo(items: [String], value: String) -> NSComboBox {
        let combo = NSComboBox(frame: .zero)
        combo.isEditable = true
        combo.completes = true
        combo.numberOfVisibleItems = 14
        combo.addItems(withObjectValues: items)
        combo.stringValue = value
        combo.font = NSFont.systemFont(ofSize: 12.5)
        combo.controlSize = .regular
        combo.bezelStyle = .roundedBezel
        combo.translatesAutoresizingMaskIntoConstraints = false
        return combo
    }

    private func stylePlaceholder(_ label: NSTextField) {
        label.font = NSFont.systemFont(ofSize: 13)
        label.textColor = .placeholderTextColor
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func makeInputTextView() -> NSScrollView {
        let textView = TranslationInputTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
        configureTextView(textView, editable: true)
        return wrapInScroll(textView)
    }

    private func makeOutputTextView() -> NSScrollView {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
        configureTextView(textView, editable: false)
        return wrapInScroll(textView)
    }

    private func configureTextView(_ textView: NSTextView, editable: Bool) {
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isEditable = editable
        textView.isSelectable = true
        textView.allowsUndo = editable
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3.5
        paragraph.paragraphSpacing = 3.5
        let textFont = NSFont.systemFont(ofSize: 13)
        textView.font = textFont
        textView.textColor = .labelColor
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: textFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
    }

    private func wrapInScroll(_ textView: NSTextView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        return scroll
    }

    private static func formatInlineTitle(_ format: TranslationFormat) -> String {
        switch format {
        case .auto: return "格式:自动"
        case .plain: return "格式:纯文本"
        case .markdown: return "格式:Markdown"
        case .html: return "格式:HTML"
        }
    }

    private static func formatTitle(_ format: TranslationFormat) -> String {
        switch format {
        case .auto: return "自动检测"
        case .plain: return "纯文本"
        case .markdown: return "Markdown"
        case .html: return "HTML"
        }
    }

    private func currentFormatOption() -> TranslationFormat {
        let index = formatPopup.indexOfSelectedItem
        guard TranslationFormat.allCases.indices.contains(index) else { return .auto }
        return TranslationFormat.allCases[index]
    }

    private func updatePlaceholders() {
        inputPlaceholder?.isHidden = !inputView.string.isEmpty
        let src = Self.displayLanguageName(TranslationLanguage.savedSourceTitle)
        let tgt = Self.displayLanguageName(TranslationLanguage.savedTarget.title)
        outputPlaceholder?.stringValue = running
            ? "正在翻译，请稍候…"
            : "译文将逐块流式显示 · \(src) → \(tgt)"
        outputPlaceholder?.isHidden = !outputView.string.isEmpty
    }

    private func updateActionStates() {
        let hasInput = !inputView.string.isEmpty
        let hasOutput = !outputView.string.isEmpty || !lastTranslatedText.isEmpty
        copyButton?.isEnabled = !running && hasOutput
        saveButton?.isEnabled = !running && hasOutput
        clearButton?.isEnabled = !running && (hasInput || hasOutput)
    }

    private func updateRunningUI() {
        langButton?.isEnabled = !running
        formatPopup?.isEnabled = !running
        openButton?.isEnabled = !running
        modelPopup?.isEnabled = !running
        translateButton?.title = running ? "取消 ⌘↩" : "翻译 ⌘↩"
        translateButton?.isCancelling = running
        translateButton?.toolTip = running ? "取消翻译（⌘↩）" : "翻译（⌘↩）"
        if running {
            progressIndicator?.startAnimation(nil)
        } else {
            progressIndicator?.stopAnimation(nil)
        }
        updatePlaceholders()
        updateActionStates()
    }

    private func showStatus(_ message: String, error: Bool) {
        statusLabel?.stringValue = message
        statusLabel?.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func showAISettingsAlert() {
        let alert = NSAlert()
        alert.messageText = "需要先配置翻译或 AI 接口"
        alert.informativeText = "可以在「翻译接口」单独配置 DeepL / Azure / Google / 百度 / 有道 / DeepLX / 独立模型，也可以在「AI 接口与整理」配置通用大模型（配置任意一个即可使用翻译）。"
        alert.addButton(withTitle: "前往配置…")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            NoteCenter.shared.showAISettings(tab: .translation)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView, textView === inputView else { return }
        updatePlaceholders()
        updateActionStates()
    }
}
