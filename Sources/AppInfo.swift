import Foundation

enum AppInfo {
    static let name = "浮图"
    static let legacyName = "贴图工具"

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// 首次以新名字启动时，把旧名字下的截图、录屏和速记目录迁到新目录。
    static func migrateLegacyDataIfNeeded() {
        let fileManager = FileManager.default
        let bases: [FileManager.SearchPathDirectory] = [.picturesDirectory, .moviesDirectory, .documentDirectory]
        for directory in bases {
            guard let base = fileManager.urls(for: directory, in: .userDomainMask).first else { continue }
            let old = base.appendingPathComponent(legacyName, isDirectory: true)
            let new = base.appendingPathComponent(name, isDirectory: true)
            guard fileManager.fileExists(atPath: old.path),
                  !fileManager.fileExists(atPath: new.path) else { continue }
            try? fileManager.moveItem(at: old, to: new)
        }
    }
}
