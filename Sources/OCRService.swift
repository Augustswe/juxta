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
    static func recognize(cgImage: CGImage) -> [OCRLine] {
        if let lines = perform(cgImage: cgImage, automaticLanguage: true) {
            return arrange(lines)
        }
        return arrange(perform(cgImage: cgImage, automaticLanguage: false) ?? [])
    }

    private static func perform(cgImage: CGImage, automaticLanguage: Bool) -> [OCRLine]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.008
        request.revision = VNRecognizeTextRequestRevision3
        if automaticLanguage {
            request.automaticallyDetectsLanguage = true
        } else {
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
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
