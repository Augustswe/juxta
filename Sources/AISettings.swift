import AppKit
import Security

/// API Key 保存在当前用户专属的本机目录（文件权限 600），避免每次启动都触发系统钥匙串授权弹窗。
/// 旧版本存在钥匙串里的 Key 会在第一次读取时迁移到文件，之后不再访问钥匙串。
enum KeychainStore {
    private static let legacyService = "local.tietu.pin.ai"

    private static var storageDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent(AppInfo.name, isDirectory: true)
    }

    private static func fileURL(_ account: String) -> URL {
        storageDirectory.appendingPathComponent("\(account).txt")
    }

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: account,
        ]
    }

    static func read(_ account: String) -> String? {
        if let value = readFile(account) {
            return value
        }
        guard let legacy = readLegacyKeychain(account), !legacy.isEmpty else { return nil }
        _ = writeFile(legacy, account: account)
        return legacy
    }

    @discardableResult
    static func write(_ value: String, account: String) -> OSStatus {
        writeFile(value, account: account) ? errSecSuccess : errSecIO
    }

    static func delete(_ account: String) {
        try? FileManager.default.removeItem(at: fileURL(account))
    }

    private static func readFile(_ account: String) -> String? {
        guard let data = try? Data(contentsOf: fileURL(account)),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    private static func writeFile(_ value: String, account: String) -> Bool {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: storageDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storageDirectory.path)
            let url = fileURL(account)
            guard let data = value.data(using: .utf8) else { return false }
            try data.write(to: url, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    private static func readLegacyKeychain(_ account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

@MainActor
enum AISettings {
    static let defaultInstruction = AISettingsDefaults.note

    private static var cachedKey: String?

    static var baseURL: String {
        get { UserDefaults.standard.string(forKey: "aiBaseURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "aiBaseURL") }
    }

    static var model: String {
        get { UserDefaults.standard.string(forKey: "aiModel") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "aiModel") }
    }

    static var sendImages: Bool {
        get { UserDefaults.standard.object(forKey: "aiSendImages") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "aiSendImages") }
    }

    static var customInstruction: String {
        get { UserDefaults.standard.string(forKey: "aiInstruction") ?? defaultInstruction }
        set { UserDefaults.standard.set(newValue, forKey: "aiInstruction") }
    }

    static var apiKey: String {
        get {
            if let cachedKey { return cachedKey }
            let value = KeychainStore.read("apiKey") ?? ""
            cachedKey = value
            return value
        }
        set {
            cachedKey = newValue
            if newValue.isEmpty {
                KeychainStore.delete("apiKey")
            } else {
                KeychainStore.write(newValue, account: "apiKey")
            }
        }
    }

    static var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespaces).isEmpty && !model.trimmingCharacters(in: .whitespaces).isEmpty
    }

    static var allowHTTP: Bool {
        get { UserDefaults.standard.bool(forKey: "aiAllowHTTP") }
        set { UserDefaults.standard.set(newValue, forKey: "aiAllowHTTP") }
    }

    static var endpoint: AIEndpoint {
        AIEndpoint(baseURL: baseURL, apiKey: apiKey, model: model.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static let presets: [(name: String, url: String)] = [
        ("OpenAI", "https://api.openai.com/v1"),
        ("DeepSeek", "https://api.deepseek.com/v1"),
        ("通义千问（阿里云百炼）", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("智谱 GLM", "https://open.bigmodel.cn/api/paas/v4"),
        ("Kimi（月之暗面）", "https://api.moonshot.cn/v1"),
        ("豆包（火山方舟）", "https://ark.cn-beijing.volces.com/api/v3"),
        ("硅基流动", "https://api.siliconflow.cn/v1"),
        ("OpenRouter", "https://openrouter.ai/api/v1"),
        ("本机 Ollama", "http://localhost:11434/v1"),
        ("本机 LM Studio", "http://localhost:1234/v1"),
    ]
}

@MainActor
final class AISettingsController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let urlField = NSTextField()
    private let keyField = NSSecureTextField()
    private let modelBox = NSComboBox()
    private let imageMode = NSPopUpButton()
    private let allowHTTPBox = NSButton(checkboxWithTitle: "允许 HTTP 明文接口（内网服务等，注意会明文传输）", target: nil, action: nil)
    private let instructionView = NSTextView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let testButton = NSButton()
    private let fetchButton = NSButton()
    private var task: Task<Void, Never>?

    func show() {
        let window = ensureWindow()
        load()
        activateApp()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        task = nil
    }

    private func load() {
        urlField.stringValue = AISettings.baseURL
        keyField.stringValue = AISettings.apiKey
        modelBox.stringValue = AISettings.model
        imageMode.selectItem(at: AISettings.sendImages ? 0 : 1)
        allowHTTPBox.state = AISettings.allowHTTP ? .on : .off
        instructionView.string = AISettings.customInstruction
        statusLabel.stringValue = "Key 只保存在本机当前用户目录（仅当前用户可读）。接口要兼容 OpenAI 的 /chat/completions；内网 HTTP 接口请勾选「允许 HTTP 明文接口」。"
        statusLabel.textColor = .secondaryLabelColor
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "AI 整理设置"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        urlField.placeholderString = "https://api.example.com/v1"
        keyField.placeholderString = "sk-…（本机模型可以不填）"
        modelBox.placeholderString = "例如 gpt-4o-mini、deepseek-chat、qwen-plus"
        modelBox.completes = true
        modelBox.numberOfVisibleItems = 12
        imageMode.addItems(withTitles: ["把图片发给模型（模型要能识图）", "只发图片里识别出的文字"])

        let presets = NSPopUpButton(frame: .zero, pullsDown: true)
        presets.addItem(withTitle: "常用服务")
        for preset in AISettings.presets {
            presets.addItem(withTitle: preset.name)
        }
        presets.target = self
        presets.action = #selector(presetChosen(_:))

        configure(fetchButton, title: "获取模型列表", action: #selector(fetchModels))

        let urlRow = NSStackView(views: [urlField, presets])
        urlRow.spacing = 8
        let modelRow = NSStackView(views: [modelBox, fetchButton])
        modelRow.spacing = 8

        instructionView.isRichText = false
        instructionView.font = NSFont.systemFont(ofSize: 13)
        instructionView.isAutomaticQuoteSubstitutionEnabled = false
        instructionView.allowsUndo = true
        instructionView.textContainerInset = NSSize(width: 4, height: 4)
        let instructionScroll = NSScrollView()
        instructionScroll.documentView = instructionView
        instructionScroll.hasVerticalScroller = true
        instructionScroll.borderType = .bezelBorder
        instructionView.autoresizingMask = [.width]
        instructionView.minSize = NSSize(width: 0, height: 90)
        instructionView.maxSize = NSSize(width: 10_000, height: 10_000)
        instructionView.isVerticallyResizable = true
        instructionView.textContainer?.widthTracksTextView = true
        let resetInstruction = NSButton(title: "恢复默认要求", target: self, action: #selector(resetInstruction))
        resetInstruction.bezelStyle = .inline
        resetInstruction.controlSize = .small

        let grid = NSGridView(views: [
            [label("接口地址"), urlRow],
            [label("API Key"), keyField],
            [label("模型"), modelRow],
            [label("图片"), imageMode],
            [label("网络"), allowHTTPBox],
            [label("默认整理要求"), instructionScroll],
            [NSGridCell.emptyContentView, resetInstruction],
        ])
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.row(at: 5).yPlacement = .top
        grid.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.maximumNumberOfLines = 3
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        configure(testButton, title: "测试连接", action: #selector(testConnection))
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存", target: self, action: #selector(save))
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        let buttons = NSStackView(views: [testButton, NSView(), cancel, save])
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(grid)
        root.addSubview(statusLabel)
        root.addSubview(buttons)
        window.contentView = root
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            modelBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            keyField.widthAnchor.constraint(equalTo: urlRow.widthAnchor),
            instructionScroll.heightAnchor.constraint(equalToConstant: 96),
            instructionScroll.widthAnchor.constraint(equalTo: urlRow.widthAnchor),
            statusLabel.topAnchor.constraint(greaterThanOrEqualTo: grid.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttons.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 12),
            buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
        ])
        self.window = window
        return window
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: 13)
        return field
    }

    private func configure(_ button: NSButton, title: String, action: Selector) {
        button.title = title
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
    }

    private var draftEndpoint: AIEndpoint {
        AIEndpoint(
            baseURL: urlField.stringValue,
            apiKey: keyField.stringValue,
            model: modelBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func show(_ message: String, error: Bool) {
        statusLabel.stringValue = message
        statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
    }

    @objc private func presetChosen(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem - 1
        guard AISettings.presets.indices.contains(index) else { return }
        urlField.stringValue = AISettings.presets[index].url
        show("已填入「\(AISettings.presets[index].name)」的地址。再填 Key 和模型名。", error: false)
    }

    @objc private func resetInstruction() {
        instructionView.string = AISettings.defaultInstruction
    }

    @objc private func fetchModels() {
        let endpoint = draftEndpoint
        guard !endpoint.baseURL.trimmingCharacters(in: .whitespaces).isEmpty else {
            show("先填接口地址", error: true)
            return
        }
        task?.cancel()
        fetchButton.isEnabled = false
        show("正在获取模型列表…", error: false)
        task = Task { [weak self] in
            do {
                let models = try await AIClient.listModels(endpoint: endpoint)
                guard let self else { return }
                self.fetchButton.isEnabled = true
                self.modelBox.removeAllItems()
                self.modelBox.addItems(withObjectValues: models)
                if models.isEmpty {
                    self.show("这个服务没有返回模型列表，请手动填写模型名", error: false)
                } else {
                    self.show("找到 \(models.count) 个模型，点模型框右侧的箭头选择", error: false)
                    if self.modelBox.stringValue.isEmpty { self.modelBox.stringValue = models[0] }
                }
            } catch is CancellationError {
                self?.fetchButton.isEnabled = true
            } catch {
                guard let self else { return }
                self.fetchButton.isEnabled = true
                self.show("没能获取模型列表：\(error.localizedDescription)。可以直接手动填写模型名。", error: true)
            }
        }
    }

    @objc private func testConnection() {
        let endpoint = draftEndpoint
        guard !endpoint.baseURL.trimmingCharacters(in: .whitespaces).isEmpty, !endpoint.model.isEmpty else {
            show("先填接口地址和模型名", error: true)
            return
        }
        task?.cancel()
        testButton.isEnabled = false
        show("正在连接 \(AIEndpoint.normalizedBase(endpoint.baseURL))/chat/completions …", error: false)
        let started = Date()
        task = Task { [weak self] in
            do {
                var reply = ""
                let messages = [AIMessage.user([.text("请只回复两个字：你好")])]
                for try await chunk in AIClient.stream(endpoint: endpoint, messages: messages) {
                    reply += chunk
                    if reply.count > 60 { break }
                }
                guard let self else { return }
                self.testButton.isEnabled = true
                let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                let preview = reply.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)
                self.show("连接成功，用时 \(seconds) 秒。模型回复：\(preview)", error: false)
            } catch is CancellationError {
                self?.testButton.isEnabled = true
            } catch {
                guard let self else { return }
                self.testButton.isEnabled = true
                self.show(error.localizedDescription, error: true)
            }
        }
    }

    @objc private func cancel() {
        window?.close()
    }

    @objc private func save() {
        AISettings.baseURL = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        AISettings.model = modelBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        AISettings.sendImages = imageMode.indexOfSelectedItem == 0
        AISettings.allowHTTP = allowHTTPBox.state == .on
        let instruction = instructionView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        AISettings.customInstruction = instruction.isEmpty ? AISettings.defaultInstruction : instruction
        let key = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if key != AISettings.apiKey {
            AISettings.apiKey = key
        }
        window?.close()
        HUD.shared.show("AI 整理设置已保存")
    }
}
