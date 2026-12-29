import AppKit

@MainActor
final class HelpWindowController: NSObject, NSWindowDelegate {
    private enum Section: Int, CaseIterable {
        case quickStart
        case capture
        case pin
        case translate
        case recordNote
        case shortcuts

        var title: String {
            switch self {
            case .quickStart: return "快速上手"
            case .capture: return "截图与标注"
            case .pin: return "贴图对照"
            case .translate: return "翻译面板"
            case .recordNote: return "录屏与速记"
            case .shortcuts: return "快捷键"
            }
        }

        var symbolName: String {
            switch self {
            case .quickStart: return "sparkles"
            case .capture: return "crop"
            case .pin: return "photo.on.rectangle.angled"
            case .translate: return "translate"
            case .recordNote: return "record.circle"
            case .shortcuts: return "keyboard"
            }
        }
    }

    private var window: NSWindow?
    private var navButtons: [Section: NSButton] = [:]
    private var contentScroll: NSScrollView?
    private var footerButton: NSButton?
    private var selectedSection: Section = .quickStart
    private var firstLaunch = false
    private var launchMode = false
    var onOpenHotkeys: (() -> Void)?

    func show(firstLaunch: Bool, launch: Bool = false) {
        self.firstLaunch = firstLaunch
        self.launchMode = launch
        let window = ensureWindow()
        select(.quickStart)
        footerButton?.title = firstLaunch ? "开始使用" : "知道了"
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // 窗口保留复用，下次打开直接显示。
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = AppInfo.name
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.minSize = NSSize(width: 720, height: 500)

        let root = NSView()
        window.contentView = root

        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .active
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(divider)

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        let name = NSTextField(labelWithString: AppInfo.name)
        name.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        name.translatesAutoresizingMaskIntoConstraints = false
        let tagline = NSTextField(labelWithString: "截图 · 标注 · 贴图")
        tagline.font = NSFont.systemFont(ofSize: 11)
        tagline.textColor = .secondaryLabelColor
        tagline.translatesAutoresizingMaskIntoConstraints = false

        let navStack = NSStackView()
        navStack.orientation = .vertical
        navStack.spacing = 4
        navStack.alignment = .leading
        navStack.translatesAutoresizingMaskIntoConstraints = false
        for section in Section.allCases {
            let button = NSButton(title: section.title, target: self, action: #selector(navClicked(_:)))
            button.tag = section.rawValue
            button.isBordered = false
            button.alignment = .left
            button.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            button.image = NSImage(systemSymbolName: section.symbolName, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.contentTintColor = .labelColor
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
            button.translatesAutoresizingMaskIntoConstraints = false
            button.heightAnchor.constraint(equalToConstant: 34).isActive = true
            button.widthAnchor.constraint(equalToConstant: 148).isActive = true
            navButtons[section] = button
            navStack.addArrangedSubview(button)
        }

        sidebar.addSubview(icon)
        sidebar.addSubview(name)
        sidebar.addSubview(tagline)
        sidebar.addSubview(navStack)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 184),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            icon.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            icon.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 24),
            icon.widthAnchor.constraint(equalToConstant: 40),
            icon.heightAnchor.constraint(equalToConstant: 40),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            name.centerYAnchor.constraint(equalTo: icon.centerYAnchor, constant: -7),
            tagline.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            tagline.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            navStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            navStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -18),
            navStack.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 26),
        ])

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        contentScroll = scroll

        let footerLine = NSBox()
        footerLine.boxType = .separator
        footerLine.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footerLine)

        let footerNote = NSTextField(labelWithString: "v\(AppInfo.version) · 快捷键可在「快捷键设置…」里修改")
        footerNote.font = NSFont.systemFont(ofSize: 11)
        footerNote.textColor = .tertiaryLabelColor
        footerNote.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footerNote)

        let hotkeyButton = NSButton(title: "快捷键设置…", target: self, action: #selector(openHotkeysClicked))
        hotkeyButton.bezelStyle = .rounded
        hotkeyButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hotkeyButton)

        let done = NSButton(title: "知道了", target: self, action: #selector(closeClicked))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.controlSize = .large
        done.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(done)
        footerButton = done

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 30),
            scroll.bottomAnchor.constraint(equalTo: footerLine.topAnchor),
            footerLine.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            footerLine.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerLine.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -58),
            footerNote.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 28),
            footerNote.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            footerNote.trailingAnchor.constraint(lessThanOrEqualTo: hotkeyButton.leadingAnchor, constant: -12),
            hotkeyButton.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            hotkeyButton.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -10),
            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            done.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            done.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
        ])

        self.window = window
        return window
    }

    @objc private func navClicked(_ sender: NSButton) {
        guard let section = Section(rawValue: sender.tag) else { return }
        select(section)
    }

    @objc private func closeClicked() {
        window?.close()
    }

    @objc private func openHotkeysClicked() {
        onOpenHotkeys?()
    }

    private func select(_ section: Section) {
        selectedSection = section
        updateNavAppearance()
        renderContent()
    }

    private func updateNavAppearance() {
        for (section, button) in navButtons {
            let active = section == selectedSection
            button.layer?.backgroundColor = active
                ? NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
                : NSColor.clear.cgColor
            button.contentTintColor = active ? .controlAccentColor : .secondaryLabelColor
            button.font = NSFont.systemFont(ofSize: 13, weight: active ? .semibold : .medium)
        }
    }

    private func renderContent() {
        guard let scroll = contentScroll else { return }
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -28),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -26),
        ])

        let views: [NSView]
        switch selectedSection {
        case .quickStart:
            views = quickStartViews()
        case .capture:
            views = captureViews()
        case .pin:
            views = pinViews()
        case .translate:
            views = translateViews()
        case .recordNote:
            views = recordNoteViews()
        case .shortcuts:
            views = shortcutViews()
        }
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        document.layoutSubtreeIfNeeded()
        scroll.documentView?.scroll(.zero)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    // MARK: - Pages

    private func quickStartViews() -> [NSView] {
        let pin = hotkey(.pin)
        let capture = hotkey(.capture)
        let block = hotkey(.captureBlock)
        let full = hotkey(.captureScreen)
        var views: [NSView] = []
        if launchMode {
            views.append(launchBanner())
        }
        let title: String
        let subtitle: String
        if launchMode {
            title = firstLaunch ? "欢迎使用\(AppInfo.name)" : "\(AppInfo.name)怎么用"
            subtitle = "下面三步就能上手；需要时可以在左侧查看完整说明。"
        } else {
            title = "怎么用，三步就够"
            subtitle = "截图、标注、贴图。记住两个快捷键就能开始。"
        }
        views.append(header(title, subtitle: subtitle))
        views.append(stepCard(
            number: "1",
            title: "截图",
            detail: "按 \(capture) 截整窗或拖动框选，按 \(block) 按页面分栏和卡片区块截取，按 \(full) 截整屏。截完直接出现在原位，可以马上标注。",
            keycap: capture
        ))
        views.append(stepCard(
            number: "2",
            title: "标注",
            detail: "选矩形、椭圆、箭头、画笔或文字，直接在图上画。选中标注可拖动，拖手柄可缩放；文字再点一次就能改。",
            keycap: "R / O / A / P / T"
        ))
        views.append(stepCard(
            number: "3",
            title: "贴图",
            detail: "按 \(pin) 把最近一张贴到屏幕上；光标在输入框里时会直接粘贴进去。拖动移动，按 Esc 关闭。",
            keycap: pin
        ))
        views.append(tipCard("快捷键在哪改", "点菜单栏图标 →「快捷键设置…」，或点下方「快捷键设置…」按钮，可以修改全部全局快捷键。"))
        views.append(tipCard("小提示", "鼠标移到贴图上边缘会显示工具条；想开机自动启动，点菜单栏图标 →「开机自动启动」。"))
        return views
    }

    private func launchBanner() -> NSView {
        let box = HelpLaunchBannerView()
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true

        let title = NSTextField(labelWithString: "\(AppInfo.name)已启动")
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let detail = NSTextField(labelWithString: "菜单栏右上角的新图标就是它，点一下打开菜单")
        detail.font = NSFont.systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor

        row.addArrangedSubview(dot)
        row.addArrangedSubview(title)
        row.addArrangedSubview(detail)
        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -14),
        ])
        return box
    }

    private func captureViews() -> [NSView] {
        let capture = hotkey(.capture)
        let block = hotkey(.captureBlock)
        let full = hotkey(.captureScreen)
        var views: [NSView] = [
            header("截图与标注", subtitle: "截图后在原位直接编辑，确认后自动复制并成为最近一张。"),
        ]
        views.append(card(
            symbol: "camera.viewfinder",
            title: "怎么截",
            bullets: [
                "按 \(capture)：鼠标移到窗口上高亮，单击截整个窗口；按住拖动自由框选区域。",
                "按 \(block)：自动识别页面的顶部栏、分栏、卡片或浏览器标签/地址栏，悬停哪块截哪块；按住 ⌥ 单击仍可截整个窗口。",
                "按 \(full)：截取鼠标所在的整块屏幕。按 Esc 或右键取消。",
            ]
        ))
        views.append(card(
            symbol: "paintbrush",
            title: "标注工具",
            bullets: [
                "R 矩形 · O 椭圆 · A 箭头 · P 画笔 · T 文字 · F 填充开关 · V 放下工具。",
                "工具栏只显示红、黄、蓝三个常用色，点调色盘图标展开全部颜色和自定义颜色。",
                "点已有标注即可选中，拖动移动；矩形、椭圆、文字拖四角或四边手柄缩放，箭头拖两端改方向。",
                "选中文字再点一次可原地改字；选中文字时，滚轮或触控板捏合直接调字号。按 Delete 删除，⌘Z 撤销。",
            ]
        ))
        views.append(card(
            symbol: "arrow.up.left.and.arrow.down.right",
            title: "查看和调整",
            bullets: [
                "不选工具时，拖动图片空白处、工具栏空白处或截图旁空白处，可移动整个截图窗口。",
                "Control+滚轮或 ⌘+ / ⌘- 缩放截图，⌘0 恢复；整张图会一起放大，编辑窗口跟着扩展到屏幕大小，超过后可滚轮平移。",
                "⌘T 或点工具栏「识别文字」：在截图上框出文字，点一段就复制；拖选多段一起复制，表格会尽量按行列保留。",
                "点工具栏「翻译」：译文直接显示在原段落下方，空间不够会自动放到上方或侧方；只有确实放不下时才向上方和左右扩展最小空间，工具栏保持紧贴截图。先用「识别文字」框选部分文字时只翻译选中的文字。右键「翻译」按钮可切换语言，点击译文可复制；再次点击翻译按钮（或按 Esc）取消翻译，翻译进行中再次点击也会立即取消（需先在「AI 整理设置…」配置接口）。",
                "Enter 或 ✓：复制编辑后的图片并成为最近一张。⌘C 复制，⌘S 保存 PNG，Esc 放弃。",
            ]
        ))
        return views
    }

    private func pinViews() -> [NSView] {
        let pin = hotkey(.pin)
        let pass = hotkey(.passThrough)
        let down = hotkey(.opacityDown)
        let up = hotkey(.opacityUp)
        let hide = hotkey(.toggleHidden)
        var views: [NSView] = [
            header("贴图对照", subtitle: "把图片浮在最前面，和下面的窗口对照。"),
        ]
        views.append(card(
            symbol: "photo.on.rectangle.angled",
            title: "贴上与移动",
            bullets: [
                "按 \(pin) 贴上最近一张图。光标在输入框里时，图片会直接粘贴进输入框。",
                "拖动图片移动；点一下贴图后，方向键微调 1 像素，按住 Shift 为 10 像素。",
                "按 Esc 关闭这张贴图。",
            ]
        ))
        views.append(card(
            symbol: "slider.horizontal.3",
            title: "缩放、透明和穿透",
            bullets: [
                "Control+滚轮或触控板双指捏合缩放图片。",
                "\(down) / \(up) 调节透明度，方便看清下面的窗口。",
                "\(pass) 开启鼠标穿透：鼠标点到下面的窗口，图片仍留在上面；要移动图片先关闭穿透。",
                "\(hide) 暂时隐藏或显示全部贴图。",
            ]
        ))
        views.append(card(
            symbol: "text.viewfinder",
            title: "识别图中文字",
            bullets: [
                "鼠标移到贴图上边缘，点工具条里的「文字」，或右键选择「识别文字」。",
                "点一行复制一行，拖选复制多行，也可以复制全部。",
            ]
        ))
        return views
    }

    private func translateViews() -> [NSView] {
        let translate = hotkey(.translatePanel)
        var views: [NSView] = [
            header("翻译面板", subtitle: "快捷键或右键截图工具栏的翻译按钮，打开独立的翻译窗口。"),
        ]
        views.append(card(
            symbol: "translate",
            title: "打开和翻译",
            bullets: [
                "按 \(translate) 打开或隐藏翻译面板；右键截图工具栏的「翻译」按钮可以选择翻译语言，菜单里也有「打开翻译面板…」；也可以从菜单栏图标菜单打开。",
                "左边输入或粘贴原文，右边显示译文；点「翻译」或按 ⌘↩ 开始，翻译中再点一次「取消」可以停止。",
                "点「复制译文」复制结果；支持打开 .txt / .md / .html 文件，也可以把译文保存成文件。",
            ]
        ))
        views.append(card(
            symbol: "globe",
            title: "语言和格式",
            bullets: [
                "源语言可以选「自动检测」，也可以手动选择或直接输入语言名；目标语言覆盖常见世界语言，也支持输入自定义语言名；点 ⇄ 交换源语言和目标语言。",
                "格式可选自动检测、纯文本、Markdown 或 HTML。长文档会自动分段翻译并显示进度，保留标题、列表、编号、表格、代码块、HTML 标签和空行等格式。",
                "截图翻译使用右键菜单或翻译面板里选中的目标语言，两处会互相同步。AI 接口在菜单「AI 整理设置…」里配置。",
            ]
        ))
        return views
    }

    private func recordNoteViews() -> [NSView] {
        let record = hotkey(.record)
        let note = hotkey(.quickNote)
        let collect = hotkey(.collectToNote)
        var views: [NSView] = [
            header("录屏与速记", subtitle: "录制画面，或者随手把想法记进画板。"),
        ]
        views.append(card(
            symbol: "record.circle",
            title: "录制屏幕",
            bullets: [
                "按 \(record) 选择整块屏幕、某个窗口或框选区域；选窗口时单击高亮窗口即可开始。",
                "按 Esc、再按一次 \(record)，或点菜单栏上的「停止」结束。",
                "只录画面，不含麦克风；视频保存在「影片/\(AppInfo.name)」。",
            ]
        ))
        views.append(card(
            symbol: "square.and.pencil",
            title: "速记画板",
            bullets: [
                "按 \(note) 打开速记：点空白处写字，⌘V 贴图片或文字，内容可以随意拖动、置顶和调透明度。",
                "在别的应用里选中内容后按 \(collect)，直接记进当前画板。",
                "工具栏星形按钮可以 AI 整理；接口在菜单「AI 整理设置…」里配置。",
            ]
        ))
        return views
    }

    private func shortcutViews() -> [NSView] {
        var views: [NSView] = [
            header("快捷键", subtitle: "可以在这里看一眼，也可以去菜单「快捷键设置…」改成自己顺手的组合。"),
        ]
        let rows = HotkeyCenter.Action.allCases.map { action in
            (action.title, hotkey(action))
        }
        views.append(shortcutCard(rows))
        views.append(tipCard("截图标注时", "V 放下工具，Enter 确认，Esc 放弃，⌘Z 撤销，⌘C 复制，⌘S 保存；R 矩形、O 椭圆、A 箭头、P 画笔、T 文字、F 填充开关。"))
        return views
    }

    // MARK: - View builders

    private func hotkey(_ action: HotkeyCenter.Action) -> String {
        let symbol = HotkeyCenter.shared.symbol(for: action)
        return symbol == "未设置" ? "未设置" : symbol
    }

    private func header(_ title: String, subtitle: String) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 23, weight: .bold)
        let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
        subtitleLabel.font = NSFont.systemFont(ofSize: 13)
        subtitleLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        return stack
    }

    private func card(symbol: String, title: String, bullets: [String]) -> NSView {
        let box = HelpCardView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSStackView()
        heading.orientation = .horizontal
        heading.alignment = .centerY
        heading.spacing = 8
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .controlAccentColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        heading.addArrangedSubview(icon)
        heading.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(heading)

        for bullet in bullets {
            let label = NSTextField(wrappingLabelWithString: "")
            label.attributedStringValue = bulletText(bullet)
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            stack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14),
        ])
        return box
    }

    private func stepCard(number: String, title: String, detail: String, keycap: String) -> NSView {
        let box = HelpCardView()
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false

        let badge = NSTextField(labelWithString: number)
        badge.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .bold)
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        badge.layer?.cornerRadius = 16
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.widthAnchor.constraint(equalToConstant: 32).isActive = true
        badge.heightAnchor.constraint(equalToConstant: 32).isActive = true

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        let detailLabel = NSTextField(wrappingLabelWithString: "")
        detailLabel.attributedStringValue = bulletText(detail, bullet: false)
        detailLabel.maximumNumberOfLines = 0
        detailLabel.lineBreakMode = .byWordWrapping
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(detailLabel)

        let key = KeycapView(keycap)
        row.addArrangedSubview(badge)
        row.addArrangedSubview(textStack)
        row.addArrangedSubview(key)
        key.setContentHuggingPriority(.required, for: .horizontal)
        key.setContentCompressionResistancePriority(.required, for: .horizontal)

        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 430),
        ])
        return box
    }

    private func tipCard(_ title: String, _ text: String) -> NSView {
        let box = HelpTipView()
        let label = NSTextField(wrappingLabelWithString: "")
        let full = NSMutableAttributedString(
            string: "\(title)：",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        full.append(NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        ))
        label.attributedStringValue = full
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
        ])
        return box
    }

    private func shortcutCard(_ rows: [(String, String)]) -> NSView {
        let box = HelpCardView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (title, key) in rows {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let label = NSTextField(labelWithString: title)
            label.font = NSFont.systemFont(ofSize: 13)
            label.translatesAutoresizingMaskIntoConstraints = false
            let keycap = KeycapView(key)
            keycap.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(label)
            row.addSubview(keycap)
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 26),
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                keycap.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                keycap.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: keycap.leadingAnchor, constant: -12),
            ])
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14),
        ])
        return box
    }

    private func bulletText(_ text: String, bullet: Bool = true) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.paragraphSpacing = 2
        paragraph.headIndent = bullet ? 13 : 0
        paragraph.firstLineHeadIndent = 0
        let result = NSMutableAttributedString()
        if bullet {
            result.append(NSAttributedString(
                string: "• ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13),
                    .foregroundColor: NSColor.tertiaryLabelColor,
                    .paragraphStyle: paragraph,
                ]
            ))
        }
        result.append(NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        ))
        return result
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class HelpCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 12
    }
}

private final class HelpLaunchBannerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.12).cgColor
        layer?.borderColor = NSColor.systemGreen.withAlphaComponent(0.25).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 10
    }
}

private final class HelpTipView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        layer?.cornerRadius = 10
    }
}

private final class KeycapView: NSView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .controlAccentColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        layer?.cornerRadius = 6
    }
}
