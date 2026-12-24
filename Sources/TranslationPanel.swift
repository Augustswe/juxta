import AppKit
import UniformTypeIdentifiers

private final class PassthroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class RoundedCardView: NSView {
    private let fillColor: NSColor
    private let strokeColor: NSColor
    private let radius: CGFloat

    init(fill: NSColor, stroke: NSColor, radius: CGFloat = 12) {
        self.fillColor = fill
        self.strokeColor = stroke
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        layer?.backgroundColor = fillColor.cgColor
        layer?.borderColor = strokeColor.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 独立翻译面板：支持任意语言互译、长文档分段翻译和 Markdown/HTML/纯文本格式保留。
@MainActor
final class TranslationPanelController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    static let shared = TranslationPanelController()

    private var window: NSWindow?
    private var sourceCombo: NSComboBox!
    private var targetCombo: NSComboBox!
    private var formatPopup: NSPopUpButton!
    private var swapButton: NSButton!
    private var inputView: NSTextView!
    private var outputView: NSTextView!
    private var inputPlaceholder: NSTextField!
    private var outputPlaceholder: NSTextField!
    private var inputCountLabel: NSTextField!
    private var outputCountLabel: NSTextField!
    private var outputFormatLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var progressIndicator: NSProgressIndicator!
    private var translateButton: NSButton!
    private var copyButton: NSButton!
    private var saveButton: NSButton!
    private var clearButton: NSButton!
    private var openButton: NSButton!

    private var translationTask: Task<Void, Never>?
    private var translationGeneration = 0
    private var running = false
    private var lastOutputFormat: TranslationFormat = .plain
    private var lastConcreteSourceTitle = "简体中文"

    func toggle() {
        if let window, window.isVisible, window.isKeyWindow {
            window.orderOut(nil)
        } else {
            show()
        }
    }

    /// 截图工具栏右键菜单切换目标语言后，翻译面板里的目标语言同步更新。
    func syncTargetLanguage() {
        guard targetCombo != nil else { return }
        targetCombo.stringValue = TranslationLanguage.savedTarget.title
    }

    func show() {
        let window = ensureWindow()
        activateApp()
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(inputView)
        updatePlaceholders()
        updateCounts()
        if statusLabel.stringValue.isEmpty {
            showStatus("按 ⌘↩ 开始翻译", error: false)
        }
    }

    func windowWillClose(_ notification: Notification) {
        if sourceCombo != nil, targetCombo != nil {
            saveSelections()
        }
        translationTask?.cancel()
        translationTask = nil
        translationGeneration += 1
        running = false
        updateRunningUI()
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1040, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "翻译"
        window.backgroundColor = .windowBackgroundColor
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentMinSize = NSSize(width: 820, height: 520)

        sourceCombo = makeCombo(items: TranslationLanguage.sourceTitles, value: TranslationLanguage.savedSourceTitle)
        sourceCombo.target = self
        sourceCombo.action = #selector(sourceChanged)
        sourceCombo.widthAnchor.constraint(equalToConstant: 210).isActive = true
        targetCombo = makeCombo(items: TranslationLanguage.targetTitles, value: TranslationLanguage.savedTarget.title)
        targetCombo.target = self
        targetCombo.action = #selector(targetChanged)
        targetCombo.widthAnchor.constraint(equalToConstant: 230).isActive = true
        if let source = TranslationLanguage.savedSource {
            lastConcreteSourceTitle = source.title
        }

        swapButton = NSButton()
        swapButton.isBordered = false
        swapButton.setButtonType(.momentaryChange)
        swapButton.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "交换语言")
        swapButton.imagePosition = .imageOnly
        swapButton.contentTintColor = .controlAccentColor
        swapButton.wantsLayer = true
        swapButton.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        swapButton.layer?.cornerRadius = 15
        swapButton.toolTip = "交换源语言和目标语言"
        swapButton.target = self
        swapButton.action = #selector(swapLanguages)
        swapButton.translatesAutoresizingMaskIntoConstraints = false
        swapButton.widthAnchor.constraint(equalToConstant: 30).isActive = true
        swapButton.heightAnchor.constraint(equalToConstant: 30).isActive = true

        formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        formatPopup.addItems(withTitles: TranslationFormat.allCases.map(\.title))
        let savedFormat = UserDefaults.standard.string(forKey: "translationPanelFormat").flatMap(TranslationFormat.init(rawValue:)) ?? .auto
        formatPopup.selectItem(at: TranslationFormat.allCases.firstIndex(of: savedFormat) ?? 0)
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)
        formatPopup.toolTip = "输入内容的格式；自动检测会识别 Markdown、HTML 或纯文本"
        formatPopup.translatesAutoresizingMaskIntoConstraints = false
        formatPopup.widthAnchor.constraint(equalToConstant: 150).isActive = true

        let sourceStack = NSStackView(views: [sectionLabel("原文语言"), sourceCombo])
        sourceStack.orientation = .vertical
        sourceStack.alignment = .leading
        sourceStack.spacing = 4
        let targetStack = NSStackView(views: [sectionLabel("翻译成"), targetCombo])
        targetStack.orientation = .vertical
        targetStack.alignment = .leading
        targetStack.spacing = 4
        let formatStack = NSStackView(views: [sectionLabel("格式"), formatPopup])
        formatStack.orientation = .vertical
        formatStack.alignment = .leading
        formatStack.spacing = 4

        let languageSpacer = NSView()
        languageSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let languageCard = RoundedCardView(
            fill: .controlBackgroundColor,
            stroke: .separatorColor.withAlphaComponent(0.35)
        )
        let languageRow = NSStackView(views: [sourceStack, swapButton, targetStack, languageSpacer, formatStack])
        languageRow.orientation = .horizontal
        languageRow.alignment = .centerY
        languageRow.spacing = 10
        languageRow.translatesAutoresizingMaskIntoConstraints = false
        languageCard.addSubview(languageRow)

        inputCountLabel = countLabel()
        outputCountLabel = countLabel()
        outputFormatLabel = NSTextField(labelWithString: "")
        outputFormatLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        outputFormatLabel.textColor = .controlAccentColor

        let inputTitle = titleLabel("原文")
        let inputHint = NSTextField(labelWithString: "输入或粘贴要翻译的内容")
        inputHint.font = NSFont.systemFont(ofSize: 11)
        inputHint.textColor = .secondaryLabelColor
        let outputTitle = titleLabel("译文")
        let inputHeaderSpacer = NSView()
        inputHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let outputHeaderSpacer = NSView()
        outputHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let inputHeader = NSStackView(views: [inputTitle, inputHint, inputHeaderSpacer, inputCountLabel])
        inputHeader.orientation = .horizontal
        inputHeader.alignment = .centerY
        inputHeader.spacing = 8
        inputHeader.translatesAutoresizingMaskIntoConstraints = false
        let outputHeader = NSStackView(views: [outputTitle, outputFormatLabel, outputHeaderSpacer, outputCountLabel])
        outputHeader.orientation = .horizontal
        outputHeader.alignment = .centerY
        outputHeader.spacing = 8
        outputHeader.translatesAutoresizingMaskIntoConstraints = false

        let inputCard = RoundedCardView(
            fill: .textBackgroundColor,
            stroke: .separatorColor.withAlphaComponent(0.45)
        )
        let outputCard = RoundedCardView(
            fill: .textBackgroundColor,
            stroke: .separatorColor.withAlphaComponent(0.45)
        )

        let inputScroll = makeTextView(editable: true)
        inputView = inputScroll.documentView as? NSTextView
        inputView.delegate = self
        let outputScroll = makeTextView(editable: false)
        outputView = outputScroll.documentView as? NSTextView
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        outputScroll.translatesAutoresizingMaskIntoConstraints = false

        inputPlaceholder = PassthroughLabel(labelWithString: "在这里输入或粘贴要翻译的内容，长文档会自动分段；支持 Markdown / HTML / 纯文本格式")
        stylePlaceholder(inputPlaceholder)
        outputPlaceholder = PassthroughLabel(labelWithString: "译文会显示在这里")
        stylePlaceholder(outputPlaceholder)

        inputCard.addSubview(inputHeader)
        inputCard.addSubview(inputScroll)
        inputCard.addSubview(inputPlaceholder)
        outputCard.addSubview(outputHeader)
        outputCard.addSubview(outputScroll)
        outputCard.addSubview(outputPlaceholder)

        openButton = makeButton("打开文件…", symbol: "folder", action: #selector(openDocument))
        openButton.toolTip = "打开 .txt / .md / .html 长文档"
        clearButton = makeButton("清空", symbol: "trash", action: #selector(clearAll))
        copyButton = makeButton("复制译文", symbol: "doc.on.doc", action: #selector(copyOutput))
        saveButton = makeButton("保存译文…", symbol: "square.and.arrow.down", action: #selector(saveOutput))

        translateButton = NSButton(title: "翻译", target: self, action: #selector(translateClicked))
        translateButton.bezelStyle = .rounded
        translateButton.bezelColor = .controlAccentColor
        translateButton.contentTintColor = .white
        translateButton.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        translateButton.keyEquivalent = "\r"
        translateButton.keyEquivalentModifierMask = [.command]
        translateButton.toolTip = "翻译（⌘↩）"
        translateButton.setContentHuggingPriority(.required, for: .horizontal)
        translateButton.translatesAutoresizingMaskIntoConstraints = false
        translateButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 94).isActive = true
        translateButton.heightAnchor.constraint(equalToConstant: 32).isActive = true

        progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        progressIndicator.widthAnchor.constraint(equalToConstant: 14).isActive = true
        progressIndicator.heightAnchor.constraint(equalToConstant: 14).isActive = true

        statusLabel = NSTextField(labelWithString: "按 ⌘↩ 开始翻译")
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let statusGroup = NSStackView(views: [progressIndicator, statusLabel])
        statusGroup.orientation = .horizontal
        statusGroup.alignment = .centerY
        statusGroup.spacing = 6
        statusGroup.translatesAutoresizingMaskIntoConstraints = false
        let leftGroup = NSStackView(views: [openButton, clearButton])
        leftGroup.orientation = .horizontal
        leftGroup.alignment = .centerY
        leftGroup.spacing = 8
        leftGroup.translatesAutoresizingMaskIntoConstraints = false
        let rightGroup = NSStackView(views: [copyButton, saveButton, translateButton])
        rightGroup.orientation = .horizontal
        rightGroup.alignment = .centerY
        rightGroup.spacing = 8
        rightGroup.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(languageCard)
        root.addSubview(inputCard)
        root.addSubview(outputCard)
        root.addSubview(leftGroup)
        root.addSubview(statusGroup)
        root.addSubview(rightGroup)
        window.contentView = root

        NSLayoutConstraint.activate([
            languageCard.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            languageCard.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            languageCard.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            languageRow.topAnchor.constraint(equalTo: languageCard.topAnchor, constant: 11),
            languageRow.bottomAnchor.constraint(equalTo: languageCard.bottomAnchor, constant: -11),
            languageRow.leadingAnchor.constraint(equalTo: languageCard.leadingAnchor, constant: 14),
            languageRow.trailingAnchor.constraint(equalTo: languageCard.trailingAnchor, constant: -14),

            inputCard.topAnchor.constraint(equalTo: languageCard.bottomAnchor, constant: 14),
            inputCard.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            inputCard.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -68),
            outputCard.topAnchor.constraint(equalTo: inputCard.topAnchor),
            outputCard.leadingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: 16),
            outputCard.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            outputCard.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor),
            inputCard.widthAnchor.constraint(equalTo: outputCard.widthAnchor),

            inputHeader.topAnchor.constraint(equalTo: inputCard.topAnchor, constant: 12),
            inputHeader.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor, constant: 14),
            inputHeader.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: -14),
            inputScroll.topAnchor.constraint(equalTo: inputHeader.bottomAnchor, constant: 4),
            inputScroll.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor),
            inputScroll.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor),
            inputScroll.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor),
            inputPlaceholder.topAnchor.constraint(equalTo: inputScroll.topAnchor, constant: 14),
            inputPlaceholder.leadingAnchor.constraint(equalTo: inputScroll.leadingAnchor, constant: 16),
            inputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: inputScroll.trailingAnchor, constant: -16),

            outputHeader.topAnchor.constraint(equalTo: outputCard.topAnchor, constant: 12),
            outputHeader.leadingAnchor.constraint(equalTo: outputCard.leadingAnchor, constant: 14),
            outputHeader.trailingAnchor.constraint(equalTo: outputCard.trailingAnchor, constant: -14),
            outputScroll.topAnchor.constraint(equalTo: outputHeader.bottomAnchor, constant: 4),
            outputScroll.leadingAnchor.constraint(equalTo: outputCard.leadingAnchor),
            outputScroll.trailingAnchor.constraint(equalTo: outputCard.trailingAnchor),
            outputScroll.bottomAnchor.constraint(equalTo: outputCard.bottomAnchor),
            outputPlaceholder.topAnchor.constraint(equalTo: outputScroll.topAnchor, constant: 14),
            outputPlaceholder.leadingAnchor.constraint(equalTo: outputScroll.leadingAnchor, constant: 16),
            outputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: outputScroll.trailingAnchor, constant: -16),

            leftGroup.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            leftGroup.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            rightGroup.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            rightGroup.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            statusGroup.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            statusGroup.centerYAnchor.constraint(equalTo: translateButton.centerYAnchor),
            statusGroup.leadingAnchor.constraint(greaterThanOrEqualTo: leftGroup.trailingAnchor, constant: 14),
            statusGroup.trailingAnchor.constraint(lessThanOrEqualTo: rightGroup.leadingAnchor, constant: -14),
        ])

        self.window = window
        updatePlaceholders()
        updateCounts()
        return window
    }

    private func makeCombo(items: [String], value: String) -> NSComboBox {
        let combo = NSComboBox(frame: .zero)
        combo.isEditable = true
        combo.completes = true
        combo.numberOfVisibleItems = 16
        combo.addItems(withObjectValues: items)
        combo.stringValue = value
        combo.font = NSFont.systemFont(ofSize: 13)
        combo.controlSize = .regular
        combo.bezelStyle = .roundedBezel
        combo.translatesAutoresizingMaskIntoConstraints = false
        return combo
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func titleLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    private func countLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .tertiaryLabelColor
        return label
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

    private func makeButton(_ title: String, symbol: String?, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
            button.imageHugsTitle = true
        }
        return button
    }

    private func makeTextView(editable: Bool) -> NSScrollView {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 480))
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isEditable = editable
        textView.isSelectable = true
        textView.allowsUndo = editable
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        paragraph.paragraphSpacing = 4
        let textFont = NSFont.systemFont(ofSize: 14)
        textView.font = textFont
        textView.textColor = .labelColor
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: textFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        textView.textContainerInset = NSSize(width: 14, height: 14)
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

    private static func formatTitle(_ format: TranslationFormat) -> String {
        switch format {
        case .auto: return "自动检测"
        case .plain: return "纯文本"
        case .markdown: return "Markdown"
        case .html: return "HTML"
        }
    }

    private func updatePlaceholders() {
        inputPlaceholder?.isHidden = !inputView.string.isEmpty
        outputPlaceholder?.stringValue = running ? "正在翻译，请稍候…" : "译文会显示在这里"
        outputPlaceholder?.isHidden = !outputView.string.isEmpty
    }

    private func updateCounts() {
        inputCountLabel?.stringValue = "\(inputView.string.count) 字"
        outputCountLabel?.stringValue = "\(outputView.string.count) 字"
        copyButton?.isEnabled = !running && !outputView.string.isEmpty
        saveButton?.isEnabled = !running && !outputView.string.isEmpty
    }

    private func updateRunningUI() {
        sourceCombo?.isEnabled = !running
        targetCombo?.isEnabled = !running
        formatPopup?.isEnabled = !running
        swapButton?.isEnabled = !running
        openButton?.isEnabled = !running
        clearButton?.isEnabled = !running
        translateButton?.title = running ? "取消" : "翻译"
        translateButton?.bezelColor = running ? .systemRed : .controlAccentColor
        translateButton?.toolTip = running ? "取消翻译（⌘↩）" : "翻译（⌘↩）"
        if running {
            progressIndicator?.startAnimation(nil)
        } else {
            progressIndicator?.stopAnimation(nil)
        }
        updatePlaceholders()
        updateCounts()
    }

    private func showStatus(_ message: String, error: Bool) {
        statusLabel?.stringValue = message
        statusLabel?.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func currentFormatOption() -> TranslationFormat {
        let index = formatPopup.indexOfSelectedItem
        guard TranslationFormat.allCases.indices.contains(index) else { return .auto }
        return TranslationFormat.allCases[index]
    }

    private func saveSelections() {
        let sourceTitle = sourceCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        TranslationLanguage.savedSourceTitle = sourceTitle.isEmpty ? TranslationLanguage.autoTitle : sourceTitle
        if let source = TranslationLanguage.resolve(title: sourceTitle) {
            lastConcreteSourceTitle = source.title
        }
        let targetTitle = targetCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let target = TranslationLanguage.resolve(title: targetTitle) {
            TranslationLanguage.savedTarget = target
            targetCombo.stringValue = target.title
        } else {
            targetCombo.stringValue = TranslationLanguage.savedTarget.title
        }
        let format = currentFormatOption()
        UserDefaults.standard.set(format.rawValue, forKey: "translationPanelFormat")
    }

    @objc private func sourceChanged() {
        let title = sourceCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        TranslationLanguage.savedSourceTitle = title.isEmpty ? TranslationLanguage.autoTitle : title
        if let source = TranslationLanguage.resolve(title: title) {
            lastConcreteSourceTitle = source.title
        }
    }

    @objc private func targetChanged() {
        if let target = TranslationLanguage.resolve(title: targetCombo.stringValue) {
            TranslationLanguage.savedTarget = target
        }
    }

    @objc private func formatChanged() {
        let format = currentFormatOption()
        UserDefaults.standard.set(format.rawValue, forKey: "translationPanelFormat")
        if format != .auto {
            outputFormatLabel?.stringValue = "按 \(Self.formatTitle(format)) 保留格式"
        } else {
            outputFormatLabel?.stringValue = ""
        }
    }

    @objc private func swapLanguages() {
        let source = sourceCombo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = TranslationLanguage.resolve(title: targetCombo.stringValue) ?? TranslationLanguage.savedTarget
        if source.isEmpty || source == TranslationLanguage.autoTitle {
            sourceCombo.stringValue = target.title
            let fallbackID = target.id == TranslationLanguage.defaultTargetID ? "en" : TranslationLanguage.defaultTargetID
            targetCombo.stringValue = TranslationLanguage.all.first { $0.id == fallbackID }?.title ?? target.title
        } else {
            sourceCombo.stringValue = target.title
            targetCombo.stringValue = source
        }
        saveSelections()
    }

    @objc private func translateClicked() {
        if running {
            cancelTranslation()
            return
        }
        let text = inputView.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showStatus("先输入要翻译的内容", error: true)
            window?.makeFirstResponder(inputView)
            return
        }
        guard AISettings.isConfigured else {
            showAISettingsAlert()
            return
        }
        saveSelections()
        let target = TranslationLanguage.savedTarget
        let source = TranslationLanguage.savedSource
        let option = currentFormatOption()
        let resolvedFormat: TranslationFormat = option == .auto ? TranslationFormat.detect(text) : option
        lastOutputFormat = resolvedFormat
        let endpoint = AISettings.endpoint

        translationTask?.cancel()
        translationGeneration += 1
        let generation = translationGeneration
        running = true
        outputView.string = ""
        outputFormatLabel.stringValue = "按 \(Self.formatTitle(resolvedFormat)) 保留格式"
        updateRunningUI()
        showStatus("正在按 \(Self.formatTitle(resolvedFormat)) 格式翻译…", error: false)

        translationTask = Task { @MainActor [weak self] in
            do {
                let result = try await DocumentTranslator.translate(
                    text: text,
                    source: source,
                    target: target,
                    format: resolvedFormat,
                    endpoint: endpoint
                ) { [weak self] current, total in
                    guard let self, self.running, generation == self.translationGeneration else { return }
                    let message = total > 1 ? "正在翻译 \(current)/\(total) 段…" : "正在翻译…"
                    self.showStatus(message, error: false)
                }
                guard let self, !Task.isCancelled, generation == self.translationGeneration else { return }
                self.translationTask = nil
                self.running = false
                self.outputView.string = result
                self.updateRunningUI()
                self.showStatus("翻译完成 · \(Self.formatTitle(resolvedFormat)) · \(target.title)", error: false)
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
        outputFormatLabel.stringValue = ""
        updateRunningUI()
        showStatus("已取消翻译", error: false)
        HUD.shared.show("已取消翻译")
    }

    @objc private func clearAll() {
        if running {
            cancelTranslation()
        }
        inputView.string = ""
        outputView.string = ""
        outputFormatLabel.stringValue = ""
        showStatus("按 ⌘↩ 开始翻译", error: false)
        updatePlaceholders()
        updateCounts()
        window?.makeFirstResponder(inputView)
    }

    @objc private func copyOutput() {
        let text = outputView.string
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if lastOutputFormat == .html {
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
            outputFormatLabel.stringValue = ""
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
            updateCounts()
            window?.makeFirstResponder(inputView)
        } catch {
            showStatus("打开失败：\(error.localizedDescription)", error: true)
        }
    }

    @objc private func saveOutput() {
        let text = outputView.string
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

    private func showAISettingsAlert() {
        let alert = NSAlert()
        alert.messageText = "翻译需要先配置 AI 接口"
        alert.informativeText = "翻译面板和截图翻译都使用菜单「AI 整理设置…」里配置的兼容 OpenAI 接口。请先填写接口地址、API Key 和模型，再回来翻译。"
        alert.addButton(withTitle: "去设置")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            NoteCenter.shared.showAISettings()
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView, textView === inputView else { return }
        updatePlaceholders()
        updateCounts()
    }
}
