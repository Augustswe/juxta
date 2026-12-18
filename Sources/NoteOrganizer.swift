import AppKit
import ImageIO
import UniformTypeIdentifiers

/// AI 整理里不依赖界面的部分：提示词、图片占位符校验、把结果排回画板。
enum NoteOrganizer {
    static let systemPrompt = """
    你是速记整理助手。用户会给你一块速记画板上的全部内容：零散的文字和图片，已按位置从上到下、从左到右排好。请把它们整理成一份结构清楚的笔记。

    规则：
    1. 只用画板里已有的信息，不要编造。看不清或拿不准的地方写「（待确认）」。
    2. 用 Markdown 输出：# 写标题，## 分小节，- 列要点，- [ ] 列待办。不要用表格，需要对比时用列表。
    3. 每张图片都有占位符，例如 {{img-001}}。把占位符原样单独放一行，放在和它最相关的内容后面。每个占位符出现且只出现一次，不要改写，也不要编新的。
    4. 保留原文里的链接、数字、人名、时间和专有名词。
    5. 跟随笔记的主要语言。直接输出笔记正文，不要解释你做了什么。
    """

    static let presets: [(name: String, instruction: String)] = [
        ("整理成笔记", AISettingsDefaults.note),
        ("会议纪要", "整理成会议纪要：议题、讨论要点、结论、待办（写明负责人和时间，原文没有就留空）。"),
        ("提取待办", "只提取待办事项，用 - [ ] 列出，每条写清楚要做什么；有负责人或截止时间就写上。最后单独列出还没想清楚的问题。"),
        ("我的默认要求", ""),
    ]

    struct Entry {
        enum Kind {
            case text(String)
            case image(placeholder: String, ocr: String, dataURL: String?)
        }

        var kind: Kind
    }

    static func placeholder(_ index: Int) -> String {
        String(format: "img-%03d", index + 1)
    }

    static func messages(title: String, entries: [Entry], instruction: String, sendImages: Bool) -> [AIMessage] {
        var parts: [AIMessagePart] = []
        var buffer = "以下是速记画板「\(title)」上的内容：\n"
        for entry in entries {
            switch entry.kind {
            case .text(let text):
                buffer += "\n【文字】\n\(text)\n"
            case .image(let placeholder, let ocr, let dataURL):
                let attached = sendImages && dataURL != nil
                let hint: String
                if !ocr.isEmpty {
                    hint = "图中识别到的文字（供参考）：\n\(ocr)"
                } else {
                    hint = attached ? "（图片见下）" : "（图中没有识别到文字）"
                }
                buffer += "\n【图片 {{\(placeholder)}}】\n\(hint)\n"
                if sendImages, let dataURL {
                    parts.append(.text(buffer))
                    parts.append(.image(dataURL: dataURL))
                    buffer = ""
                }
            }
        }
        buffer += "\n整理要求：\(instruction)"
        parts.append(.text(buffer))
        return [.system(systemPrompt), .user(parts)]
    }

    struct Validation: Equatable {
        var markdown: String
        var missing: [String]
        var unknown: [String]
    }

    private static let placeholderPattern = try! NSRegularExpression(pattern: "\\{\\{\\s*(img-\\d{3,})\\s*\\}\\}")

    /// 去掉模型编出来的占位符和重复的占位符，漏掉的图片补在最后。
    static func validate(_ markdown: String, known: [String]) -> Validation {
        let knownSet = Set(known)
        var seen = Set<String>()
        var unknown: [String] = []
        let ns = markdown as NSString
        var output = ""
        var cursor = 0
        for match in placeholderPattern.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
            output += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let id = ns.substring(with: match.range(at: 1))
            if knownSet.contains(id), !seen.contains(id) {
                output += "{{\(id)}}"
                seen.insert(id)
            } else if !knownSet.contains(id) {
                unknown.append(id)
            }
            cursor = NSMaxRange(match.range)
        }
        output += ns.substring(from: cursor)
        var lines = output.components(separatedBy: "\n")
        var collapsed: [String] = []
        for line in lines {
            let blank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if blank, collapsed.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { continue }
            collapsed.append(line)
        }
        lines = collapsed
        let missing = known.filter { !seen.contains($0) }
        var text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !missing.isEmpty {
            text += "\n\n## 其他图片\n\n" + missing.map { "{{\($0)}}" }.joined(separator: "\n")
        }
        return Validation(markdown: text, missing: missing, unknown: unknown)
    }

    static func placeholders(in text: String) -> [String] {
        let ns = text as NSString
        return placeholderPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range(at: 1))
        }
    }

    struct Section: Equatable {
        var markdown: String
        var images: [String]
    }

    /// 按 # 和 ## 分节；只有标题没有正文的节并到下一节。占位符从文字里拿出来，图片放在这一节旁边。
    static func sections(_ markdown: String) -> [Section] {
        var groups: [[String]] = [[]]
        var inFence = false
        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inFence.toggle() }
            if !inFence, trimmed.hasPrefix("# ") || trimmed.hasPrefix("## "), !(groups.last?.isEmpty ?? true) {
                groups.append([])
            }
            groups[groups.count - 1].append(line)
        }
        var result: [Section] = []
        var carried: [String] = []
        for group in groups {
            let images = group.flatMap(placeholders(in:))
            var lines: [String] = []
            for line in group {
                let ns = line as NSString
                let stripped = placeholderPattern.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: ns.length), withTemplate: "")
                if stripped.trimmingCharacters(in: .whitespaces).isEmpty, stripped != line { continue }
                lines.append(stripped)
            }
            let text = (carried + lines).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let headingOnly = images.isEmpty && !text.isEmpty && text.components(separatedBy: "\n").allSatisfy {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty || trimmed.hasPrefix("#")
            }
            if headingOnly {
                carried = text.components(separatedBy: "\n") + [""]
                continue
            }
            carried = []
            if text.isEmpty, images.isEmpty { continue }
            result.append(Section(markdown: text, images: images))
        }
        if !carried.isEmpty {
            let text = carried.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { result.append(Section(markdown: text, images: [])) }
        }
        return result
    }

    struct Placed: Equatable {
        var markdown: String?
        var placeholder: String?
        var frame: CGRect
    }

    /// 每节一张文字卡片排成一列，这一节提到的图片放在卡片右边。
    static func layout(
        _ markdown: String,
        origin: CGPoint,
        imageSizes: [String: CGSize],
        cardWidth: CGFloat = 440,
        measure: (String, CGFloat) -> CGFloat
    ) -> [Placed] {
        var placed: [Placed] = []
        var y = origin.y
        for section in sections(markdown) {
            var bottom = y
            var imageX = origin.x
            if !section.markdown.isEmpty {
                let height = measure(section.markdown, cardWidth)
                placed.append(Placed(markdown: section.markdown, placeholder: nil, frame: CGRect(x: origin.x, y: y, width: cardWidth, height: height)))
                bottom = y + height
                imageX = origin.x + cardWidth + 24
            }
            var imageY = y
            for id in section.images {
                guard let natural = imageSizes[id] else { continue }
                let scale = min(1, 320 / max(natural.width, 1), 360 / max(natural.height, 1))
                let size = CGSize(width: round(natural.width * scale), height: round(natural.height * scale))
                placed.append(Placed(markdown: nil, placeholder: id, frame: CGRect(origin: CGPoint(x: imageX, y: imageY), size: size)))
                imageY += size.height + 16
            }
            bottom = max(bottom, imageY - 16)
            y = bottom + 32
        }
        return placed
    }

    static func jpegDataURL(_ image: CGImage, maxSide: Int = 1600) -> String? {
        let longest = max(image.width, image.height)
        let scale = longest > maxSide ? Double(maxSide) / Double(longest) : 1
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return "data:image/jpeg;base64," + (data as Data).base64EncodedString()
    }
}

enum AISettingsDefaults {
    static let note = "整理成结构清楚的笔记：先用一两句话写结论或要点，再按主题分小节；零散的想法归到对应主题下，待办单独列出。"
}

/// AI 整理窗口：选整理方式和范围，流式看结果，再决定放到新画板还是替换当前内容。
@MainActor
final class NoteOrganizerController: NSObject, NSWindowDelegate {
    private weak var host: NoteWindowController?
    private var window: NSWindow?
    private let presetPopup = NSPopUpButton()
    private let scopePopup = NSPopUpButton()
    private let instructionView = NSTextView()
    private let previewView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let modelLabel = NSTextField(labelWithString: "")
    private let startButton = NSButton()
    private let copyButton = NSButton()
    private let newBoardButton = NSButton()
    private let replaceButton = NSButton()
    private var task: Task<Void, Never>?
    private static let replaceActionName = "替换为整理结果"
    private var replaced = false
    private var result = ""
    private var finalMarkdown: String?
    private var sources: [String: NoteItem] = [:]
    private var scopeIDs: [String] = []
    private var renderScheduled = false

    init(host: NoteWindowController) {
        self.host = host
        super.init()
    }

    func show() {
        let window = ensureWindow()
        refreshScope()
        refreshModel()
        if let host {
            window.level = host.window.level
            if !window.isVisible {
                let frame = host.window.frame
                window.setFrameTopLeftPoint(NSPoint(x: frame.minX + 40, y: frame.maxY - 40))
            }
        }
        activateApp()
        window.makeKeyAndOrderFront(nil)
        if !AISettings.isConfigured {
            setStatus("还没有设置接口。先点右下角「设置…」填写接口地址、Key 和模型。", error: true)
        }
    }

    func selectionChanged() {
        if task == nil { refreshScope() }
    }

    func boardChanged() {
        task?.cancel()
        task = nil
        replaced = false
        result = ""
        finalMarkdown = nil
        previewView.string = ""
        refreshScope()
        updateButtons()
    }

    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        task = nil
        updateButtons()
    }

    // MARK: - 界面

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AI 整理"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 460, height: 480)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        for preset in NoteOrganizer.presets { presetPopup.addItem(withTitle: preset.name) }
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged)
        scopePopup.target = self
        scopePopup.action = #selector(scopeChanged)

        let options = NSStackView(views: [label("方式"), presetPopup, label("范围"), scopePopup])
        options.spacing = 8

        configureText(instructionView, editable: true)
        instructionView.string = NoteOrganizer.presets[0].instruction
        let instructionScroll = scroll(instructionView)

        configureText(previewView, editable: false)
        previewView.textContainerInset = NSSize(width: 10, height: 10)
        let previewScroll = scroll(previewView)

        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.textColor = .secondaryLabelColor
        modelLabel.font = NSFont.systemFont(ofSize: 11)
        modelLabel.textColor = .tertiaryLabelColor
        modelLabel.lineBreakMode = .byTruncatingMiddle
        let settings = NSButton(title: "设置…", target: self, action: #selector(openSettings))
        settings.bezelStyle = .inline
        settings.controlSize = .small
        let modelRow = NSStackView(views: [modelLabel, settings])
        modelRow.spacing = 6

        configure(copyButton, "复制 Markdown", #selector(copyMarkdown))
        configure(newBoardButton, "放到新画板", #selector(applyToNewBoard))
        configure(replaceButton, "替换原内容", #selector(applyReplace))
        configure(startButton, "开始整理", #selector(startOrStop))
        startButton.keyEquivalent = "\r"
        let buttons = NSStackView(views: [copyButton, NSView(), newBoardButton, replaceButton, startButton])
        buttons.spacing = 8

        let stack = NSStackView(views: [options, label("整理要求（可以改）"), instructionScroll, previewScroll, statusLabel, modelRow, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(stack)
        window.contentView = root
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            instructionScroll.heightAnchor.constraint(equalToConstant: 64),
            instructionScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            previewScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            previewScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        self.window = window
        updateButtons()
        return window
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: 12)
        field.textColor = .secondaryLabelColor
        return field
    }

    private func configure(_ button: NSButton, _ title: String, _ action: Selector) {
        button.title = title
        button.bezelStyle = .rounded
        button.target = self
        button.action = action
    }

    private func configureText(_ view: NSTextView, editable: Bool) {
        view.isEditable = editable
        view.isRichText = !editable
        view.font = NSFont.systemFont(ofSize: 13)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.allowsUndo = editable
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.minSize = NSSize(width: 0, height: 0)
        view.maxSize = NSSize(width: 100_000, height: 1_000_000)
        view.textContainer?.widthTracksTextView = true
    }

    private func scroll(_ view: NSTextView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    private func refreshScope() {
        guard let host else { return }
        let total = host.canvas.itemViews.count
        let selected = host.canvas.selectedViews.count
        scopePopup.removeAllItems()
        scopePopup.addItem(withTitle: "整块画板（\(total) 项）")
        if selected > 0 {
            scopePopup.addItem(withTitle: "选中的 \(selected) 项")
            scopePopup.selectItem(at: 1)
        }
    }

    private func refreshModel() {
        if AISettings.isConfigured {
            let mode = AISettings.sendImages ? "发送图片" : "只发图中文字"
            modelLabel.stringValue = "模型：\(AISettings.model) · \(AIEndpoint.normalizedBase(AISettings.baseURL)) · \(mode)"
        } else {
            modelLabel.stringValue = "还没有设置模型"
        }
    }

    private func setStatus(_ text: String, error: Bool = false) {
        statusLabel.stringValue = text
        statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func updateButtons() {
        let running = task != nil
        startButton.title = running ? "停止" : (finalMarkdown == nil ? "开始整理" : "重新整理")
        let ready = !running && finalMarkdown != nil
        copyButton.isEnabled = ready
        newBoardButton.isEnabled = ready
        replaceButton.title = replaced ? "撤销替换" : "替换原内容"
        replaceButton.isEnabled = replaced ? !running : ready
        presetPopup.isEnabled = !running
        scopePopup.isEnabled = !running
        instructionView.isEditable = !running
    }

    @objc private func presetChanged() {
        let index = presetPopup.indexOfSelectedItem
        guard NoteOrganizer.presets.indices.contains(index) else { return }
        let preset = NoteOrganizer.presets[index]
        instructionView.string = preset.instruction.isEmpty ? AISettings.customInstruction : preset.instruction
    }

    @objc private func scopeChanged() {}

    @objc private func openSettings() {
        NoteCenter.shared.showAISettings()
    }

    // MARK: - 整理

    @objc private func startOrStop() {
        if let task {
            task.cancel()
            self.task = nil
            setStatus(result.isEmpty ? "已停止" : "已停止，下面是已经收到的部分")
            finalMarkdown = result.isEmpty ? nil : NoteOrganizer.validate(result, known: Array(sources.keys).sorted()).markdown
            updateButtons()
            return
        }
        guard AISettings.isConfigured else {
            setStatus("还没有设置接口，先在「设置…」里填写", error: true)
            NoteCenter.shared.showAISettings()
            return
        }
        guard let host else { return }
        host.saveNow()
        refreshModel()
        let useSelection = scopePopup.indexOfSelectedItem == 1
        let views = useSelection ? host.canvas.selectedViews : host.canvas.itemViews
        let items = NoteLayout.readingOrder(views.map { host.canvas.snapshot(of: $0) }) { $0.frame }
        guard !items.isEmpty else {
            setStatus("没有可整理的内容", error: true)
            return
        }
        scopeIDs = items.map(\.id)
        sources = [:]
        var jobs: [(placeholder: String, id: String, url: URL, ocr: String?)] = []
        var order: [(item: NoteItem, placeholder: String?)] = []
        for item in items {
            if item.kind == .image, let asset = item.asset {
                let placeholder = NoteOrganizer.placeholder(jobs.count)
                jobs.append((placeholder, item.id, host.store.assetURL(board: host.board.id, name: asset), item.ocr))
                sources[placeholder] = item
                order.append((item, placeholder))
            } else if item.kind == .text, !(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                order.append((item, nil))
            }
        }
        let instruction = instructionView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendImages = AISettings.sendImages
        let endpoint = AISettings.endpoint
        let title = host.board.title
        replaced = false
        result = ""
        finalMarkdown = nil
        previewView.string = ""
        // 模型能看图时不用先在本机识别；只发文字时才识别，第一次要加载识别模型，会慢一些
        let needsOCR = !sendImages && jobs.contains { $0.ocr == nil }
        if needsOCR {
            setStatus("正在识别图片里的文字（这次启动后第一次识别要加载模型，可能要等一会）…")
        } else {
            setStatus(jobs.isEmpty ? "正在发送…" : "正在准备 \(jobs.count) 张图片…")
        }

        task = Task { [weak self] in
            let prepared = await Task.detached(priority: .userInitiated) { () -> [String: (ocr: String, dataURL: String?)] in
                var output: [String: (ocr: String, dataURL: String?)] = [:]
                for job in jobs {
                    guard let source = CGImageSourceCreateWithURL(job.url as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        output[job.placeholder] = (job.ocr ?? "", nil)
                        continue
                    }
                    if sendImages {
                        output[job.placeholder] = (job.ocr ?? "", NoteOrganizer.jpegDataURL(image))
                    } else {
                        let ocr = job.ocr ?? OCRService.recognize(cgImage: image).map(\.text).joined(separator: "\n")
                        output[job.placeholder] = (ocr, nil)
                    }
                }
                return output
            }.value
            guard let self, !Task.isCancelled else { return }
            for job in jobs where job.ocr == nil && !sendImages {
                if let ocr = prepared[job.placeholder]?.ocr {
                    self.host?.canvas.setOCR(ocr, for: job.id)
                }
            }
            let entries = order.map { entry -> NoteOrganizer.Entry in
                if let placeholder = entry.placeholder {
                    let info = prepared[placeholder]
                    return .init(kind: .image(placeholder: placeholder, ocr: info?.ocr ?? "", dataURL: info?.dataURL))
                }
                return .init(kind: .text(entry.item.text ?? ""))
            }
            let messages = NoteOrganizer.messages(title: title, entries: entries, instruction: instruction, sendImages: sendImages)
            await self.run(endpoint: endpoint, messages: messages)
        }
        updateButtons()
    }

    private func run(endpoint: AIEndpoint, messages: [AIMessage]) async {
        setStatus("正在等模型回复…")
        do {
            for try await chunk in AIClient.stream(endpoint: endpoint, messages: messages) {
                result += chunk
                scheduleRender()
            }
            finish()
        } catch is CancellationError {
            return
        } catch {
            let status = (error as? AIError)?.status ?? 0
            if result.isEmpty, status == 400 || status >= 500 {
                setStatus("流式请求失败，改用普通请求重试…")
                do {
                    result = try await AIClient.complete(endpoint: endpoint, messages: messages)
                    finish()
                    return
                } catch is CancellationError {
                    return
                } catch {
                    fail(error)
                    return
                }
            }
            fail(error)
        }
    }

    private func finish() {
        task = nil
        let validation = NoteOrganizer.validate(result, known: Array(sources.keys).sorted())
        finalMarkdown = validation.markdown
        render(validation.markdown)
        var notes: [String] = []
        if !validation.missing.isEmpty { notes.append("模型漏掉了 \(validation.missing.count) 张图，已放到最后") }
        if !validation.unknown.isEmpty { notes.append("去掉了 \(validation.unknown.count) 个不存在的图片编号") }
        setStatus((["整理好了，可以放到新画板，或替换原内容"] + notes).joined(separator: "；"))
        updateButtons()
    }

    private func fail(_ error: Error) {
        task = nil
        setStatus(error.localizedDescription, error: true)
        if !result.isEmpty {
            finalMarkdown = NoteOrganizer.validate(result, known: Array(sources.keys).sorted()).markdown
        }
        updateButtons()
    }

    private func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.renderScheduled = false
                guard self.task != nil else { return }
                self.render(self.result)
                self.setStatus("正在整理… 已收到 \(self.result.count) 字")
            }
        }
    }

    /// 预览里把占位符换成真的缩略图。
    private func render(_ markdown: String) {
        let text = NSMutableAttributedString(attributedString: NoteMarkdown.attributed(from: markdown))
        let pattern = try? NSRegularExpression(pattern: "\\{\\{\\s*(img-\\d{3,})\\s*\\}\\}")
        let matches = pattern?.matches(in: text.string, range: NSRange(location: 0, length: text.length)) ?? []
        for match in matches.reversed() {
            let id = (text.string as NSString).substring(with: match.range(at: 1))
            guard let item = sources[id], let image = host?.canvas.image(for: item) else { continue }
            let attachment = NSTextAttachment()
            attachment.image = image
            let scale = min(1, 240 / max(image.size.width, 1), 180 / max(image.size.height, 1))
            attachment.bounds = CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
            text.replaceCharacters(in: match.range, with: NSAttributedString(attachment: attachment))
        }
        previewView.textStorage?.setAttributedString(text)
        if task != nil { previewView.scrollToEndOfDocument(nil) }
    }

    // MARK: - 应用结果

    @objc private func copyMarkdown() {
        guard let markdown = finalMarkdown else { return }
        CaptureHub.shared.suppressNextClipboardImage = true
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
        setStatus("已复制 Markdown。图片在文中写作 {{img-…}}")
    }

    private func plannedItems(origin: CGPoint) -> [NoteItem] {
        guard let markdown = finalMarkdown else { return [] }
        var sizes: [String: CGSize] = [:]
        for (id, item) in sources { sizes[id] = item.frame.size }
        let placed = NoteOrganizer.layout(markdown, origin: origin, imageSizes: sizes) { text, width in
            NoteTextItemView.measuredHeight(NoteMarkdown.attributed(from: text), width: width)
        }
        return placed.compactMap { entry in
            if let text = entry.markdown {
                return NoteItem(id: NoteItem.makeID(), kind: .text, frame: entry.frame, text: text, asset: nil, ocr: nil, created: Date())
            }
            guard let id = entry.placeholder, let source = sources[id] else { return nil }
            return NoteItem(id: NoteItem.makeID(), kind: .image, frame: entry.frame, text: nil, asset: source.asset, ocr: source.ocr, created: Date())
        }
    }

    @objc private func applyToNewBoard() {
        guard let host else { return }
        let items = plannedItems(origin: .zero)
        guard !items.isEmpty else { return }
        host.createBoard(title: "整理 · \(host.board.title)", items: items, assetsFrom: host.board.id)
        setStatus("已放到新画板「整理 · …」。原来的画板没有改动，可以从画板菜单切回去")
    }

    @objc private func applyReplace() {
        guard let host else { return }
        if replaced {
            undoReplace(host)
            return
        }
        let ids = Set(scopeIDs)
        let views = host.canvas.itemViews.filter { ids.contains($0.item.id) }
        guard !views.isEmpty else {
            setStatus("原内容已经不在画板上了，换成「放到新画板」", error: true)
            return
        }
        host.saveNow()
        host.store.snapshot(host.board)
        let bounds = views.map { host.canvas.boardRect($0.frame) }.reduce(CGRect.null) { $0.union($1) }
        let items = plannedItems(origin: bounds.isNull ? .zero : bounds.origin)
        guard !items.isEmpty else { return }
        host.canvas.replace(views, with: items, name: Self.replaceActionName)
        host.canvas.restoreViewport(origin: CGPoint(x: (bounds.isNull ? 0 : bounds.minX) - 40, y: (bounds.isNull ? 0 : bounds.minY) - 40), magnification: host.scrollView.magnification)
        replaced = true
        setStatus("已替换。不满意就点「撤销替换」；替换前的内容也备份在画板文件夹的 versions 里")
        updateButtons()
    }

    /// 键盘焦点在整理窗口时 ⌘Z 撤销不到画板，所以在这里直接撤销。
    private func undoReplace(_ host: NoteWindowController) {
        let history = host.canvas.history
        guard history.canUndo, history.undoActionName == Self.replaceActionName else {
            setStatus("替换之后画板又改过了。请在速记窗口里点一下任意卡片，再按 ⌘Z 逐步撤销", error: true)
            return
        }
        history.undo()
        replaced = false
        setStatus("已恢复替换前的内容")
        updateButtons()
    }
}
