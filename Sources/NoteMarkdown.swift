import AppKit

extension NSAttributedString.Key {
    /// 段落类型，只在内存里使用；保存时换成 Markdown。
    static let noteBlock = NSAttributedString.Key("TietuNoteBlock")
    static let noteLevel = NSAttributedString.Key("TietuNoteLevel")
    static let noteCode = NSAttributedString.Key("TietuNoteCode")
}

enum NoteStyle {
    static let bodySize: CGFloat = 14
    static let codeSize: CGFloat = 13
    static let listIndent: CGFloat = 18
    static let quoteIndent: CGFloat = 14

    static func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 22
        case 2: return 18
        default: return 15.5
        }
    }

    static func font(size: CGFloat = bodySize, bold: Bool = false, italic: Bool = false, mono: Bool = false) -> NSFont {
        let weight: NSFont.Weight = bold ? .bold : .regular
        let font = mono
            ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        guard italic else { return font }
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
        return NSFont(descriptor: descriptor, size: size) ?? font
    }

    static func paragraph(firstIndent: CGFloat = 0, headIndent: CGFloat = 0, spacingBefore: CGFloat = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = firstIndent
        style.headIndent = headIndent
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = 2
        style.lineHeightMultiple = 1.06
        return style
    }

    static var bodyAttributes: [NSAttributedString.Key: Any] {
        [.font: font(), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph()]
    }

    static var highlight: NSColor { NSColor.systemYellow.withAlphaComponent(0.4) }
    static var codeBackground: NSColor { NSColor.gray.withAlphaComponent(0.16) }

    static func isBold(_ font: NSFont) -> Bool {
        if font.fontDescriptor.symbolicTraits.contains(.bold) { return true }
        if let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any],
           let weight = traits[.weight] as? CGFloat {
            return weight >= NSFont.Weight.semibold.rawValue - 0.01
        }
        let name = font.fontName.lowercased()
        return name.contains("bold") || name.contains("heavy") || name.contains("black")
    }

    static func isItalic(_ font: NSFont) -> Bool {
        font.fontDescriptor.symbolicTraits.contains(.italic)
    }

    static func isMono(_ font: NSFont) -> Bool {
        if font.fontDescriptor.symbolicTraits.contains(.monoSpace) { return true }
        let name = font.fontName.lowercased()
        return name.contains("mono") || name.contains("courier") || name.contains("menlo") || name.contains("consol")
    }
}

enum NoteBlock: Equatable {
    case body
    case heading(Int)
    case bullet(Int)
    case numbered(Int, Int)
    case todo(Int, Bool)
    case quote
    case code
    case rule

    var tag: String? {
        switch self {
        case .body: return nil
        case .heading(let level): return "h\(level)"
        case .bullet: return "bullet"
        case .numbered: return "numbered"
        case .todo: return "todo"
        case .quote: return "quote"
        case .code: return "code"
        case .rule: return "rule"
        }
    }

    var level: Int {
        switch self {
        case .bullet(let level), .numbered(let level, _), .todo(let level, _): return level
        default: return 0
        }
    }

    var isList: Bool {
        switch self {
        case .bullet, .numbered, .todo: return true
        default: return false
        }
    }
}

/// 速记卡片的内容以 Markdown 保存。这里负责 Markdown 和编辑用的富文本互转，两边能来回转换而不走样。
enum NoteMarkdown {
    static let bulletPrefix = "• "
    static let todoPrefix = "☐ "
    static let donePrefix = "☑ "
    static let ruleText = "⎯⎯⎯⎯⎯⎯⎯⎯⎯⎯"

    enum Source {
        case own
        case pasted
    }

    struct InlineTraits: Equatable {
        var bold = false
        var italic = false
        var strike = false
        var underline = false
        var highlight = false
        var code = false
        var link: String?
    }

    struct Paragraph: Equatable {
        var block: NoteBlock
        var inline: String
    }

    private static let escapable: Set<Character> = [
        "\\", "`", "*", "_", "[", "]", "(", ")", "#", "+", "-", ".", "!", "~", "=", ">", "|", "<", "{", "}",
    ]

    // MARK: - Markdown → 富文本

    static func attributed(from markdown: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var newline: [NSAttributedString.Key: Any]?
        var inFence = false
        var previousBlank = false
        for line in trimmedLines(markdown) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            let built: (NSAttributedString, [NSAttributedString.Key: Any])
            if inFence {
                built = paragraph(.code, content: line)
                previousBlank = false
            } else {
                if trimmed.isEmpty {
                    if previousBlank { continue }
                    previousBlank = true
                } else {
                    previousBlank = false
                }
                let parsed = classify(line)
                built = paragraph(parsed.block, content: parsed.content)
            }
            if let newline {
                out.append(NSAttributedString(string: "\n", attributes: newline))
            }
            out.append(built.0)
            newline = built.1
        }
        return out
    }

    /// 逐行生成段落，不合并空行，也不处理代码围栏。改段落格式时用。
    static func attributed(lines: [String]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let parsed = classify(line)
            let built = paragraph(parsed.block, content: parsed.content)
            out.append(built.0)
            if index < lines.count - 1 {
                out.append(NSAttributedString(string: "\n", attributes: built.1))
            }
        }
        return out
    }

    static func typingAttributes(for block: NoteBlock) -> [NSAttributedString.Key: Any] {
        paragraph(block, content: "").1
    }

    static func line(_ block: NoteBlock, inline: String) -> String {
        let indent = String(repeating: "  ", count: block.level)
        switch block {
        case .body: return escapeLineStart(inline)
        case .heading(let level): return String(repeating: "#", count: level) + " " + inline
        case .bullet: return indent + "- " + inline
        case .numbered(_, let number): return indent + "\(number). " + inline
        case .todo(_, let done): return indent + (done ? "- [x] " : "- [ ] ") + inline
        case .quote: return "> " + inline
        case .code: return inline
        case .rule: return "---"
        }
    }

    static func classify(_ line: String) -> (block: NoteBlock, content: String) {
        var indent = 0
        var index = line.startIndex
        while index < line.endIndex, line[index] == " " || line[index] == "\t" {
            indent += line[index] == "\t" ? 4 : 1
            index = line.index(after: index)
        }
        let rest = String(line[index...])
        let level = min(indent / 2, 4)

        if isRule(rest) { return (.rule, "") }
        if rest.hasPrefix("#") {
            let hashes = rest.prefix(while: { $0 == "#" }).count
            let after = rest.dropFirst(hashes)
            if hashes <= 6, after.isEmpty || after.first == " " {
                return (.heading(min(hashes, 3)), after.trimmingCharacters(in: .whitespaces))
            }
        }
        for bullet in ["- ", "* ", "+ "] {
            for (marker, done) in [("[ ]", false), ("[x]", true), ("[X]", true)] {
                let head = bullet + marker
                if rest == head { return (.todo(level, done), "") }
                if rest.hasPrefix(head + " ") { return (.todo(level, done), String(rest.dropFirst(head.count + 1))) }
            }
        }
        if rest.hasPrefix(todoPrefix) { return (.todo(level, false), String(rest.dropFirst(todoPrefix.count))) }
        if rest.hasPrefix(donePrefix) { return (.todo(level, true), String(rest.dropFirst(donePrefix.count))) }
        for bullet in ["- ", "* ", "+ ", bulletPrefix, "◦ ", "· "] where rest.hasPrefix(bullet) {
            return (.bullet(level), String(rest.dropFirst(bullet.count)))
        }
        if let number = numberPrefix(rest) {
            return (.numbered(level, number.value), String(rest.dropFirst(number.length)))
        }
        if rest.hasPrefix(">") {
            var content = rest.dropFirst()
            if content.first == " " { content = content.dropFirst() }
            return (.quote, String(content))
        }
        return (.body, line)
    }

    private static func numberPrefix(_ text: String) -> (value: Int, length: Int)? {
        let digits = text.prefix(while: { ("0"..."9").contains($0) })
        guard (1...3).contains(digits.count) else { return nil }
        let after = text.dropFirst(digits.count)
        guard let mark = after.first, mark == "." || mark == ")", after.dropFirst().first == " " else { return nil }
        return (Int(digits) ?? 1, digits.count + 2)
    }

    private static func isRule(_ text: String) -> Bool {
        let compact = text.filter { $0 != " " }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func trimmedLines(_ text: String) -> [String] {
        var lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines
    }

    private struct Base {
        var size = NoteStyle.bodySize
        var bold = false
        var mono = false
        var strike = false
        var color: NSColor = .labelColor
        var paragraph = NoteStyle.paragraph()
        var block: String?
        var level = 0
    }

    private static func listPrefix(_ block: NoteBlock) -> String {
        switch block {
        case .numbered(_, let number): return "\(number). "
        case .todo(_, let done): return done ? donePrefix : todoPrefix
        default: return bulletPrefix
        }
    }

    private static func paragraph(_ block: NoteBlock, content: String) -> (NSAttributedString, [NSAttributedString.Key: Any]) {
        var base = Base()
        base.block = block.tag
        base.level = block.level
        let out = NSMutableAttributedString()
        switch block {
        case .body:
            break
        case .heading(let level):
            base.size = NoteStyle.headingSize(level)
            base.bold = true
            base.paragraph = NoteStyle.paragraph(spacingBefore: level == 1 ? 6 : 4)
        case .bullet, .numbered, .todo:
            let prefix = listPrefix(block)
            let indent = CGFloat(block.level) * NoteStyle.listIndent
            base.paragraph = NoteStyle.paragraph(firstIndent: indent, headIndent: indent + prefixWidth(prefix))
            out.append(NSAttributedString(string: prefix, attributes: attributes(InlineTraits(), base)))
            if case .todo(_, true) = block {
                base.strike = true
                base.color = .secondaryLabelColor
            }
        case .quote:
            base.color = .secondaryLabelColor
            base.paragraph = NoteStyle.paragraph(firstIndent: NoteStyle.quoteIndent, headIndent: NoteStyle.quoteIndent)
        case .code:
            base.size = NoteStyle.codeSize
            base.mono = true
            out.append(NSAttributedString(string: content, attributes: attributes(InlineTraits(), base)))
            return (out, attributes(InlineTraits(), base))
        case .rule:
            base.color = .tertiaryLabelColor
            out.append(NSAttributedString(string: ruleText, attributes: attributes(InlineTraits(), base)))
            return (out, attributes(InlineTraits(), base))
        }
        let start = out.length
        let chars = Array(content)
        parse(chars, 0, chars.count, InlineTraits(), base, out)
        detectLinks(in: out, from: start)
        var newline = attributes(InlineTraits(), base)
        newline[.strikethroughStyle] = nil
        return (out, newline)
    }

    private static func prefixWidth(_ prefix: String) -> CGFloat {
        ceil((prefix as NSString).size(withAttributes: [.font: NoteStyle.font()]).width)
    }

    private static func attributes(_ traits: InlineTraits, _ base: Base) -> [NSAttributedString.Key: Any] {
        let mono = base.mono || traits.code
        let size = traits.code && !base.mono ? min(base.size, NoteStyle.codeSize) : base.size
        var attrs: [NSAttributedString.Key: Any] = [
            .font: NoteStyle.font(size: size, bold: base.bold || traits.bold, italic: traits.italic, mono: mono),
            .foregroundColor: base.color,
            .paragraphStyle: base.paragraph,
        ]
        if let block = base.block { attrs[.noteBlock] = block }
        if base.level > 0 { attrs[.noteLevel] = base.level }
        if base.strike || traits.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if traits.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if traits.highlight { attrs[.backgroundColor] = NoteStyle.highlight }
        if mono { attrs[.backgroundColor] = NoteStyle.codeBackground }
        if traits.code { attrs[.noteCode] = true }
        if let link = traits.link, !link.isEmpty { attrs[.link] = link }
        return attrs
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// 正文里直接写的 http(s) 地址也变成链接。
    private static func detectLinks(in text: NSMutableAttributedString, from start: Int) {
        guard let detector = linkDetector, text.length > start else { return }
        let ns = text.string as NSString
        let range = NSRange(location: start, length: text.length - start)
        for match in detector.matches(in: text.string, options: [], range: range) {
            let raw = ns.substring(with: match.range)
            let lower = raw.lowercased()
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { continue }
            var occupied = false
            text.enumerateAttributes(in: match.range) { attrs, _, stop in
                if attrs[.link] != nil || attrs[.noteCode] != nil || attrs[.noteBlock] as? String == "code" {
                    occupied = true
                    stop.pointee = true
                }
            }
            if !occupied {
                text.addAttribute(.link, value: raw, range: match.range)
            }
        }
    }

    // MARK: - 行内语法

    private enum SpanKind {
        case boldItalic
        case bold
        case italic
        case strike
        case highlight
        case underline
    }

    private struct Span {
        var contentStart: Int
        var contentEnd: Int
        var end: Int
        var kind: SpanKind
    }

    private static let delimiters: [(open: [Character], close: [Character], kind: SpanKind)] = [
        (Array("***"), Array("***"), .boldItalic),
        (Array("**"), Array("**"), .bold),
        (Array("~~"), Array("~~"), .strike),
        (Array("=="), Array("=="), .highlight),
        (Array("<u>"), Array("</u>"), .underline),
        (Array("*"), Array("*"), .italic),
    ]

    private static func parse(
        _ c: [Character],
        _ start: Int,
        _ end: Int,
        _ traits: InlineTraits,
        _ base: Base,
        _ out: NSMutableAttributedString
    ) {
        var buffer = ""
        func flush() {
            guard !buffer.isEmpty else { return }
            out.append(NSAttributedString(string: buffer, attributes: attributes(traits, base)))
            buffer = ""
        }
        var i = start
        while i < end {
            let ch = c[i]
            if ch == "\\", i + 1 < end, escapable.contains(c[i + 1]) {
                buffer.append(c[i + 1])
                i += 2
                continue
            }
            if ch == "`" {
                var ticks = 0
                while i + ticks < end, c[i + ticks] == "`" { ticks += 1 }
                if let close = backtickRun(c, ticks, from: i + ticks, to: end), close > i + ticks {
                    flush()
                    var content = String(c[(i + ticks)..<close])
                    if ticks > 1, content.count >= 2, content.hasPrefix(" "), content.hasSuffix(" ") {
                        content = String(content.dropFirst().dropLast())
                    }
                    var inner = traits
                    inner.code = true
                    out.append(NSAttributedString(string: content, attributes: attributes(inner, base)))
                    i = close + ticks
                } else {
                    buffer.append(String(repeating: "`", count: ticks))
                    i += ticks
                }
                continue
            }
            if ch == "[" || (ch == "!" && i + 1 < end && c[i + 1] == "["),
               let link = parseLink(c, ch == "!" ? i + 1 : i, end) {
                flush()
                var inner = traits
                inner.link = link.url
                if link.textEnd > link.textStart {
                    parse(c, link.textStart, link.textEnd, inner, base, out)
                } else {
                    out.append(NSAttributedString(string: link.url, attributes: attributes(inner, base)))
                }
                i = link.end
                continue
            }
            if "*~=<".contains(ch), let span = emphasis(c, i, end) {
                flush()
                var inner = traits
                switch span.kind {
                case .boldItalic:
                    inner.bold = true
                    inner.italic = true
                case .bold: inner.bold = true
                case .italic: inner.italic = true
                case .strike: inner.strike = true
                case .highlight: inner.highlight = true
                case .underline: inner.underline = true
                }
                parse(c, span.contentStart, span.contentEnd, inner, base, out)
                i = span.end
                continue
            }
            buffer.append(ch)
            i += 1
        }
        flush()
    }

    private static func matches(_ c: [Character], _ pattern: [Character], at index: Int, end: Int) -> Bool {
        guard index >= 0, index + pattern.count <= end else { return false }
        for (offset, ch) in pattern.enumerated() where c[index + offset] != ch {
            return false
        }
        return true
    }

    private static func backtickRun(_ c: [Character], _ count: Int, from start: Int, to end: Int) -> Int? {
        var k = start
        while k < end {
            if c[k] == "`" {
                var run = 0
                while k + run < end, c[k + run] == "`" { run += 1 }
                if run == count { return k }
                k += run
            } else {
                k += 1
            }
        }
        return nil
    }

    private static func emphasis(_ c: [Character], _ i: Int, _ end: Int) -> Span? {
        for delimiter in delimiters where matches(c, delimiter.open, at: i, end: end) {
            let contentStart = i + delimiter.open.count
            guard contentStart < end else { continue }
            let underline = delimiter.kind == .underline
            if !underline, c[contentStart].isWhitespace { continue }
            var k = contentStart + 1
            while k < end {
                if c[k] == "\\" {
                    k += 2
                    continue
                }
                if c[k] == "`", let close = backtickRun(c, 1, from: k + 1, to: end) {
                    k = close + 1
                    continue
                }
                if delimiter.kind == .italic, c[k] == "*", k + 1 < end, c[k + 1] == "*" {
                    k += 2
                    continue
                }
                if matches(c, delimiter.close, at: k, end: end), underline || !c[k - 1].isWhitespace {
                    return Span(contentStart: contentStart, contentEnd: k, end: k + delimiter.close.count, kind: delimiter.kind)
                }
                k += 1
            }
        }
        return nil
    }

    private static func parseLink(_ c: [Character], _ i: Int, _ end: Int) -> (textStart: Int, textEnd: Int, url: String, end: Int)? {
        guard i < end, c[i] == "[" else { return nil }
        var k = i + 1
        var depth = 0
        while k < end {
            if c[k] == "\\" {
                k += 2
                continue
            }
            if c[k] == "[" {
                depth += 1
            } else if c[k] == "]" {
                if depth == 0 { break }
                depth -= 1
            }
            k += 1
        }
        guard k + 1 < end, c[k + 1] == "(" else { return nil }
        var p = k + 2
        var parens = 0
        while p < end {
            if c[p] == "(" {
                parens += 1
            } else if c[p] == ")" {
                if parens == 0 { break }
                parens -= 1
            }
            p += 1
        }
        guard p < end else { return nil }
        var url = String(c[(k + 2)..<p]).trimmingCharacters(in: .whitespaces)
        if url.hasPrefix("<"), url.hasSuffix(">") {
            url = String(url.dropFirst().dropLast())
        } else if let space = url.firstIndex(of: " "), url[space...].contains("\"") {
            url = String(url[..<space])
        }
        guard !url.isEmpty else { return nil }
        return (i + 1, k, url, p + 1)
    }

    // MARK: - 富文本 → Markdown

    static func markdown(from text: NSAttributedString, source: Source = .own) -> String {
        var lines: [String] = []
        var inCode = false
        for paragraph in paragraphs(of: text, source: source) {
            if paragraph.block == .code {
                if !inCode {
                    lines.append("```")
                    inCode = true
                }
                lines.append(paragraph.inline)
                continue
            }
            if inCode {
                lines.append("```")
                inCode = false
            }
            lines.append(line(paragraph.block, inline: paragraph.inline))
        }
        if inCode { lines.append("```") }
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// 把每一段拆成段落类型和行内 Markdown。代码段的 inline 是原文。
    static func paragraphs(of text: NSAttributedString, source: Source = .own) -> [Paragraph] {
        let ns = text.string as NSString
        let baseSize = source == .pasted ? dominantSize(text) : NoteStyle.bodySize
        return paragraphRanges(ns).map { range in
            let detected = detectBlock(text, range, source: source, baseSize: baseSize)
            if detected.block == .code {
                return Paragraph(block: .code, inline: ns.substring(with: range))
            }
            if detected.block == .rule {
                return Paragraph(block: .rule, inline: "")
            }
            let ignoreBold: Bool
            if case .heading = detected.block { ignoreBold = true } else { ignoreBold = false }
            let ignoreStrike: Bool
            if case .todo(_, true) = detected.block { ignoreStrike = true } else { ignoreStrike = false }
            let inline = inlineMarkdown(text, detected.content, ignoreBold: ignoreBold, ignoreStrike: ignoreStrike, source: source)
            return Paragraph(block: detected.block, inline: inline)
        }
    }

    static func normalized(_ pasted: NSAttributedString) -> NSAttributedString {
        attributed(from: markdown(from: pasted, source: .pasted))
    }

    /// 复制到其他应用时用：去掉随深浅色变化的系统颜色，免得在别处变成白字。
    static func portable(_ text: NSAttributedString) -> NSAttributedString {
        let copy = NSMutableAttributedString(attributedString: text)
        let full = NSRange(location: 0, length: copy.length)
        copy.enumerateAttribute(.foregroundColor, in: full) { value, range, _ in
            guard let color = value as? NSColor else { return }
            if color == NSColor.labelColor || color == NSColor.textColor {
                copy.removeAttribute(.foregroundColor, range: range)
            } else if color == NSColor.secondaryLabelColor {
                copy.addAttribute(.foregroundColor, value: NSColor(white: 0.45, alpha: 1), range: range)
            } else if color == NSColor.tertiaryLabelColor {
                copy.addAttribute(.foregroundColor, value: NSColor(white: 0.62, alpha: 1), range: range)
            }
        }
        copy.enumerateAttribute(.backgroundColor, in: full) { value, range, _ in
            guard let color = value as? NSColor,
                  (color.usingColorSpace(.sRGB)?.saturationComponent ?? 0) < 0.2 else { return }
            copy.addAttribute(.backgroundColor, value: NSColor(white: 0.93, alpha: 1), range: range)
        }
        for key in [NSAttributedString.Key.noteBlock, .noteLevel, .noteCode] {
            copy.removeAttribute(key, range: full)
        }
        return copy
    }

    private static func paragraphRanges(_ ns: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var location = 0
        let length = ns.length
        while location < length {
            var end = location
            while end < length, !isTerminator(ns.character(at: end)) {
                end += 1
            }
            ranges.append(NSRange(location: location, length: end - location))
            if end + 1 < length, ns.character(at: end) == 0x0D, ns.character(at: end + 1) == 0x0A {
                end += 1
            }
            location = end + 1
        }
        return ranges
    }

    static func isTerminator(_ ch: unichar) -> Bool {
        ch == 0x0A || ch == 0x0D || ch == 0x2028 || ch == 0x2029
    }

    private static func detectBlock(
        _ text: NSAttributedString,
        _ range: NSRange,
        source: Source,
        baseSize: CGFloat
    ) -> (block: NoteBlock, content: NSRange) {
        let ns = text.string as NSString
        let probe = min(range.location, max(0, text.length - 1))
        let attrs = text.length > 0 ? text.attributes(at: probe, effectiveRange: nil) : [:]
        let tag = attrs[.noteBlock] as? String
        let string = ns.substring(with: range)

        if let list = listInfo(string, tag: tag, level: attrs[.noteLevel] as? Int ?? 0, source: source,
                               style: attrs[.paragraphStyle] as? NSParagraphStyle) {
            let content = NSRange(location: range.location + list.prefix, length: range.length - list.prefix)
            return (list.block, content)
        }
        if range.length == 0 {
            return (tag == "code" ? .code : .body, range)
        }
        switch tag {
        case "h1": return (.heading(1), range)
        case "h2": return (.heading(2), range)
        case "h3": return (.heading(3), range)
        case "quote": return (.quote, range)
        case "code": return (.code, range)
        case "rule": return (.rule, range)
        default: break
        }
        if string.allSatisfy({ $0 == "⎯" }) { return (.rule, range) }
        if source == .pasted {
            if allMono(text, range) { return (.code, range) }
            if let level = headingLevel(text, range, baseSize) { return (.heading(level), range) }
        }
        return (.body, range)
    }

    private static func listInfo(
        _ string: String,
        tag: String?,
        level: Int,
        source: Source,
        style: NSParagraphStyle?
    ) -> (block: NoteBlock, prefix: Int)? {
        var level = level
        if source == .pasted, let lists = style?.textLists, let list = lists.last {
            level = min(lists.count - 1, 4)
            if let markerEnd = pastedMarkerEnd(string) {
                let marker = (string as NSString).substring(to: markerEnd).trimmingCharacters(in: .whitespaces)
                switch list.markerFormat {
                case .box: return (.todo(level, false), markerEnd)
                case .check: return (.todo(level, true), markerEnd)
                case .decimal, .lowercaseAlpha, .uppercaseAlpha, .lowercaseRoman, .uppercaseRoman,
                     .octal, .lowercaseHexadecimal, .uppercaseHexadecimal:
                    let digits = marker.filter { ("0"..."9").contains($0) }
                    return (.numbered(level, Int(digits) ?? 1), markerEnd)
                default:
                    return (.bullet(level), markerEnd)
                }
            }
        }
        let prefixes: [(String, NoteBlock)] = [
            (bulletPrefix, .bullet(level)),
            ("◦ ", .bullet(level)),
            ("· ", .bullet(level)),
            (todoPrefix, .todo(level, false)),
            (donePrefix, .todo(level, true)),
        ]
        for (prefix, block) in prefixes where string.hasPrefix(prefix) {
            return (block, (prefix as NSString).length)
        }
        if tag == "numbered" || source == .pasted, let number = numberPrefix(string) {
            return (.numbered(level, number.value), number.length)
        }
        return nil
    }

    /// 从网页或文档粘贴的列表，段首带着“\t符号\t”。
    private static func pastedMarkerEnd(_ string: String) -> Int? {
        let ns = string as NSString
        var index = 0
        if ns.length > 0, ns.character(at: 0) == 0x09 { index = 1 }
        let limit = min(ns.length, index + 12)
        while index < limit {
            if ns.character(at: index) == 0x09 { return index + 1 }
            index += 1
        }
        return nil
    }

    private static func dominantSize(_ text: NSAttributedString) -> CGFloat {
        var counts: [CGFloat: Int] = [:]
        let ns = text.string as NSString
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let font = value as? NSFont else { return }
            let visible = ns.substring(with: range).filter { !$0.isWhitespace }.count
            guard visible > 0 else { return }
            counts[(font.pointSize * 2).rounded() / 2, default: 0] += visible
        }
        return counts.max(by: { $0.value < $1.value })?.key ?? NoteStyle.bodySize
    }

    private static func allMono(_ text: NSAttributedString, _ range: NSRange) -> Bool {
        var visible = 0
        var mono = true
        let ns = text.string as NSString
        text.enumerateAttribute(.font, in: range) { value, sub, stop in
            let count = ns.substring(with: sub).filter { !$0.isWhitespace }.count
            guard count > 0 else { return }
            visible += count
            if let font = value as? NSFont, NoteStyle.isMono(font) { return }
            mono = false
            stop.pointee = true
        }
        return mono && visible > 0
    }

    private static func headingLevel(_ text: NSAttributedString, _ range: NSRange, _ base: CGFloat) -> Int? {
        var size: CGFloat = 0
        var visible = 0
        var allBold = true
        let ns = text.string as NSString
        text.enumerateAttribute(.font, in: range) { value, sub, _ in
            guard let font = value as? NSFont else { return }
            let count = ns.substring(with: sub).filter { !$0.isWhitespace }.count
            guard count > 0 else { return }
            visible += count
            size = max(size, font.pointSize)
            if !NoteStyle.isBold(font) { allBold = false }
        }
        guard visible > 0, visible <= 120, base > 0 else { return nil }
        let ratio = size / base
        if ratio >= 1.45 { return 1 }
        if ratio >= 1.2 { return 2 }
        if ratio >= 1.07, allBold { return 3 }
        return nil
    }

    private static func isHighlight(_ color: NSColor?, source: Source) -> Bool {
        guard let color, let rgb = color.usingColorSpace(.sRGB), rgb.alphaComponent > 0.12 else { return false }
        if source == .own { return rgb.saturationComponent > 0.2 }
        return rgb.saturationComponent > 0.25 && rgb.brightnessComponent > 0.35
    }

    private static func inlineMarkdown(
        _ text: NSAttributedString,
        _ range: NSRange,
        ignoreBold: Bool,
        ignoreStrike: Bool,
        source: Source
    ) -> String {
        guard range.length > 0 else { return "" }
        let ns = text.string as NSString
        var segments: [(String, InlineTraits)] = []
        text.enumerateAttributes(in: range) { attrs, sub, _ in
            let piece = ns.substring(with: sub)
            var traits = InlineTraits()
            let font = attrs[.font] as? NSFont
            if attrs[.noteCode] != nil || (source == .pasted && font.map(NoteStyle.isMono) == true) {
                traits.code = true
            } else {
                if let font {
                    traits.bold = !ignoreBold && NoteStyle.isBold(font)
                    traits.italic = NoteStyle.isItalic(font)
                }
                traits.strike = !ignoreStrike && (attrs[.strikethroughStyle] as? Int ?? 0) != 0
                traits.underline = attrs[.link] == nil && (attrs[.underlineStyle] as? Int ?? 0) != 0
                traits.highlight = isHighlight(attrs[.backgroundColor] as? NSColor, source: source)
            }
            if let url = attrs[.link] as? URL {
                traits.link = url.absoluteString
            } else if let link = attrs[.link] as? String {
                traits.link = link
            }
            if traits.link == piece { traits.link = nil }
            segments.append((piece, traits))
        }
        return emit(segments)
    }

    private enum Marker: Equatable {
        case link(String)
        case bold
        case italic
        case strike
        case highlight
        case underline

        var open: String {
            switch self {
            case .link: return "["
            case .bold: return "**"
            case .italic: return "*"
            case .strike: return "~~"
            case .highlight: return "=="
            case .underline: return "<u>"
            }
        }

        var close: String {
            switch self {
            case .link(let url): return url.contains(" ") ? "](<\(url)>)" : "](\(url))"
            case .bold: return "**"
            case .italic: return "*"
            case .strike: return "~~"
            case .highlight: return "=="
            case .underline: return "</u>"
            }
        }
    }

    private static func markers(for traits: InlineTraits) -> [Marker] {
        var list: [Marker] = []
        if let link = traits.link { list.append(.link(link)) }
        if traits.bold { list.append(.bold) }
        if traits.italic { list.append(.italic) }
        if traits.strike { list.append(.strike) }
        if traits.highlight { list.append(.highlight) }
        if traits.underline { list.append(.underline) }
        return list
    }

    private static func emit(_ segments: [(String, InlineTraits)]) -> String {
        var merged: [(String, InlineTraits)] = []
        for segment in segments where !segment.0.isEmpty {
            if let last = merged.last, last.1 == segment.1 {
                merged[merged.count - 1].0 += segment.0
            } else {
                merged.append(segment)
            }
        }
        var out = ""
        var open: [Marker] = []
        var pending = ""
        func transition(to wanted: [Marker]) {
            var keep = 0
            while keep < open.count, keep < wanted.count, open[keep] == wanted[keep] { keep += 1 }
            while open.count > keep { out += open.removeLast().close }
            out += pending
            pending = ""
            for marker in wanted.dropFirst(keep) {
                out += marker.open
                open.append(marker)
            }
        }
        for (text, traits) in merged {
            if traits.code {
                transition(to: traits.link.map { [Marker.link($0)] } ?? [])
                out += text.contains("`") ? "`` \(text) ``" : "`\(text)`"
                continue
            }
            let lead = text.prefix(while: { $0 == " " || $0 == "\t" })
            let afterLead = text.dropFirst(lead.count)
            let trail = String(afterLead.reversed().prefix(while: { $0 == " " || $0 == "\t" }))
            let core = String(afterLead.dropLast(trail.count))
            if core.isEmpty {
                pending += text
                continue
            }
            pending += lead
            transition(to: markers(for: traits))
            out += escape(core)
            pending = trail
        }
        while let marker = open.popLast() { out += marker.close }
        return out + pending
    }

    private static func escape(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        for (index, ch) in chars.enumerated() {
            switch ch {
            case "\\", "*", "`":
                out.append("\\")
            case "~", "=":
                if index + 1 < chars.count, chars[index + 1] == ch { out.append("\\") }
            case "<":
                let rest = String(chars[(index + 1)...].prefix(3))
                if rest.hasPrefix("u>") || rest.hasPrefix("/u>") { out.append("\\") }
            default:
                break
            }
            out.append(ch)
        }
        return out
    }

    /// 正文恰好以 Markdown 记号开头时加反斜杠，免得再次打开时变成标题或列表。
    private static func escapeLineStart(_ line: String) -> String {
        guard classify(line).block != .body,
              let first = line.firstIndex(where: { $0 != " " && $0 != "\t" }) else { return line }
        var copy = line
        if ("0"..."9").contains(line[first]),
           let mark = line[first...].firstIndex(where: { $0 == "." || $0 == ")" }) {
            copy.insert("\\", at: mark)
        } else {
            copy.insert("\\", at: first)
        }
        return copy
    }
}
