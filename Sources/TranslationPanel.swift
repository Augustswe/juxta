import AppKit

@MainActor
final class TranslationPanelController: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?

    private struct TargetLanguage {
        let name: String
        let prompt: String
    }

    private let targets: [TargetLanguage] = [
        TargetLanguage(name: "简体中文", prompt: "简体中文"),
        TargetLanguage(name: "English", prompt: "English"),
        TargetLanguage(name: "日本語", prompt: "日本語"),
        TargetLanguage(name: "한국어", prompt: "韩语"),
    ]

    private let sourceText: String
    private let panel: TranslationPanel
    private let languagePopup: NSPopUpButton
    private let statusLabel: NSTextField
    private let textView: NSTextView
    private let copyButton: NSButton
    private var task: Task<Void, Never>?
    private var generation = 0
    private var started = false
    private var closed = false
    private var translatedText = ""

    init(sourceText: String, anchorFrame: NSRect) {
        self.sourceText = sourceText
        let width: CGFloat = 440
        let height: CGFloat = 340
        let screen = NSScreen.screens.first { $0.frame.intersects(anchorFrame) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var origin = NSPoint(x: anchorFrame.maxX + 12, y: anchorFrame.midY - height / 2)
        if origin.x + width > visible.maxX - 12 {
            origin.x = anchorFrame.midX - width / 2
        }
        if origin.y + height > visible.maxY - 12 {
            origin.y = visible.maxY - height - 12
        }
        origin.x = min(max(origin.x, visible.minX + 12), visible.maxX - width - 12)
        origin.y = min(max(origin.y, visible.minY + 12), visible.maxY - height - 12)

        panel = TranslationPanel(
            contentRect: NSRect(x: origin.x, y: origin.y, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "翻译"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        languagePopup.addItems(withTitles: targets.map(\.name))
        languagePopup.selectItem(at: 0)
        languagePopup.translatesAutoresizingMaskIntoConstraints = false

        statusLabel = NSTextField(wrappingLabelWithString: "正在翻译成简体中文…")
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.frame = NSRect(x: 0, y: 0, width: 410, height: 210)
        textView.string = "正在翻译…"

        copyButton = NSButton(title: "复制译文", target: nil, action: nil)
        copyButton.bezelStyle = .rounded
        copyButton.isEnabled = false
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        super.init()
        panel.delegate = self
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged)
        copyButton.target = self
        copyButton.action = #selector(copyClicked)

        let root = NSView()
        panel.contentView = root

        let languageLabel = NSTextField(labelWithString: "翻译为：")
        languageLabel.font = NSFont.systemFont(ofSize: 12)
        languageLabel.textColor = .secondaryLabelColor
        languageLabel.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let done = NSButton(title: "完成", target: self, action: #selector(closeClicked))
        done.bezelStyle = .rounded
        done.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(languageLabel)
        root.addSubview(languagePopup)
        root.addSubview(statusLabel)
        root.addSubview(scroll)
        root.addSubview(copyButton)
        root.addSubview(done)

        NSLayoutConstraint.activate([
            languageLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            languageLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            languagePopup.leadingAnchor.constraint(equalTo: languageLabel.trailingAnchor, constant: 4),
            languagePopup.centerYAnchor.constraint(equalTo: languageLabel.centerYAnchor),
            languagePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            statusLabel.topAnchor.constraint(equalTo: languageLabel.bottomAnchor, constant: 10),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: copyButton.topAnchor, constant: -10),
            copyButton.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -8),
            copyButton.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            copyButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            done.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor),
            done.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
        ])
    }

    func show() {
        let firstShow = !started
        started = true
        panel.makeKeyAndOrderFront(nil)
        if firstShow {
            translate()
        }
    }

    func closePanel() {
        panel.close()
    }

    @objc private func languageChanged() {
        translate()
    }

    private func translate() {
        task?.cancel()
        generation += 1
        let current = generation
        let index = min(max(languagePopup.indexOfSelectedItem, 0), targets.count - 1)
        let target = targets[index]
        statusLabel.stringValue = "正在翻译成\(target.name)…"
        copyButton.isEnabled = false
        translatedText = ""
        textView.string = "正在翻译…"
        let source = sourceText
        task = Task { @MainActor [weak self] in
            do {
                let messages: [AIMessage] = [
                    .system("你是翻译助手。请把用户提供的文字翻译成\(target.prompt)。保留原文的换行和制表符/表格列结构；只输出译文，不要解释。"),
                    .user([.text(source)]),
                ]
                let output = try await AIClient.complete(endpoint: AISettings.endpoint, messages: messages)
                guard let self, !self.closed, !Task.isCancelled, self.generation == current else { return }
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.translatedText = trimmed
                self.textView.string = trimmed
                self.statusLabel.stringValue = "已翻译成\(target.name)，可复制译文或切换语言重试。"
                self.copyButton.isEnabled = !trimmed.isEmpty
            } catch {
                guard let self, !self.closed, !Task.isCancelled, self.generation == current else { return }
                self.translatedText = ""
                self.textView.string = ""
                self.statusLabel.stringValue = "翻译失败：\(error.localizedDescription)"
                self.copyButton.isEnabled = false
            }
        }
    }

    @objc private func copyClicked() {
        let text = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            HUD.shared.show("还没有译文")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if let html = OCRService.htmlTable(fromText: text) {
            pasteboard.setString(html, forType: .html)
        }
        statusLabel.stringValue = "已复制译文，可以直接粘贴。"
        HUD.shared.show("已复制译文")
    }

    @objc private func closeClicked() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        generation += 1
        task?.cancel()
        let callback = onClose
        onClose = nil
        callback?()
    }
}

@MainActor
private final class TranslationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
