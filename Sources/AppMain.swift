import AppKit
import UniformTypeIdentifiers

@main
enum AppEntry {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            DispatchQueue.main.async {
                let status = runSelfTest()
                exit(status)
            }
            app.run()
        }

        MainActor.assumeIsolated {
            let delegate = AppDelegate()
            let app = NSApplication.shared
            app.delegate = delegate
            _ = Unmanaged.passRetained(delegate)
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var hotkeySettings: HotkeySettingsController?
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--self-test") {
            let status = runSelfTest()
            exit(status)
        }

        NSApp.setActivationPolicy(.accessory)
        NSWindow.allowsAutomaticWindowTabbing = false
        installMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "贴图工具")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "贴图工具"
        }
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu()

        CaptureHub.shared.onHistoryChange = { [weak self] in
            self?.refreshTooltip()
        }
        HotkeyCenter.shared.onFire = { id in
            guard let action = HotkeyCenter.Action(rawValue: id) else { return }
            switch action {
            case .pin:
                if FocusContext.focusedElementIsTextInput() {
                    CaptureHub.shared.pasteLatestIntoFocusedField()
                } else {
                    CaptureHub.shared.pinLatest()
                }
            case .capture:
                CaptureHub.shared.captureRegion()
            case .captureScreen:
                CaptureHub.shared.captureFullScreen()
            case .record:
                ScreenRecorder.shared.toggle()
            case .passThrough:
                PinManager.shared.togglePassThrough()
            case .opacityDown:
                PinManager.shared.adjustOpacity(by: -0.1)
            case .opacityUp:
                PinManager.shared.adjustOpacity(by: 0.1)
            case .toggleHidden:
                PinManager.shared.toggleHidden()
            case .quickNote:
                NoteCenter.shared.toggleWindow()
            case .collectToNote:
                NoteCenter.shared.collectSelection()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .pinHotkeysChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTooltip() }
        }

        CaptureHub.shared.start()
        HotkeyCenter.shared.register()
        ScreenRecorder.shared.onRecordingChange = { [weak self] recording in
            self?.showRecordingStop(recording)
        }
        refreshTooltip()
        pinFiles(from: CommandLine.arguments)

        if !CommandLine.arguments.contains("--no-welcome"),
           !UserDefaults.standard.bool(forKey: "didShowWelcome") {
            UserDefaults.standard.set(true, forKey: "didShowWelcome")
            showHelp(firstLaunch: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NoteCenter.shared.saveNow()
        HotkeyCenter.shared.unregister()
        if ScreenRecorder.shared.isRecording {
            ScreenRecorder.shared.stop()
        }
        CaptureHub.shared.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            CaptureHub.shared.importFile(url, pin: true)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    /// 主菜单只在速记、设置这类窗口在前面时显示。贴图自己处理 ⌘W、⌘C，不受这里影响。
    private func installMainMenu() {
        let main = NSMenu()
        let appMenu = NSMenu()
        let settings = NSMenuItem(title: "AI 整理设置…", action: #selector(showAISettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "退出贴图工具", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        addSubmenu(appMenu, title: "贴图工具", to: main)

        let file = NSMenu(title: "文件")
        file.addItem(entry("新建画板", #selector(NoteWindow.noteNewBoard(_:)), "n"))
        file.addItem(entry("重命名画板…", #selector(NoteWindow.noteRenameBoard(_:))))
        file.addItem(entry("导出为 Markdown…", #selector(NoteWindow.noteExportMarkdown(_:)), "e", [.command, .shift]))
        file.addItem(entry("在 Finder 中显示", #selector(NoteWindow.noteRevealInFinder(_:))))
        file.addItem(.separator())
        file.addItem(entry("关闭速记窗口", #selector(NoteWindow.noteCloseWindow(_:)), "w"))
        addSubmenu(file, title: "文件", to: main)

        let edit = NSMenu(title: "编辑")
        edit.addItem(entry("撤销", Selector(("undo:")), "z"))
        edit.addItem(entry("重做", Selector(("redo:")), "z", [.command, .shift]))
        edit.addItem(.separator())
        edit.addItem(entry("剪切", #selector(NSText.cut(_:)), "x"))
        edit.addItem(entry("拷贝", #selector(NSText.copy(_:)), "c"))
        edit.addItem(entry("粘贴", #selector(NSText.paste(_:)), "v"))
        edit.addItem(entry("粘贴并匹配样式", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]))
        edit.addItem(entry("删除", #selector(NSText.delete(_:))))
        edit.addItem(entry("全选", #selector(NSResponder.selectAll(_:)), "a"))
        addSubmenu(edit, title: "编辑", to: main)

        let format = NSMenu(title: "格式")
        format.addItem(entry("标题", #selector(NoteTextView.noteHeading1(_:)), "t", [.command, .shift]))
        format.addItem(entry("小标题", #selector(NoteTextView.noteHeading2(_:)), "h", [.command, .shift]))
        format.addItem(entry("副标题", #selector(NoteTextView.noteHeading3(_:)), "j", [.command, .shift]))
        format.addItem(entry("正文", #selector(NoteTextView.noteBody(_:)), "b", [.command, .shift]))
        format.addItem(.separator())
        format.addItem(entry("项目符号列表", #selector(NoteTextView.noteBulletList(_:)), "7", [.command, .shift]))
        format.addItem(entry("编号列表", #selector(NoteTextView.noteNumberedList(_:)), "9", [.command, .shift]))
        format.addItem(entry("待办清单", #selector(NoteTextView.noteTodoList(_:)), "l", [.command, .shift]))
        format.addItem(entry("引用", #selector(NoteTextView.noteQuote(_:)), "'", [.command]))
        format.addItem(.separator())
        format.addItem(entry("粗体", #selector(NoteTextView.noteBold(_:)), "b"))
        format.addItem(entry("斜体", #selector(NoteTextView.noteItalic(_:)), "i"))
        format.addItem(entry("下划线", #selector(NoteTextView.noteUnderline(_:)), "u"))
        format.addItem(entry("删除线", #selector(NoteTextView.noteStrikethrough(_:)), "x", [.command, .shift]))
        format.addItem(entry("高亮", #selector(NoteTextView.noteHighlight(_:)), "y", [.command, .shift]))
        format.addItem(entry("行内代码", #selector(NoteTextView.noteInlineCode(_:)), "m", [.command, .shift]))
        format.addItem(.separator())
        format.addItem(entry("清除格式", #selector(NoteTextView.noteClearFormatting(_:))))
        addSubmenu(format, title: "格式", to: main)

        let view = NSMenu(title: "显示")
        view.addItem(entry("置顶速记窗口", #selector(NoteWindow.noteToggleOnTop(_:)), "t", [.command, .control]))
        let opacity = NSMenu(title: "透明度")
        for value in [100, 90, 80, 70, 60, 50] {
            let item = entry("\(value)%", #selector(NoteWindow.noteSetOpacity(_:)))
            item.tag = value
            opacity.addItem(item)
        }
        let opacityItem = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        opacityItem.submenu = opacity
        view.addItem(opacityItem)
        view.addItem(.separator())
        view.addItem(entry("放大", #selector(NoteWindow.noteZoomIn(_:)), "="))
        view.addItem(entry("缩小", #selector(NoteWindow.noteZoomOut(_:)), "-"))
        view.addItem(entry("实际大小", #selector(NoteWindow.noteActualSize(_:)), "0"))
        view.addItem(entry("显示全部内容", #selector(NoteWindow.noteZoomToFit(_:)), "0", [.command, .shift]))
        addSubmenu(view, title: "显示", to: main)

        let note = NSMenu(title: "速记")
        note.addItem(entry("写字", #selector(NoteWindow.noteAddText(_:)), "\r", [.command]))
        note.addItem(entry("插入图片…", #selector(NoteWindow.noteInsertImage(_:)), "i", [.command, .shift]))
        note.addItem(entry("截图放进速记", #selector(NoteWindow.noteCapture(_:)), "s", [.command, .shift]))
        note.addItem(.separator())
        note.addItem(entry("AI 整理…", #selector(NoteWindow.noteOrganize(_:)), "e"))
        addSubmenu(note, title: "速记", to: main)

        NSApp.mainMenu = main
    }

    private func addSubmenu(_ submenu: NSMenu, title: String, to main: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        submenu.title = title
        item.submenu = submenu
        main.addItem(item)
    }

    private func entry(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        return item
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        add(labeled("贴上最近的图片", .pin), action: #selector(pinLatest))
        add(labeled("截图", .capture), action: #selector(capture))
        add(labeled("截取整个屏幕", .captureScreen), action: #selector(captureScreen))
        let recordTitle = ScreenRecorder.shared.isRecording ? "停止录制屏幕" : "开始录制…"
        add(labeled(recordTitle, .record), action: #selector(toggleRecording))
        add("从文件贴上…", action: #selector(openFiles))

        let recent = NSMenu()
        if CaptureHub.shared.history.isEmpty {
            let empty = NSMenuItem(title: "还没有截图或复制的图片", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recent.addItem(empty)
        } else {
            for item in CaptureHub.shared.history {
                let title = "\(short(item.title))  \(timeFormatter.string(from: item.date))"
                let entry = NSMenuItem(title: title, action: #selector(pinHistory(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = item.fingerprint
                entry.image = item.thumbnail
                recent.addItem(entry)
            }
            recent.addItem(.separator())
            let clear = NSMenuItem(title: "清空列表", action: #selector(clearHistory), keyEquivalent: "")
            clear.target = self
            recent.addItem(clear)
        }
        let recentItem = NSMenuItem(title: "最近的图片", action: nil, keyEquivalent: "")
        recentItem.submenu = recent
        menu.addItem(recentItem)

        menu.addItem(.separator())
        add(labeled(NoteCenter.shared.isWindowVisible ? "隐藏速记" : "打开速记", .quickNote), action: #selector(toggleNote))
        add(labeled("复制选中内容记到速记", .collectToNote), action: #selector(collectToNote))
        let collect = add("复制即记：别的应用里复制的内容都记到速记", action: #selector(toggleAutoCollect))
        collect.state = NoteCenter.shared.autoCollect ? .on : .off
        add("AI 整理设置…", action: #selector(showAISettings))

        menu.addItem(.separator())
        let clipboard = add("剪贴板一有新图片就自动贴上", action: #selector(toggleAutoClipboard))
        clipboard.state = CaptureHub.shared.autoPinClipboard ? .on : .off
        let shots = add("系统新截图自动贴上", action: #selector(toggleAutoShots))
        shots.state = CaptureHub.shared.autoPinScreenshots ? .on : .off

        menu.addItem(.separator())
        let hideName = PinManager.shared.allHidden ? "显示所有贴图" : "暂时隐藏所有贴图"
        let hideTitle = labeled(hideName, .toggleHidden)
        let hide = add(hideTitle, action: #selector(toggleHidden))
        hide.isEnabled = !PinManager.shared.pins.isEmpty
        let close = add("关闭所有贴图", action: #selector(closeAll))
        close.isEnabled = !PinManager.shared.pins.isEmpty
        menu.addItem(.separator())
        if HotkeyCenter.shared.failed {
            let warning = NSMenuItem(title: "有快捷键没能注册，请改用这里的菜单", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
        }
        add("快捷键设置…", action: #selector(showHotkeySettings))
        add("辅助功能权限…", action: #selector(openAccessibilitySettings))
        add("怎么使用", action: #selector(showHelpFromMenu))
        menu.addItem(.separator())
        add("退出贴图工具", action: #selector(quit))
    }

    @discardableResult
    private func add(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func labeled(_ name: String, _ action: HotkeyCenter.Action) -> String {
        let symbol = HotkeyCenter.shared.symbol(for: action)
        if symbol == "未设置" { return name }
        return "\(name)\t\(symbol)"
    }

    private func refreshTooltip() {
        if ScreenRecorder.shared.isRecording { return }
        let symbol = HotkeyCenter.shared.symbol(for: .pin)
        let key = symbol == "未设置" ? "" : "  \(symbol)"
        if let title = CaptureHub.shared.history.first?.title {
            statusItem.button?.toolTip = "贴图工具\(key) 贴上「\(short(title))」"
        } else {
            statusItem.button?.toolTip = "贴图工具\(key) 贴上最近的截图"
        }
    }

    /// 录制中的停止按钮放在菜单栏里，避免挡住屏幕上的内容。左键停止，右键仍打开菜单。
    private func showRecordingStop(_ recording: Bool) {
        guard let button = statusItem.button else { return }
        if recording {
            statusItem.menu = nil
            statusItem.length = NSStatusItem.variableLength
            let image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "停止录制")
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            button.title = "停止"
            button.contentTintColor = .systemRed
            button.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            button.toolTip = "停止录制。右键可以打开菜单。"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        } else {
            button.sendAction(on: [.leftMouseUp])
            button.action = nil
            button.target = nil
            button.title = ""
            button.contentTintColor = nil
            button.imagePosition = .imageOnly
            button.font = nil
            statusItem.length = NSStatusItem.squareLength
            let image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "贴图工具")
            image?.isTemplate = true
            button.image = image
            statusItem.menu = menu
            refreshTooltip()
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let rightClick = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if rightClick {
            rebuildMenu()
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            if ScreenRecorder.shared.isRecording {
                statusItem.menu = nil
            }
            return
        }
        ScreenRecorder.shared.stop()
    }

    private func short(_ title: String) -> String {
        if title.count <= 28 { return title }
        return String(title.prefix(28)) + "…"
    }

    private func pinFiles(from arguments: [String]) {
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--pin-file", index + 1 < arguments.count {
                CaptureHub.shared.importFile(URL(fileURLWithPath: arguments[index + 1]), pin: true)
                index += 2
                continue
            }
            index += 1
        }
    }

    @objc private func pinLatest() { CaptureHub.shared.pinLatest() }
    @objc private func capture() { CaptureHub.shared.captureRegion() }
    @objc private func captureScreen() { CaptureHub.shared.captureFullScreen() }
    @objc private func toggleRecording() { ScreenRecorder.shared.toggle() }
    @objc private func toggleHidden() { PinManager.shared.toggleHidden() }
    @objc private func closeAll() { PinManager.shared.closeAll() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func toggleNote() { NoteCenter.shared.toggleWindow() }
    @objc private func collectToNote() { NoteCenter.shared.collectSelection() }
    @objc private func toggleAutoCollect() { NoteCenter.shared.autoCollect.toggle() }
    @objc private func showAISettings() { NoteCenter.shared.showAISettings() }

    @objc private func toggleAutoClipboard() {
        CaptureHub.shared.autoPinClipboard.toggle()
    }

    @objc private func toggleAutoShots() {
        CaptureHub.shared.autoPinScreenshots.toggle()
    }

    @objc private func pinHistory(_ sender: NSMenuItem) {
        guard let fingerprint = sender.representedObject as? String,
              let item = CaptureHub.shared.history.first(where: { $0.fingerprint == fingerprint }) else { return }
        PinManager.shared.pin(item, automatic: false)
    }

    @objc private func clearHistory() {
        // 仅从菜单隐藏：下一张新图会重新积累。正在贴着的图片不受影响。
        CaptureHub.shared.clearHistoryKeepingPins()
        refreshTooltip()
    }

    @objc private func openFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "贴上"
        panel.message = "选择要贴到窗口上的图片"
        activateApp()
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            CaptureHub.shared.importFile(url, pin: true)
        }
    }

    @objc private func showHotkeySettings() {
        if hotkeySettings == nil {
            hotkeySettings = HotkeySettingsController()
        }
        hotkeySettings?.show()
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func showHelpFromMenu() {
        showHelp(firstLaunch: false)
    }

    private func showHelp(firstLaunch: Bool) {
        activateApp()
        let alert = NSAlert()
        alert.messageText = firstLaunch ? "贴图工具已在菜单栏" : "贴图工具怎么用"
        let pin = HotkeyCenter.shared.symbol(for: .pin)
        let capture = HotkeyCenter.shared.symbol(for: .capture)
        let full = HotkeyCenter.shared.symbol(for: .captureScreen)
        let record = HotkeyCenter.shared.symbol(for: .record)
        let pass = HotkeyCenter.shared.symbol(for: .passThrough)
        let down = HotkeyCenter.shared.symbol(for: .opacityDown)
        let up = HotkeyCenter.shared.symbol(for: .opacityUp)
        let hide = HotkeyCenter.shared.symbol(for: .toggleHidden)
        let note = HotkeyCenter.shared.symbol(for: .quickNote)
        let collect = HotkeyCenter.shared.symbol(for: .collectToNote)
        func key(_ symbol: String, _ fallback: String) -> String {
            symbol == "未设置" ? fallback : symbol
        }
        alert.informativeText = """
        菜单栏右上角的图钉就是它。截图之后，可以把图片浮在任何窗口上对照。

        1. 用任意方式截图。复制到剪贴板的、以及系统截图文件夹里的新图，都会被记住。也可以按 \(key(capture, "菜单里的截图"))：鼠标移到哪个窗口就高亮哪个，单击直接截这个窗口；浏览器窗口会拆成标签栏、地址栏、书签栏、信息栏和网页内容，悬停哪块截哪块，按住 ⌥ 单击截整个窗口（在「辅助功能」里允许贴图工具后可用）；按住拖动则框选一块区域；按 Esc 或右键取消。按 \(key(full, "截取整个屏幕")) 会截下鼠标所在的整块屏幕。自己截的图不会直接贴上，编辑浮层会出现在刚截取的窗口或框选区域原位，截图四周有一条很窄的彩色渐变分界线方便区分，底下跟一条小工具栏：先点工具，再在图上框选、画椭圆和箭头、涂画或写入文字，选好颜色和粗细，矩形和椭圆可以通过粗细滑块右侧的方形按钮或按 F 切换浅色填充与无填充，可以撤销。直接点已经画好的框线、箭头、画笔线或文字就能选中并拖动位置；选中文字后再次单击可以原地编辑内容，回车保存、Esc 取消（按住拖动仍是移动文字）；选中文字后拖四角/四边手柄，或者直接滚动滚轮、触控板捏合可以调整字号（不选中文字时滚轮平移、捏合缩放截图）；选中矩形或椭圆后四角和四边中点会出现拖动手柄，按住手柄可以调整大小，选中箭头后两端也有控制点可以调起点和终点；按 Delete 删除选中的标注。如果当前正拿着绘图工具，点已有标注也会先选中它，点空白处才继续画，再点一次当前工具或按 V 可以放下工具。不选绘图工具时，拖动图片空白处、工具栏空白处或截图旁空白处可以移动整个截图窗口。编辑时可以用触控板两指捏合、按住 Control 滚动滚轮，或者按 ⌘+ / ⌘- 放大缩小，⌘0 恢复原始大小，放大后可以滚动平移。编辑完点右下角的 ✓ 确认，编辑后的图片会复制到剪贴板并成为最近一张，之后按 \(key(pin, "贴上最近的图片")) 贴上的或直接粘贴的都是编辑后的图片；也可以直接复制、贴上或保存，按 Esc 放弃。
        按 \(key(record, "开始录制")) 可以选录整块屏幕、某个窗口或框选一块区域，按 Esc、再按一次快捷键，或点菜单栏上的「停止」结束。选窗口时像系统自带截图一样，鼠标移到哪个窗口就高亮哪个，单击即可开始录制。录制时打开的速记画板会一起录进视频。视频在「影片/贴图工具」，不含麦克风。
        2. 按 \(key(pin, "贴上最近的图片")) 把最近一张图贴到屏幕上。如果光标在输入框里，图片会贴进这个输入框；否则贴到鼠标所在的窗口上，一直浮在上面。
        3. 拖动移动。鼠标按住 Control 再滚动滚轮来缩放，触控板用两指捏合。点一下图片后，方向键按 1 个屏幕像素微调，按住 Shift 是 10 像素。再按 Esc 关闭这张贴图。
        4. 拉低透明度，或按 \(key(down, "降低")) / \(key(up, "提高"))，就能同时看见图和下面的窗口。
        5. 按 \(key(pass, "穿透")) 开启穿透：鼠标会点到下面的窗口，图片仍留在上面。要移动图片，拖「拖动移动」。
        6. 点「文字」识别图中的字。点一行就复制，拖选可以复制多行；右侧文字也可以随便选中再复制。
        7. 按 \(key(note, "菜单里的打开速记")) 打开速记：点空白处就能写字，⌘V 贴图片或文字，内容可以随意摆放，可以置顶。在别的应用里选中内容后按 \(key(collect, "菜单里的记到速记")) 直接记进来。填好接口后，点「AI 整理」把画板整理成笔记。

        鼠标移到贴图上边缘会唤出工具条。\(key(hide, "菜单里的隐藏")) 可以暂时隐藏全部贴图。
        快捷键都可以在菜单「快捷键设置」里修改。
        如果某个截图软件既不复制、也不存进系统截图文件夹，用「从文件贴上」，或把图片拖到贴图上。
        """
        alert.addButton(withTitle: firstLaunch ? "开始使用" : "知道了")
        alert.runModal()
    }
}

private func runSelfTest() -> Int32 {
    let image = NSImage(size: NSSize(width: 860, height: 280), flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 56, weight: .bold),
            .foregroundColor: NSColor.black,
        ]
        ("对比 Hello 123" as NSString).draw(at: NSPoint(x: 40, y: 150), withAttributes: attributes)
        ("第二行 OCR" as NSString).draw(at: NSPoint(x: 40, y: 48), withAttributes: attributes)
        return true
    }
    let red = NSImage(size: NSSize(width: 80, height: 80), flipped: false) { rect in
        NSColor.systemRed.setFill()
        rect.fill()
        return true
    }

    let first = ImageDecoding.fingerprint(of: image)
    let second = ImageDecoding.fingerprint(of: image)
    let other = ImageDecoding.fingerprint(of: red)
    guard first == second, first != other else {
        fputs("fingerprint failed\n", stderr)
        return 1
    }
    guard let cgImage = ImageDecoding.cgImage(from: image) else {
        fputs("cgImage failed\n", stderr)
        return 1
    }
    let lines = OCRService.recognize(cgImage: cgImage)
    let text = lines.map(\.text).joined(separator: "\n")
    print(text)
    fflush(stdout)
    guard text.contains("Hello"), text.contains("123") else {
        fputs("ocr failed\n", stderr)
        return 1
    }
    let blank = NSImage(size: NSSize(width: 100, height: 100), flipped: false) { rect in
        NSColor.white.setFill()
        rect.fill()
        return true
    }
    guard let blankCG = ImageDecoding.cgImage(from: blank) else {
        fputs("editor base image failed\n", stderr)
        return 1
    }
    let testWidth = blankCG.width
    let testHeight = blankCG.height
    guard let marked = ScreenshotMarkup.flatten(cgImage: blankCG, annotations: [
              .init(kind: .rectangle, color: .systemRed, lineWidth: 10, start: .zero, end: CGPoint(x: testWidth, y: testHeight)),
              .init(kind: .text, color: .black, lineWidth: 4, start: CGPoint(x: 20, y: 30), end: CGPoint(x: 20, y: 30), text: "编辑测试", fontSize: 24),
          ]),
          marked.width == testWidth, marked.height == testHeight else {
        fputs("editor flatten failed\n", stderr)
        return 1
    }
    let sampled = NSBitmapImageRep(cgImage: marked)
    if let center = sampled.colorAt(x: testWidth / 2, y: testHeight / 2)?.usingColorSpace(.sRGB),
       center.blueComponent > 0.95 {
        fputs("editor annotation not drawn\n", stderr)
        return 1
    }

    let failures = MainActor.assumeIsolated { NoteSelfTest.run() }
    for failure in failures {
        fputs("note self-test failed: \(failure)\n", stderr)
    }
    return failures.isEmpty ? 0 : 1
}
