import Foundation

/// 把整段文本/长文档分段翻译，保持 Markdown、HTML、纯文本的结构与换行。
@MainActor
enum DocumentTranslator {
    private static let maxChunkCharacters = 4000

    private struct Unit {
        let text: String
        let separatorAfter: String
        let skip: Bool
    }

    private struct Chunk {
        var text: String
        let separatorAfter: String
        let translatable: Bool
    }

    private struct PreparedDocument {
        let leading: String
        let chunks: [Chunk]
    }

    private struct Piece {
        let text: String
        let separator: String
    }

    static func translate(
        text: String,
        source: TranslationLanguage?,
        target: TranslationLanguage,
        format: TranslationFormat,
        endpoint: AIEndpoint,
        onProgress: @escaping (Int, Int) -> Void,
        onPartial: ((String) -> Void)? = nil
    ) async throws -> String {
        try await translate(
            text: text,
            source: source,
            target: target,
            format: format,
            backend: .openAI(endpoint: endpoint, allowHTTP: AISettings.allowHTTP, isDedicated: false),
            onProgress: onProgress,
            onPartial: onPartial
        )
    }

    private static func maxCharacters(for backend: TranslationBackend) -> Int {
        switch backend {
        case .machine(let config):
            switch config.provider {
            case .baidu: return 1800
            case .youdao: return 3000
            default: return maxChunkCharacters
            }
        case .openAI:
            return maxChunkCharacters
        }
    }

    static func translate(
        text: String,
        source: TranslationLanguage?,
        target: TranslationLanguage,
        format: TranslationFormat,
        backend: TranslationBackend,
        onProgress: @escaping (Int, Int) -> Void,
        onPartial: ((String) -> Void)? = nil
    ) async throws -> String {
        guard !text.isEmpty else { return text }
        let chunkLimit = maxCharacters(for: backend)
        let prepared = prepare(text, format: format, maxCharacters: chunkLimit)
        let total = prepared.chunks.filter(\.translatable).count
        guard total > 0 else { return text }

        var translated: [Int: String] = [:]
        var current = 0
        for (index, chunk) in prepared.chunks.enumerated() {
            try Task.checkCancellation()
            if !chunk.translatable {
                translated[index] = chunk.text
                if let onPartial {
                    onPartial(renderPrefix(prepared: prepared, translated: translated, through: index, currentText: nil))
                }
                continue
            }
            current += 1
            onProgress(current, total)
            let leading = String(chunk.text.prefix { $0.isWhitespace && $0 != "\n" && $0 != "\r" })
            let trailing = String(chunk.text.reversed().prefix { $0.isWhitespace && $0 != "\n" && $0 != "\r" }.reversed())
            let core: String
            switch backend {
            case .openAI(let endpoint, let allowHTTP, _):
                let prompt = makePrompt(
                    source: source,
                    target: target,
                    format: format,
                    chunkIndex: current,
                    chunkCount: total
                )
                let messages: [AIMessage] = [
                    .system(prompt),
                    .user([.text(chunk.text)]),
                ]
                var streamed = ""
                var gotChunk = false
                do {
                    for try await delta in AIClient.stream(endpoint: endpoint, messages: messages, allowHTTP: allowHTTP) {
                        try Task.checkCancellation()
                        streamed += delta
                        gotChunk = true
                        if let onPartial {
                            let partialCore = streamed.trimmingCharacters(in: .newlines)
                            onPartial(renderPrefix(
                                prepared: prepared,
                                translated: translated,
                                through: index,
                                currentText: leading + partialCore
                            ))
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if gotChunk { throw error }
                    streamed = try await AIClient.complete(endpoint: endpoint, messages: messages, allowHTTP: allowHTTP)
                }
                core = streamed.trimmingCharacters(in: .whitespacesAndNewlines)
            case .machine(let config):
                if current > 1, config.provider == .baidu {
                    try await Task.sleep(nanoseconds: 1_050_000_000)
                } else if current > 1, config.provider == .youdao {
                    try await Task.sleep(nanoseconds: 350_000_000)
                }
                let inner = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let result = try await TranslationClient.translate(
                    text: inner,
                    source: source,
                    target: target,
                    config: config,
                    isHTML: format == .html
                )
                let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
                core = format == .markdown ? restoreMarkdownPrefixes(source: inner, translated: trimmed) : trimmed
            }
            try Task.checkCancellation()
            guard !core.isEmpty else { throw AIError.emptyReply }
            translated[index] = leading + core + trailing
            if let onPartial {
                onPartial(renderPrefix(prepared: prepared, translated: translated, through: index, currentText: nil))
            }
        }

        var output = prepared.leading
        for (index, chunk) in prepared.chunks.enumerated() {
            output += translated[index] ?? chunk.text
            output += chunk.separatorAfter
        }
        return output
    }

    private static func renderPrefix(
        prepared: PreparedDocument,
        translated: [Int: String],
        through limitIndex: Int,
        currentText: String?
    ) -> String {
        var output = prepared.leading
        for index in 0...limitIndex {
            let chunk = prepared.chunks[index]
            if index == limitIndex, let currentText {
                output += currentText
                continue
            }
            output += translated[index] ?? chunk.text
            if index < limitIndex {
                output += chunk.separatorAfter
            }
        }
        return output
    }

    private static func makePrompt(
        source: TranslationLanguage?,
        target: TranslationLanguage,
        format: TranslationFormat,
        chunkIndex: Int,
        chunkCount: Int
    ) -> String {
        var parts: [String] = []
        parts.append("你是专业翻译助手。请把用户提供的文本翻译成\(target.prompt)。")
        if let source {
            parts.append("源语言是\(source.prompt)，请确保准确理解后再翻译。")
        } else {
            parts.append("请先自动识别源语言，再准确翻译。")
        }
        switch format {
        case .markdown:
            parts.append("输入是 Markdown 文档。请严格保留原有 Markdown 格式和结构：标题的 #、列表符号和编号、缩进、粗体/斜体标记、链接和图片地址、引用 >、分隔线、表格的竖线和分隔行、代码块围栏及其中的代码、行内代码、HTML 标签等都保持原样；只翻译自然语言正文。表格必须保持相同的行数和列数，段落之间空行数量不变。")
        case .html:
            parts.append("输入是 HTML 文档。请严格保留所有 HTML 标签、属性、类名、ID、链接地址、图片地址、脚本、样式和注释不变，只翻译标签之间的自然语言文本；保持原有的标签嵌套、换行和空白结构，不要新增或删除标签，不要改变属性值。")
        case .plain, .auto:
            parts.append("输入是纯文本。请严格保留原有段落分段、换行、空行、缩进、列表符号、编号、制表符或空格对齐的表格列，以及 {name}、%s、{{var}} 这类占位符不变；只翻译自然语言内容。")
        }
        parts.append("无论输入是什么格式，都只输出翻译后的正文本身：不要解释、不要总结、不要添加“译文：”等前缀，也不要给整个输出额外加上代码块围栏。")
        if chunkCount > 1 {
            parts.append("这是一篇长文档的第 \(chunkIndex)/\(chunkCount) 段，请只翻译本段并保持本段的原有格式、换行和空行，不要补充上下文或合并段落。")
        }
        return parts.joined(separator: "\n")
    }

    private static func prepare(_ text: String, format: TranslationFormat, maxCharacters: Int) -> PreparedDocument {
        let ns = text as NSString
        let lines = text.components(separatedBy: "\n")
        var lineStarts: [Int] = []
        var offset = 0
        for line in lines {
            lineStarts.append(offset)
            offset += (line as NSString).length + 1
        }

        var isContent = Array(repeating: false, count: lines.count)
        var inFence = false
        var fenceMarker = ""
        let tracksMarkdownFence = format == .markdown || format == .auto
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if tracksMarkdownFence {
                if inFence {
                    isContent[index] = true
                    if trimmed.hasPrefix(fenceMarker) {
                        inFence = false
                    }
                    continue
                }
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    isContent[index] = true
                    inFence = true
                    fenceMarker = String(trimmed.prefix(3))
                    continue
                }
            }
            isContent[index] = !trimmed.isEmpty
        }

        var units: [Unit] = []
        var index = 0
        var firstUnitLocation: Int?
        while index < lines.count {
            guard isContent[index] else {
                index += 1
                continue
            }
            let startLine = index
            while index < lines.count, isContent[index] {
                index += 1
            }
            let endLine = index - 1
            let start = lineStarts[startLine]
            let end = lineStarts[endLine] + (lines[endLine] as NSString).length
            let unitText = ns.substring(with: NSRange(location: start, length: end - start))
            if firstUnitLocation == nil {
                firstUnitLocation = start
            }
            var nextStart = ns.length
            var scan = endLine + 1
            while scan < lines.count {
                if isContent[scan] {
                    nextStart = lineStarts[scan]
                    break
                }
                scan += 1
            }
            let separator = ns.substring(with: NSRange(location: end, length: max(0, nextStart - end)))
            units.append(Unit(
                text: unitText,
                separatorAfter: separator,
                skip: isSkippableBlock(unitText, format: format)
            ))
        }

        let leading = firstUnitLocation.map { ns.substring(to: $0) } ?? text
        guard !units.isEmpty else {
            return PreparedDocument(leading: text, chunks: [])
        }

        var chunks: [Chunk] = []
        index = 0
        while index < units.count {
            let unit = units[index]
            if unit.skip {
                chunks.append(Chunk(text: unit.text, separatorAfter: unit.separatorAfter, translatable: false))
                index += 1
                continue
            }
            if unit.text.count > maxCharacters {
                let pieces = splitOversized(unit.text, format: format, maxCharacters: maxCharacters)
                for (pieceIndex, piece) in pieces.enumerated() {
                    let separator = pieceIndex == pieces.count - 1 ? unit.separatorAfter : piece.separator
                    chunks.append(Chunk(text: piece.text, separatorAfter: separator, translatable: true))
                }
                index += 1
                continue
            }
            var combined = unit.text
            var separatorAfter = unit.separatorAfter
            var next = index + 1
            while next < units.count, !units[next].skip {
                let candidate = units[next]
                if combined.count + separatorAfter.count + candidate.text.count > maxCharacters {
                    break
                }
                combined += separatorAfter + candidate.text
                separatorAfter = candidate.separatorAfter
                next += 1
            }
            chunks.append(Chunk(text: combined, separatorAfter: separatorAfter, translatable: true))
            index = next
        }
        return PreparedDocument(leading: leading, chunks: chunks)
    }

    private static func isSkippableBlock(_ text: String, format: TranslationFormat) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if !trimmed.contains("\n") {
            let lower = trimmed.lowercased()
            if (lower.hasPrefix("http://") || lower.hasPrefix("https://")) && !trimmed.contains(" ") {
                return true
            }
            if format == .markdown || format == .auto {
                let compact = trimmed.replacingOccurrences(of: " ", with: "")
                if compact.count >= 3 && (compact.allSatisfy { $0 == "-" } || compact.allSatisfy { $0 == "*" } || compact.allSatisfy { $0 == "_" }) {
                    return true
                }
            }
        }
        if format == .markdown || format == .auto {
            let lines = trimmed.components(separatedBy: "\n")
            if lines.count >= 2,
               let first = lines.first?.trimmingCharacters(in: .whitespaces),
               first.hasPrefix("```") || first.hasPrefix("~~~") {
                let marker = String(first.prefix(3))
                let last = lines.last?.trimmingCharacters(in: .whitespaces) ?? ""
                if last.hasPrefix(marker) {
                    return true
                }
            }
        }
        if format == .html {
            let lower = trimmed.lowercased()
            for tag in ["pre", "script", "style"] {
                if lower.hasPrefix("<\(tag)") && lower.hasSuffix("</\(tag)>") {
                    return true
                }
            }
        }
        return false
    }

    private static func restoreMarkdownPrefixes(source: String, translated: String) -> String {
        let srcLines = source.components(separatedBy: "\n")
        let tgtLines = translated.components(separatedBy: "\n")
        guard srcLines.count == tgtLines.count else { return translated }
        let prefixRegex = try? NSRegularExpression(pattern: #"^(\s*(?:#{1,6}|>|[-*+]|\d+\.)\s+)"#)
        var output: [String] = []
        for (src, tgt) in zip(srcLines, tgtLines) {
            guard let regex = prefixRegex else {
                output.append(tgt)
                continue
            }
            let nsSrc = src as NSString
            if let match = regex.firstMatch(in: src, range: NSRange(location: 0, length: nsSrc.length)) {
                let prefix = nsSrc.substring(with: match.range(at: 1))
                let marker = prefix.trimmingCharacters(in: .whitespaces)
                var body = tgt.trimmingCharacters(in: .whitespaces)
                if body.hasPrefix(marker) {
                    body = String(body.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
                    output.append(prefix + body)
                    continue
                }
            }
            output.append(tgt)
        }
        return output.joined(separator: "\n")
    }

    private static func splitOversized(_ text: String, format: TranslationFormat, maxCharacters: Int) -> [Piece] {
        if text.contains("\n") {
            let lines = text.components(separatedBy: "\n")
            var pieces: [Piece] = []
            var currentLines: [String] = []
            var currentLength = 0
            for line in lines {
                if line.count > maxCharacters {
                    if !currentLines.isEmpty {
                        pieces.append(Piece(text: currentLines.joined(separator: "\n"), separator: "\n"))
                        currentLines.removeAll()
                        currentLength = 0
                    }
                    let split = splitLongLine(line, format: format, maxCharacters: maxCharacters)
                    for (lineIndex, part) in split.enumerated() {
                        pieces.append(Piece(text: part, separator: lineIndex == split.count - 1 ? "\n" : ""))
                    }
                    continue
                }
                let added = currentLines.isEmpty ? line.count : line.count + 1
                if currentLength + added > maxCharacters, !currentLines.isEmpty {
                    pieces.append(Piece(text: currentLines.joined(separator: "\n"), separator: "\n"))
                    currentLines = [line]
                    currentLength = line.count
                } else {
                    currentLines.append(line)
                    currentLength += added
                }
            }
            if !currentLines.isEmpty {
                pieces.append(Piece(text: currentLines.joined(separator: "\n"), separator: "\n"))
            }
            return pieces
        }
        return splitLongLine(text, format: format, maxCharacters: maxCharacters).map { Piece(text: $0, separator: "") }
    }

    private static func splitLongLine(_ line: String, format: TranslationFormat, maxCharacters: Int) -> [String] {
        guard line.count > maxCharacters else { return [line] }
        let sentenceBreaks: Set<Character> = [".", "!", "?", "。", "！", "？", ";", "；"]
        var pieces: [String] = []
        var start = line.startIndex
        var cursor = line.startIndex
        var lastBreak: String.Index?
        var count = 0
        while cursor < line.endIndex {
            let character = line[cursor]
            count += 1
            let next = line.index(after: cursor)
            if format == .html, character == ">" {
                lastBreak = next
            } else if format != .html, sentenceBreaks.contains(character) {
                lastBreak = next
            }
            if count >= maxCharacters {
                let cut = lastBreak ?? next
                if cut > start {
                    pieces.append(String(line[start..<cut]))
                    start = cut
                    count = 0
                    lastBreak = nil
                    cursor = cut
                    continue
                }
            }
            cursor = next
        }
        if start < line.endIndex {
            pieces.append(String(line[start...]))
        }
        return pieces
    }
}
