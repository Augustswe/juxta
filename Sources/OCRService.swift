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

    /// 按 OCR 框的位置还原行和列：同一行的多列用制表符分隔，行间保留换行；看起来像表格时同时生成 HTML 表格。
    static func formattedText(from lines: [OCRLine]) -> FormattedText {
        guard !lines.isEmpty else { return FormattedText(text: "", html: nil) }
        struct Row {
            var lines: [OCRLine]
            var midY: CGFloat
            var height: CGFloat
            var top: CGFloat
            var bottom: CGFloat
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
                rows[rows.count - 1] = row
            } else {
                rows.append(Row(
                    lines: [line],
                    midY: line.box.midY,
                    height: line.box.height,
                    top: line.box.maxY,
                    bottom: line.box.minY
                ))
            }
        }

        var textLines: [String] = []
        var tableRows: [[String]] = []
        var previousBottom: CGFloat?
        for row in rows {
            let cells = row.lines.sorted { $0.box.minX < $1.box.minX }
            if let previousBottom {
                let gap = previousBottom - row.top
                if gap > max(row.height, 0.01) * 2.8 {
                    textLines.append("")
                    tableRows.append([])
                }
            }
            var lineText = ""
            for (index, cell) in cells.enumerated() {
                if index > 0 {
                    let previous = cells[index - 1]
                    let gap = cell.box.minX - previous.box.maxX
                    let averageHeight = (cell.box.height + previous.box.height) / 2
                    lineText += gap > max(0.012, averageHeight * 0.8) ? "\t" : " "
                }
                lineText += cell.text
            }
            textLines.append(lineText)
            tableRows.append(cells.map(\.text))
            previousBottom = row.bottom
        }

        let text = textLines.joined(separator: "\n")
        let html = tableRows.contains(where: { $0.count > 1 }) ? htmlTable(rows: tableRows) : nil
        return FormattedText(text: text, html: html)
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
