import CoreGraphics
import Foundation

struct VisualRegion {
    /// CG 全局坐标（主屏左上角为原点，单位点）。
    let frame: CGRect
    let title: String
}

/// 一张屏幕冻帧的快速亮度快照，供多个窗口共享采样而无需重复拷贝整屏像素。
final class ScreenVisualBuffer: @unchecked Sendable {
    let frame: CGRect
    let scale: CGFloat
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bytesPerPixel: Int
    let rOffset: Int
    let gOffset: Int
    let bOffset: Int
    private let backingData: CFData?
    private let ownedData: NSMutableData?
    let basePointer: UnsafePointer<UInt8>

    private init(
        frame: CGRect,
        scale: CGFloat,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bytesPerPixel: Int,
        rOffset: Int,
        gOffset: Int,
        bOffset: Int,
        backingData: CFData?,
        ownedData: NSMutableData?,
        basePointer: UnsafePointer<UInt8>
    ) {
        self.frame = frame
        self.scale = scale
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bytesPerPixel = bytesPerPixel
        self.rOffset = rOffset
        self.gOffset = gOffset
        self.bOffset = bOffset
        self.backingData = backingData
        self.ownedData = ownedData
        self.basePointer = basePointer
    }

    static func make(from image: CGImage, frame: CGRect, scale: CGFloat) -> ScreenVisualBuffer? {
        let pxW = image.width
        let pxH = image.height
        guard pxW >= 64, pxH >= 64 else { return nil }

        // 优先零拷贝直读 32bpp 位图内存
        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           let providerData = image.dataProvider?.data,
           let ptr = CFDataGetBytePtr(providerData) {
            let bpr = image.bytesPerRow
            if bpr >= pxW * 4 && CFDataGetLength(providerData) >= bpr * pxH {
                let order = image.bitmapInfo.intersection(.byteOrderMask)
                let alpha = image.alphaInfo
                if order == .byteOrder32Little && (alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst) {
                    return ScreenVisualBuffer(
                        frame: frame, scale: scale, width: pxW, height: pxH,
                        bytesPerRow: bpr, bytesPerPixel: 4, rOffset: 2, gOffset: 1, bOffset: 0,
                        backingData: providerData, ownedData: nil, basePointer: ptr
                    )
                }
                if (order == .byteOrder32Big || order == []) && (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast) {
                    return ScreenVisualBuffer(
                        frame: frame, scale: scale, width: pxW, height: pxH,
                        bytesPerRow: bpr, bytesPerPixel: 4, rOffset: 0, gOffset: 1, bOffset: 2,
                        backingData: providerData, ownedData: nil, basePointer: ptr
                    )
                }
            }
        }

        // 非常规像素格式（如 10bit HDR）回退一次拷贝到标准 RGBA8888
        let bpr = pxW * 4
        guard let mutable = NSMutableData(length: bpr * pxH) else { return nil }
        let cs = CGColorSpaceCreateDeviceRGB()
        let bi = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: mutable.mutableBytes, width: pxW, height: pxH,
            bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: bi
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
        let ptr = mutable.bytes.assumingMemoryBound(to: UInt8.self)
        return ScreenVisualBuffer(
            frame: frame, scale: scale, width: pxW, height: pxH,
            bytesPerRow: bpr, bytesPerPixel: 4, rOffset: 0, gOffset: 1, bOffset: 2,
            backingData: nil, ownedData: mutable, basePointer: ptr
        )
    }
}

/// 纯视觉区块检测：在无任何系统辅助功能权限时，直接从截屏位图里切出顶部栏、页面分栏与独立卡片轮廓。
enum VisualRegionDetector {
    static func regions(in buffer: ScreenVisualBuffer, regionRect: CGRect) -> [VisualRegion] {
        let visible = regionRect.intersection(buffer.frame)
        guard !visible.isNull, visible.width >= 240, visible.height >= 160 else { return [] }

        let scale = max(1, buffer.scale)
        let originPxX = max(0, Int(((visible.minX - buffer.frame.minX) * scale).rounded()))
        let originPxY = max(0, Int(((visible.minY - buffer.frame.minY) * scale).rounded()))
        let maxPxW = buffer.width - originPxX
        let maxPxH = buffer.height - originPxY
        let pxW = min(maxPxW, Int((visible.width * scale).rounded()))
        let pxH = min(maxPxH, Int((visible.height * scale).rounded()))
        guard pxW >= 64, pxH >= 64 else { return [] }

        let ptW = CGFloat(pxW) / scale
        let ptH = CGFloat(pxH) / scale
        let targetCellPt = max(2.0, max(ptW, ptH) / 720.0)
        let stepPx = max(1, Int((targetCellPt * scale).rounded()))
        let gw = pxW / stepPx
        let gh = pxH / stepPx
        let cellPt = CGFloat(stepPx) / scale
        guard gw >= 30, gh >= 25 else { return [] }

        var luma = [UInt8](repeating: 0, count: gw * gh)
        var edgeH = [UInt8](repeating: 0, count: gw * gh)
        var edgeV = [UInt8](repeating: 0, count: gw * gh)

        let ptr = buffer.basePointer
        let bpr = buffer.bytesPerRow
        let bpp = buffer.bytesPerPixel
        let ro = buffer.rOffset
        let go = buffer.gOffset
        let bo = buffer.bOffset

        @inline(__always)
        func pixelLuma(_ px: Int, _ py: Int) -> Int {
            let off = py * bpr + px * bpp
            return (Int(ptr[off + ro]) * 77 + Int(ptr[off + go]) * 150 + Int(ptr[off + bo]) * 29) >> 8
        }

        // 在每个 ~2pt 单元内沿十字中心采样最大相邻梯度，确保 1px 细分隔线不会被降采样抹掉
        for gy in 0..<gh {
            let py0 = originPxY + gy * stepPx
            let pyMid = py0 + stepPx / 2
            for gx in 0..<gw {
                let px0 = originPxX + gx * stepPx
                let pxMid = px0 + stepPx / 2
                let lMid = pixelLuma(pxMid, pyMid)

                var maxEH = 0
                var prevY = lMid
                for dy in 0..<stepPx {
                    let l = pixelLuma(pxMid, py0 + dy)
                    if dy > 0 {
                        let d = abs(l - prevY)
                        if d > maxEH { maxEH = d }
                    }
                    prevY = l
                }

                var maxEV = 0
                var prevX = lMid
                for dx in 0..<stepPx {
                    let l = pixelLuma(px0 + dx, pyMid)
                    if dx > 0 {
                        let d = abs(l - prevX)
                        if d > maxEV { maxEV = d }
                    }
                    prevX = l
                }

                let idx = gy * gw + gx
                luma[idx] = UInt8(lMid)
                edgeH[idx] = UInt8(min(255, maxEH))
                edgeV[idx] = UInt8(min(255, maxEV))
            }
        }

        for gy in 1..<gh {
            let row = gy * gw
            let prev = (gy - 1) * gw
            for gx in 1..<gw {
                let dH = abs(Int(luma[row + gx]) - Int(luma[prev + gx]))
                if dH > Int(edgeH[row + gx]) { edgeH[row + gx] = UInt8(dH) }
                let dV = abs(Int(luma[row + gx]) - Int(luma[row + gx - 1]))
                if dV > Int(edgeV[row + gx]) { edgeV[row + gx] = UInt8(dV) }
            }
        }

        func toGlobalRect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> CGRect {
            CGRect(
                x: visible.minX + CGFloat(x0) * cellPt,
                y: visible.minY + CGFloat(y0) * cellPt,
                width: CGFloat(x1 - x0) * cellPt,
                height: CGFloat(y1 - y0) * cellPt
            ).intersection(regionRect)
        }

        // 1. 递归 XY-Cut 分割顶部栏与多栏布局
        var panes: [(Int, Int, Int, Int)] = []
        let minPaneW = max(12, Int((110.0 / cellPt).rounded()))
        let minPaneH = max(8, Int((36.0 / cellPt).rounded()))

        func verticalDividerScore(_ x: Int, _ y0: Int, _ y1: Int) -> Double {
            guard y1 - y0 >= minPaneH else { return 0 }
            var edgeHits = 0
            var smoothHits = 0
            var prevL = Int(luma[y0 * gw + x])
            var validCount = 0
            for y in (y0 + 2)..<(y1 - 2) {
                let idx = y * gw + x
                let e = max(Int(edgeV[idx]), Int(edgeV[idx - 1]), Int(edgeV[idx + 1]))
                if e >= 6 { edgeHits += 1 }
                let l = Int(luma[idx])
                if abs(l - prevL) <= 10 { smoothHits += 1 }
                prevL = l
                validCount += 1
            }
            guard validCount > 10 else { return 0 }
            let edgeRatio = Double(edgeHits) / Double(validCount)
            let smoothRatio = Double(smoothHits) / Double(validCount)
            return (edgeRatio >= 0.82 && smoothRatio >= 0.84) ? (edgeRatio + smoothRatio) : 0
        }

        func horizontalDividerScore(_ y: Int, _ x0: Int, _ x1: Int) -> Double {
            guard x1 - x0 >= minPaneW else { return 0 }
            var edgeHits = 0
            var smoothHits = 0
            var prevL = Int(luma[y * gw + x0])
            var validCount = 0
            for x in (x0 + 2)..<(x1 - 2) {
                let idx = y * gw + x
                let e = max(Int(edgeH[idx]), Int(edgeH[(y - 1) * gw + x]), Int(edgeH[(y + 1) * gw + x]))
                if e >= 6 { edgeHits += 1 }
                let l = Int(luma[idx])
                if abs(l - prevL) <= 10 { smoothHits += 1 }
                prevL = l
                validCount += 1
            }
            guard validCount > 10 else { return 0 }
            let edgeRatio = Double(edgeHits) / Double(validCount)
            let smoothRatio = Double(smoothHits) / Double(validCount)
            return (edgeRatio >= 0.82 && smoothRatio >= 0.84) ? (edgeRatio + smoothRatio) : 0
        }

        func splitPane(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, depth: Int) {
            if depth >= 3 || (x1 - x0) < minPaneW || (y1 - y0) < minPaneH {
                panes.append((x0, y0, x1, y1))
                return
            }
            var bestX: (pos: Int, score: Double)?
            if x1 - x0 >= minPaneW * 2 {
                for x in (x0 + minPaneW)...(x1 - minPaneW) {
                    let s = verticalDividerScore(x, y0, y1)
                    if s > (bestX?.score ?? 0) { bestX = (x, s) }
                }
            }
            var bestY: (pos: Int, score: Double)?
            if y1 - y0 >= minPaneH * 2 {
                for y in (y0 + minPaneH)...(y1 - minPaneH) {
                    let s = horizontalDividerScore(y, x0, x1)
                    if s > (bestY?.score ?? 0) { bestY = (y, s) }
                }
            }
            if let bx = bestX, (bestY == nil || bx.score >= bestY!.score) {
                splitPane(x0, y0, bx.pos, y1, depth: depth + 1)
                splitPane(bx.pos, y0, x1, y1, depth: depth + 1)
                return
            }
            if let by = bestY {
                splitPane(x0, y0, x1, by.pos, depth: depth + 1)
                splitPane(x0, by.pos, x1, y1, depth: depth + 1)
                return
            }
            panes.append((x0, y0, x1, y1))
        }
        splitPane(2, 2, gw - 2, gh - 2, depth: 0)

        // 2. 在各分栏内部匹配闭合轮廓卡片（四边连续且不跨空白缝隙合并多张卡片）
        let minCardW = max(20, Int((115.0 / cellPt).rounded()))
        let minCardH = max(8, Int((32.0 / cellPt).rounded()))
        let baseCornerSkip = max(2, Int((8.0 / cellPt).rounded()))
        let maxCornerSkip = max(3, Int((18.0 / cellPt).rounded()))
        let maxGap = max(2, Int((4.0 / cellPt).rounded()))

        struct HRun { let y: Int; let x0: Int; let x1: Int }
        var cardRects: [CGRect] = []

        for (px0, py0, px1, py1) in panes {
            let pw = px1 - px0
            let ph = py1 - py0
            guard pw >= minCardW, ph >= minCardH else { continue }

            var hRuns: [HRun] = []
            for y in (py0 + 2)..<(py1 - 2) {
                var runStart = -1
                for x in (px0 + 1)..<(px1 - 1) {
                    let idx = y * gw + x
                    let e = max(Int(edgeH[idx]), Int(edgeH[(y - 1) * gw + x]), Int(edgeH[(y + 1) * gw + x]))
                    let sOn = abs(Int(luma[idx]) - Int(luma[idx - 1])) <= 10
                    let sAbove = abs(Int(luma[(y - 1) * gw + x]) - Int(luma[(y - 1) * gw + x - 1])) <= 8
                    let sBelow = abs(Int(luma[(y + 1) * gw + x]) - Int(luma[(y + 1) * gw + x - 1])) <= 8
                    if e >= 6 && (sOn || sAbove || sBelow) {
                        if runStart < 0 { runStart = x }
                    } else if runStart >= 0 {
                        if x - runStart >= minCardW - maxCornerSkip * 2 {
                            hRuns.append(HRun(y: y, x0: runStart, x1: x))
                        }
                        runStart = -1
                    }
                }
                if runStart >= 0 && (px1 - 1) - runStart >= minCardW - maxCornerSkip * 2 {
                    hRuns.append(HRun(y: y, x0: runStart, x1: px1 - 1))
                }
            }

            var filteredH: [HRun] = []
            for r in hRuns {
                if let last = filteredH.last,
                   abs(last.y - r.y) <= 2 && abs(last.x0 - r.x0) <= 6 && abs(last.x1 - r.x1) <= 6 {
                    continue
                }
                filteredH.append(r)
            }

            func vEdgeContinuousCoverage(x: Int, y0: Int, y1: Int, skip: Int) -> Double {
                let ys = y0 + skip
                let ye = y1 - skip
                guard ye > ys + 2 else { return 0 }
                var hits = 0
                var curGap = 0
                for y in ys..<ye {
                    var hit = false
                    for dx in -2...2 {
                        let xx = x + dx
                        if xx >= 1 && xx < gw - 1 && edgeV[y * gw + xx] >= 6 {
                            hit = true
                            break
                        }
                    }
                    if hit {
                        hits += 1
                        curGap = 0
                    } else {
                        curGap += 1
                        if curGap > maxGap { return 0 }
                    }
                }
                return Double(hits) / Double(ye - ys)
            }

            for i in 0..<filteredH.count {
                let top = filteredH[i]
                var matchedInner: HRun?
                var matchedOuter: HRun?
                for j in (i + 1)..<filteredH.count {
                    let bot = filteredH[j]
                    let ch = bot.y - top.y
                    if ch < minCardH { continue }
                    if ch > Int(Double(ph) * 0.94) { break }
                    if abs(top.x0 - bot.x0) > 10 || abs(top.x1 - bot.x1) > 10 { continue }

                    let skip = min(maxCornerSkip, max(baseCornerSkip, ch / 6))
                    let lx = min(top.x0, bot.x0)
                    let rx = max(top.x1, bot.x1)

                    var bestLC = 0.0
                    var bestLX = lx
                    for candX in max(px0, lx - skip)...min(px1 - 1, lx + 2) {
                        let c = vEdgeContinuousCoverage(x: candX, y0: top.y, y1: bot.y, skip: skip)
                        if c > bestLC { bestLC = c; bestLX = candX }
                    }
                    guard bestLC >= 0.80 else { continue }

                    var bestRC = 0.0
                    var bestRX = rx
                    for candX in max(px0 + 1, rx - 2)...min(px1, rx + skip) {
                        let c = vEdgeContinuousCoverage(x: candX, y0: top.y, y1: bot.y, skip: skip)
                        if c > bestRC { bestRC = c; bestRX = candX }
                    }
                    guard bestRC >= 0.80, bestRX - bestLX >= minCardW else { continue }

                    if matchedInner == nil {
                        matchedInner = HRun(y: bot.y, x0: bestLX, x1: bestRX)
                        let rect = toGlobalRect(bestLX, top.y, bestRX, bot.y)
                        if !rect.isEmpty { cardRects.append(rect) }
                    } else {
                        matchedOuter = HRun(y: bot.y, x0: bestLX, x1: bestRX)
                    }
                }
                if let outer = matchedOuter, let inner = matchedInner, outer.y - inner.y >= minCardH {
                    let rect = toGlobalRect(outer.x0, top.y, outer.x1, outer.y)
                    if !rect.isEmpty { cardRects.append(rect) }
                }
            }
        }

        // 3. 去重并按面积从小到大排序，确保悬停小卡片优先、空隙处落到分栏
        var results: [VisualRegion] = []
        for rect in cardRects {
            if !results.contains(where: { iou($0.frame, rect) > 0.72 }) {
                results.append(VisualRegion(frame: rect, title: "页面卡片"))
            }
        }
        let wholeArea = visible.width * visible.height
        for (x0, y0, x1, y1) in panes {
            let rect = toGlobalRect(x0, y0, x1, y1)
            guard !rect.isEmpty, rect.width >= 90, rect.height >= 32 else { continue }
            if rect.width * rect.height < wholeArea * 0.92 {
                let isTopBar = rect.height <= 84 && (rect.minY - visible.minY) <= 14 && rect.width >= visible.width * 0.25
                let label = isTopBar ? "顶部栏" : "页面分栏"
                if !results.contains(where: { iou($0.frame, rect) > 0.88 }) {
                    results.append(VisualRegion(frame: rect, title: label))
                }
            }
        }
        results.sort { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        if results.count > 44 {
            return Array(results.prefix(44))
        }
        return results
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let ia = inter.width * inter.height
        return ia / max(1, a.width * a.height + b.width * b.height - ia)
    }
}
