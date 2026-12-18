import AppKit

/// 文字卡片里的编辑器。格式命令直接作用在 Markdown 段落上，所以存下来的内容总能读回同样的样子。
@MainActor
final class NoteTextView: NSTextView {
    weak var owner: NoteTextItemView?
    private var forwardingDrag = false

    private enum Inline {
        case bold
        case italic
        case underline
        case strike
        case highlight
        case code
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { owner?.setEditing(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { owner?.setEditing(false) }
        return accepted
    }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let owner {
            forwardingDrag = true
            owner.canvas?.itemMouseDown(owner, event: event)
            return
        }
        if toggleTodo(at: event) { return }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if forwardingDrag {
            owner?.canvas?.itemMouseDragged(event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if forwardingDrag, let owner {
            forwardingDrag = false
            owner.canvas?.itemMouseUp(owner, event: event)
            return
        }
        super.mouseUp(with: event)
    }

    // MARK: - 剪贴板

    override func copy(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0, let storage = textStorage else {
            super.copy(sender)
            return
        }
        NoteClipboard.write(text: storage.attributedSubstring(from: range))
    }

    override func cut(_ sender: Any?) {
        let range = selectedRange()
        guard range.length > 0, let storage = textStorage else {
            super.cut(sender)
            return
        }
        NoteClipboard.write(text: storage.attributedSubstring(from: range))
        replace(range, with: NSAttributedString(string: ""), caret: range.location)
    }

    override func paste(_ sender: Any?) {
        guard let content = NoteClipboard.read(NSPasteboard.general) else {
            super.paste(sender)
            return
        }
        switch content {
        case .images(let images):
            if let owner { owner.canvas?.pasteImages(images, from: owner) }
        case .text(let text, let images):
            let range = selectedRange()
            replace(range, with: text, caret: range.location + text.length)
            if !images.isEmpty, let owner { owner.canvas?.pasteImages(images, from: owner) }
        }
    }

    override func pasteAsRichText(_ sender: Any?) {
        paste(sender)
    }

    // MARK: - 撤销

    @objc func undo(_ sender: Any?) {
        undoManager?.undo()
    }

    @objc func redo(_ sender: Any?) {
        undoManager?.redo()
    }

    // MARK: - 输入时的 Markdown 快捷写法

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        let typed = (string as? String) ?? (string as? NSAttributedString)?.string
        if typed == " " { applyMarkdownShortcut() }
    }

    override func insertNewline(_ sender: Any?) {
        guard let storage = textStorage, selectedRange().length == 0 else {
            super.insertNewline(sender)
            return
        }
        let caret = selectedRange().location
        let paragraph = contentRange(of: (storage.string as NSString).paragraphRange(for: NSRange(location: caret, length: 0)))
        guard let info = NoteMarkdown.paragraphs(of: storage.attributedSubstring(from: paragraph)).first else {
            super.insertNewline(sender)
            return
        }
        let empty = info.inline.trimmingCharacters(in: .whitespaces).isEmpty
        switch info.block {
        case .bullet, .numbered, .todo, .quote:
            if empty {
                // 空的列表项再按一次回车，结束列表
                replace(paragraph, with: NoteMarkdown.attributed(lines: [""]), caret: paragraph.location)
                typingAttributes = NoteStyle.bodyAttributes
                return
            }
            super.insertNewline(sender)
            let next: NoteBlock
            switch info.block {
            case .numbered(let level, let number): next = .numbered(level, number + 1)
            case .todo(let level, _): next = .todo(level, false)
            case .bullet(let level): next = .bullet(level)
            default: return
            }
            let prefix = NoteMarkdown.attributed(lines: [NoteMarkdown.line(next, inline: "")])
            let at = selectedRange().location
            replace(NSRange(location: at, length: 0), with: prefix, caret: at + prefix.length)
            typingAttributes = NoteMarkdown.typingAttributes(for: next)
        case .heading:
            super.insertNewline(sender)
            typingAttributes = NoteStyle.bodyAttributes
        case .code where empty:
            replace(paragraph, with: NoteMarkdown.attributed(lines: [""]), caret: paragraph.location)
            typingAttributes = NoteStyle.bodyAttributes
        default:
            super.insertNewline(sender)
        }
    }

    private func applyMarkdownShortcut() {
        guard let storage = textStorage else { return }
        let caret = selectedRange().location
        let ns = storage.string as NSString
        let paragraph = contentRange(of: ns.paragraphRange(for: NSRange(location: caret, length: 0)))
        let headLength = caret - paragraph.location
        guard (2...5).contains(headLength),
              storage.attribute(.noteBlock, at: paragraph.location, effectiveRange: nil) == nil else { return }
        let head = ns.substring(with: NSRange(location: paragraph.location, length: headLength))
        let block: NoteBlock
        switch head {
        case "- ", "* ", "+ ": block = .bullet(0)
        case "[] ", "[ ] ": block = .todo(0, false)
        case "# ": block = .heading(1)
        case "## ": block = .heading(2)
        case "### ": block = .heading(3)
        case "> ": block = .quote
        default:
            let digits = head.dropLast(2)
            guard head.hasSuffix(". "), !digits.isEmpty, digits.allSatisfy({ ("0"..."9").contains($0) }) else { return }
            block = .numbered(0, Int(digits) ?? 1)
        }
        let rest = NSRange(location: caret, length: NSMaxRange(paragraph) - caret)
        let inline = NoteMarkdown.paragraphs(of: storage.attributedSubstring(from: rest)).first?.inline ?? ""
        let replacement = NoteMarkdown.attributed(lines: [NoteMarkdown.line(block, inline: inline)])
        breakUndoCoalescing()
        let prefixLength = replacement.length - (storage.attributedSubstring(from: rest).length)
        replace(paragraph, with: replacement, caret: paragraph.location + max(0, prefixLength))
        typingAttributes = NoteMarkdown.typingAttributes(for: block)
        breakUndoCoalescing()
    }

    // MARK: - 待办勾选

    private func toggleTodo(at event: NSEvent) -> Bool {
        guard let manager = layoutManager, let container = textContainer, let storage = textStorage, storage.length > 0 else {
            return false
        }
        let point = convert(event.locationInWindow, from: nil)
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = manager.glyphIndex(for: local, in: container)
        let index = manager.characterIndexForGlyph(at: glyph)
        guard index < storage.length else { return false }
        let ns = storage.string as NSString
        let character = ns.substring(with: NSRange(location: index, length: 1))
        guard character == "☐" || character == "☑" else { return false }
        let paragraph = contentRange(of: ns.paragraphRange(for: NSRange(location: index, length: 0)))
        guard paragraph.location == index else { return false }
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard rect.insetBy(dx: -3, dy: -2).contains(local),
              let info = NoteMarkdown.paragraphs(of: storage.attributedSubstring(from: paragraph)).first,
              case .todo(let level, let done) = info.block else { return false }
        let caret = selectedRange()
        let replacement = NoteMarkdown.attributed(lines: [NoteMarkdown.line(.todo(level, !done), inline: info.inline)])
        replace(paragraph, with: replacement, caret: nil)
        setSelectedRange(NSRange(location: min(caret.location, storage.length), length: 0))
        return true
    }

    // MARK: - 格式命令

    @objc func noteHeading1(_ sender: Any?) { applyBlock(.heading(1)) }
    @objc func noteHeading2(_ sender: Any?) { applyBlock(.heading(2)) }
    @objc func noteHeading3(_ sender: Any?) { applyBlock(.heading(3)) }
    @objc func noteBody(_ sender: Any?) { applyBlock(.body) }
    @objc func noteBulletList(_ sender: Any?) { applyBlock(.bullet(0)) }
    @objc func noteNumberedList(_ sender: Any?) { applyBlock(.numbered(0, 1)) }
    @objc func noteTodoList(_ sender: Any?) { applyBlock(.todo(0, false)) }
    @objc func noteQuote(_ sender: Any?) { applyBlock(.quote) }
    @objc func noteBold(_ sender: Any?) { toggle(.bold) }
    @objc func noteItalic(_ sender: Any?) { toggle(.italic) }
    @objc func noteUnderline(_ sender: Any?) { toggle(.underline) }
    @objc func noteStrikethrough(_ sender: Any?) { toggle(.strike) }
    @objc func noteHighlight(_ sender: Any?) { toggle(.highlight) }
    @objc func noteInlineCode(_ sender: Any?) { toggle(.code) }

    @objc func noteClearFormatting(_ sender: Any?) {
        guard let storage = textStorage else { return }
        let range = selectedRange()
        guard range.length > 0 else {
            typingAttributes = NoteStyle.bodyAttributes
            return
        }
        guard shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.enumerateAttributes(in: range) { attrs, sub, _ in
            var clean: [NSAttributedString.Key: Any] = [:]
            for key in [NSAttributedString.Key.paragraphStyle, .noteBlock, .noteLevel, .foregroundColor] {
                clean[key] = attrs[key]
            }
            clean[.font] = baseFont(for: attrs[.noteBlock] as? String)
            storage.setAttributes(clean, range: sub)
        }
        storage.endEditing()
        didChangeText()
        setSelectedRange(range)
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return super.validateMenuItem(menuItem) }
        if action == #selector(undo(_:)) { return undoManager?.canUndo ?? false }
        if action == #selector(redo(_:)) { return undoManager?.canRedo ?? false }
        let inline: [Selector: Inline] = [
            #selector(noteBold(_:)): .bold,
            #selector(noteItalic(_:)): .italic,
            #selector(noteUnderline(_:)): .underline,
            #selector(noteStrikethrough(_:)): .strike,
            #selector(noteHighlight(_:)): .highlight,
            #selector(noteInlineCode(_:)): .code,
        ]
        if let trait = inline[action] {
            menuItem.state = selectionHas(trait) ? .on : .off
            return isEditable
        }
        let blocks: [Selector: (NoteBlock) -> Bool] = [
            #selector(noteHeading1(_:)): { $0 == .heading(1) },
            #selector(noteHeading2(_:)): { $0 == .heading(2) },
            #selector(noteHeading3(_:)): { $0 == .heading(3) },
            #selector(noteBody(_:)): { $0 == .body },
            #selector(noteBulletList(_:)): { if case .bullet = $0 { return true } else { return false } },
            #selector(noteNumberedList(_:)): { if case .numbered = $0 { return true } else { return false } },
            #selector(noteTodoList(_:)): { if case .todo = $0 { return true } else { return false } },
            #selector(noteQuote(_:)): { $0 == .quote },
        ]
        if let test = blocks[action] {
            menuItem.state = currentBlock().map(test) == true ? .on : .off
            return isEditable
        }
        if action == #selector(noteClearFormatting(_:)) { return isEditable }
        return super.validateMenuItem(menuItem)
    }

    private func currentBlock() -> NoteBlock? {
        guard let storage = textStorage else { return nil }
        let paragraph = contentRange(of: (storage.string as NSString).paragraphRange(for: NSRange(location: selectedRange().location, length: 0)))
        return NoteMarkdown.paragraphs(of: storage.attributedSubstring(from: paragraph)).first?.block
    }

    private func applyBlock(_ target: NoteBlock) {
        guard let storage = textStorage else { return }
        let range = contentRange(of: (storage.string as NSString).paragraphRange(for: selectedRange()))
        let paragraphs = NoteMarkdown.paragraphs(of: storage.attributedSubstring(from: range))
        let allSame = paragraphs.allSatisfy { sameKind($0.block, target) }
        var number = 1
        let lines = paragraphs.map { paragraph -> String in
            var block = allSame ? NoteBlock.body : target
            switch block {
            case .bullet: block = .bullet(paragraph.block.level)
            case .todo: block = .todo(paragraph.block.level, false)
            case .numbered:
                block = .numbered(paragraph.block.level, number)
                number += 1
            default: break
            }
            let inline = paragraph.block == .code ? paragraph.inline.trimmingCharacters(in: .whitespaces) : paragraph.inline
            return NoteMarkdown.line(block, inline: inline)
        }
        let replacement = NoteMarkdown.attributed(lines: lines)
        replace(range, with: replacement, caret: range.location + replacement.length)
        typingAttributes = NoteMarkdown.typingAttributes(for: allSame ? .body : target)
    }

    private func sameKind(_ a: NoteBlock, _ b: NoteBlock) -> Bool {
        switch (a, b) {
        case (.bullet, .bullet), (.numbered, .numbered), (.todo, .todo): return true
        default: return a == b
        }
    }

    private func toggle(_ trait: Inline) {
        guard let storage = textStorage else { return }
        let range = selectedRange()
        if range.length == 0 {
            typingAttributes = toggled(typingAttributes, trait, on: !has(typingAttributes, trait))
            return
        }
        let turnOn = !selectionHas(trait)
        guard shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.enumerateAttributes(in: range) { attrs, sub, _ in
            storage.setAttributes(toggled(attrs, trait, on: turnOn), range: sub)
        }
        storage.endEditing()
        didChangeText()
        setSelectedRange(range)
    }

    private func selectionHas(_ trait: Inline) -> Bool {
        guard let storage = textStorage else { return false }
        let range = selectedRange()
        if range.length == 0 { return has(typingAttributes, trait) }
        var all = true
        storage.enumerateAttributes(in: range) { attrs, _, stop in
            if !has(attrs, trait) {
                all = false
                stop.pointee = true
            }
        }
        return all
    }

    private func has(_ attrs: [NSAttributedString.Key: Any], _ trait: Inline) -> Bool {
        let font = attrs[.font] as? NSFont ?? NoteStyle.font()
        switch trait {
        case .bold: return NoteStyle.isBold(font)
        case .italic: return NoteStyle.isItalic(font)
        case .underline: return (attrs[.underlineStyle] as? Int ?? 0) != 0
        case .strike: return (attrs[.strikethroughStyle] as? Int ?? 0) != 0
        case .highlight: return attrs[.noteCode] == nil && attrs[.backgroundColor] != nil
        case .code: return attrs[.noteCode] != nil
        }
    }

    private func toggled(_ attrs: [NSAttributedString.Key: Any], _ trait: Inline, on: Bool) -> [NSAttributedString.Key: Any] {
        var attrs = attrs
        let font = attrs[.font] as? NSFont ?? NoteStyle.font()
        let block = attrs[.noteBlock] as? String
        switch trait {
        case .bold:
            attrs[.font] = NoteStyle.font(size: font.pointSize, bold: on, italic: NoteStyle.isItalic(font), mono: NoteStyle.isMono(font))
        case .italic:
            attrs[.font] = NoteStyle.font(size: font.pointSize, bold: NoteStyle.isBold(font), italic: on, mono: NoteStyle.isMono(font))
        case .underline:
            attrs[.underlineStyle] = on ? NSUnderlineStyle.single.rawValue : nil
        case .strike:
            attrs[.strikethroughStyle] = on ? NSUnderlineStyle.single.rawValue : nil
        case .highlight:
            attrs[.noteCode] = nil
            attrs[.backgroundColor] = on ? NoteStyle.highlight : nil
            if !on || NoteStyle.isMono(font) { attrs[.font] = baseFont(for: block) }
        case .code:
            if on {
                attrs[.noteCode] = true
                attrs[.font] = NoteStyle.font(size: min(font.pointSize, NoteStyle.codeSize), mono: true)
                attrs[.backgroundColor] = NoteStyle.codeBackground
            } else {
                attrs[.noteCode] = nil
                attrs[.font] = baseFont(for: block)
                attrs[.backgroundColor] = nil
            }
        }
        return attrs
    }

    private func baseFont(for block: String?) -> NSFont {
        switch block {
        case "h1": return NoteStyle.font(size: NoteStyle.headingSize(1), bold: true)
        case "h2": return NoteStyle.font(size: NoteStyle.headingSize(2), bold: true)
        case "h3": return NoteStyle.font(size: NoteStyle.headingSize(3), bold: true)
        case "code": return NoteStyle.font(size: NoteStyle.codeSize, mono: true)
        default: return NoteStyle.font()
        }
    }

    // MARK: - 工具

    private func contentRange(of paragraph: NSRange) -> NSRange {
        guard let storage = textStorage else { return paragraph }
        let ns = storage.string as NSString
        var range = paragraph
        while range.length > 0, NoteMarkdown.isTerminator(ns.character(at: NSMaxRange(range) - 1)) {
            range.length -= 1
        }
        return range
    }

    private func replace(_ range: NSRange, with text: NSAttributedString, caret: Int?) {
        guard let storage = textStorage, shouldChangeText(in: range, replacementString: text.string) else { return }
        storage.replaceCharacters(in: range, with: text)
        didChangeText()
        if let caret {
            setSelectedRange(NSRange(location: min(max(0, caret), storage.length), length: 0))
        }
    }
}
