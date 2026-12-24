import AppKit
import UniformTypeIdentifiers

private final class PlaceholderLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "翻译"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentMinSize = NSSize(width: 780, height: 480)
        window.isMovableByWindowBackground = false

        sourceCombo = makeCombo(items: TranslationLanguage.sourceTitles, value: TranslationLanguage.savedSourceTitle)
        sourceCombo.target = self
        sourceCombo.action = #selector(sourceChanged)
        targetCombo = makeCombo(items: TranslationLanguage.targetTitles, value: TranslationLanguage.savedTarget.title)
        targetCombo.target = self
        targetCombo.action = #selector(targetChanged)
        if let source = TranslationLanguage.savedSource {
            lastConcreteSourceTitle = source.title
        }

        swapButton = NSButton(title: "⇄", target: self, action: #selector(swapLanguages))
        swapButton.bezelStyle = .rounded
        swapButton.controlSize = .regular
        swapButton.toolTip = "交换源语言和目标语言"
        swapButton.translatesAutoresizingMaskIntoConstraints = false
        swapButton.widthAnchor.constraint(equalToConstant: 34).isActive = true

        formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        formatPopup.addItems(withTitles: TranslationFormat.allCases.map(\.title))
        let savedFormat = UserDefaults.standard.string(forKey: "translationPanelFormat").flatMap(TranslationFormat.init(rawValue:)) ?? .auto
        formatPopup.selectItem(at: TranslationFormat.allCases.firstIndex(of: savedFormat) ?? 0)
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)
        formatPopup.toolTip = "输入内容的格式；自动检测会识别 Markdown、HTML 或纯文本"
        formatPopup.translatesAutoresizingMaskIntoConstraints = false
        formatPopup.widthAnchor.constraint(equalToConstant: 142).isActive = true

        let sourceLabel = smallLabel("从")
        let targetLabel = smallLabel("翻译成")
        let formatLabel = smallLabel("格式")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.translatesAutoresizingMaskIntoConstraints = false
        let topBar = NSStackView(views: [sourceLabel, sourceCombo, swapButton, targetLabel, targetCombo, spacer, formatLabel, formatPopup])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8
        topBar.translatesAutoresizingMaskIntoConstraints = false

        inputCountLabel = smallCountLabel()
        outputCountLabel = smallCountLabel()
        outputFormatLabel = smallCountLabel()
        let inputTitle = NSTextField(labelWithString: "原文")
        inputTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let outputTitle = NSTextField(labelWithString: "译文")
        outputTitle.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let inputHeaderSpacer = NSView()
        inputHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let outputHeaderSpacer = NSView()
        outputHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let inputHeader = NSStackView(views: [inputTitle, inputHeaderSpacer, inputCountLabel])
        inputHeader.orientation = .horizontal
        inputHeader.alignment = .centerY
        inputHeader.spacing = 6
        inputHeader.translatesAutoresizingMaskIntoConstraints = false
        let outputHeader = NSStackView(views: [outputTitle, outputFormatLabel, outputHeaderSpacer, outputCountLabel])
        outputHeader.orientation = .horizontal
        outputHeader.alignment = .centerY
        outputHeader.spacing = 8
        outputHeader.translatesAutoresizingMaskIntoConstraints = false

        let inputScroll = makeTextView(editable: true)
        inputView = inputScroll.documentView as? NSTextView
        inputView.delegate = self
        let outputScroll = makeTextView(editable: false)
        outputView = outputScroll.documentView as? NSTextView
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        outputScroll.translatesAutoresizingMaskIntoConstraints = false

        inputPlaceholder = PlaceholderLabel(labelWithString: "在这里输入或粘贴要翻译的内容，长文档会自动分段；支持 Markdown / HTML / 纯文本格式")
        inputPlaceholder.font = NSFont.systemFont(ofSize: 13)
        inputPlaceholder.textColor = .placeholderTextColor
        inputPlaceholder.isEditable = false
        inputPlaceholder.isBordered = false
        inputPlaceholder.drawsBackground = false
        inputPlaceholder.maximumNumberOfLines = 2
        inputPlaceholder.lineBreakMode = .byWordWrapping
        inputPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        inputPlaceholder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        outputPlaceholder = PlaceholderLabel(labelWithString: "译文会显示在这里")
        outputPlaceholder.font = NSFont.systemFont(ofSize: 13)
        outputPlaceholder.textColor = .placeholderTextColor
        outputPlaceholder.isEditable = false
        outputPlaceholder.isBordered = false
        outputPlaceholder.drawsBackground = false
        outputPlaceholder.translatesAutoresizingMaskIntoConstraints = false

        openButton = makeButton("打开文件…", action: #selector(openDocument))
        openButton.toolTip = "打开 .txt / .md / .html 长文档"
        clearButton = makeButton("清空", action: #selector(clearAll))
        copyButton = makeButton("复制译文", action: #selector(copyOutput))
        saveButton = makeButton("保存译文…", action: #selector(saveOutput))
        translateButton = NSButton(title: "翻译", target: self, action: #selector(translateClicked))
        translateButton.bezelStyle = .rounded
        translateButton.keyEquivalent = "\r"
        translateButton.keyEquivalentModifierMask = [.command]
        translateButton.toolTip = "翻译（⌘↩）"
        translateButton.setContentHuggingPriority(.required, for: .horizontal)
        translateButton.translatesAutoresizingMaskIntoConstraints = false
        translateButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true

        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let bottomSpacer = NSView()
        bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottomBar = NSStackView(views: [openButton, clearButton, copyButton, saveButton, bottomSpacer, statusLabel, translateButton])
        bottomBar.orientation = .horizontal
        bottomBar.alignment = .centerY
        bottomBar.spacing = 8
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(topBar)
        root.addSubview(inputHeader)
        root.addSubview(outputHeader)
        root.addSubview(inputScroll)
        root.addSubview(outputScroll)
        root.addSubview(inputPlaceholder)
        root.addSubview(outputPlaceholder)
        root.addSubview(bottomBar)
        window.contentView = root

        NSLayoutConstraint.activate([
            sourceCombo.widthAnchor.constraint(equalToConstant: 178),
            targetCombo.widthAnchor.constraint(equalToConstant: 196),

            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            inputHeader.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 14),
            inputHeader.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            inputHeader.trailingAnchor.constraint(equalTo: inputScroll.trailingAnchor),
            outputHeader.topAnchor.constraint(equalTo: inputHeader.topAnchor),
            outputHeader.leadingAnchor.constraint(equalTo: outputScroll.leadingAnchor),
            outputHeader.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            inputScroll.topAnchor.constraint(equalTo: inputHeader.bottomAnchor, constant: 6),
            inputScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            inputScroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -12),
            outputScroll.topAnchor.constraint(equalTo: inputScroll.topAnchor),
            outputScroll.leadingAnchor.constraint(equalTo: inputScroll.trailingAnchor, constant: 14),
            outputScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            outputScroll.bottomAnchor.constraint(equalTo: inputScroll.bottomAnchor),
            inputScroll.widthAnchor.constraint(equalTo: outputScroll.widthAnchor),

            inputPlaceholder.topAnchor.constraint(equalTo: inputScroll.topAnchor, constant: 12),
            inputPlaceholder.leadingAnchor.constraint(equalTo: inputScroll.leadingAnchor, constant: 15),
            inputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: inputScroll.trailingAnchor, constant: -15),
            outputPlaceholder.topAnchor.constraint(equalTo: outputScroll.topAnchor, constant: 12),
            outputPlaceholder.leadingAnchor.constraint(equalTo: outputScroll.leadingAnchor, constant: 15),
            outputPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: outputScroll.trailingAnchor, constant: -15),

            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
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
        combo.translatesAutoresizingMaskIntoConstraints = false
        return combo
    }

    private func smallLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func smallCountLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .tertiaryLabelColor
        return label
    }

    private func makeButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    private func makeTextView(editable: Bool) -> NSScrollView {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 480))
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isEditable = editable
        textView.isSelectable = true
        textView.allowsUndo = editable
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textColor = .labelColor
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

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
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
        translateButton?.toolTip = running ? "取消翻译（⌘↩）" : "翻译（⌘↩）"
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
        showStatus("", error: false)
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
