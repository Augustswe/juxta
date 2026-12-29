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

private final class SubtleIconButton: NSButton {
    var onRightClick: ((NSEvent) -> Void)?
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

    override func rightMouseDown(with event: NSEvent) {
        if let onRightClick {
            onRightClick(event)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class TranslationInputTextView: NSTextView {
    var onPasteAction: (() -> Void)?
    var onPasteImage: ((CGImage) -> Void)?
    var onSubmitShortcut: (() -> Void)?
    var onTypingStateChange: ((Bool) -> Void)?

    private(set) var isTypingActive = false

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command && (event.keyCode == 36 || event.keyCode == 76) {
            onSubmitShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let incomingNonEmpty: Bool
        if let text = string as? String {
            incomingNonEmpty = !text.isEmpty
        } else if let attr = string as? NSAttributedString {
            incomingNonEmpty = attr.length > 0
        } else {
            incomingNonEmpty = false
        }
        isTypingActive = incomingNonEmpty
        onTypingStateChange?(incomingNonEmpty)
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        let active = hasMarkedText()
        if isTypingActive != active {
            isTypingActive = active
            onTypingStateChange?(active)
        }
    }

    override func unmarkText() {
        super.unmarkText()
        let active = hasMarkedText()
        isTypingActive = active
        onTypingStateChange?(active)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        isTypingActive = hasMarkedText()
        onTypingStateChange?(isTypingActive)
    }

    override func didChangeText() {
        super.didChangeText()
        isTypingActive = hasMarkedText()
        onTypingStateChange?(isTypingActive)
    }

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76), !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.isEmpty || flags == .command {
                onSubmitShortcut?()
                return
            }
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isTypingKey = !flags.contains(.command)
            && !flags.contains(.control)
            && !(event.charactersIgnoringModifiers ?? "").isEmpty
            && event.keyCode != 53
            && event.keyCode != 51
            && event.keyCode != 117
            && event.keyCode != 48
            && !(123...126).contains(event.keyCode)
        if isTypingKey {
            isTypingActive = true
            onTypingStateChange?(true)
        }
        super.keyDown(with: event)
        let active = hasMarkedText()
        if isTypingActive != active {
            isTypingActive = active
            onTypingStateChange?(active)
        }
    }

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

private final class TranslationOutputTextView: NSTextView {
    var onSpeakSelection: ((String) -> Void)?
    var onPhoneticSelection: ((String) -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let range = selectedRange()
        if range.length > 0 && range.length <= 80 {
            let selected = (string as NSString)
                .substring(with: range)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !selected.isEmpty && !selected.contains("\n") {
                let clipped = selected.count > 16 ? "\(selected.prefix(14))…" : selected
                let speakItem = NSMenuItem(
                    title: "朗读「\(clipped)」",
                    action: #selector(contextSpeakSelection(_:)),
                    keyEquivalent: ""
                )
                speakItem.target = self
                speakItem.representedObject = selected

                let phoneticItem = NSMenuItem(
                    title: "查看「\(clipped)」音标",
                    action: #selector(contextPhoneticSelection(_:)),
                    keyEquivalent: ""
                )
                phoneticItem.target = self
                phoneticItem.representedObject = selected

                menu.insertItem(NSMenuItem.separator(), at: 0)
                menu.insertItem(phoneticItem, at: 0)
                menu.insertItem(speakItem, at: 0)
            }
        }
        return menu
    }

    @objc private func contextSpeakSelection(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        onSpeakSelection?(text)
    }

    @objc private func contextPhoneticSelection(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        onPhoneticSelection?(text)
    }
}

private final class FloatingSelectionPillButton: NSButton {
    var onPress: (() -> Void)?
    private var hovered = false
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        setButtonType(.momentaryChange)
        font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        imagePosition = .imageLeading
        wantsLayer = true
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        target = self
        action = #selector(pressed)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func pressed() {
        onPress?()
    }

    func updateIcon(speaking: Bool) {
        let name = speaking ? "stop.circle.fill" : "speaker.wave.2.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: min(max(base.width + 16, 66), 210), height: 22)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg = NSColor.controlAccentColor.withAlphaComponent(hovered ? 0.98 : 0.90)
            layer?.backgroundColor = bg.cgColor
            layer?.cornerRadius = 11
            layer?.cornerCurve = .continuous
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.22
            layer?.shadowRadius = 4
            layer?.shadowOffset = NSSize(width: 0, height: -1)
            contentTintColor = .white
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.white,
                    .paragraphStyle: style,
                ]
            )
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

private final class TranslationPanelHostWindow: NSWindow {
    var onSubmitShortcut: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command && (event.keyCode == 36 || event.keyCode == 76) {
            onSubmitShortcut?()
            return true
        }
        return super.performKeyEquivalent(with: event)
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
    private var outputView: TranslationOutputTextView!
    private var outputStackView: NSStackView!
    private var outputScrollView: NSScrollView!
    private var inputPlaceholder: NSTextField!
    private var outputPlaceholder: NSTextField!

    private var formatPopup: NSPopUpButton!
    private var readInputButton: SubtleIconButton!
    private var submitHintLabel: NSTextField!
    private var progressIndicator: NSProgressIndicator!

    private var inputPhoneticBar: NSView!
    private var inputPhoneticDivider: NSView!
    private var inputPhoneticLabel: NSTextField!
    private var inputPhoneticUSButton: NSButton!
    private var inputPhoneticUKButton: NSButton!

    private var phoneticBar: NSView!
    private var phoneticDivider: NSView!
    private var phoneticLabel: NSTextField!
    private var phoneticUSButton: NSButton!
    private var phoneticUKButton: NSButton!
    private var selectionSpeakButton: FloatingSelectionPillButton!
    private var currentSourcePhonetic: PhoneticInfo?
    private var currentTargetPhonetic: PhoneticInfo?
    private var autoShowPhonetics = true
    private var phoneticLoading = false
    private var selectedOutputSnippet = ""
    private var selectedOutputRange = NSRange(location: 0, length: 0)
    private var selectionLookupTask: Task<Void, Never>?
    private var selectionLookupGen = 0
    private var outputScrollObserver: NSObjectProtocol?

    private var statusLabel: NSTextField!
    private var speakOutputButton: SubtleIconButton!
    private var phoneticButton: SubtleIconButton!
    private var openButton: SubtleIconButton!
    private var clearButton: SubtleIconButton!
    private var copyButton: SubtleIconButton!

    private var languagePopover: NSPopover?
    private var sourcePopup: NSPopUpButton?
    private var targetPopup: NSPopUpButton?
    private var terminateObserver: NSObjectProtocol?

    private var translationTask: Task<Void, Never>?
    private var modelFetchTask: Task<Void, Never>?
    private var ocrTask: Task<Void, Never>?
    private var phoneticTask: Task<Void, Never>?
    private var phoneticGeneration = 0
    private var translationGeneration = 0
    private var running = false
    private var inputCollapsed = false
    private var viewMode: ViewMode = .translation
    private var lastOutputFormat: TranslationFormat = .plain
    private var lastInputText = ""
    private var lastTranslatedText = ""
    private var lastResolvedTarget: TranslationLanguage = TranslationLanguage.savedTarget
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
        targetPopup?.selectItem(withTitle: TranslationLanguage.savedTargetTitle)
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

    func showWithText(_ text: String) {
        show()
        if inputCollapsed {
            inputCollapsed = false
            applyViewModeLayout()
        }
        inputView.string = text
        lastInputText = text
        lastTranslatedText = ""
        outputView.string = ""
        clearPhonetic()
        updatePlaceholders()
        updateActionStates()
        startTranslation()
    }

    func windowDidResize(_ notification: Notification) {
        saveWindowFrame()
        repositionSelectionSpeakButton()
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
        phoneticTask?.cancel()
        phoneticTask = nil
        SpeechService.shared.stop()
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

        let window = TranslationPanelHostWindow(
            contentRect: NSRect(x: 0, y: 0, width: initialWidth, height: initialHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.onSubmitShortcut = { [weak self] in
            self?.toggleTranslationShortcut()
        }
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
        inputView.onSubmitShortcut = { [weak self] in
            self?.toggleTranslationShortcut()
        }
        inputView.onTypingStateChange = { [weak self] _ in
            self?.updatePlaceholders()
        }
        inputScroll.translatesAutoresizingMaskIntoConstraints = false

        let outputScroll = makeOutputTextView()
        outputScrollView = outputScroll
        outputView = outputScroll.documentView as? TranslationOutputTextView
        outputView.delegate = self
        outputView.onSpeakSelection = { [weak self] selected in
            self?.speakSelectionText(selected)
        }
        outputView.onPhoneticSelection = { [weak self] selected in
            self?.lookupSelectionPhoneticExplicit(selected)
        }
        outputScroll.translatesAutoresizingMaskIntoConstraints = false
        outputScroll.contentView.postsBoundsChangedNotifications = true
        if outputScrollObserver == nil {
            outputScrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: outputScroll.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.repositionSelectionSpeakButton() }
            }
        }

        inputPlaceholder = PassthroughLabel(labelWithString: "粘贴或输入要翻译的文本/截图，按 ↩ 或 ⌘↩ 翻译")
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

        submitHintLabel = PassthroughLabel(labelWithString: "↩ 翻译 · ⇧↩ 换行")
        submitHintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        submitHintLabel.textColor = .tertiaryLabelColor
        submitHintLabel.translatesAutoresizingMaskIntoConstraints = false
        submitHintLabel.setContentHuggingPriority(.required, for: .horizontal)

        let inputInlineActions = NSStackView(views: [formatPopup, submitHintLabel, progressIndicator])
        inputInlineActions.orientation = .horizontal
        inputInlineActions.alignment = .centerY
        inputInlineActions.spacing = 8
        inputInlineActions.translatesAutoresizingMaskIntoConstraints = false

        readInputButton = SubtleIconButton(
            symbol: "speaker.wave.2",
            pointSize: 12,
            toolTip: "朗读原文（右键可调语速与英美音）",
            target: self,
            action: #selector(speakInputClicked)
        )
        readInputButton.onRightClick = { [weak self] event in
            self?.showSpeechOptionsMenu(event, anchor: self?.readInputButton)
        }

        inputPhoneticBar = NSView()
        inputPhoneticBar.translatesAutoresizingMaskIntoConstraints = false
        inputPhoneticBar.isHidden = true

        inputPhoneticDivider = NSView()
        inputPhoneticDivider.wantsLayer = true
        inputPhoneticDivider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.32).cgColor
        inputPhoneticDivider.translatesAutoresizingMaskIntoConstraints = false

        inputPhoneticLabel = NSTextField(labelWithString: "")
        inputPhoneticLabel.font = NSFont.systemFont(ofSize: 11.5)
        inputPhoneticLabel.textColor = .secondaryLabelColor
        inputPhoneticLabel.lineBreakMode = .byTruncatingTail
        inputPhoneticLabel.translatesAutoresizingMaskIntoConstraints = false
        inputPhoneticLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let srcPhoneticClick = NSClickGestureRecognizer(target: self, action: #selector(copySourcePhoneticClicked))
        inputPhoneticLabel.addGestureRecognizer(srcPhoneticClick)
        inputPhoneticLabel.toolTip = "点击复制原文音标/注音"

        inputPhoneticUSButton = NSButton(title: "美", target: self, action: #selector(speakSourcePhoneticUSClicked))
        inputPhoneticUSButton.bezelStyle = .inline
        inputPhoneticUSButton.controlSize = .small
        inputPhoneticUSButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        inputPhoneticUSButton.toolTip = "播放原文美音"
        inputPhoneticUSButton.translatesAutoresizingMaskIntoConstraints = false

        inputPhoneticUKButton = NSButton(title: "英", target: self, action: #selector(speakSourcePhoneticUKClicked))
        inputPhoneticUKButton.bezelStyle = .inline
        inputPhoneticUKButton.controlSize = .small
        inputPhoneticUKButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        inputPhoneticUKButton.toolTip = "播放原文英音"
        inputPhoneticUKButton.translatesAutoresizingMaskIntoConstraints = false

        inputPhoneticBar.addSubview(inputPhoneticDivider)
        inputPhoneticBar.addSubview(inputPhoneticLabel)
        inputPhoneticBar.addSubview(inputPhoneticUSButton)
        inputPhoneticBar.addSubview(inputPhoneticUKButton)

        let inputStack = NSStackView(views: [inputScroll, inputPhoneticBar])
        inputStack.orientation = .vertical
        inputStack.alignment = .leading
        inputStack.spacing = 0
        inputStack.translatesAutoresizingMaskIntoConstraints = false

        inputCard.addSubview(inputPlaceholder)
        inputCard.addSubview(inputStack)
        inputCard.addSubview(readInputButton)
        inputCard.addSubview(inputInlineActions)

        phoneticBar = NSView()
        phoneticBar.translatesAutoresizingMaskIntoConstraints = false
        phoneticBar.isHidden = true

        phoneticDivider = NSView()
        phoneticDivider.wantsLayer = true
        phoneticDivider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        phoneticDivider.translatesAutoresizingMaskIntoConstraints = false

        phoneticLabel = NSTextField(labelWithString: "")
        phoneticLabel.font = NSFont.systemFont(ofSize: 11.5)
        phoneticLabel.textColor = .secondaryLabelColor
        phoneticLabel.lineBreakMode = .byTruncatingTail
        phoneticLabel.translatesAutoresizingMaskIntoConstraints = false
        phoneticLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let phoneticClick = NSClickGestureRecognizer(target: self, action: #selector(copyPhoneticClicked))
        phoneticLabel.addGestureRecognizer(phoneticClick)
        phoneticLabel.toolTip = "点击复制译文音标/注音"

        phoneticUSButton = NSButton(title: "美", target: self, action: #selector(speakPhoneticUSClicked))
        phoneticUSButton.bezelStyle = .inline
        phoneticUSButton.controlSize = .small
        phoneticUSButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        phoneticUSButton.toolTip = "播放译文美音"
        phoneticUSButton.translatesAutoresizingMaskIntoConstraints = false

        phoneticUKButton = NSButton(title: "英", target: self, action: #selector(speakPhoneticUKClicked))
        phoneticUKButton.bezelStyle = .inline
        phoneticUKButton.controlSize = .small
        phoneticUKButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        phoneticUKButton.toolTip = "播放译文英音"
        phoneticUKButton.translatesAutoresizingMaskIntoConstraints = false

        phoneticBar.addSubview(phoneticDivider)
        phoneticBar.addSubview(phoneticLabel)
        phoneticBar.addSubview(phoneticUSButton)
        phoneticBar.addSubview(phoneticUKButton)

        let outputStack = NSStackView(views: [outputScroll, phoneticBar])
        outputStack.orientation = .vertical
        outputStack.alignment = .leading
        outputStack.spacing = 0
        outputStack.translatesAutoresizingMaskIntoConstraints = false
        outputStackView = outputStack

        selectionSpeakButton = FloatingSelectionPillButton(frame: .zero)
        selectionSpeakButton.isHidden = true
        selectionSpeakButton.toolTip = "点击朗读选中的单词或短语"
        selectionSpeakButton.onPress = { [weak self] in
            guard let self, !self.selectedOutputSnippet.isEmpty else { return }
            self.speakSelectionText(self.selectedOutputSnippet)
        }

        outputCard.addSubview(outputPlaceholder)
        outputCard.addSubview(outputStack)
        outputCard.addSubview(selectionSpeakButton)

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

        phoneticButton = SubtleIconButton(symbol: "textformat.abc", pointSize: 12, toolTip: "查看/生成音标或注音", target: self, action: #selector(lookupPhoneticClicked))
        speakOutputButton = SubtleIconButton(symbol: "speaker.wave.2", pointSize: 12, toolTip: "朗读译文（右键可调语速与英美音）", target: self, action: #selector(speakOutputClicked))
        speakOutputButton.onRightClick = { [weak self] event in
            self?.showSpeechOptionsMenu(event, anchor: self?.speakOutputButton)
        }
        openButton = SubtleIconButton(symbol: "folder", pointSize: 12.5, toolTip: "打开 .txt / .md / .html 文件", target: self, action: #selector(openDocument))
        clearButton = SubtleIconButton(symbol: "trash", pointSize: 12, toolTip: "清空内容", target: self, action: #selector(clearAll))
        copyButton = SubtleIconButton(symbol: "doc.on.doc", pointSize: 12.5, toolTip: "复制译文", target: self, action: #selector(copyOutput))

        let bottomIcons = NSStackView(views: [phoneticButton, speakOutputButton, openButton, clearButton, copyButton])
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

            inputStack.topAnchor.constraint(equalTo: inputCard.topAnchor, constant: 2),
            inputStack.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor),
            inputStack.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor),
            inputStack.bottomAnchor.constraint(equalTo: inputInlineActions.topAnchor, constant: -2),

            inputScroll.widthAnchor.constraint(equalTo: inputStack.widthAnchor),
            inputPhoneticBar.widthAnchor.constraint(equalTo: inputStack.widthAnchor),
            inputPhoneticBar.heightAnchor.constraint(equalToConstant: 23),

            inputPhoneticDivider.topAnchor.constraint(equalTo: inputPhoneticBar.topAnchor),
            inputPhoneticDivider.leadingAnchor.constraint(equalTo: inputPhoneticBar.leadingAnchor, constant: 10),
            inputPhoneticDivider.trailingAnchor.constraint(equalTo: inputPhoneticBar.trailingAnchor, constant: -10),
            inputPhoneticDivider.heightAnchor.constraint(equalToConstant: 0.5),

            inputPhoneticLabel.leadingAnchor.constraint(equalTo: inputPhoneticBar.leadingAnchor, constant: 10),
            inputPhoneticLabel.centerYAnchor.constraint(equalTo: inputPhoneticBar.centerYAnchor, constant: 1),
            inputPhoneticLabel.trailingAnchor.constraint(lessThanOrEqualTo: inputPhoneticUSButton.leadingAnchor, constant: -6),

            inputPhoneticUSButton.trailingAnchor.constraint(equalTo: inputPhoneticUKButton.leadingAnchor, constant: -4),
            inputPhoneticUSButton.centerYAnchor.constraint(equalTo: inputPhoneticBar.centerYAnchor, constant: 1),
            inputPhoneticUKButton.trailingAnchor.constraint(equalTo: inputPhoneticBar.trailingAnchor, constant: -10),
            inputPhoneticUKButton.centerYAnchor.constraint(equalTo: inputPhoneticBar.centerYAnchor, constant: 1),

            inputPlaceholder.topAnchor.constraint(equalTo: inputScroll.topAnchor, constant: 10),
            inputPlaceholder.leadingAnchor.constraint(equalTo: inputScroll.leadingAnchor, constant: 12),
            inputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: inputScroll.trailingAnchor, constant: -12),

            readInputButton.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor, constant: 8),
            readInputButton.centerYAnchor.constraint(equalTo: inputInlineActions.centerYAnchor),

            inputInlineActions.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: -10),
            inputInlineActions.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: -7),

            outputStack.topAnchor.constraint(equalTo: outputCard.topAnchor, constant: 2),
            outputStack.leadingAnchor.constraint(equalTo: outputCard.leadingAnchor),
            outputStack.trailingAnchor.constraint(equalTo: outputCard.trailingAnchor),
            outputStack.bottomAnchor.constraint(equalTo: outputCard.bottomAnchor, constant: -2),

            outputScroll.widthAnchor.constraint(equalTo: outputStack.widthAnchor),
            phoneticBar.widthAnchor.constraint(equalTo: outputStack.widthAnchor),
            phoneticBar.heightAnchor.constraint(equalToConstant: 26),

            phoneticDivider.topAnchor.constraint(equalTo: phoneticBar.topAnchor),
            phoneticDivider.leadingAnchor.constraint(equalTo: phoneticBar.leadingAnchor, constant: 10),
            phoneticDivider.trailingAnchor.constraint(equalTo: phoneticBar.trailingAnchor, constant: -10),
            phoneticDivider.heightAnchor.constraint(equalToConstant: 0.5),

            phoneticLabel.leadingAnchor.constraint(equalTo: phoneticBar.leadingAnchor, constant: 10),
            phoneticLabel.centerYAnchor.constraint(equalTo: phoneticBar.centerYAnchor, constant: 1),
            phoneticLabel.trailingAnchor.constraint(lessThanOrEqualTo: phoneticUSButton.leadingAnchor, constant: -6),

            phoneticUSButton.trailingAnchor.constraint(equalTo: phoneticUKButton.leadingAnchor, constant: -4),
            phoneticUSButton.centerYAnchor.constraint(equalTo: phoneticBar.centerYAnchor, constant: 1),
            phoneticUKButton.trailingAnchor.constraint(equalTo: phoneticBar.trailingAnchor, constant: -10),
            phoneticUKButton.centerYAnchor.constraint(equalTo: phoneticBar.centerYAnchor, constant: 1),

            outputPlaceholder.topAnchor.constraint(equalTo: outputScroll.topAnchor, constant: 10),
            outputPlaceholder.leadingAnchor.constraint(equalTo: outputScroll.leadingAnchor, constant: 12),
            outputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: outputScroll.trailingAnchor, constant: -12),

            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            statusLabel.centerYAnchor.constraint(equalTo: bottomIcons.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: bottomIcons.leadingAnchor, constant: -10),

            bottomIcons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            bottomIcons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -7),
        ])

        SpeechService.shared.onStateChange = { [weak self] in
            self?.updateSpeechUI()
        }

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

        let srcPopup = makeLanguagePopup(
            items: TranslationLanguage.sourceTitles,
            selected: TranslationLanguage.savedSourceTitle,
            action: #selector(sourcePopupChanged(_:))
        )
        let tgtPopup = makeLanguagePopup(
            items: TranslationLanguage.targetTitles,
            selected: TranslationLanguage.savedTargetTitle,
            action: #selector(targetPopupChanged(_:))
        )

        self.sourcePopup = srcPopup
        self.targetPopup = tgtPopup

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

        let row = NSStackView(views: [srcPopup, swap, tgtPopup])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false

        let presets: [(String, String, String)] = [
            ("自动 ⇄ 自动", TranslationLanguage.autoTitle, TranslationLanguage.autoTargetTitle),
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
            srcPopup.widthAnchor.constraint(equalToConstant: 150),
            tgtPopup.widthAnchor.constraint(equalToConstant: 158),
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
        if let src = sourcePopup?.selectedItem?.title {
            TranslationLanguage.savedSourceTitle = src
        }
        if let tgt = targetPopup?.selectedItem?.title {
            TranslationLanguage.savedTargetTitle = tgt
        }
        refreshLanguageUI()
    }

    @objc private func presetPairClicked(_ sender: NSButton) {
        let presets: [(String, String)] = [
            (TranslationLanguage.autoTitle, TranslationLanguage.autoTargetTitle),
            (TranslationLanguage.autoTitle, "简体中文"),
            ("英语（English）", "简体中文"),
            ("简体中文", "英语（English）"),
            ("日语（日本語）", "简体中文"),
        ]
        guard presets.indices.contains(sender.tag) else { return }
        let pair = presets[sender.tag]
        TranslationLanguage.savedSourceTitle = pair.0
        TranslationLanguage.savedTargetTitle = pair.1
        sourcePopup?.selectItem(withTitle: pair.0)
        targetPopup?.selectItem(withTitle: pair.1)
        refreshLanguageUI()
        languagePopover?.close()
    }

    @objc private func sourcePopupChanged(_ sender: NSPopUpButton) {
        let title = sender.selectedItem?.title ?? TranslationLanguage.autoTitle
        TranslationLanguage.savedSourceTitle = title
        refreshLanguageUI()
    }

    @objc private func targetPopupChanged(_ sender: NSPopUpButton) {
        let title = sender.selectedItem?.title ?? TranslationLanguage.autoTargetTitle
        TranslationLanguage.savedTargetTitle = title
        refreshLanguageUI()
    }

    @objc private func swapLanguages() {
        let source = sourcePopup?.selectedItem?.title ?? TranslationLanguage.savedSourceTitle
        let targetTitle = targetPopup?.selectedItem?.title ?? TranslationLanguage.savedTargetTitle
        let nextSource: String
        let nextTargetTitle: String
        if targetTitle == TranslationLanguage.autoTargetTitle {
            if source == TranslationLanguage.autoTitle {
                nextSource = "简体中文"
                nextTargetTitle = "英语（English）"
            } else {
                nextSource = TranslationLanguage.autoTitle
                nextTargetTitle = source
            }
        } else if source.isEmpty || source == TranslationLanguage.autoTitle {
            nextSource = targetTitle
            let fallbackID = (TranslationLanguage.resolve(title: targetTitle)?.id == TranslationLanguage.defaultTargetID) ? "en" : TranslationLanguage.defaultTargetID
            nextTargetTitle = TranslationLanguage.all.first { $0.id == fallbackID }?.title ?? targetTitle
        } else {
            nextSource = targetTitle
            nextTargetTitle = source
        }
        TranslationLanguage.savedSourceTitle = nextSource
        TranslationLanguage.savedTargetTitle = nextTargetTitle
        sourcePopup?.selectItem(withTitle: nextSource)
        targetPopup?.selectItem(withTitle: nextTargetTitle)
        refreshLanguageUI()
    }

    private func refreshLanguageUI() {
        let sourceTitle = TranslationLanguage.savedSourceTitle
        let targetTitle = TranslationLanguage.savedTargetTitle
        if sourceTitle == TranslationLanguage.autoTitle && targetTitle == TranslationLanguage.autoTargetTitle {
            langButton?.displayTitle = "自动 ⇄ 自动"
        } else {
            langButton?.displayTitle = "\(Self.shortLanguageCode(sourceTitle)) → \(Self.shortLanguageCode(targetTitle))"
        }
        updatePlaceholders()
    }

    private static func shortLanguageCode(_ title: String) -> String {
        switch title {
        case TranslationLanguage.autoTitle: return "自动"
        case TranslationLanguage.autoTargetTitle: return "自动"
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
        if title == TranslationLanguage.autoTargetTitle { return "自动（中英互译）" }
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
        let trimmed = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if autoTranslateOnPaste {
            startTranslation()
        } else {
            showStatus("已粘贴 · 按 ↩ 或 ⌘↩ 翻译", error: false)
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
            if self.autoTranslateOnPaste {
                self.startTranslation()
            } else {
                self.showStatus("已识别截图文字 · \(trimmed.count) 字 · 按 ↩ 翻译", error: false)
            }
        }
    }

    @objc private func toggleTranslationShortcut() {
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

        let target = TranslationLanguage.effectiveTarget(for: text)
        let source = TranslationLanguage.savedSource
        lastResolvedTarget = target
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
        clearPhonetic()
        updateRunningUI()
        showStatus("正在翻译…（按 ⌘↩ 取消）", error: false)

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
                self.refreshAutomaticPhonetic(sourceText: text, translatedText: result, sourceLang: source, targetLang: target)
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
            hideSelectionSpeakButton()
            updatePlaceholders()
            updateActionStates()
            return
        }
        if viewMode == .bilingual, !lastInputText.isEmpty {
            outputView.textStorage?.setAttributedString(
                makeBilingualAttributedString(
                    source: lastInputText,
                    translated: lastTranslatedText,
                    sourcePhonetic: autoShowPhonetics ? currentSourcePhonetic : nil,
                    targetPhonetic: autoShowPhonetics ? currentTargetPhonetic : nil
                )
            )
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
        hideSelectionSpeakButton()
        updatePlaceholders()
        updateActionStates()
    }

    private func makeBilingualAttributedString(
        source: String,
        translated: String,
        sourcePhonetic: PhoneticInfo?,
        targetPhonetic: PhoneticInfo?
    ) -> NSAttributedString {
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
        srcPara.paragraphSpacing = 2
        let phoneticPara = NSMutableParagraphStyle()
        phoneticPara.lineSpacing = 2.5
        phoneticPara.paragraphSpacing = 6
        let tgtPara = NSMutableParagraphStyle()
        tgtPara.lineSpacing = 3.5
        tgtPara.paragraphSpacing = 2

        let srcAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: srcPara,
        ]
        let phoneticAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor.tertiaryLabelColor,
            .paragraphStyle: phoneticPara,
        ]
        let tgtAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: tgtPara,
        ]

        let srcPh = sourcePhonetic?.displaySummary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tgtPh = targetPhonetic?.displaySummary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if srcParts.count == 1 && tgtParts.count == 1 {
            result.append(NSAttributedString(string: srcParts[0] + "\n", attributes: srcAttrs))
            if !srcPh.isEmpty {
                result.append(NSAttributedString(string: "\(srcPh)\n", attributes: phoneticAttrs))
            } else {
                result.append(NSAttributedString(string: "\n", attributes: phoneticAttrs))
            }
            result.append(NSAttributedString(string: tgtParts[0], attributes: tgtAttrs))
            if !tgtPh.isEmpty {
                result.append(NSAttributedString(string: "\n\(tgtPh)", attributes: phoneticAttrs))
            }
        } else if srcParts.count == tgtParts.count {
            for index in srcParts.indices {
                result.append(NSAttributedString(string: srcParts[index] + "\n", attributes: srcAttrs))
                let suffix = index == srcParts.count - 1 ? "" : "\n\n"
                result.append(NSAttributedString(string: tgtParts[index] + suffix, attributes: tgtAttrs))
            }
            if !srcPh.isEmpty || !tgtPh.isEmpty {
                result.append(NSAttributedString(string: "\n", attributes: phoneticAttrs))
                if !srcPh.isEmpty {
                    result.append(NSAttributedString(string: "\n原文注音：\(srcPh)", attributes: phoneticAttrs))
                }
                if !tgtPh.isEmpty {
                    result.append(NSAttributedString(string: "\n译文注音：\(tgtPh)", attributes: phoneticAttrs))
                }
            }
        } else {
            result.append(NSAttributedString(string: source.trimmingCharacters(in: .whitespacesAndNewlines) + "\n", attributes: srcAttrs))
            if !srcPh.isEmpty {
                result.append(NSAttributedString(string: "\(srcPh)\n", attributes: phoneticAttrs))
            }
            result.append(NSAttributedString(string: "\n" + translated.trimmingCharacters(in: .whitespacesAndNewlines), attributes: tgtAttrs))
            if !tgtPh.isEmpty {
                result.append(NSAttributedString(string: "\n\(tgtPh)", attributes: phoneticAttrs))
            }
        }
        return result
    }

    // MARK: - Bottom Bar Actions

    @objc private func clearAll() {
        if running { cancelTranslation() }
        ocrTask?.cancel()
        phoneticTask?.cancel()
        SpeechService.shared.stop()
        inputView.unmarkText()
        inputView.string = ""
        outputView.string = ""
        lastInputText = ""
        lastTranslatedText = ""
        clearPhonetic()
        showStatus("", error: false)
        updatePlaceholders()
        updateActionStates()
        window?.makeFirstResponder(inputView)
    }

    // MARK: - Speech & Phonetics

    private func refreshAutomaticPhonetic(sourceText: String, translatedText: String, sourceLang: TranslationLanguage?, targetLang: TranslationLanguage) {
        phoneticTask?.cancel()
        phoneticGeneration += 1
        let gen = phoneticGeneration
        phoneticTask = Task { @MainActor [weak self] in
            let pair = await PhoneticService.lookupPair(
                sourceText: sourceText,
                translatedText: translatedText,
                sourceHint: sourceLang,
                targetHint: targetLang
            )
            guard let self, !Task.isCancelled, gen == self.phoneticGeneration else { return }
            self.applyPhoneticPair(pair)
        }
    }

    @objc private func lookupPhoneticClicked() {
        if currentSourcePhonetic != nil || currentTargetPhonetic != nil {
            autoShowPhonetics.toggle()
            applyPhoneticVisibility()
            if viewMode == .bilingual {
                renderOutputForCurrentMode()
            }
            return
        }
        let src = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let tgt = (lastTranslatedText.isEmpty ? outputView.string : lastTranslatedText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty || !tgt.isEmpty else {
            showStatus("先输入或翻译内容后再查看音标", error: true)
            return
        }
        guard !phoneticLoading else { return }
        phoneticLoading = true
        autoShowPhonetics = true
        phoneticTask?.cancel()
        phoneticGeneration += 1
        let gen = phoneticGeneration
        showStatus("正在生成双边音标与注音…", error: false)
        phoneticTask = Task { @MainActor [weak self] in
            defer { self?.phoneticLoading = false }
            let pair = await PhoneticService.lookupPair(
                sourceText: src,
                translatedText: tgt,
                sourceHint: TranslationLanguage.savedSource,
                targetHint: self?.lastResolvedTarget ?? TranslationLanguage.effectiveTarget(for: src)
            )
            var resolvedSrc = pair.source
            var resolvedTgt = pair.target
            if resolvedSrc == nil && !src.isEmpty {
                resolvedSrc = try? await PhoneticService.lookupExplicit(text: src, languageHint: TranslationLanguage.savedSource)
            }
            if resolvedTgt == nil && !tgt.isEmpty {
                resolvedTgt = try? await PhoneticService.lookupExplicit(text: tgt, languageHint: self?.lastResolvedTarget ?? TranslationLanguage.savedTarget)
            }
            guard let self, !Task.isCancelled, gen == self.phoneticGeneration else { return }
            if resolvedSrc != nil || resolvedTgt != nil {
                self.applyPhoneticPair(BilingualPhonetics(source: resolvedSrc, target: resolvedTgt))
                self.showStatus("已生成音标与注音", error: false)
            } else {
                self.showStatus("暂未查到该内容的音标或注音", error: false)
            }
        }
    }

    private func applyPhoneticPair(_ pair: BilingualPhonetics) {
        currentSourcePhonetic = pair.source
        currentTargetPhonetic = pair.target
        applyPhoneticVisibility()
        if viewMode == .bilingual && !lastTranslatedText.isEmpty {
            renderOutputForCurrentMode()
        }
    }

    private func applyPhoneticVisibility() {
        if autoShowPhonetics, let src = currentSourcePhonetic, !src.displaySummary.isEmpty {
            inputPhoneticLabel.stringValue = "\(src.sourceLabel)：\(src.displaySummary)"
            let isEn = PhoneticService.detectKind(text: src.text, hint: TranslationLanguage.savedSource) == "en" || src.usPhonetic != nil || src.ukPhonetic != nil
            inputPhoneticUSButton.isHidden = !isEn
            inputPhoneticUKButton.isHidden = !isEn
            inputPhoneticBar.isHidden = false
        } else {
            inputPhoneticBar.isHidden = true
            inputPhoneticLabel.stringValue = ""
            inputPhoneticUSButton.isHidden = true
            inputPhoneticUKButton.isHidden = true
        }

        if autoShowPhonetics, let tgt = currentTargetPhonetic, !tgt.displaySummary.isEmpty {
            phoneticLabel.stringValue = "\(tgt.sourceLabel)：\(tgt.displaySummary)"
            let isEn = PhoneticService.detectKind(text: tgt.text, hint: lastResolvedTarget) == "en" || tgt.usPhonetic != nil || tgt.ukPhonetic != nil
            phoneticUSButton.isHidden = !isEn
            phoneticUKButton.isHidden = !isEn
            phoneticBar.isHidden = false
        } else {
            phoneticBar.isHidden = true
            phoneticLabel.stringValue = ""
            phoneticUSButton.isHidden = true
            phoneticUKButton.isHidden = true
        }
        updateSpeechUI()
    }

    private func clearPhonetic() {
        phoneticTask?.cancel()
        phoneticGeneration += 1
        selectionLookupTask?.cancel()
        selectionLookupGen += 1
        currentSourcePhonetic = nil
        currentTargetPhonetic = nil
        selectedOutputSnippet = ""
        hideSelectionSpeakButton()
        applyPhoneticVisibility()
    }

    @objc private func copySourcePhoneticClicked() {
        guard let text = currentSourcePhonetic?.displaySummary, !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showStatus("已复制原文音标", error: false)
        HUD.shared.show("已复制原文音标")
    }

    @objc private func copyPhoneticClicked() {
        guard let text = currentTargetPhonetic?.displaySummary, !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showStatus("已复制译文音标", error: false)
        HUD.shared.show("已复制译文音标")
    }

    @objc private func speakInputClicked() {
        let selRange = inputView.selectedRange()
        let fullText = inputView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedText: String? = {
            guard selRange.length > 0 else { return nil }
            let s = (inputView.string as NSString).substring(with: selRange).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }()
        let text = selectedText ?? fullText
        guard !text.isEmpty else {
            showStatus("先输入或粘贴要朗读的内容", error: true)
            return
        }
        let info = (currentSourcePhonetic?.text.caseInsensitiveCompare(text) == .orderedSame) ? currentSourcePhonetic : nil
        let audio = SpeechService.englishAccent == .uk ? info?.ukAudioURL : info?.usAudioURL
        let lang = selectedText == nil ? TranslationLanguage.savedSource : nil
        SpeechService.shared.toggle(text: text, language: lang, role: .panelSource, preferredAudioURL: audio)
    }

    @objc private func speakOutputClicked() {
        if !selectedOutputSnippet.isEmpty {
            speakSelectionText(selectedOutputSnippet)
            return
        }
        let text = (lastTranslatedText.isEmpty ? outputView.string : lastTranslatedText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            showStatus("还没有可朗读的译文", error: true)
            return
        }
        let info = (currentTargetPhonetic?.text.caseInsensitiveCompare(text) == .orderedSame) ? currentTargetPhonetic : nil
        let audio = SpeechService.englishAccent == .uk ? info?.ukAudioURL : info?.usAudioURL
        SpeechService.shared.toggle(text: text, language: lastResolvedTarget, role: .panelTarget, preferredAudioURL: audio)
    }

    private func speakSelectionText(_ word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cached = PhoneticService.cachedYoudao(for: trimmed)
        let audio = SpeechService.englishAccent == .uk ? cached?.ukAudioURL : cached?.usAudioURL
        SpeechService.shared.toggle(text: trimmed, language: nil, role: .panelSelection, preferredAudioURL: audio)
    }

    private func lookupSelectionPhoneticExplicit(_ word: String) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showStatus("正在查询「\(trimmed)」音标…", error: false)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let info = try? await PhoneticService.lookupExplicit(text: trimmed, languageHint: nil) {
                self.showStatus("「\(trimmed)」\(info.sourceLabel)：\(info.displaySummary)", error: false)
            } else {
                self.showStatus("暂未查到「\(trimmed)」的音标", error: false)
            }
        }
    }

    @objc private func speakSourcePhoneticUSClicked() {
        guard let info = currentSourcePhonetic else { return }
        SpeechService.shared.toggle(
            text: info.text,
            language: TranslationLanguage.resolve(title: "en"),
            role: .panelSourcePhoneticUS,
            preferredAudioURL: info.usAudioURL,
            accentOverride: .us
        )
    }

    @objc private func speakSourcePhoneticUKClicked() {
        guard let info = currentSourcePhonetic else { return }
        SpeechService.shared.toggle(
            text: info.text,
            language: TranslationLanguage.resolve(title: "en"),
            role: .panelSourcePhoneticUK,
            preferredAudioURL: info.ukAudioURL,
            accentOverride: .uk
        )
    }

    @objc private func speakPhoneticUSClicked() {
        guard let info = currentTargetPhonetic else { return }
        SpeechService.shared.toggle(
            text: info.text,
            language: TranslationLanguage.resolve(title: "en"),
            role: .panelPhoneticUS,
            preferredAudioURL: info.usAudioURL,
            accentOverride: .us
        )
    }

    @objc private func speakPhoneticUKClicked() {
        guard let info = currentTargetPhonetic else { return }
        SpeechService.shared.toggle(
            text: info.text,
            language: TranslationLanguage.resolve(title: "en"),
            role: .panelPhoneticUK,
            preferredAudioURL: info.ukAudioURL,
            accentOverride: .uk
        )
    }

    private func showSpeechOptionsMenu(_ event: NSEvent, anchor: NSView?) {
        let menu = NSMenu()
        let accentHeader = NSMenuItem(title: "英文发音偏好", action: nil, keyEquivalent: "")
        accentHeader.isEnabled = false
        menu.addItem(accentHeader)
        for accent in EnglishAccent.allCases {
            let item = NSMenuItem(title: accent.title, action: #selector(speechAccentChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = accent.rawValue
            item.state = SpeechService.englishAccent == accent ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let rateHeader = NSMenuItem(title: "朗读语速", action: nil, keyEquivalent: "")
        rateHeader.isEnabled = false
        menu.addItem(rateHeader)
        let rates: [(String, Float)] = [("0.8× 慢速", 0.8), ("1.0× 正常", 1.0), ("1.2× 较快", 1.2)]
        for (title, val) in rates {
            let item = NSMenuItem(title: title, action: #selector(speechRateChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = val
            item.state = abs(SpeechService.savedRate - val) < 0.05 ? .on : .off
            menu.addItem(item)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: anchor ?? window!.contentView!)
    }

    @objc private func speechAccentChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let accent = EnglishAccent(rawValue: raw) else { return }
        SpeechService.englishAccent = accent
        showStatus("英文发音已设为：\(accent.title)", error: false)
    }

    @objc private func speechRateChosen(_ sender: NSMenuItem) {
        guard let rate = sender.representedObject as? Float else { return }
        SpeechService.savedRate = rate
        showStatus("朗读语速已设为 \(String(format: "%.1f×", rate))", error: false)
    }

    private func updateSpeechUI() {
        let role = SpeechService.shared.activeRole
        let speakingInput = role == .panelSource
        let speakingOutput = role == .panelTarget
        let speakingSelection = role == .panelSelection
        readInputButton?.setSymbol(speakingInput ? "stop.circle.fill" : "speaker.wave.2", pointSize: 12.5)
        readInputButton?.contentTintColor = speakingInput ? .controlAccentColor : .secondaryLabelColor
        readInputButton?.toolTip = speakingInput ? "停止朗读" : "朗读原文（右键可调语速与英美音）"
        speakOutputButton?.setSymbol(speakingOutput ? "stop.circle.fill" : "speaker.wave.2", pointSize: 12.5)
        speakOutputButton?.contentTintColor = speakingOutput ? .controlAccentColor : .secondaryLabelColor
        speakOutputButton?.toolTip = speakingOutput ? "停止朗读" : "朗读译文（右键可调语速与英美音）"
        selectionSpeakButton?.updateIcon(speaking: speakingSelection)
        let hasAnyPhonetic = (currentSourcePhonetic != nil || currentTargetPhonetic != nil) && autoShowPhonetics
        phoneticButton?.contentTintColor = hasAnyPhonetic ? .controlAccentColor : .secondaryLabelColor
        phoneticButton?.toolTip = hasAnyPhonetic ? "显示/隐藏自动音标与注音" : "生成双边音标与注音"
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
            clearPhonetic()
            if inputCollapsed {
                inputCollapsed = false
                applyViewModeLayout()
            }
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

    private func makeLanguagePopup(items: [String], selected: String, action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: items)
        if items.contains(selected) {
            popup.selectItem(withTitle: selected)
        } else {
            popup.selectItem(at: 0)
        }
        popup.font = NSFont.systemFont(ofSize: 12.5)
        popup.controlSize = .regular
        popup.target = self
        popup.action = action
        popup.translatesAutoresizingMaskIntoConstraints = false
        return popup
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
        let textView = TranslationOutputTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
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
        let hasInputOrComposition = !inputView.string.isEmpty || inputView.hasMarkedText() || inputView.isTypingActive
        inputPlaceholder?.isHidden = hasInputOrComposition
        let src = Self.displayLanguageName(TranslationLanguage.savedSourceTitle)
        let tgt = Self.displayLanguageName(TranslationLanguage.savedTargetTitle)
        outputPlaceholder?.stringValue = running
            ? "正在翻译，请稍候…"
            : "译文将逐块流式显示 · \(src) → \(tgt)"
        outputPlaceholder?.isHidden = !outputView.string.isEmpty
    }

    private func updateActionStates() {
        let hasInput = !inputView.string.isEmpty
        let hasOutput = !outputView.string.isEmpty || !lastTranslatedText.isEmpty
        readInputButton?.isEnabled = hasInput
        speakOutputButton?.isEnabled = !running && hasOutput
        phoneticButton?.isEnabled = !running && (hasInput || hasOutput)
        copyButton?.isEnabled = !running && hasOutput
        clearButton?.isEnabled = !running && (hasInput || hasOutput)
        updateSpeechUI()
    }

    private func updateRunningUI() {
        langButton?.isEnabled = !running
        formatPopup?.isEnabled = !running
        openButton?.isEnabled = !running
        modelPopup?.isEnabled = !running
        if running {
            progressIndicator?.startAnimation(nil)
            submitHintLabel?.stringValue = "⌘↩ 取消"
        } else {
            progressIndicator?.stopAnimation(nil)
            submitHintLabel?.stringValue = "↩ 翻译 · ⇧↩ 换行"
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

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView, textView === outputView else { return }
        let range = outputView.selectedRange()
        guard range.length > 0 && range.length <= 80 else {
            selectedOutputSnippet = ""
            selectedOutputRange = NSRange(location: 0, length: 0)
            selectionLookupTask?.cancel()
            hideSelectionSpeakButton()
            return
        }
        let selected = (outputView.string as NSString)
            .substring(with: range)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty && !selected.contains("\n") else {
            selectedOutputSnippet = ""
            selectedOutputRange = NSRange(location: 0, length: 0)
            hideSelectionSpeakButton()
            return
        }
        selectedOutputSnippet = selected
        selectedOutputRange = range
        let clipped = selected.count > 14 ? "\(selected.prefix(12))…" : selected
        selectionSpeakButton.title = "读「\(clipped)」"
        selectionSpeakButton.updateIcon(speaking: SpeechService.shared.activeRole == .panelSelection)
        repositionSelectionSpeakButton()

        if selected.count <= 36 {
            selectionLookupTask?.cancel()
            selectionLookupGen += 1
            let gen = selectionLookupGen
            selectionLookupTask = Task { @MainActor [weak self] in
                if let info = await PhoneticService.lookupAutomatic(text: selected, languageHint: nil) {
                    guard let self, !Task.isCancelled, gen == self.selectionLookupGen, self.selectedOutputSnippet == selected else { return }
                    self.showStatus("「\(selected)」\(info.sourceLabel)：\(info.displaySummary)", error: false)
                }
            }
        }
    }

    private func hideSelectionSpeakButton() {
        selectionSpeakButton?.isHidden = true
    }

    private func repositionSelectionSpeakButton() {
        guard let selectionSpeakButton,
              let outputCard,
              let outputView,
              let window,
              !selectedOutputSnippet.isEmpty,
              selectedOutputRange.length > 0,
              selectedOutputRange.location + selectedOutputRange.length <= (outputView.string as NSString).length,
              !outputCard.isHidden else {
            selectionSpeakButton?.isHidden = true
            return
        }
        let screenRect = outputView.firstRect(forCharacterRange: selectedOutputRange, actualRange: nil)
        guard screenRect != .zero else {
            selectionSpeakButton.isHidden = true
            return
        }
        let winRect = window.convertFromScreen(screenRect)
        let cardRect = outputCard.convert(winRect, from: nil)
        let scrollRect = outputCard.convert(outputScrollView.frame, from: outputStackView)
        guard cardRect.maxY >= scrollRect.minY - 6 && cardRect.minY <= scrollRect.maxY + 6 else {
            selectionSpeakButton.isHidden = true
            return
        }
        let pillSize = selectionSpeakButton.intrinsicContentSize
        let margin: CGFloat = 8
        let x = min(max(margin, cardRect.midX - pillSize.width / 2), max(margin, outputCard.bounds.width - pillSize.width - margin))
        let phoneticTopInCard = phoneticBar.isHidden ? 6 : outputCard.convert(phoneticBar.frame, from: outputStackView).maxY + 4
        let minY = phoneticTopInCard
        let maxY = outputCard.bounds.height - pillSize.height - 6
        // 优先放在选中文字正上方（macOS 坐标 y 向上增大），空间不够则放到正下方
        var y = cardRect.maxY + 4
        if y > maxY {
            y = cardRect.minY - pillSize.height - 4
        }
        y = min(max(minY, y), max(minY, maxY))
        selectionSpeakButton.frame = NSRect(origin: NSPoint(x: x.rounded(), y: y.rounded()), size: pillSize)
        selectionSpeakButton.isHidden = false
    }
}
