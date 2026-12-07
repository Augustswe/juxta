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

    private func installMainMenu() {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "退出贴图工具", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)
        NSApp.mainMenu = main
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        add(labeled("贴上最近的图片", .pin), action: #selector(pinLatest))
        add(labeled("框选截图并贴上", .capture), action: #selector(capture))
        add(labeled("截取整个屏幕并贴上", .captureScreen), action: #selector(captureScreen))
        let recordTitle = ScreenRecorder.shared.isRecording ? "停止录制屏幕" : "开始录制屏幕"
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
        func key(_ symbol: String, _ fallback: String) -> String {
            symbol == "未设置" ? fallback : symbol
        }
        alert.informativeText = """
        菜单栏右上角的图钉就是它。截图之后，可以把图片浮在任何窗口上对照。

        1. 用任意方式截图。复制到剪贴板的、以及系统截图文件夹里的新图，都会被记住。也可以按 \(key(capture, "菜单里的框选")) 自己框选，框选时按空格可改为截整个窗口。按 \(key(full, "截取整个屏幕")) 会截下鼠标所在的整块屏幕并贴上，文件在「图片/贴图工具」。
        按 \(key(record, "开始录制")) 录制这块屏幕，再按一次，或点菜单栏上的「停止」。视频在「影片/贴图工具」，不含麦克风。
        2. 按 \(key(pin, "贴上最近的图片"))。如果光标在输入框里，图片会贴进这个输入框；否则贴到鼠标所在的窗口上，一直浮在上面。
        3. 拖动移动。鼠标按住 Control 再滚动滚轮来缩放，触控板用两指捏合。点一下图片后，方向键按 1 个屏幕像素微调，按住 Shift 是 10 像素。再按 Esc 关闭这张贴图。
        4. 拉低透明度，或按 \(key(down, "降低")) / \(key(up, "提高"))，就能同时看见图和下面的窗口。
        5. 按 \(key(pass, "穿透")) 开启穿透：鼠标会点到下面的窗口，图片仍留在上面。要移动图片，拖「拖动移动」。
        6. 点「文字」识别图中的字。点一行就复制，拖选可以复制多行；右侧文字也可以随便选中再复制。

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
    if text.contains("Hello"), text.contains("123") {
        return 0
    }
    fputs("ocr failed\n", stderr)
    return 1
}
