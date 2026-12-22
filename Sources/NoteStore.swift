import AppKit
import UniformTypeIdentifiers

struct NoteItem: Codable, Equatable {
    enum Kind: String, Codable {
        case text
        case image
    }

    var id: String
    var kind: Kind
    /// 画板坐标，原点在左上角，y 向下。
    var frame: CGRect
    /// 文字卡片的内容，Markdown。
    var text: String?
    /// 图片在 assets 目录里的文件名。
    var asset: String?
    /// 图中识别出的文字，AI 整理时用。
    var ocr: String?
    var created: Date

    static func makeID() -> String {
        UUID().uuidString.lowercased()
    }
}

struct NoteBoard: Codable {
    var id: String
    var title: String
    var created: Date
    var modified: Date
    var items: [NoteItem]
    var viewOrigin: CGPoint?
    var magnification: CGFloat?
}

struct NoteBoardSummary: Equatable {
    let id: String
    let title: String
    let modified: Date
    let count: Int
}

/// 每块画板一个文件夹：board.json、assets/ 放图片、versions/ 放 AI 替换前的备份。
final class NoteStore {
    let root: URL
    private let files = FileManager.default

    init(root: URL = NoteStore.defaultRoot) {
        self.root = root
    }

    static var defaultRoot: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        return documents
            .appendingPathComponent(AppInfo.name, isDirectory: true)
            .appendingPathComponent("速记", isDirectory: true)
    }

    func folder(_ id: String) -> URL {
        root.appendingPathComponent(id, isDirectory: true)
    }

    func assetURL(board: String, name: String) -> URL {
        folder(board).appendingPathComponent("assets", isDirectory: true).appendingPathComponent(name)
    }

    private func file(_ id: String) -> URL {
        folder(id).appendingPathComponent("board.json")
    }

    func list() -> [NoteBoardSummary] {
        guard let folders = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        return folders
            .compactMap { load($0.lastPathComponent) }
            .map { NoteBoardSummary(id: $0.id, title: $0.title, modified: $0.modified, count: $0.items.count) }
            .sorted { $0.modified > $1.modified }
    }

    func load(_ id: String) -> NoteBoard? {
        guard let data = try? Data(contentsOf: file(id)) else { return nil }
        return try? Self.decoder.decode(NoteBoard.self, from: data)
    }

    func save(_ board: NoteBoard) throws {
        try files.createDirectory(at: folder(board.id).appendingPathComponent("assets", isDirectory: true), withIntermediateDirectories: true)
        let data = try Self.encoder.encode(board)
        try data.write(to: file(board.id), options: .atomic)
    }

    func create(title: String, items: [NoteItem] = []) throws -> NoteBoard {
        let now = Date()
        var id = Self.boardID(now)
        while files.fileExists(atPath: folder(id).path) {
            id = Self.boardID(now)
        }
        let board = NoteBoard(id: id, title: title, created: now, modified: now, items: items, viewOrigin: nil, magnification: nil)
        try save(board)
        return board
    }

    func saveImage(_ cgImage: CGImage, board: String) -> String? {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        let name = "\(NoteItem.makeID()).png"
        let url = assetURL(board: board, name: name)
        do {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    @discardableResult
    func copyAsset(_ name: String, from source: String, to target: String) -> Bool {
        let from = assetURL(board: source, name: name)
        let to = assetURL(board: target, name: name)
        if files.fileExists(atPath: to.path) { return true }
        do {
            try files.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: from, to: to)
            return true
        } catch {
            return false
        }
    }

    /// AI 替换画板内容前先留一份。
    @discardableResult
    func snapshot(_ board: NoteBoard) -> URL? {
        let folder = folder(board.id).appendingPathComponent("versions", isDirectory: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = folder.appendingPathComponent("\(formatter.string(from: Date())).json")
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.encoder.encode(board).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func trash(_ id: String) throws {
        try files.trashItem(at: folder(id), resultingItemURL: nil)
    }

    static func boardID(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = String(NoteItem.makeID().prefix(4))
        return "\(formatter.string(from: date))-\(suffix)"
    }

    static func defaultTitle(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        return "速记 \(formatter.string(from: date))"
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

enum NoteLayout {
    /// 阅读顺序：上下位置相近的算一行，行内从左到右，行与行从上到下。
    static func readingOrder<T>(_ items: [T], frame: (T) -> CGRect) -> [T] {
        let sorted = items.sorted {
            let a = frame($0)
            let b = frame($1)
            return a.minY != b.minY ? a.minY < b.minY : a.minX < b.minX
        }
        var rows: [[T]] = []
        var reach = -CGFloat.infinity
        for item in sorted {
            let rect = frame(item)
            if !rows.isEmpty, rect.minY <= reach {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
                reach = rect.minY + min(max(rect.height * 0.5, 12), 48)
            }
        }
        return rows.flatMap { row in row.sorted { frame($0).minX < frame($1).minX } }
    }

    static func exportMarkdown(_ items: [NoteItem], imageLink: (NoteItem) -> String?) -> String {
        var parts: [String] = []
        for item in readingOrder(items, frame: { $0.frame }) {
            switch item.kind {
            case .text:
                let text = (item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { parts.append(text) }
            case .image:
                if let link = imageLink(item) {
                    parts.append(link.contains(" ") ? "![图片](<\(link)>)" : "![图片](\(link))")
                }
            }
        }
        return parts.joined(separator: "\n\n") + "\n"
    }
}

/// 速记和剪贴板之间的读写。
@MainActor
enum NoteClipboard {
    static let markdownType = NSPasteboard.PasteboardType("local.tietu.note.markdown")
    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, NSPasteboard.PasteboardType("public.jpeg"), NSPasteboard.PasteboardType("public.heic"),
    ]
    static let dropTypes: [NSPasteboard.PasteboardType] = [
        markdownType, .fileURL, .png, .tiff, NSPasteboard.PasteboardType("public.jpeg"), .rtf, .html, .string, .URL,
    ]
    private static let concealedTypes = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
    ]

    enum Content {
        case images([NSImage])
        case text(NSAttributedString, images: [NSImage])
    }

    /// 密码管理器等应用会给剪贴板打上这些标记，不收进速记。
    static func isConcealed(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: concealedTypes) != nil
    }

    static func read(_ pasteboard: NSPasteboard) -> Content? {
        if let markdown = pasteboard.string(forType: markdownType) {
            return .text(NoteMarkdown.attributed(from: markdown), images: imagesInOtherItems(pasteboard))
        }
        let fileURLs = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !fileURLs.isEmpty {
            let images = fileURLs.compactMap { isImageFile($0) ? NSImage(contentsOf: $0) : nil }
            if !images.isEmpty { return .images(images) }
            let lines = fileURLs.map { "- [\($0.lastPathComponent)](<\($0.absoluteString)>)" }
            return .text(NoteMarkdown.attributed(from: lines.joined(separator: "\n")), images: [])
        }
        if prefersImage(pasteboard) {
            let images = CaptureHub.readImagesForDrop(pasteboard)
            if !images.isEmpty { return .images(images) }
        }
        if let rich = richText(pasteboard) {
            let images = attachmentImages(rich)
            let text = NoteMarkdown.normalized(rich)
            if text.length > 0 { return .text(text, images: images) }
            if !images.isEmpty { return .images(images) }
        }
        if let string = pasteboard.string(forType: .string),
           !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(plainText(string), images: [])
        }
        let images = CaptureHub.readImagesForDrop(pasteboard)
        return images.isEmpty ? nil : .images(images)
    }

    static func plainText(_ string: String) -> NSAttributedString {
        let normalized = string
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .newlines)
        return NSAttributedString(string: normalized, attributes: NoteStyle.bodyAttributes)
    }

    /// 写文字：给其他应用 RTF 和纯文本，给自己留一份 Markdown，贴回速记时不走样。
    static func write(text: NSAttributedString, images: [NSImage] = []) {
        var objects: [NSPasteboardWriting] = []
        if text.length > 0 {
            let portable = NoteMarkdown.portable(text)
            let item = NSPasteboardItem()
            if let rtf = portable.rtf(from: NSRange(location: 0, length: portable.length), documentAttributes: [:]) {
                item.setData(rtf, forType: .rtf)
            }
            item.setString(portable.string, forType: .string)
            item.setString(NoteMarkdown.markdown(from: text), forType: markdownType)
            objects.append(item)
        }
        objects.append(contentsOf: images)
        guard !objects.isEmpty else { return }
        CaptureHub.shared.suppressNextClipboardImage = true
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(objects)
    }

    private static func prefersImage(_ pasteboard: NSPasteboard) -> Bool {
        guard pasteboard.availableType(from: imageTypes) != nil else { return false }
        let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty { return true }
        // 浏览器里“复制图片”时，文字部分只是图片地址
        if !text.contains(where: { $0.isWhitespace }), let url = URL(string: text), url.scheme != nil {
            return true
        }
        return false
    }

    private static func isImageFile(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
    }

    private static func richText(_ pasteboard: NSPasteboard) -> NSAttributedString? {
        if let data = pasteboard.data(forType: .rtf), let text = NSAttributedString(rtf: data, documentAttributes: nil) {
            return text
        }
        if let data = pasteboard.data(forType: .rtfd), let text = NSAttributedString(rtfd: data, documentAttributes: nil) {
            return text
        }
        if let data = pasteboard.data(forType: .html) {
            let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue,
            ]
            return try? NSAttributedString(data: data, options: options, documentAttributes: nil)
        }
        return nil
    }

    private static func attachmentImages(_ text: NSAttributedString) -> [NSImage] {
        var images: [NSImage] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            var image = attachment.image
            if image == nil, let data = attachment.fileWrapper?.regularFileContents {
                image = NSImage(data: data)
            }
            if let image, image.size.width >= 24, image.size.height >= 24 {
                images.append(image)
            }
        }
        return images
    }

    private static func imagesInOtherItems(_ pasteboard: NSPasteboard) -> [NSImage] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            guard item.availableType(from: [markdownType]) == nil,
                  let type = item.availableType(from: imageTypes),
                  let data = item.data(forType: type) else { return nil }
            return NSImage(data: data)
        }
    }
}
