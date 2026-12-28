import AppKit
import UniformTypeIdentifiers

/// 速记窗口的菜单命令都在这里，只有速记窗口是关键窗口时才可用，不影响贴图的快捷键。
@MainActor
final class NoteWindow: NSWindow {
    weak var controller: NoteWindowController?

    @objc func noteNewBoard(_ sender: Any?) { controller?.newBoard() }
    @objc func noteRenameBoard(_ sender: Any?) { controller?.renameBoard() }
    @objc func noteExportMarkdown(_ sender: Any?) { controller?.exportMarkdown() }
    @objc func noteRevealInFinder(_ sender: Any?) { controller?.revealInFinder() }
    @objc func noteDeleteBoard(_ sender: Any?) { controller?.deleteBoard() }
    @objc func noteCloseWindow(_ sender: Any?) { controller?.hide() }
    @objc func noteToggleOnTop(_ sender: Any?) { controller?.toggleOnTop() }
    @objc func noteSetOpacity(_ sender: NSMenuItem) { controller?.setOpacity(CGFloat(sender.tag) / 100) }
    @objc func noteZoomIn(_ sender: Any?) { controller?.canvas.zoom(by: 1.25) }
    @objc func noteZoomOut(_ sender: Any?) { controller?.canvas.zoom(by: 0.8) }
    @objc func noteActualSize(_ sender: Any?) { controller?.canvas.zoomToActualSize() }
    @objc func noteZoomToFit(_ sender: Any?) { controller?.canvas.zoomToFit() }
    @objc func noteOrganize(_ sender: Any?) { controller?.organize() }
    @objc func noteCapture(_ sender: Any?) { controller?.capture() }
    @objc func noteInsertImage(_ sender: Any?) { controller?.insertImageFile() }
    @objc func noteAddText(_ sender: Any?) { controller?.canvas.addTextAtVisibleArea() }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let controller else { return super.validateMenuItem(menuItem) }
        switch menuItem.action {
        case #selector(noteToggleOnTop(_:)):
            menuItem.state = controller.onTop ? .on : .off
        case #selector(noteSetOpacity(_:)):
            menuItem.state = abs(alphaValue * 100 - CGFloat(menuItem.tag)) < 2 ? .on : .off
        case #selector(noteOrganize(_:)), #selector(noteZoomToFit(_:)), #selector(noteExportMarkdown(_:)):
            return !controller.canvas.isEmptyBoard
        default:
            break
        }
        return super.validateMenuItem(menuItem)
    }
}

@MainActor
final class NoteWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    let store: NoteStore
    let window: NoteWindow
    let scrollView: NoteScrollView
    let canvas: NoteCanvasView
    private(set) var board: NoteBoard

    private var saveWork: DispatchWorkItem?
    private var contentDirty = false
    private var boundsObserver: NSObjectProtocol?
    private var previousApp: NSRunningApplication?
    private var onTopButton: NSButton?
    private var collectButton: NSButton?
    private let boardsMenu = NSMenu()
    private let opacityMenu = NSMenu()
    private var organizer: NoteOrganizerController?

    private enum ToolbarID {
        static let boards = NSToolbarItem.Identifier("note.boards")
        static let newBoard = NSToolbarItem.Identifier("note.new")
        static let text = NSToolbarItem.Identifier("note.text")
        static let image = NSToolbarItem.Identifier("note.image")
        static let capture = NSToolbarItem.Identifier("note.capture")
        static let collect = NSToolbarItem.Identifier("note.collect")
        static let opacity = NSToolbarItem.Identifier("note.opacity")
        static let onTop = NSToolbarItem.Identifier("note.ontop")
        static let organize = NSToolbarItem.Identifier("note.organize")
    }

    init(store: NoteStore, board: NoteBoard) {
        self.store = store
        self.board = board
        window = NoteWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        scrollView = NoteScrollView(frame: NSRect(x: 0, y: 0, width: 760, height: 560))
        canvas = NoteCanvasView(frame: NSRect(x: 0, y: 0, width: 4000, height: 3000))
        super.init()

        window.controller = self
        window.delegate = self
        window.title = board.title
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 300)
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unifiedCompact
        window.hidesOnDeactivate = false

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.2
        scrollView.maxMagnification = 4
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = canvas
        scrollView.contentView.postsBoundsChangedNotifications = true
        window.contentView = scrollView

        let toolbar = NSToolbar(identifier: "TietuNoteToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        boardsMenu.delegate = self
        buildOpacityMenu()

        canvas.onChange = { [weak self] in self?.contentChanged() }
        canvas.onSelectionChange = { [weak self] in self?.organizer?.selectionChanged() }
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.canvas.boundsChanged() }
        }

        let hasSavedFrame = UserDefaults.standard.string(forKey: "NSWindow Frame TietuNoteWindow") != nil
        window.setFrameAutosaveName("TietuNoteWindow")
        if !hasSavedFrame { placeOnMouseScreen() }

        canvas.load(board, store: store)
        canvas.restoreViewport(origin: board.viewOrigin, magnification: board.magnification)
        applyOnTop()
        window.alphaValue = opacity
        updateSubtitle()
    }

    // MARK: - 显示

    var onTop: Bool {
        get { UserDefaults.standard.object(forKey: "noteOnTop") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "noteOnTop") }
    }

    var opacity: CGFloat {
        get {
            let value = UserDefaults.standard.double(forKey: "noteOpacity")
            return value > 0 ? CGFloat(value) : 1
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: "noteOpacity") }
    }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != NSRunningApplication.current.processIdentifier {
            previousApp = front
        }
        activateApp()
        window.makeKeyAndOrderFront(nil)
        if window.firstResponder === window { window.makeFirstResponder(canvas) }
    }

    func hide() {
        saveNow()
        window.orderOut(nil)
        returnFocus()
    }

    func toggle() {
        if window.isVisible, window.isKeyWindow, NSApp.isActive {
            hide()
        } else {
            show()
        }
    }

    func toggleOnTop() {
        onTop.toggle()
        applyOnTop()
        HUD.shared.show(onTop ? "速记窗口已置顶" : "速记窗口已取消置顶")
    }

    func setOpacity(_ value: CGFloat) {
        opacity = min(1, max(0.3, value))
        window.alphaValue = opacity
    }

    private func applyOnTop() {
        window.level = onTop ? .floating : .normal
        window.collectionBehavior = onTop ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.managed]
        if let button = onTopButton {
            button.state = onTop ? .on : .off
            button.image = symbol(onTop ? "pin.fill" : "pin", "置顶")
            button.contentTintColor = onTop ? .controlAccentColor : nil
            button.toolTip = onTop ? "已置顶，点一下取消（⌃⌘T）" : "置顶，浮在所有窗口上面（⌃⌘T）"
        }
    }

    func refreshCollectState() {
        let on = NoteCenter.shared.autoCollect
        guard let button = collectButton else { return }
        button.state = on ? .on : .off
        button.contentTintColor = on ? .controlAccentColor : nil
        button.toolTip = on ? "复制即记：已开启。在别的应用里复制的文字和图片会自动记到这里" : "复制即记：开启后，在别的应用里复制的文字和图片会自动记到这里"
    }

    private func placeOnMouseScreen() {
        guard let screen = ScreenLocator.underMouse() ?? NSScreen.main else {
            window.center()
            return
        }
        let visible = screen.visibleFrame
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 40, y: visible.maxY - size.height - 40))
    }

    private func returnFocus() {
        guard NSApp.isActive, let app = previousApp, !app.isTerminated else { return }
        previousApp = nil
        let others = NSApp.windows.contains { $0 !== window && $0.isVisible && $0.canBecomeMain }
        if !others {
            app.activate(options: [])
        }
    }

    // MARK: - 保存

    private func contentChanged() {
        contentDirty = true
        updateSubtitle()
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    func saveNow() {
        saveWork?.cancel()
        saveWork = nil
        board.viewOrigin = canvas.viewOrigin
        board.magnification = scrollView.magnification
        if contentDirty {
            board.items = canvas.snapshotItems()
            board.modified = Date()
        }
        do {
            try store.save(board)
            contentDirty = false
        } catch {
            HUD.shared.show("速记没能保存：\(error.localizedDescription)")
        }
    }

    private func updateSubtitle() {
        let count = canvas.itemViews.count
        window.subtitle = count == 0 ? "" : "\(count) 项"
    }

    // MARK: - 画板

    func open(_ id: String) {
        guard id != board.id, let next = store.load(id) else { return }
        saveNow()
        board = next
        canvas.load(next, store: store)
        canvas.restoreViewport(origin: next.viewOrigin, magnification: next.magnification)
        window.title = next.title
        UserDefaults.standard.set(id, forKey: "noteCurrentBoard")
        updateSubtitle()
        organizer?.boardChanged()
    }

    func newBoard() {
        do {
            let created = try store.create(title: NoteStore.defaultTitle())
            open(created.id)
            show()
        } catch {
            HUD.shared.show("没能新建画板：\(error.localizedDescription)")
        }
    }

    /// AI 整理生成的新画板。
    func createBoard(title: String, items: [NoteItem], assetsFrom source: String) {
        do {
            var created = try store.create(title: title)
            for item in items {
                if let asset = item.asset { store.copyAsset(asset, from: source, to: created.id) }
            }
            created.items = items
            try store.save(created)
            open(created.id)
            show()
        } catch {
            HUD.shared.show("没能新建画板：\(error.localizedDescription)")
        }
    }

    func renameBoard() {
        let alert = NSAlert()
        alert.messageText = "重命名画板"
        let field = NSTextField(string: board.title)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .alertFirstButtonReturn else { return }
                let title = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return }
                self.board.title = title
                self.window.title = title
                self.contentDirty = true
                self.saveNow()
            }
        }
    }

    func deleteBoard() {
        let alert = NSAlert()
        alert.messageText = "删除画板「\(board.title)」？"
        alert.informativeText = "画板文件夹会移到废纸篓，需要时可以从废纸篓放回原处。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .alertFirstButtonReturn else { return }
                let doomed = self.board.id
                self.saveWork?.cancel()
                do {
                    try self.store.trash(doomed)
                } catch {
                    HUD.shared.show("没能删除：\(error.localizedDescription)")
                    return
                }
                let next = self.store.list().first { $0.id != doomed }?.id
                let target = next ?? (try? self.store.create(title: NoteStore.defaultTitle()))?.id
                guard let target, let loaded = self.store.load(target) else { return }
                self.board = loaded
                self.contentDirty = false
                self.canvas.load(loaded, store: self.store)
                self.canvas.restoreViewport(origin: loaded.viewOrigin, magnification: loaded.magnification)
                self.window.title = loaded.title
                UserDefaults.standard.set(target, forKey: "noteCurrentBoard")
                self.updateSubtitle()
                self.organizer?.boardChanged()
            }
        }
    }

    func revealInFinder() {
        saveNow()
        NSWorkspace.shared.activateFileViewerSelecting([store.folder(board.id)])
    }

    func exportMarkdown() {
        saveNow()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = safeFileName(board.title) + ".md"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url else { return }
                self.writeMarkdown(to: url)
            }
        }
    }

    private func writeMarkdown(to url: URL) {
        let folderName = url.deletingPathExtension().lastPathComponent + " 图片"
        let folder = url.deletingLastPathComponent().appendingPathComponent(folderName, isDirectory: true)
        let files = FileManager.default
        let markdown = NoteLayout.exportMarkdown(board.items) { item in
            guard let asset = item.asset else { return nil }
            let source = store.assetURL(board: board.id, name: asset)
            guard files.fileExists(atPath: source.path) else { return nil }
            try? files.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(asset)
            if !files.fileExists(atPath: target.path) {
                try? files.copyItem(at: source, to: target)
            }
            return "\(folderName)/\(asset)"
        }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            HUD.shared.show("导出失败：\(error.localizedDescription)")
        }
    }

    private func safeFileName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        return cleaned.isEmpty ? "速记" : cleaned
    }

    // MARK: - 内容

    func capture() {
        CaptureHub.shared.captureRegion(intoNote: true)
    }

    func insertImageFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "放进速记"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK else { return }
                let images = panel.urls.compactMap { NSImage(contentsOf: $0) }
                guard !images.isEmpty else { return }
                self.canvas.addImages(images, at: self.canvas.insertionPoint(), name: "插入图片")
            }
        }
    }

    func organize() {
        guard !canvas.isEmptyBoard else {
            HUD.shared.show("画板上还没有内容")
            return
        }
        if organizer == nil {
            organizer = NoteOrganizerController(host: self)
        }
        organizer?.show()
    }

    // MARK: - 窗口代理

    func windowWillClose(_ notification: Notification) {
        saveNow()
        returnFocus()
    }

    func windowDidResignKey(_ notification: Notification) {
        if contentDirty { saveNow() }
    }

    // MARK: - 工具栏

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            ToolbarID.boards, ToolbarID.newBoard, .space,
            ToolbarID.text, ToolbarID.image, ToolbarID.capture, .flexibleSpace,
            ToolbarID.collect, ToolbarID.opacity, ToolbarID.onTop, ToolbarID.organize,
        ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.boards:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.image = symbol("rectangle.stack", "画板")
            item.label = "画板"
            item.toolTip = "切换、重命名、导出画板"
            item.menu = boardsMenu
            item.showsIndicator = true
            return item
        case ToolbarID.newBoard:
            return button(itemIdentifier, "plus", "新建画板", #selector(newBoardAction))
        case ToolbarID.text:
            return button(itemIdentifier, "character.cursor.ibeam", "写字（也可以直接点画板空白处）", #selector(addTextAction))
        case ToolbarID.image:
            return button(itemIdentifier, "photo", "插入图片文件", #selector(insertImageAction))
        case ToolbarID.capture:
            return button(itemIdentifier, "camera.viewfinder", "截图（点窗口或框选），放进速记", #selector(captureAction))
        case ToolbarID.collect:
            let control = toggleButton("doc.on.clipboard", #selector(collectAction))
            collectButton = control
            refreshCollectState()
            return customItem(itemIdentifier, control, "复制即记")
        case ToolbarID.opacity:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.image = symbol("circle.lefthalf.filled", "透明度")
            item.label = "透明度"
            item.toolTip = "窗口透明度"
            item.menu = opacityMenu
            item.showsIndicator = false
            return item
        case ToolbarID.onTop:
            let control = toggleButton("pin", #selector(onTopAction))
            onTopButton = control
            applyOnTop()
            return customItem(itemIdentifier, control, "置顶")
        case ToolbarID.organize:
            return button(itemIdentifier, "sparkles", "AI 整理这块画板", #selector(organizeAction))
        default:
            return nil
        }
    }

    private func symbol(_ name: String, _ description: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
    }

    private func button(_ id: NSToolbarItem.Identifier, _ symbolName: String, _ tip: String, _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = symbol(symbolName, tip)
        item.label = tip
        item.toolTip = tip
        item.target = self
        item.action = action
        item.isBordered = true
        return item
    }

    private func toggleButton(_ symbolName: String, _ action: Selector) -> NSButton {
        let control = NSButton(image: symbol(symbolName, ""), target: self, action: action)
        control.bezelStyle = .texturedRounded
        control.setButtonType(.pushOnPushOff)
        control.imagePosition = .imageOnly
        return control
    }

    private func customItem(_ id: NSToolbarItem.Identifier, _ view: NSView, _ label: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = view
        item.label = label
        return item
    }

    private func buildOpacityMenu() {
        for value in [100, 90, 80, 70, 60, 50] {
            let entry = NSMenuItem(title: "\(value)%", action: #selector(NoteWindow.noteSetOpacity(_:)), keyEquivalent: "")
            entry.tag = value
            opacityMenu.addItem(entry)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === boardsMenu else { return }
        saveNow()
        menu.removeAllItems()
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        for summary in store.list().prefix(30) {
            let entry = NSMenuItem(title: summary.title, action: #selector(openBoardAction(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = summary.id
            entry.state = summary.id == board.id ? .on : .off
            entry.toolTip = "\(summary.count) 项，\(formatter.string(from: summary.modified)) 修改"
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "新建画板", action: #selector(NoteWindow.noteNewBoard(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "重命名当前画板…", action: #selector(NoteWindow.noteRenameBoard(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "导出为 Markdown…", action: #selector(NoteWindow.noteExportMarkdown(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "在 Finder 中显示", action: #selector(NoteWindow.noteRevealInFinder(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "删除当前画板…", action: #selector(NoteWindow.noteDeleteBoard(_:)), keyEquivalent: "")
    }

    @objc private func openBoardAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { open(id) }
    }

    @objc private func newBoardAction() { newBoard() }
    @objc private func addTextAction() { canvas.addTextAtVisibleArea() }
    @objc private func insertImageAction() { insertImageFile() }
    @objc private func captureAction() { capture() }
    @objc private func organizeAction() { organize() }

    @objc private func onTopAction() {
        toggleOnTop()
    }

    @objc private func collectAction() {
        NoteCenter.shared.autoCollect.toggle()
        if NoteCenter.shared.autoCollect {
            HUD.shared.show("复制即记已开启：在别的应用里复制的内容会记到「\(board.title)」")
        } else {
            HUD.shared.show("复制即记已关闭")
        }
    }
}

/// 速记的总入口：快捷键、菜单栏、截图和贴图都通过这里把内容交给速记窗口。
@MainActor
final class NoteCenter {
    static let shared = NoteCenter()

    let store = NoteStore()
    private var controller: NoteWindowController?
    private var aiSettings: AISettingsController?
    private var lastCollectedChange = -1
    private var lastCollectedText: String?
    private var warnedAccessibility = false

    private init() {}

    var autoCollect: Bool {
        get { UserDefaults.standard.bool(forKey: "noteAutoCollect") }
        set {
            UserDefaults.standard.set(newValue, forKey: "noteAutoCollect")
            controller?.refreshCollectState()
        }
    }

    var isWindowVisible: Bool { controller?.window.isVisible ?? false }

    func windowController() -> NoteWindowController {
        if let controller { return controller }
        let created = NoteWindowController(store: store, board: currentBoard())
        controller = created
        return created
    }

    private func currentBoard() -> NoteBoard {
        if let id = UserDefaults.standard.string(forKey: "noteCurrentBoard"), let board = store.load(id) {
            return board
        }
        if let latest = store.list().first, let board = store.load(latest.id) {
            return board
        }
        if let board = try? store.create(title: NoteStore.defaultTitle()) {
            UserDefaults.standard.set(board.id, forKey: "noteCurrentBoard")
            return board
        }
        let now = Date()
        return NoteBoard(id: NoteStore.boardID(now), title: NoteStore.defaultTitle(now), created: now, modified: now, items: [])
    }

    func toggleWindow() { windowController().toggle() }
    func showWindow() { windowController().show() }
    func saveNow() { controller?.saveNow() }

    func showAISettings(tab: AISettingsController.SettingsTab = .ai) {
        if aiSettings == nil { aiSettings = AISettingsController() }
        aiSettings?.show(tab: tab)
    }

    /// 快捷键：先替前台应用按一次 ⌘C，再把复制到的内容记下来。
    func collectSelection() {
        let ours = NSWorkspace.shared.frontmostApplication?.processIdentifier == NSRunningApplication.current.processIdentifier
        if ours {
            collectClipboard(announce: true)
            return
        }
        guard FocusContext.trusted(prompt: "要直接记下选中的内容，请在「辅助功能」中允许\(AppInfo.name)。这次先记下剪贴板里已有的内容。") else {
            if !warnedAccessibility {
                warnedAccessibility = true
                HUD.shared.show("没有「辅助功能」权限，先记下剪贴板里已有的内容")
            }
            collectClipboard(announce: true)
            return
        }
        let before = NSPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                FocusContext.copyCommandC()
                self?.waitForCopy(since: before, attempts: 14)
            }
        }
    }

    private func waitForCopy(since before: Int, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if NSPasteboard.general.changeCount != before {
                    self.collectClipboard(announce: true)
                } else if attempts > 0 {
                    self.waitForCopy(since: before, attempts: attempts - 1)
                } else {
                    let key = HotkeyCenter.shared.symbol(for: .collectToNote)
                    HUD.shared.show("没有复制到内容。先选中文字或图片，再按 \(key)")
                }
            }
        }
    }

    private func collectClipboard(announce: Bool) {
        let pasteboard = NSPasteboard.general
        lastCollectedChange = pasteboard.changeCount
        guard !NoteClipboard.isConcealed(pasteboard), let content = NoteClipboard.read(pasteboard) else {
            if announce { HUD.shared.show("剪贴板里没有文字或图片") }
            return
        }
        if case .text(let text, let images) = content, images.isEmpty {
            if text.string == lastCollectedText, !announce { return }
            lastCollectedText = text.string
        }
        let controller = windowController()
        controller.canvas.append(content)
        if announce || !controller.window.isVisible {
            HUD.shared.show("已记到速记「\(controller.board.title)」")
        }
    }

    /// 剪贴板一有变化 CaptureHub 就会通知这里；只在开启「复制即记」时收下别的应用里复制的内容。
    func clipboardDidChange(_ pasteboard: NSPasteboard) {
        guard autoCollect, pasteboard.changeCount != lastCollectedChange, !NSApp.isActive else { return }
        collectClipboard(announce: false)
    }

    func collect(image: NSImage, ocr: String?, announce: Bool) {
        let controller = windowController()
        let added = controller.canvas.append(.images([image]))
        if let picture = added.first, let ocr, !ocr.isEmpty {
            controller.canvas.setOCR(ocr, for: picture.item.id)
        }
        if announce || !controller.window.isVisible {
            HUD.shared.show("已记到速记「\(controller.board.title)」")
        }
    }
}
