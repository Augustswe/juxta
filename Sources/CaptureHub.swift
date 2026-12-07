import AppKit
import Foundation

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
        let image: NSImage
        let cgImage: CGImage
        let thumbnail: NSImage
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

    var pinNextClipboard = false
    var suppressNextClipboardImage = false

    private var lastChangeCount = NSPasteboard.general.changeCount
    private var timer: Timer?
    private var seenShots = Set<String>()
    private var loadingShots = Set<String>()
    private var shotFailures: [String: Int] = [:]
    private var watchedDirectory: String?
    private let historyLimit = 8

    func start() {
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
        pinNextClipboard = false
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

    func captureRegion() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-i", "-c"]
        let errorPipe = Pipe()
        task.standardError = errorPipe
        let before = NSPasteboard.general.changeCount
        pinNextClipboard = true
        do {
            try task.run()
        } catch {
            pinNextClipboard = false
            HUD.shared.show("无法启动系统截图")
            return
        }

        task.terminationHandler = { process in
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: data, encoding: .utf8) ?? ""
            let status = process.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let changed = NSPasteboard.general.changeCount != before
                    if status != 0 || !changed {
                        self.pinNextClipboard = false
                        let lower = message.lowercased()
                        if lower.contains("perm") || lower.contains("author") || lower.contains("denied")
                            || message.contains("授权") || message.contains("不允许") {
                            self.showCapturePermissionHelp()
                        }
                        return
                    }
                    _ = self.ingestClipboard(policy: .force)
                }
            }
        }
    }

    func showCapturePermissionHelp() {
        activateApp()
        let alert = NSAlert()
        alert.messageText = "还不能框选截图"
        let pin = HotkeyCenter.shared.symbol(for: .pin)
        let pinHint = pin == "未设置" ? "仍然可以从菜单贴上。" : "仍然可以按 \(pin) 贴上。"
        alert.informativeText = "请打开「系统设置 → 隐私与安全性 → 屏幕录制」，允许「贴图工具」，然后重新打开它。\n\n用其他方式截好、并复制或存成系统截图的图片，\(pinHint)"
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }

    // MARK: - Clipboard

    private enum IngestPolicy {
        case historyOnly
        case autoIfEnabled
        case force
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
        } else if policy != .force {
            return nil
        }

        guard let image = Self.readImage(from: pasteboard, preferFiles: false) else { return nil }
        guard let item = remember(image: image, title: "剪贴板", source: .clipboard, date: Date()) else { return nil }

        let shouldPin: Bool
        switch policy {
        case .historyOnly:
            shouldPin = false
        case .autoIfEnabled:
            shouldPin = pinNextClipboard || autoPinClipboard
        case .force:
            shouldPin = true
        }
        if shouldPin {
            pinNextClipboard = false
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

    @discardableResult
    private func remember(image: NSImage, title: String, source: Source, date: Date) -> Item? {
        guard let cgImage = ImageDecoding.cgImage(from: image) else { return nil }
        let fingerprint = ImageDecoding.fingerprint(of: image)
        if let index = history.firstIndex(where: { $0.fingerprint == fingerprint }) {
            history[index].date = max(history[index].date, date)
            history[index].title = title
            let item = history[index]
            history.sort { $0.date > $1.date }
            onHistoryChange?()
            return item
        }

        let item = Item(
            fingerprint: fingerprint,
            title: title,
            date: date,
            image: ImageDecoding.stableImage(cgImage: cgImage),
            cgImage: cgImage,
            thumbnail: ImageDecoding.thumbnail(of: image),
            source: source
        )
        history.append(item)
        history.sort { $0.date > $1.date }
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

        if let newest = files
            .filter({ looksLikeScreenshot($0.name, dedicatedFolder: dedicated) })
            .max(by: { $0.mtime < $1.mtime }),
           Date().timeIntervalSince(newest.mtime) < 120,
           let image = NSImage(contentsOf: newest.url) {
            _ = remember(image: image, title: newest.name, source: .screenshot, date: newest.mtime)
        }

        lastChangeCount = NSPasteboard.general.changeCount
        if let image = Self.readImage(from: NSPasteboard.general, preferFiles: false) {
            let date = history.isEmpty ? Date() : Date().addingTimeInterval(-3600)
            _ = remember(image: image, title: "剪贴板", source: .clipboard, date: date)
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
        for file in listShots(in: directory) {
            if seenShots.contains(file.key) || loadingShots.contains(file.key) { continue }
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
                        guard let item = self.remember(image: image, title: name, source: .screenshot, date: mtime) else { return }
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
