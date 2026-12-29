import AppKit
import ServiceManagement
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
            SingleInstanceGuard.acquireOrExit(isRelaunch: CommandLine.arguments.contains("--relaunch"))
            let delegate = AppDelegate()
            let app = NSApplication.shared
            app.delegate = delegate
            _ = Unmanaged.passRetained(delegate)
            app.run()
        }
    }
}

private enum SingleInstanceGuard {
    private static var lockFD: Int32 = -1

    static func acquireOrExit(isRelaunch: Bool) {
        let deadline = Date().addingTimeInterval(isRelaunch ? 3.0 : 0)
        while true {
            if otherRunningInstances().isEmpty, tryLock() {
                return
            }
            if Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            if !isRelaunch, let existing = otherRunningInstances().first {
                if #available(macOS 14.0, *) {
                    existing.activate()
                } else {
                    existing.activate(options: [.activateIgnoringOtherApps])
                }
            }
            exit(0)
        }
    }

    private static func otherRunningInstances() -> [NSRunningApplication] {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return [] }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter {
            $0.processIdentifier != currentPID && !$0.isTerminated
        }
    }

    private static func tryLock() -> Bool {
        if lockFD >= 0 { return true }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = support.appendingPathComponent(AppInfo.name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockURL = dir.appendingPathComponent("instance.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            lockFD = fd
            return true
        }
        close(fd)
        return false
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var updateBadgeView: NSView?
    private let menu = NSMenu()
    private var hotkeySettings: HotkeySettingsController?
    private let helpController = HelpWindowController()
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

        AppInfo.migrateLegacyDataIfNeeded()
        NSApp.setActivationPolicy(.accessory)
        NSWindow.allowsAutomaticWindowTabbing = false
        installMainMenu()
        helpController.onOpenHotkeys = { [weak self] in
            self?.showHotkeySettings()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: AppInfo.name)
            image?.isTemplate = true
            button.image = image
            button.toolTip = AppInfo.name
        }
        setupUpdateBadge()
        UpdateChecker.shared.onAvailabilityChange = { [weak self] update in
            self?.refreshUpdateBadge(update)
        }
        refreshUpdateBadge(UpdateChecker.shared.availableUpdate)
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
            case .captureBlock:
                CaptureHub.shared.captureRegion(includeSubRegions: true)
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
            case .translatePanel:
                TranslationPanelController.shared.toggle()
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
            showHelp(firstLaunch: true, launch: true)
        }
        if !CommandLine.arguments.contains("--no-update-check") {
            UpdateChecker.shared.startPeriodicChecks()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                UpdateChecker.shared.checkOnLaunch()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NoteCenter.shared.saveNow()
        HotkeyCenter.shared.unregister()
        if ScreenRecorder.shared.isRecording {
            ScreenRecorder.shared.stop()
        }
        CaptureHub.shared.stop()
        UpdateChecker.shared.stopPeriodicChecks()
    }

    private func setupUpdateBadge() {
        guard let button = statusItem.button else { return }
        let badge = UpdateBadgeDotView()
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.systemRed.cgColor
        badge.layer?.cornerRadius = 4
        badge.layer?.borderWidth = 1
        badge.layer?.borderColor = NSColor.windowBackgroundColor.cgColor
        badge.isHidden = true
        button.addSubview(badge)
        updateBadgeView = badge
    }

    private func refreshUpdateBadge(_ update: AppUpdate?) {
        guard let button = statusItem.button else { return }
        button.layoutSubtreeIfNeeded()
        if let update {
            let dot: CGFloat = 8
            let rawSize = button.bounds.size
            let size = rawSize.width > 1 && rawSize.height > 1 ? rawSize : NSSize(width: 24, height: 22)
            let y = button.isFlipped ? 2 : max(2, size.height - dot - 2)
            updateBadgeView?.frame = NSRect(x: max(0, size.width - dot - 2), y: y, width: dot, height: dot)
            updateBadgeView?.isHidden = false
            button.toolTip = "\(AppInfo.name) · 发现新版本 v\(update.version)"
        } else {
            updateBadgeView?.isHidden = true
            button.toolTip = AppInfo.name
        }
        button.needsDisplay = true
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
        let updates = NSMenuItem(title: "检查更新…", action: #selector(checkUpdates), keyEquivalent: "")
        updates.target = self
        appMenu.addItem(updates)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "退出\(AppInfo.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        addSubmenu(appMenu, title: AppInfo.name, to: main)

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
        add(labeled("截图", .capture), action: #selector(capture))
        add(labeled("区块截图", .captureBlock), action: #selector(captureBlock))
        add(labeled("截取整个屏幕", .captureScreen), action: #selector(captureScreen))
        add(labeled("贴上最近的图片", .pin), action: #selector(pinLatest))
        let recordTitle = ScreenRecorder.shared.isRecording ? "停止录制屏幕" : "开始录制…"
        add(labeled(recordTitle, .record), action: #selector(toggleRecording))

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
            recent.addItem(makeItem("清空列表", action: #selector(clearHistory)))
        }
        recent.addItem(.separator())
        recent.addItem(makeItem("从文件贴上…", action: #selector(openFiles)))
        let recentItem = NSMenuItem(title: "最近的图片", action: nil, keyEquivalent: "")
        recentItem.submenu = recent
        menu.addItem(recentItem)

        menu.addItem(.separator())
        add(labeled("翻译面板", .translatePanel), action: #selector(toggleTranslationPanel))
        add(labeled(NoteCenter.shared.isWindowVisible ? "隐藏速记" : "打开速记", .quickNote), action: #selector(toggleNote))

        if !PinManager.shared.pins.isEmpty {
            menu.addItem(.separator())
            let hideName = PinManager.shared.allHidden ? "显示所有贴图" : "暂时隐藏所有贴图"
            add(labeled(hideName, .toggleHidden), action: #selector(toggleHidden))
            add("关闭所有贴图", action: #selector(closeAll))
        }

        menu.addItem(.separator())
        if HotkeyCenter.shared.failed {
            let warning = NSMenuItem(title: "有快捷键未注册，请到设置中修改", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
        }
        if let update = UpdateChecker.shared.availableUpdate {
            add("发现新版本 v\(update.version)…", action: #selector(checkUpdates))
        }

        let settings = NSMenu()
        settings.addItem(makeItem("翻译接口设置…", action: #selector(showTranslationSettings)))
        settings.addItem(makeItem("AI 接口与整理设置…", action: #selector(showAISettings)))
        settings.addItem(makeItem("快捷键设置…", action: #selector(showHotkeySettings)))
        settings.addItem(.separator())
        let clipboard = makeItem("剪贴板新图自动贴上", action: #selector(toggleAutoClipboard))
        clipboard.state = CaptureHub.shared.autoPinClipboard ? .on : .off
        settings.addItem(clipboard)
        let shots = makeItem("系统新截图自动贴上", action: #selector(toggleAutoShots))
        shots.state = CaptureHub.shared.autoPinScreenshots ? .on : .off
        settings.addItem(shots)
        let collect = makeItem("复制即记到速记", action: #selector(toggleAutoCollect))
        collect.state = NoteCenter.shared.autoCollect ? .on : .off
        settings.addItem(collect)
        settings.addItem(makeItem(labeled("复制选中内容记到速记", .collectToNote), action: #selector(collectToNote)))
        settings.addItem(.separator())
        let launchAtLogin = makeItem("开机自动启动", action: #selector(toggleLaunchAtLogin))
        launchAtLogin.state = SMAppService.mainApp.status == .enabled ? .on : .off
        settings.addItem(launchAtLogin)
        settings.addItem(makeItem("辅助功能权限…", action: #selector(openAccessibilitySettings)))
        settings.addItem(.separator())
        settings.addItem(makeItem("怎么使用", action: #selector(showHelpFromMenu)))
        settings.addItem(makeItem("检查更新…", action: #selector(checkUpdates)))
        let settingsItem = NSMenuItem(title: "设置与帮助", action: nil, keyEquivalent: "")
        settingsItem.submenu = settings
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        add("退出\(AppInfo.name)", action: #selector(quit))
    }

    @discardableResult
    private func add(_ title: String, action: Selector) -> NSMenuItem {
        let item = makeItem(title, action: action)
        menu.addItem(item)
        return item
    }

    private func makeItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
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
            statusItem.button?.toolTip = "\(AppInfo.name)\(key) 贴上「\(short(title))」"
        } else {
            statusItem.button?.toolTip = "\(AppInfo.name)\(key) 贴上最近的截图"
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
            let image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: AppInfo.name)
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
    @objc private func captureBlock() { CaptureHub.shared.captureRegion(includeSubRegions: true) }
    @objc private func captureScreen() { CaptureHub.shared.captureFullScreen() }
    @objc private func toggleRecording() { ScreenRecorder.shared.toggle() }
    @objc private func toggleHidden() { PinManager.shared.toggleHidden() }
    @objc private func closeAll() { PinManager.shared.closeAll() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func checkUpdates() { UpdateChecker.shared.checkManually() }

    @objc private func toggleNote() { NoteCenter.shared.toggleWindow() }
    @objc private func toggleTranslationPanel() { TranslationPanelController.shared.toggle() }
    @objc private func collectToNote() { NoteCenter.shared.collectSelection() }
    @objc private func toggleAutoCollect() { NoteCenter.shared.autoCollect.toggle() }
    @objc private func showTranslationSettings() { NoteCenter.shared.showAISettings(tab: .translation) }
    @objc private func showAISettings() { NoteCenter.shared.showAISettings(tab: .ai) }

    @objc private func toggleAutoClipboard() {
        CaptureHub.shared.autoPinClipboard.toggle()
    }

    @objc private func toggleAutoShots() {
        CaptureHub.shared.autoPinScreenshots.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
                HUD.shared.show("已关闭开机自启")
            } else {
                try service.register()
                if service.status == .requiresApproval {
                    showLoginItemsApprovalHelp()
                } else {
                    HUD.shared.show("已开启开机自启")
                }
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法设置开机自启"
            alert.informativeText = "\(error.localizedDescription)\n\n请在「系统设置 → 通用 → 登录项与扩展」里允许\(AppInfo.name)。"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "知道了")
            if alert.runModal() == .alertFirstButtonReturn {
                openLoginItemsSettings()
            }
        }
        rebuildMenu()
    }

    private func showLoginItemsApprovalHelp() {
        let alert = NSAlert()
        alert.messageText = "已添加到登录项"
        alert.informativeText = "请在「系统设置 → 通用 → 登录项与扩展」里允许\(AppInfo.name)开机自动启动。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "知道了")
        if alert.runModal() == .alertFirstButtonReturn {
            openLoginItemsSettings()
        }
    }

    private func openLoginItemsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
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

    private func showHelp(firstLaunch: Bool, launch: Bool = false) {
        helpController.show(firstLaunch: firstLaunch, launch: launch)
    }
}

private final class UpdateBadgeDotView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
