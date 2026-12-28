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
final class AISettingsController: NSObject, NSWindowDelegate, NSTextFieldDelegate, NSComboBoxDelegate {
    enum SettingsTab: Int {
        case translation = 0
        case ai = 1
    }

    private var window: NSWindow?
    private let tabView = NSTabView()

    // Translation tab controls
    private let transEnabledBox = NSButton(checkboxWithTitle: "启用单独的翻译接口（优先使用；关闭或留空时自动降级用 AI 接口）", target: nil, action: nil)
    private let transProviderPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let transURLLabel = NSTextField(labelWithString: "接口地址")
    private let transURLField = NSTextField()
    private let transPresetsPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let transKeyLabel = NSTextField(labelWithString: "API Key")
    private let transKeyField = NSSecureTextField()
    private let transExtraLabel = NSTextField(labelWithString: "模型")
    private let transModelBox = NSComboBox()
    private let transFetchButton = NSButton()
    private let transSecretField = NSSecureTextField()
    private let transRegionField = NSTextField()
    private let transAllowHTTPBox = NSButton(checkboxWithTitle: "允许 HTTP 明文接口（自建或内网服务等，注意会明文传输）", target: nil, action: nil)
    private let transStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let transTestButton = NSButton()
    private let transClearButton = NSButton()

    // AI tab controls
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
    private var transTask: Task<Void, Never>?
    private var providerDrafts: [TranslationProviderKind: TranslationConfig] = [:]
    private var activeDraftProvider: TranslationProviderKind = .deepl

    func show(tab: SettingsTab = .ai) {
        let window = ensureWindow()
        load()
        tabView.selectTabViewItem(at: tab.rawValue)
        activateApp()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        task = nil
        transTask?.cancel()
        transTask = nil
    }

    private func load() {
        // Translation tab
        let savedProvider = TranslationSettings.provider
        activeDraftProvider = savedProvider
        providerDrafts = [savedProvider: TranslationSettings.config]
        transEnabledBox.state = TranslationSettings.enabled ? .on : .off
        let providerIndex = TranslationProviderKind.allCases.firstIndex(of: savedProvider) ?? 1
        transProviderPopup.selectItem(at: providerIndex)
        applyTranslationDraft(TranslationSettings.config)
        updateTranslationProviderUI(resetHint: true)

        // AI tab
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
            contentRect: NSRect(x: 0, y: 0, width: 590, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "接口与翻译设置"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        tabView.tabViewType = .topTabsBezelBorder
        tabView.translatesAutoresizingMaskIntoConstraints = false

        let transItem = NSTabViewItem(identifier: "translation")
        transItem.label = "翻译接口"
        transItem.view = buildTranslationTabView()

        let aiItem = NSTabViewItem(identifier: "ai")
        aiItem.label = "AI 接口与整理"
        aiItem.view = buildAITabView()

        tabView.addTabViewItem(transItem)
        tabView.addTabViewItem(aiItem)

        let root = NSView()
        root.addSubview(tabView)
        window.contentView = root
        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            tabView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            tabView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            tabView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])
        self.window = window
        return window
    }

    private func buildTranslationTabView() -> NSView {
        transEnabledBox.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        transEnabledBox.translatesAutoresizingMaskIntoConstraints = false

        for kind in TranslationProviderKind.allCases {
            transProviderPopup.addItem(withTitle: kind.title)
        }
        transProviderPopup.target = self
        transProviderPopup.action = #selector(translationProviderChanged)

        transPresetsPopup.addItem(withTitle: "常用服务")
        for preset in AISettings.presets {
            transPresetsPopup.addItem(withTitle: preset.name)
        }
        transPresetsPopup.target = self
        transPresetsPopup.action = #selector(transPresetChosen(_:))

        transURLField.delegate = self
        transKeyField.delegate = self
        transSecretField.delegate = self
        transRegionField.delegate = self
        transModelBox.delegate = self

        transModelBox.placeholderString = "例如 deepseek-chat、gpt-4o-mini、qwen-plus"
        transModelBox.completes = true
        transModelBox.numberOfVisibleItems = 12
        configure(transFetchButton, title: "获取模型列表", action: #selector(fetchTranslationModels))

        let urlRow = NSStackView(views: [transURLField, transPresetsPopup])
        urlRow.spacing = 8

        let extraStack = NSStackView(views: [transModelBox, transFetchButton, transSecretField, transRegionField])
        extraStack.spacing = 8

        transURLLabel.font = NSFont.systemFont(ofSize: 13)
        transKeyLabel.font = NSFont.systemFont(ofSize: 13)
        transExtraLabel.font = NSFont.systemFont(ofSize: 13)

        let grid = NSGridView(views: [
            [label("服务类型"), transProviderPopup],
            [transURLLabel, urlRow],
            [transKeyLabel, transKeyField],
            [transExtraLabel, extraStack],
            [label("网络"), transAllowHTTPBox],
        ])
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false

        transStatusLabel.font = NSFont.systemFont(ofSize: 12)
        transStatusLabel.maximumNumberOfLines = 4
        transStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        configure(transTestButton, title: "测试翻译", action: #selector(testTranslationConnection))
        configure(transClearButton, title: "清空翻译配置", action: #selector(clearTranslationConfig))
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存", target: self, action: #selector(saveTranslation))
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        let buttons = NSStackView(views: [transTestButton, transClearButton, NSView(), cancel, save])
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(transEnabledBox)
        container.addSubview(grid)
        container.addSubview(transStatusLabel)
        container.addSubview(buttons)

        NSLayoutConstraint.activate([
            transEnabledBox.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            transEnabledBox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            transEnabledBox.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -14),

            grid.topAnchor.constraint(equalTo: transEnabledBox.bottomAnchor, constant: 14),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),

            transProviderPopup.widthAnchor.constraint(equalTo: urlRow.widthAnchor),
            transURLField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            transKeyField.widthAnchor.constraint(equalTo: urlRow.widthAnchor),
            extraStack.widthAnchor.constraint(equalTo: urlRow.widthAnchor),
            transModelBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),

            transStatusLabel.topAnchor.constraint(greaterThanOrEqualTo: grid.bottomAnchor, constant: 14),
            transStatusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            transStatusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),

            buttons.topAnchor.constraint(equalTo: transStatusLabel.bottomAnchor, constant: 14),
            buttons.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            buttons.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            buttons.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
        ])
        return container
    }

    private func buildAITabView() -> NSView {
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
        let save = NSButton(title: "保存", target: self, action: #selector(saveAI))
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        let buttons = NSStackView(views: [testButton, NSView(), cancel, save])
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(grid)
        container.addSubview(statusLabel)
        container.addSubview(buttons)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 280),
            modelBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 280),
            keyField.widthAnchor.constraint(equalTo: urlRow.widthAnchor),
            instructionScroll.heightAnchor.constraint(equalToConstant: 88),
            instructionScroll.widthAnchor.constraint(equalTo: urlRow.widthAnchor),
            statusLabel.topAnchor.constraint(greaterThanOrEqualTo: grid.bottomAnchor, constant: 10),
            statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            statusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            buttons.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 10),
            buttons.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            buttons.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            buttons.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
        ])
        return container
    }

    private func selectedTranslationProvider() -> TranslationProviderKind {
        let idx = transProviderPopup.indexOfSelectedItem
        return TranslationProviderKind.allCases.indices.contains(idx) ? TranslationProviderKind.allCases[idx] : .deepl
    }

    private func updateTranslationProviderUI(resetHint: Bool) {
        let kind = selectedTranslationProvider()
        let isOpenAI = kind == .openAI
        let isBaiduOrYoudao = kind == .baidu || kind == .youdao
        let isAzure = kind == .azure

        transPresetsPopup.isHidden = !isOpenAI
        transModelBox.isHidden = !isOpenAI
        transFetchButton.isHidden = !isOpenAI
        transSecretField.isHidden = !isBaiduOrYoudao
        transRegionField.isHidden = !isAzure
        transExtraLabel.isHidden = !(isOpenAI || isBaiduOrYoudao || isAzure)

        switch kind {
        case .openAI:
            transURLLabel.stringValue = "接口地址"
            transURLField.placeholderString = "https://api.example.com/v1"
            transKeyLabel.stringValue = "API Key"
            transKeyField.placeholderString = "sk-…（本机模型可以不填）"
            transExtraLabel.stringValue = "模型"
        case .deepl:
            transURLLabel.stringValue = "接口地址"
            transURLField.placeholderString = "留空自动区分（:fx 走免费版，否则专业版）"
            transKeyLabel.stringValue = "API Key"
            transKeyField.placeholderString = "DeepL Auth Key"
        case .azure:
            transURLLabel.stringValue = "接口地址"
            transURLField.placeholderString = "留空默认 api.cognitive.microsofttranslator.com"
            transKeyLabel.stringValue = "API Key"
            transKeyField.placeholderString = "Ocp-Apim-Subscription-Key"
            transExtraLabel.stringValue = "区域 Region"
            transRegionField.placeholderString = "可选，例如 eastasia、global"
        case .google:
            transURLLabel.stringValue = "接口地址"
            transURLField.placeholderString = "留空默认 translation.googleapis.com"
            transKeyLabel.stringValue = "API Key"
            transKeyField.placeholderString = "Google Cloud Translation API Key"
        case .baidu:
            transURLLabel.stringValue = "接口地址"
            transURLField.placeholderString = "留空默认 fanyi-api.baidu.com"
            transKeyLabel.stringValue = "App ID"
            transKeyField.placeholderString = "百度翻译 App ID"
            transExtraLabel.stringValue = "密钥"
            transSecretField.placeholderString = "百度翻译密钥"
        case .youdao:
            transURLLabel.stringValue = "接口地址"
            transURLField.placeholderString = "留空默认 openapi.youdao.com"
            transKeyLabel.stringValue = "应用 ID"
            transKeyField.placeholderString = "有道智云应用 ID（appKey）"
            transExtraLabel.stringValue = "应用密钥"
            transSecretField.placeholderString = "有道智云应用密钥（appSecret）"
        case .customRest:
            transURLLabel.stringValue = "接口地址"
            transURLField.placeholderString = "例如 http://127.0.0.1:1188/translate（DeepLX / LibreTranslate）"
            transKeyLabel.stringValue = "API Key"
            transKeyField.placeholderString = "可选（不需要鉴权可留空）"
        }

        if resetHint {
            showTrans("翻译时优先使用此处配置；未启用或未填写时自动降级使用「AI 接口与整理」。配置任意一个即可使用翻译。", error: false)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === transURLField || field === transKeyField || field === transSecretField || field === transRegionField || field === transModelBox {
            if !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transEnabledBox.state = .on
            }
        }
    }

    private func applyTranslationDraft(_ cfg: TranslationConfig) {
        transURLField.stringValue = cfg.baseURL
        transKeyField.stringValue = cfg.apiKey
        transModelBox.stringValue = cfg.model
        transSecretField.stringValue = (cfg.provider == .baidu || cfg.provider == .youdao) ? cfg.secretOrRegion : ""
        transRegionField.stringValue = cfg.provider == .azure ? cfg.secretOrRegion : ""
        transAllowHTTPBox.state = cfg.allowHTTP ? .on : .off
    }

    private func draftTranslationConfig(for kind: TranslationProviderKind? = nil) -> TranslationConfig {
        let targetKind = kind ?? selectedTranslationProvider()
        let secret = targetKind == .azure
            ? transRegionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            : ((targetKind == .baidu || targetKind == .youdao) ? transSecretField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : "")
        return TranslationConfig(
            provider: targetKind,
            baseURL: transURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: transKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            secretOrRegion: secret,
            model: transModelBox.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            allowHTTP: transAllowHTTPBox.state == .on
        )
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

    private func showTrans(_ message: String, error: Bool) {
        transStatusLabel.stringValue = message
        transStatusLabel.textColor = error ? .systemRed : .secondaryLabelColor
    }

    @objc private func translationProviderChanged() {
        let previous = activeDraftProvider
        providerDrafts[previous] = draftTranslationConfig(for: previous)
        let next = selectedTranslationProvider()
        activeDraftProvider = next
        let nextDraft = providerDrafts[next] ?? TranslationConfig(
            provider: next,
            baseURL: "",
            apiKey: "",
            secretOrRegion: "",
            model: "",
            allowHTTP: false
        )
        applyTranslationDraft(nextDraft)
        updateTranslationProviderUI(resetHint: true)
    }

    @objc private func transPresetChosen(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem - 1
        guard AISettings.presets.indices.contains(index) else { return }
        transURLField.stringValue = AISettings.presets[index].url
        transEnabledBox.state = .on
        showTrans("已填入「\(AISettings.presets[index].name)」地址。再填 Key 和模型名。", error: false)
    }

    @objc private func fetchTranslationModels() {
        let cfg = draftTranslationConfig()
        guard !cfg.baseURL.isEmpty else {
            showTrans("先填接口地址", error: true)
            return
        }
        transTask?.cancel()
        transFetchButton.isEnabled = false
        showTrans("正在获取模型列表…", error: false)
        transTask = Task { [weak self] in
            do {
                let models = try await AIClient.listModels(endpoint: cfg.aiEndpoint, allowHTTP: cfg.allowHTTP)
                guard let self else { return }
                self.transFetchButton.isEnabled = true
                self.transModelBox.removeAllItems()
                self.transModelBox.addItems(withObjectValues: models)
                if models.isEmpty {
                    self.showTrans("这个服务没有返回模型列表，请手动填写模型名", error: false)
                } else {
                    self.showTrans("找到 \(models.count) 个模型，点模型框右侧的箭头选择", error: false)
                    if self.transModelBox.stringValue.isEmpty { self.transModelBox.stringValue = models[0] }
                }
            } catch is CancellationError {
                self?.transFetchButton.isEnabled = true
            } catch {
                guard let self else { return }
                self.transFetchButton.isEnabled = true
                self.showTrans("没能获取模型列表：\(error.localizedDescription)", error: true)
            }
        }
    }

    @objc private func testTranslationConnection() {
        let cfg = draftTranslationConfig()
        guard cfg.isConfigured else {
            showTrans("请先填写该翻译服务所需的必填字段", error: true)
            return
        }
        transTask?.cancel()
        transTestButton.isEnabled = false
        showTrans("正在测试「\(cfg.provider.shortTitle)」翻译…", error: false)
        let started = Date()
        transTask = Task { [weak self] in
            do {
                let target = TranslationLanguage.resolve(title: "简体中文") ?? TranslationLanguage.savedTarget
                let sample = "Hello, world!"
                let reply: String
                if cfg.provider == .openAI {
                    let messages = [AIMessage.user([.text("Translate to Simplified Chinese only: \(sample)")])]
                    reply = try await AIClient.complete(endpoint: cfg.aiEndpoint, messages: messages, allowHTTP: cfg.allowHTTP)
                } else {
                    reply = try await TranslationClient.translate(text: sample, source: nil, target: target, config: cfg)
                }
                guard let self else { return }
                self.transTestButton.isEnabled = true
                let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                let preview = reply.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)
                self.showTrans("测试成功（\(seconds) 秒），译文：\(preview)", error: false)
            } catch is CancellationError {
                self?.transTestButton.isEnabled = true
            } catch {
                guard let self else { return }
                self.transTestButton.isEnabled = true
                self.showTrans(error.localizedDescription, error: true)
            }
        }
    }

    @objc private func clearTranslationConfig() {
        TranslationSettings.clear()
        providerDrafts.removeAll()
        transEnabledBox.state = .off
        transURLField.stringValue = ""
        transKeyField.stringValue = ""
        transSecretField.stringValue = ""
        transRegionField.stringValue = ""
        transModelBox.stringValue = ""
        transAllowHTTPBox.state = .off
        TranslationPanelController.shared.refreshBackendUI()
        showTrans("已清空单独的翻译接口配置，当前将使用「AI 接口与整理」进行翻译。", error: false)
    }

    @objc private func saveTranslation() {
        saveAllSettings(fromTranslationTab: true)
    }

    private func saveAllSettings(fromTranslationTab: Bool) {
        let cfg = draftTranslationConfig()
        let wantsEnable = transEnabledBox.state == .on
        if wantsEnable && !cfg.isConfigured {
            tabView.selectTabViewItem(at: SettingsTab.translation.rawValue)
            showTrans("当前翻译接口必填项尚未填完整；若暂不启用，请取消勾选「启用单独的翻译接口」", error: true)
            return
        }
        TranslationSettings.enabled = wantsEnable
        TranslationSettings.provider = cfg.provider
        TranslationSettings.baseURL = cfg.baseURL
        TranslationSettings.model = cfg.model
        TranslationSettings.allowHTTP = cfg.allowHTTP
        if cfg.apiKey != TranslationSettings.apiKey {
            TranslationSettings.apiKey = cfg.apiKey
        }
        if cfg.secretOrRegion != TranslationSettings.secretOrRegion {
            TranslationSettings.secretOrRegion = cfg.secretOrRegion
        }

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

        TranslationPanelController.shared.refreshBackendUI()
        window?.close()
        if fromTranslationTab {
            HUD.shared.show(wantsEnable ? "翻译接口已保存（优先使用）" : "设置已保存（当前翻译将使用 AI 接口）")
        } else {
            HUD.shared.show("接口与整理设置已保存")
        }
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
                let models = try await AIClient.listModels(endpoint: endpoint, allowHTTP: self?.allowHTTPBox.state == .on)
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
        let allowHTTP = allowHTTPBox.state == .on
        task = Task { [weak self] in
            do {
                var reply = ""
                let messages = [AIMessage.user([.text("请只回复两个字：你好")])]
                for try await chunk in AIClient.stream(endpoint: endpoint, messages: messages, allowHTTP: allowHTTP) {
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

    @objc private func saveAI() {
        saveAllSettings(fromTranslationTab: false)
    }
}
