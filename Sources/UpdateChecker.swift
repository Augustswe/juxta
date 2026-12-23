import AppKit

struct AppUpdate {
    let version: String
    let notes: String
    let downloadURL: URL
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
    }

    private let defaultDownloadURL = "https://github.com/Augustswe/juxta/releases/latest"
    private(set) var availableUpdate: AppUpdate?
    private var checking = false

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
                let update = AppUpdate(
                    version: latest,
                    notes: (manifest.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    downloadURL: URL(string: urlText) ?? URL(string: self?.defaultDownloadURL ?? "")!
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
        activateApp()
        let alert = NSAlert()
        alert.messageText = "发现新版本 v\(update.version)"
        var body = "当前版本 v\(Self.currentVersion)。"
        if !update.notes.isEmpty {
            body += "\n\n\(update.notes)"
        }
        alert.informativeText = body
        alert.addButton(withTitle: "去下载")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(update.downloadURL)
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
