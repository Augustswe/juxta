import CoreGraphics
import Foundation
import Vision

struct OCRLine {
    let id = UUID()
    let text: String
    /// Vision 归一化矩形，原点在左下角。
    let box: CGRect
    var range = NSRange(location: NSNotFound, length: 0)
}

enum OCRService {
    private static let preferredLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]

    static func recognize(cgImage: CGImage) -> [OCRLine] {
        let prepared = prepareImageIfNeeded(cgImage)
        if let lines = perform(cgImage: prepared, languages: preferredLanguages, automaticLanguage: false, useRevision3: true),
           !lines.isEmpty {
            return arrange(lines)
        }
        if let lines = perform(cgImage: prepared, languages: preferredLanguages, automaticLanguage: false, useRevision3: false),
           !lines.isEmpty {
            return arrange(lines)
        }
        if let lines = perform(cgImage: prepared, languages: nil, automaticLanguage: true, useRevision3: true),
           !lines.isEmpty {
            return arrange(lines)
        }
        return []
    }

    /// 太小的截图（单行文字或按钮截片）直接进 Vision 常返回空结果，适当放大并补白边后识别率更高。
    private static func prepareImageIfNeeded(_ cgImage: CGImage) -> CGImage {
        let minDim = 96
        guard cgImage.width < minDim || cgImage.height < minDim else { return cgImage }
        let scale = max(2, Int(ceil(Double(minDim) / Double(max(1, min(cgImage.width, cgImage.height))))))
        let cappedScale = min(scale, 4)
        let width = cgImage.width * cappedScale
        let height = cgImage.height * cappedScale
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return cgImage
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage() ?? cgImage
    }

    private static func perform(
        cgImage: CGImage,
        languages: [String]?,
        automaticLanguage: Bool,
        useRevision3: Bool
    ) -> [OCRLine]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.008
        if useRevision3 {
            request.revision = VNRecognizeTextRequestRevision3
        }
        if automaticLanguage {
            request.automaticallyDetectsLanguage = true
        } else {
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = languages ?? preferredLanguages
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        let observations = request.results ?? []
        return observations.compactMap { observation in
            guard let raw = observation.topCandidates(1).first?.string else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return OCRLine(text: text, box: observation.boundingBox)
        }
    }

    struct FormattedText {
        let text: String
        let html: String?
    }

    struct FormattedParagraph {
        let text: String
        let range: NSRange
        let lineIDs: [UUID]
        let box: CGRect
        let isTable: Bool
    }

    struct FormattedLineSpan {
        let lineID: UUID
        let range: NSRange
    }

    struct FormattedDocument {
        let text: String
        let html: String?
        let paragraphs: [FormattedParagraph]
        let lineSpans: [FormattedLineSpan]
    }

    struct TextBlock {
        let box: CGRect
        let text: String
    }

    /// 把 OCR 行整理成适合逐段翻译的文本块：连续且对齐的正文行合成一段；同一行的多个单元格分开成块。
    static func textBlocks(from lines: [OCRLine]) -> [TextBlock] {
        guard !lines.isEmpty else { return [] }
        struct Row {
            var lines: [OCRLine]
            var midY: CGFloat
            var height: CGFloat
        }
        let sorted = lines.sorted { $0.box.midY > $1.box.midY }
        var rows: [Row] = []
        for line in sorted {
            let threshold = max(0.012, min(line.box.height, rows.last?.height ?? line.box.height) * 0.55)
            if let last = rows.last, abs(line.box.midY - last.midY) <= threshold {
                var row = last
                row.lines.append(line)
                let count = CGFloat(row.lines.count)
                row.midY = row.lines.reduce(0) { $0 + $1.box.midY } / count
                row.height = row.lines.reduce(0) { $0 + $1.box.height } / count
                rows[rows.count - 1] = row
            } else {
                rows.append(Row(lines: [line], midY: line.box.midY, height: line.box.height))
            }
        }

        var blocks: [TextBlock] = []
        var paragraphBox: CGRect?
        var paragraphLines: [String] = []
        var paragraphLast: CGRect?

        func flushParagraph() {
            if let box = paragraphBox, !paragraphLines.isEmpty {
                blocks.append(TextBlock(box: box, text: paragraphLines.joined(separator: "\n")))
            }
            paragraphBox = nil
            paragraphLines = []
            paragraphLast = nil
        }

        for row in rows {
            let cells = row.lines.sorted { $0.box.minX < $1.box.minX }
            if cells.count > 1 {
                flushParagraph()
                for cell in cells {
                    blocks.append(TextBlock(box: cell.box, text: cell.text))
                }
                continue
            }
            guard let cell = cells.first else { continue }
            if let lastBox = paragraphLast, let lastHeight = paragraphLast?.height {
                let gap = lastBox.minY - cell.box.maxY
                let averageHeight = (lastHeight + cell.box.height) / 2
                let alignedLeft = abs(lastBox.minX - cell.box.minX) <= max(0.03, averageHeight * 1.2)
                let alignedCenter = abs(lastBox.midX - cell.box.midX) <= max(0.04, averageHeight * 1.5)
                if gap >= -0.02, gap <= max(0.02, averageHeight * 1.0), alignedLeft || alignedCenter {
                    paragraphBox = paragraphBox?.union(cell.box) ?? cell.box
                    paragraphLines.append(cell.text)
                    paragraphLast = cell.box
                    continue
                }
            }
            flushParagraph()
            paragraphBox = cell.box
            paragraphLines = [cell.text]
            paragraphLast = cell.box
        }
        flushParagraph()
        return blocks
    }

    /// 按 OCR 框的位置还原段落、行和列，并保留每个段落与每行在最终文本中的精确区间映射。
    static func formattedDocument(from lines: [OCRLine]) -> FormattedDocument {
        guard !lines.isEmpty else {
            return FormattedDocument(text: "", html: nil, paragraphs: [], lineSpans: [])
        }
        struct Row {
            var lines: [OCRLine]
            var midY: CGFloat
            var height: CGFloat
            var top: CGFloat
            var bottom: CGFloat
            var minX: CGFloat
            var maxX: CGFloat
        }

        let sorted = lines.sorted { $0.box.midY > $1.box.midY }
        var rows: [Row] = []
        for line in sorted {
            let threshold = max(0.012, min(line.box.height, rows.last?.height ?? line.box.height) * 0.55)
            if let last = rows.last, abs(line.box.midY - last.midY) <= threshold {
                var row = last
                row.lines.append(line)
                let count = CGFloat(row.lines.count)
                row.midY = row.lines.reduce(0) { $0 + $1.box.midY } / count
                row.height = row.lines.reduce(0) { $0 + $1.box.height } / count
                row.top = row.lines.map(\.box.maxY).max() ?? line.box.maxY
                row.bottom = row.lines.map(\.box.minY).min() ?? line.box.minY
                row.minX = row.lines.map(\.box.minX).min() ?? line.box.minX
                row.maxX = row.lines.map(\.box.maxX).max() ?? line.box.maxX
                rows[rows.count - 1] = row
            } else {
                rows.append(Row(
                    lines: [line],
                    midY: line.box.midY,
                    height: line.box.height,
                    top: line.box.maxY,
                    bottom: line.box.minY,
                    minX: line.box.minX,
                    maxX: line.box.maxX
                ))
            }
        }

        struct BuiltRow {
            let text: String
            let cells: [OCRLine]
            let cellOffsets: [(UUID, Int, Int)]
            let box: CGRect
            let top: CGFloat
            let bottom: CGFloat
            let height: CGFloat
            let minX: CGFloat
            let maxX: CGFloat
            var isTable: Bool { cells.count > 1 }
        }

        var builtRows: [BuiltRow] = []
        var tableRows: [[String]] = []
        for row in rows {
            let cells = row.lines.sorted { $0.box.minX < $1.box.minX }
            var lineText = ""
            var offsets: [(UUID, Int, Int)] = []
            var rowBox = cells[0].box
            for (index, cell) in cells.enumerated() {
                rowBox = rowBox.union(cell.box)
                if index > 0 {
                    let previous = cells[index - 1]
                    let gap = cell.box.minX - previous.box.maxX
                    let averageHeight = (cell.box.height + previous.box.height) / 2
                    lineText += gap > max(0.012, averageHeight * 0.8) ? "\t" : " "
                }
                let start = (lineText as NSString).length
                lineText += cell.text
                let len = (cell.text as NSString).length
                offsets.append((cell.id, start, len))
            }
            builtRows.append(BuiltRow(
                text: lineText,
                cells: cells,
                cellOffsets: offsets,
                box: rowBox,
                top: row.top,
                bottom: row.bottom,
                height: row.height,
                minX: row.minX,
                maxX: row.maxX
            ))
            tableRows.append(cells.map(\.text))
        }

        var groups: [[BuiltRow]] = []
        for row in builtRows {
            if var current = groups.last, let prev = current.last {
                let gap = prev.bottom - row.top
                let avgHeight = max(0.01, (prev.height + row.height) / 2)
                let groupMaxX = current.map(\.maxX).max() ?? prev.maxX
                let sameKind = prev.isTable == row.isTable
                let smallGap = gap <= avgHeight * 1.15
                let aligned = prev.isTable || abs(row.minX - prev.minX) <= max(0.06, avgHeight * 3.0)
                let prevWrapped = prev.isTable || prev.maxX >= groupMaxX - max(0.09, avgHeight * 3.5)
                if sameKind && smallGap && aligned && prevWrapped {
                    current.append(row)
                    groups[groups.count - 1] = current
                    continue
                }
            }
            groups.append([row])
        }

        var fullText = ""
        var paragraphs: [FormattedParagraph] = []
        var lineSpans: [FormattedLineSpan] = []

        for (groupIndex, group) in groups.enumerated() {
            if groupIndex > 0 {
                fullText += "\n\n"
            }
            let paraStart = (fullText as NSString).length
            var paraText = ""
            var paraLineIDs: [UUID] = []
            var paraBox = group[0].box

            for (rowIndex, row) in group.enumerated() {
                if rowIndex > 0 {
                    fullText += "\n"
                    paraText += "\n"
                }
                let rowBase = (fullText as NSString).length
                fullText += row.text
                paraText += row.text
                paraBox = paraBox.union(row.box)
                for (id, offset, len) in row.cellOffsets {
                    paraLineIDs.append(id)
                    lineSpans.append(FormattedLineSpan(lineID: id, range: NSRange(location: rowBase + offset, length: len)))
                }
            }
            let paraLen = (paraText as NSString).length
            paragraphs.append(FormattedParagraph(
                text: paraText,
                range: NSRange(location: paraStart, length: paraLen),
                lineIDs: paraLineIDs,
                box: paraBox,
                isTable: group.contains(where: \.isTable)
            ))
        }

        let html = tableRows.contains(where: { $0.count > 1 }) ? htmlTable(rows: tableRows) : nil
        return FormattedDocument(text: fullText, html: html, paragraphs: paragraphs, lineSpans: lineSpans)
    }

    /// 按 OCR 框的位置还原行和列：同一行的多列用制表符分隔，行间保留换行；看起来像表格时同时生成 HTML 表格。
    static func formattedText(from lines: [OCRLine]) -> FormattedText {
        let doc = formattedDocument(from: lines)
        return FormattedText(text: doc.text, html: doc.html)
    }

    static func htmlTable(fromText text: String) -> String? {
        let rows = text
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { $0.components(separatedBy: "\t") }
        guard rows.contains(where: { $0.count > 1 }) else { return nil }
        return htmlTable(rows: rows)
    }

    private static func htmlTable(rows: [[String]]) -> String {
        var body = ""
        for row in rows where !row.isEmpty {
            let cells = row.map { "<td>\(escapeHTML($0))</td>" }.joined()
            body += "<tr>\(cells)</tr>"
        }
        return "<html><head><meta charset=\"utf-8\"></head><body><table border=\"1\" cellspacing=\"0\" cellpadding=\"4\">\(body)</table></body></html>"
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 先从上到下，再从左到右，按阅读顺序排列。
    private static func arrange(_ lines: [OCRLine]) -> [OCRLine] {
        lines.sorted { lhs, rhs in
            let threshold = max(0.012, min(lhs.box.height, rhs.box.height) * 0.55)
            if abs(lhs.box.midY - rhs.box.midY) > threshold {
                return lhs.box.midY > rhs.box.midY
            }
            return lhs.box.minX < rhs.box.minX
        }
    }
}
