import AppKit
import Foundation
import ScreenCaptureKit

/// 记住剪贴板和系统截图文件夹里的新图片，供 ⌥⌘V 贴上。
@MainActor
final class CaptureHub {
    static let shared = CaptureHub()

    enum Source {
        case clipboard
        case screenshot
        case file
    }

    struct Item {
        let fingerprint: String
        var title: String
        var date: Date
        /// 先后顺序。系统时间可能被改（比如跨年演练），排序不能靠 date。
        var order: Int
        var image: NSImage
        var cgImage: CGImage
        var thumbnail: NSImage
        let source: Source
    }

    private(set) var history: [Item] = []
    var onHistoryChange: (() -> Void)?

    var autoPinClipboard: Bool {
        get { UserDefaults.standard.bool(forKey: "autoPinClipboard") }
        set { UserDefaults.standard.set(newValue, forKey: "autoPinClipboard") }
    }

    var autoPinScreenshots: Bool {
        get { UserDefaults.standard.bool(forKey: "autoPinScreenshots") }
        set { UserDefaults.standard.set(newValue, forKey: "autoPinScreenshots") }
    }

    /// 编辑截图后复制到剪贴板的图不用再被轮询当成一张新图。
    var suppressNextClipboardImage = false
    private var lastOrder = 0

    private var lastChangeCount = NSPasteboard.general.changeCount
    private var timer: Timer?
    private var seenShots = Set<String>()
    private var loadingShots = Set<String>()
    private var shotFailures: [String: Int] = [:]
    private var watchedDirectory: String?
    private let historyLimit = 8

    func start() {
        launchedWithScreenCapture = CGPreflightScreenCaptureAccess()
        seed()
        let timer = Timer(timeInterval: 0.45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
            }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func pinLatest() {
        guard let item = latestItem() else {
            missingImage()
            return
        }
        PinManager.shared.pin(item, automatic: false)
    }

    /// 光标在输入框里时：把最近一张图放进剪贴板，再向当前输入框发送 ⌘V。
    func pasteLatestIntoFocusedField() {
        guard let item = latestItem() else {
            missingImage()
            return
        }
        suppressNextClipboardImage = true
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([item.image])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            MainActor.assumeIsolated {
                FocusContext.pasteCommandV()
            }
        }
    }

    private func latestItem() -> Item? {
        let fresh = ingestClipboard(policy: .historyOnly)
        return fresh ?? history.first
    }

    private func missingImage() {
        let capture = HotkeyCenter.shared.symbol(for: .capture)
        let hint = capture == "未设置" ? "先截一张，或用菜单框选。" : "先截一张，或按 \(capture) 框选。"
        HUD.shared.show("还没有可贴的图片。\(hint)")
        NSSound.beep()
    }

    func pinExternal(image: NSImage, title: String) {
        guard let item = remember(image: image, title: title, source: .file, date: Date()) else {
            HUD.shared.show("无法读取这张图片")
            return
        }
        PinManager.shared.pin(item, automatic: false)
    }

    func clearHistoryKeepingPins() {
        history.removeAll()
        onHistoryChange?()
    }

    func importFile(_ url: URL, pin: Bool) {
        guard let image = NSImage(contentsOf: url), image.size.width > 1 else {
            HUD.shared.show("无法打开这张图片")
            return
        }
        guard let item = remember(image: image, title: url.lastPathComponent, source: .file, date: Date()) else {
            HUD.shared.show("无法读取这张图片")
            return
        }
        if pin {
            PinManager.shared.pin(item, automatic: false)
        }
    }

    /// 截图：鼠标移到窗口上高亮，单击截这个窗口（开启区块模式时识别分栏与卡片）；按住拖动框选区域。
    func captureRegion(intoNote: Bool = false, includeSubRegions: Bool = false) {
        if ScreenshotSelector.isActive || isCapturingWindow || ScreenshotEditor.shared.hasOpenEditor {
            if ScreenshotSelector.isActive {
                ScreenshotSelector.focusActive()
            } else if ScreenshotEditor.shared.hasOpenEditor {
                ScreenshotEditor.shared.focusOpenEditor()
            }
            HUD.shared.show("请先完成或取消当前截图")
            return
        }
        ScreenRecorder.shared.cancelChoosing()
        guard prepareScreenCapture(feature: includeSubRegions ? "区块截图" : "截图") else { return }
        ScreenshotSelector.begin(includeSubRegions: includeSubRegions) { [weak self] result in
            guard let self, let result else { return }
            switch result {
            case .region(let image, let frame, let title, let initialCrop):
                self.finishScreenshot(
                    cgImage: image,
                    title: title,
                    intoNote: intoNote,
                    anchorFrame: ScreenGeometry.appKitRect(fromCG: frame),
                    initialCrop: initialCrop
                )
            case .window(let window, let title, let crop, let frame, let localBlockInBase):
                self.isCapturingWindow = true
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.isCapturingWindow = false }
                    if let captured = await ScreenshotSelector.captureWindow(window, crop: crop) {
                        let anchorFrame: NSRect
                        if let local = captured.localContentFrame {
                            let contentFrame = CGRect(
                                x: frame.minX + local.minX,
                                y: frame.minY + local.minY,
                                width: local.width,
                                height: local.height
                            )
                            anchorFrame = ScreenGeometry.appKitRect(fromCG: contentFrame)
                        } else {
                            anchorFrame = ScreenGeometry.appKitRect(fromCG: frame)
                        }
                        var initialCropPx: CGRect?
                        if let block = localBlockInBase, frame.width > 0, frame.height > 0 {
                            let sx = CGFloat(captured.image.width) / frame.width
                            let sy = CGFloat(captured.image.height) / frame.height
                            let minX = max(0, (block.minX * sx).rounded())
                            let w = max(4, min(CGFloat(captured.image.width) - minX, (block.width * sx).rounded()))
                            let h = max(4, min(CGFloat(captured.image.height), (block.height * sy).rounded()))
                            let topOff = max(0, (block.minY * sy).rounded())
                            let minY = max(0, min(CGFloat(captured.image.height) - h, CGFloat(captured.image.height) - topOff - h))
                            initialCropPx = CGRect(x: minX, y: minY, width: w, height: h)
                        }
                        self.finishScreenshot(
                            cgImage: captured.image,
                            title: title,
                            intoNote: intoNote,
                            anchorFrame: anchorFrame,
                            initialCrop: initialCropPx
                        )
                    } else {
                        HUD.shared.show("无法截取这个窗口")
                    }
                }
            }
        }
    }

    private func finishScreenshot(
        cgImage: CGImage,
        title: String,
        intoNote: Bool,
        anchorFrame: NSRect? = nil,
        initialCrop: CGRect? = nil
    ) {
        let exportImage: CGImage
        if intoNote, let initialCrop {
            let topY = max(0, min(CGFloat(cgImage.height) - initialCrop.height, CGFloat(cgImage.height) - initialCrop.maxY))
            let px = CGRect(x: initialCrop.minX, y: topY, width: initialCrop.width, height: initialCrop.height).integral
            exportImage = cgImage.cropping(to: px) ?? cgImage
        } else {
            exportImage = cgImage
        }
        let image = ImageDecoding.stableImage(cgImage: exportImage)
        guard let item = remember(image: image, title: title, source: .screenshot, date: Date()) else {
            HUD.shared.show("无法读取截图")
            return
        }
        if intoNote {
            NoteCenter.shared.collect(image: item.image, ocr: nil, announce: false)
        } else {
            ScreenshotEditor.shared.open(cgImage: item.cgImage, fullScreen: false, anchorFrame: anchorFrame, initialCrop: initialCrop)
        }
    }

    func captureFullScreen() {
        if ScreenshotSelector.isActive || isCapturingWindow || ScreenshotEditor.shared.hasOpenEditor {
            if ScreenshotSelector.isActive {
                ScreenshotSelector.focusActive()
            } else if ScreenshotEditor.shared.hasOpenEditor {
                ScreenshotEditor.shared.focusOpenEditor()
            }
            HUD.shared.show("请先完成或取消当前截图")
            return
        }
        ScreenRecorder.shared.cancelChoosing()
        guard prepareScreenCapture(feature: "截取整个屏幕") else { return }
        guard let screen = ScreenLocator.underMouse() ?? NSScreen.main,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let cgImage = CGDisplayCreateImage(displayID) else {
            screenCaptureNeedsRelaunch(feature: "截取整个屏幕")
            return
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let image = NSImage(size: NSSize(width: rep.pixelsWide, height: rep.pixelsHigh))
        image.addRepresentation(rep)
        let folder = Self.mediaFolder(pictures: true)
        let url = folder.appendingPathComponent("截图 \(Self.mediaStamp()).png")
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        }
        guard let item = remember(image: image, title: url.lastPathComponent, source: .screenshot, date: Date()) else {
            HUD.shared.show("无法读取截图")
            return
        }
        ScreenshotEditor.shared.open(cgImage: item.cgImage, fullScreen: true)
    }

    static func mediaFolder(pictures: Bool) -> URL {
        let base = FileManager.default.urls(for: pictures ? .picturesDirectory : .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let folder = base.appendingPathComponent(AppInfo.name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func mediaStamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: Date())
    }

    private var didRequestScreenCapture = false
    private var launchedWithScreenCapture = false
    private var avoidCaptureAPI = false
    private var showingPermissionHelp = false
    private var relaunching = false
    private var isCapturingWindow = false
    private var activationObserver: NSObjectProtocol?

    /// 当前这次启动还没有录屏权限时，不要反复调用截屏接口，否则系统权限框会一直出现。
    func prepareScreenCapture(feature: String) -> Bool {
        if avoidCaptureAPI {
            showScreenRecordingHelp(feature: feature)
            return false
        }
        let granted = CGPreflightScreenCaptureAccess()
        if granted && launchedWithScreenCapture {
            return true
        }
        if granted {
            // 权限是这次运行期间才在系统设置里打开的，要重新打开程序才会生效。
            relaunch()
            return false
        }
        if !didRequestScreenCapture {
            didRequestScreenCapture = true
            requestScreenCaptureRegistration(feature: feature)
            return false
        }
        showScreenRecordingHelp(feature: feature)
        return false
    }

    /// 新版 macOS 里 CGRequestScreenCaptureAccess 不会弹出授权框，只会直接返回拒绝；
    /// 调 ScreenCaptureKit 才会让系统把程序登记到「屏幕录制」列表里并弹出系统的授权提示。
    private func requestScreenCaptureRegistration(feature: String) {
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.screenCapturePermissionMayHaveChanged()
                }
            }
        }
        Task { [weak self] in
            _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            await MainActor.run {
                guard let self else { return }
                if CGPreflightScreenCaptureAccess() {
                    self.relaunch()
                } else {
                    self.showScreenRecordingHelp(feature: feature)
                }
            }
        }
    }

    /// 用户从系统设置回来时，如果刚刚打开了录屏权限，自动重新打开程序让它生效。
    private func screenCapturePermissionMayHaveChanged() {
        guard didRequestScreenCapture, CGPreflightScreenCaptureAccess() else { return }
        relaunch()
    }

    func screenCaptureNeedsRelaunch(feature: String) {
        didRequestScreenCapture = true
        avoidCaptureAPI = true
        showScreenRecordingHelp(feature: feature)
    }

    func showScreenRecordingHelp(feature: String) {
        if showingPermissionHelp { return }
        showingPermissionHelp = true
        defer { showingPermissionHelp = false }
        activateApp()
        let alert = NSAlert()
        alert.messageText = "还不能\(feature)"
        alert.informativeText = "「\(AppInfo.name)」还没有拿到屏幕录制权限。\n\n请在「系统设置 → 隐私与安全性 → 屏幕录制」里打开「\(AppInfo.name)」的开关；如果列表里没有它，点「打开系统设置」，把「\(AppInfo.name)」加进去。\n\n打开开关后回到\(AppInfo.name)，程序会自动重新打开；也可以点「退出并重新打开」。那个框写的是屏幕和音频，这里只录画面，不会开麦克风。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "退出并重新打开")
        alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        case .alertSecondButtonReturn:
            relaunch()
        default:
            break
        }
    }

    private func relaunch() {
        guard !relaunching else { return }
        relaunching = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--relaunch"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { [weak self] _, error in
            DispatchQueue.main.async {
                if error == nil {
                    NSApp.terminate(nil)
                } else {
                    MainActor.assumeIsolated { self?.relaunching = false }
                }
            }
        }
    }

    // MARK: - Clipboard

    private enum IngestPolicy {
        case historyOnly
        case autoIfEnabled
    }

    @discardableResult
    private func ingestClipboard(policy: IngestPolicy) -> Item? {
        let pasteboard = NSPasteboard.general
        let changed = pasteboard.changeCount != lastChangeCount
        if changed {
            lastChangeCount = pasteboard.changeCount
            if suppressNextClipboardImage {
                suppressNextClipboardImage = false
                return nil
            }
        } else {
            return nil
        }

        guard let image = Self.readImage(from: pasteboard, preferFiles: false) else {
            if changed {
                NoteCenter.shared.clipboardDidChange(pasteboard)
            }
            return nil
        }
        guard let item = remember(image: image, title: "剪贴板", source: .clipboard, date: Date()) else { return nil }
        if changed { NoteCenter.shared.clipboardDidChange(pasteboard) }

        if policy == .autoIfEnabled, autoPinClipboard {
            PinManager.shared.pin(item, automatic: true)
        }
        return item
    }

    static func readImage(from pasteboard: NSPasteboard, preferFiles: Bool) -> NSImage? {
        if preferFiles, let image = firstFileImage(on: pasteboard) {
            return image
        }
        if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let image = images.first(where: { $0.size.width > 1 && $0.size.height > 1 }) {
            return image
        }
        let types: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.heic"),
        ]
        for type in types {
            if let data = pasteboard.data(forType: type),
               let image = NSImage(data: data),
               image.size.width > 1, image.size.height > 1 {
                return image
            }
        }
        if !preferFiles {
            return firstFileImage(on: pasteboard)
        }
        return nil
    }

    static func readImagesForDrop(_ pasteboard: NSPasteboard) -> [NSImage] {
        if let urls = fileURLs(on: pasteboard), !urls.isEmpty {
            let images = urls.compactMap { url -> NSImage? in
                guard let image = NSImage(contentsOf: url), image.size.width > 1 else { return nil }
                return image
            }
            if !images.isEmpty { return images }
        }
        if let image = readImage(from: pasteboard, preferFiles: false) {
            return [image]
        }
        return []
    }

    private static func firstFileImage(on pasteboard: NSPasteboard) -> NSImage? {
        guard let urls = fileURLs(on: pasteboard) else { return nil }
        for url in urls {
            if let image = NSImage(contentsOf: url), image.size.width > 1, image.size.height > 1 {
                return image
            }
        }
        return nil
    }

    private static func fileURLs(on pasteboard: NSPasteboard) -> [URL]? {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    }

    // MARK: - History

    private func nextOrder() -> Int {
        lastOrder += 1
        return lastOrder
    }

    /// order 不传时按“刚刚看到”算；截图文件在发现时就占好位置，读完再放进来。
    @discardableResult
    func remember(image: NSImage, title: String, source: Source, date: Date, order: Int? = nil) -> Item? {
        guard let cgImage = ImageDecoding.cgImage(from: image) else { return nil }
        let fingerprint = ImageDecoding.fingerprint(of: image)
        let order = order ?? nextOrder()
        if let index = history.firstIndex(where: { $0.fingerprint == fingerprint }) {
            if order >= history[index].order {
                history[index].order = order
                history[index].date = date
                history[index].title = title
                // 同一张小图指纹可能分不出细微标注，以新的图片内容为准，保证贴出来的是编辑后的版本。
                history[index].image = ImageDecoding.stableImage(cgImage: cgImage)
                history[index].cgImage = cgImage
                history[index].thumbnail = ImageDecoding.thumbnail(of: image)
            }
            let item = history[index]
            history.sort { $0.order > $1.order }
            onHistoryChange?()
            return item
        }

        let item = Item(
            fingerprint: fingerprint,
            title: title,
            date: date,
            order: order,
            image: ImageDecoding.stableImage(cgImage: cgImage),
            cgImage: cgImage,
            thumbnail: ImageDecoding.thumbnail(of: image),
            source: source
        )
        history.append(item)
        history.sort { $0.order > $1.order }
        if history.count > historyLimit {
            history = Array(history.prefix(historyLimit))
        }
        onHistoryChange?()
        return history.first(where: { $0.fingerprint == fingerprint }) ?? item
    }

    // MARK: - Screenshots

    private func seed() {
        let directory = screenshotDirectory()
        watchedDirectory = directory.path
        let dedicated = isDedicatedScreenshotFolder(directory)
        let files = listShots(in: directory)
        for file in files {
            seenShots.insert(file.key)
        }

        // 剪贴板里原有的图先记；两分钟内的截图后记，排在它前面
        lastChangeCount = NSPasteboard.general.changeCount
        if let image = Self.readImage(from: NSPasteboard.general, preferFiles: false) {
            _ = remember(image: image, title: "剪贴板", source: .clipboard, date: Date())
        }

        if let newest = files
            .filter({ looksLikeScreenshot($0.name, dedicatedFolder: dedicated) })
            .max(by: { $0.mtime < $1.mtime }),
           abs(Date().timeIntervalSince(newest.mtime)) < 120,
           let image = NSImage(contentsOf: newest.url) {
            _ = remember(image: image, title: newest.name, source: .screenshot, date: newest.mtime)
        }
    }

    private func poll() {
        ingestClipboard(policy: .autoIfEnabled)
        pollScreenshots()
    }

    private func pollScreenshots() {
        let directory = screenshotDirectory()
        if watchedDirectory != directory.path {
            watchedDirectory = directory.path
            for file in listShots(in: directory) where !seenShots.contains(file.key) {
                seenShots.insert(file.key)
            }
            return
        }

        let dedicated = isDedicatedScreenshotFolder(directory)
        let fresh = listShots(in: directory)
            .filter { !seenShots.contains($0.key) && !loadingShots.contains($0.key) }
            .sorted { $0.mtime < $1.mtime }
        for file in fresh {
            guard looksLikeScreenshot(file.name, dedicatedFolder: dedicated) else {
                seenShots.insert(file.key)
                continue
            }
            if file.size < 64 { continue }
            loadingShots.insert(file.key)
            let key = file.key
            let url = file.url
            let name = file.name
            let mtime = file.mtime
            let order = nextOrder()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = try? Data(contentsOf: url)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.loadingShots.remove(key)
                        guard let data, let image = NSImage(data: data), image.size.width > 2, image.size.height > 2 else {
                            self.shotFailures[key, default: 0] += 1
                            if self.shotFailures[key, default: 0] > 8 {
                                self.seenShots.insert(key)
                            }
                            return
                        }
                        self.seenShots.insert(key)
                        guard let item = self.remember(image: image, title: name, source: .screenshot, date: mtime, order: order) else { return }
                        if self.autoPinScreenshots {
                            PinManager.shared.pin(item, automatic: true)
                        } else {
                            let pin = HotkeyCenter.shared.symbol(for: .pin)
                            let hint = pin == "未设置" ? "到要对照的窗口后，从菜单贴上" : "到要对照的窗口按 \(pin) 贴上"
                            HUD.shared.show("已记住截图，\(hint)")
                        }
                    }
                }
            }
        }
    }

    private struct ShotFile {
        let url: URL
        let name: String
        let mtime: Date
        let size: Int
        var key: String { "\(url.path)|\(Int(mtime.timeIntervalSince1970 * 1000))|\(size)" }
    }

    private func listShots(in directory: URL) -> [ShotFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let extensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "heic", "gif", "webp", "bmp"]
        var files: [ShotFile] = []
        for url in urls {
            guard extensions.contains(url.pathExtension.lowercased()) else { continue }
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile != false else { continue }
            files.append(ShotFile(
                url: url,
                name: url.lastPathComponent,
                mtime: values.contentModificationDate ?? .distantPast,
                size: values.fileSize ?? 0
            ))
        }
        return files
    }

    private func screenshotDirectory() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let value = CFPreferencesCopyAppValue("location" as CFString, "com.apple.screencapture" as CFString) as? String {
            let expanded = (value as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            if !expanded.isEmpty,
               FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }
        return home.appendingPathComponent("Desktop", isDirectory: true)
    }

    private func isDedicatedScreenshotFolder(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name != "Desktop" && name != "桌面"
    }

    private func looksLikeScreenshot(_ name: String, dedicatedFolder: Bool) -> Bool {
        if dedicatedFolder { return true }
        if name.hasPrefix("截屏") || name.hasPrefix("屏幕快照") { return true }
        let lower = name.lowercased()
        return lower.hasPrefix("screenshot") || lower.hasPrefix("screen shot")
    }
}

func activateApp() {
    if #available(macOS 14.0, *) {
        NSApp.activate()
    } else {
        NSApp.activate(ignoringOtherApps: true)
    }
}
