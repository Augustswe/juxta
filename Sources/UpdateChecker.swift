import AppKit

struct AppUpdate {
    let version: String
    let notes: String
    let downloadURL: URL
    let packageURL: URL?
}

@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()

    private struct Manifest: Decodable {
        let version: String
        let notes: String?
        let download_url: String?
        let release_url: String?
        let url: String?
        let macos_url: String?
    }

    private let defaultDownloadURL = "https://github.com/Augustswe/juxta/releases/latest"
    private(set) var availableUpdate: AppUpdate? {
        didSet {
            if oldValue?.version != availableUpdate?.version {
                onAvailabilityChange?(availableUpdate)
            }
        }
    }
    var onAvailabilityChange: ((AppUpdate?) -> Void)?
    private var checking = false
    private var updating = false
    private var periodicTimer: Timer?

    func startPeriodicChecks(interval: TimeInterval = 6 * 3600) {
        periodicTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkOnLaunch()
            }
        }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    func stopPeriodicChecks() {
        periodicTimer?.invalidate()
        periodicTimer = nil
    }

    private var manifestURL: URL {
        if let override = ProcessInfo.processInfo.environment["JUXTA_UPDATE_MANIFEST_URL"],
           let url = URL(string: override) {
            return url
        }
        return URL(string: "https://raw.githubusercontent.com/Augustswe/juxta/main/version.json")!
    }

    static var currentVersion: String { AppInfo.version }

    static func isNewer(_ remote: String, than current: String) -> Bool {
        compare(remote, current) > 0
    }

    static func compare(_ lhs: String, _ rhs: String) -> Int {
        func parts(_ value: String) -> [Int] {
            let trimmed = value.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            return trimmed.split(separator: ".").map { part in
                let digits = part.prefix { $0.isNumber }
                return Int(digits) ?? 0
            }
        }
        let a = parts(lhs)
        let b = parts(rhs)
        let count = max(a.count, b.count)
        for index in 0..<count {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    func checkOnLaunch() {
        guard !checking else { return }
        check(userInitiated: false)
    }

    func checkManually() {
        if let update = availableUpdate {
            present(update)
            return
        }
        guard !checking else { return }
        check(userInitiated: true)
    }

    private func check(userInitiated: Bool) {
        checking = true
        var components = URLComponents(url: manifestURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
        guard let url = components?.url else {
            checking = false
            if userInitiated { showMessage(title: "检查更新失败", text: "版本清单地址不对。") }
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        Task { @MainActor [weak self] in
            defer { self?.checking = false }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw NSError(domain: "UpdateChecker", code: 1, userInfo: [NSLocalizedDescriptionKey: "服务器返回了错误"])
                }
                let manifest = try JSONDecoder().decode(Manifest.self, from: data)
                let latest = manifest.version.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isNewer(latest, than: Self.currentVersion) else {
                    self?.availableUpdate = nil
                    if userInitiated {
                        self?.showMessage(title: "已是最新版本", text: "当前版本 v\(Self.currentVersion)，没有发现新版本。")
                    }
                    return
                }
                let urlText = manifest.download_url ?? manifest.release_url ?? manifest.url ?? self?.defaultDownloadURL ?? ""
                let downloadURL = URL(string: urlText) ?? URL(string: self?.defaultDownloadURL ?? "")!
                let macosText = manifest.macos_url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let packageURL: URL?
                if !macosText.isEmpty, let explicit = URL(string: macosText) {
                    packageURL = explicit
                } else if downloadURL.pathExtension.lowercased() == "zip" {
                    packageURL = downloadURL
                } else {
                    packageURL = nil
                }
                let update = AppUpdate(
                    version: latest,
                    notes: (manifest.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    downloadURL: downloadURL,
                    packageURL: packageURL
                )
                self?.availableUpdate = update
                if userInitiated {
                    self?.present(update)
                } else if UserDefaults.standard.string(forKey: "lastUpdateNotifiedVersion") != latest {
                    UserDefaults.standard.set(latest, forKey: "lastUpdateNotifiedVersion")
                    self?.present(update)
                }
            } catch {
                if userInitiated {
                    self?.showMessage(title: "检查更新失败", text: error.localizedDescription)
                }
            }
        }
    }

    private func present(_ update: AppUpdate) {
        if updating {
            HUD.shared.show("正在下载并安装 v\(update.version)…")
            return
        }
        activateApp()
        let alert = NSAlert()
        alert.messageText = "发现新版本 v\(update.version)"
        var body = "当前版本 v\(Self.currentVersion)。"
        if !update.notes.isEmpty {
            body += "\n\n\(update.notes)"
        }
        alert.informativeText = body
        if update.packageURL != nil {
            alert.addButton(withTitle: "立即更新")
            alert.addButton(withTitle: "稍后")
            if alert.runModal() == .alertFirstButtonReturn {
                install(update)
            }
        } else {
            alert.addButton(withTitle: "去下载")
            alert.addButton(withTitle: "稍后")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(update.downloadURL)
            }
        }
    }

    private func install(_ update: AppUpdate) {
        guard !updating, let packageURL = update.packageURL else { return }
        updating = true
        HUD.shared.show("正在下载 v\(update.version)…")

        let currentAppURL = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let targetAppURL = try Self.resolveInstallTarget(currentAppURL: currentAppURL)
                var request = URLRequest(url: packageURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 120)
                request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
                let (downloadedTempURL, response) = try await URLSession.shared.download(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw NSError(domain: "UpdateChecker", code: 2, userInfo: [NSLocalizedDescriptionKey: "安装包下载失败"])
                }

                HUD.shared.show("正在解压并准备重启…")
                let (stagingURL, newAppURL) = try await Task.detached(priority: .userInitiated) {
                    try Self.extractDownloadedApp(from: downloadedTempURL)
                }.value

                try Self.launchReplacerAndQuit(
                    pid: pid,
                    newAppURL: newAppURL,
                    targetAppURL: targetAppURL,
                    stagingURL: stagingURL
                )
            } catch {
                self.updating = false
                self.showUpdateFailure(error: error, fallbackURL: update.downloadURL)
            }
        }
    }

    private nonisolated static func resolveInstallTarget(currentAppURL: URL) throws -> URL {
        let fm = FileManager.default
        if currentAppURL.pathExtension.lowercased() == "app" {
            let parent = currentAppURL.deletingLastPathComponent()
            if fm.isWritableFile(atPath: parent.path) && !currentAppURL.path.contains("/AppTranslocation/") {
                return currentAppURL
            }
        }
        let applicationsURL = URL(fileURLWithPath: "/Applications/\(AppInfo.name).app", isDirectory: true)
        if fm.isWritableFile(atPath: "/Applications") {
            return applicationsURL
        }
        throw NSError(
            domain: "UpdateChecker",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "当前应用所在目录不可写，请点击「打开下载页」手动下载更新。"]
        )
    }

    private nonisolated static func extractDownloadedApp(from tempZipURL: URL) throws -> (stagingURL: URL, appURL: URL) {
        let fm = FileManager.default
        let stagingURL = fm.temporaryDirectory.appendingPathComponent("juxta-update-\(UUID().uuidString)", isDirectory: true)
        let zipURL = stagingURL.appendingPathComponent("update.zip")
        let extractDir = stagingURL.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: zipURL.path) {
            try fm.removeItem(at: zipURL)
        }
        try fm.moveItem(at: tempZipURL, to: zipURL)

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        unzip.standardOutput = FileHandle.nullDevice
        unzip.standardError = FileHandle.nullDevice
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            try? fm.removeItem(at: stagingURL)
            throw NSError(domain: "UpdateChecker", code: 4, userInfo: [NSLocalizedDescriptionKey: "安装包解压失败"])
        }

        let items = try fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let preferredName = "\(AppInfo.name).app"
        let appURL = items.first { $0.lastPathComponent == preferredName }
            ?? items.first { $0.pathExtension.lowercased() == "app" }
        guard let appURL else {
            try? fm.removeItem(at: stagingURL)
            throw NSError(domain: "UpdateChecker", code: 5, userInfo: [NSLocalizedDescriptionKey: "更新包里没有找到应用文件"])
        }

        let execURL = appURL.appendingPathComponent("Contents/MacOS/\(AppInfo.name)")
        guard fm.isExecutableFile(atPath: execURL.path) else {
            try? fm.removeItem(at: stagingURL)
            throw NSError(domain: "UpdateChecker", code: 6, userInfo: [NSLocalizedDescriptionKey: "新版本应用结构不完整"])
        }

        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-cr", appURL.path]
        xattr.standardOutput = FileHandle.nullDevice
        xattr.standardError = FileHandle.nullDevice
        try? xattr.run()
        xattr.waitUntilExit()

        return (stagingURL, appURL)
    }

    private static func launchReplacerAndQuit(pid: Int32, newAppURL: URL, targetAppURL: URL, stagingURL: URL) throws {
        let script = """
        pid="$1"
        new_app="$2"
        target_app="$3"
        staging_dir="$4"
        while kill -0 "$pid" 2>/dev/null; do
          sleep 0.15
        done
        backup="${target_app}.old"
        rm -rf "$backup"
        if [ -e "$target_app" ]; then
          mv "$target_app" "$backup" || exit 1
        fi
        if mv "$new_app" "$target_app"; then
          rm -rf "$backup" "$staging_dir"
          open "$target_app" --args --relaunch
        else
          if [ -e "$backup" ] && [ ! -e "$target_app" ]; then
            mv "$backup" "$target_app"
          fi
          rm -rf "$staging_dir"
          exit 1
        fi
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", script, "juxta-updater", String(pid), newAppURL.path, targetAppURL.path, stagingURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        NSApp.terminate(nil)
    }

    private func showUpdateFailure(error: Error, fallbackURL: URL) {
        activateApp()
        let alert = NSAlert()
        alert.messageText = "自动更新失败"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "打开下载页")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(fallbackURL)
        }
    }

    private func showMessage(title: String, text: String) {
        activateApp()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }
}
