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
    let scaleX: CGFloat
    let scaleY: CGFloat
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
        scaleX: CGFloat,
        scaleY: CGFloat,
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
        self.scaleX = scaleX
        self.scaleY = scaleY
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
        let actualScaleX = frame.width > 0 ? CGFloat(pxW) / frame.width : max(1, scale)
        let actualScaleY = frame.height > 0 ? CGFloat(pxH) / frame.height : max(1, scale)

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
                        frame: frame, scaleX: actualScaleX, scaleY: actualScaleY, width: pxW, height: pxH,
                        bytesPerRow: bpr, bytesPerPixel: 4, rOffset: 2, gOffset: 1, bOffset: 0,
                        backingData: providerData, ownedData: nil, basePointer: ptr
                    )
                }
                if (order == .byteOrder32Big || order == []) && (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast) {
                    return ScreenVisualBuffer(
                        frame: frame, scaleX: actualScaleX, scaleY: actualScaleY, width: pxW, height: pxH,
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
            frame: frame, scaleX: actualScaleX, scaleY: actualScaleY, width: pxW, height: pxH,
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

        let scaleX = max(0.5, buffer.scaleX)
        let scaleY = max(0.5, buffer.scaleY)
        let originPxX = max(0, Int(((visible.minX - buffer.frame.minX) * scaleX).rounded()))
        let originPxY = max(0, Int(((visible.minY - buffer.frame.minY) * scaleY).rounded()))
        let maxPxW = buffer.width - originPxX
        let maxPxH = buffer.height - originPxY
        let pxW = min(maxPxW, Int((visible.width * scaleX).rounded()))
        let pxH = min(maxPxH, Int((visible.height * scaleY).rounded()))
        guard pxW >= 64, pxH >= 64 else { return [] }

        let alignedOriginX = buffer.frame.minX + CGFloat(originPxX) / scaleX
        let alignedOriginY = buffer.frame.minY + CGFloat(originPxY) / scaleY
        let ptW = CGFloat(pxW) / scaleX
        let ptH = CGFloat(pxH) / scaleY
        let avgScale = (scaleX + scaleY) * 0.5
        let targetCellPt = max(2.0, max(ptW, ptH) / 720.0)
        let stepPx = max(1, Int((targetCellPt * avgScale).rounded()))
        let gw = pxW / stepPx
        let gh = pxH / stepPx
        let cellPtX = CGFloat(stepPx) / scaleX
        let cellPtY = CGFloat(stepPx) / scaleY
        let cellPt = (cellPtX + cellPtY) * 0.5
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
                x: alignedOriginX + CGFloat(x0) * cellPtX,
                y: alignedOriginY + CGFloat(y0) * cellPtY,
                width: CGFloat(x1 - x0) * cellPtX,
                height: CGFloat(y1 - y0) * cellPtY
            ).intersection(regionRect)
        }

        // 1px 级外缘精细对齐并加 3pt 安全外扩，确保框线与裁剪绝不切掉内容边缘
        func refineOuterBounds(x0: Int, y0: Int, x1: Int, y1: Int, paneBounds: (Int, Int, Int, Int)) -> CGRect {
            let maxSearchPx = max(6, stepPx * 2)
            let padPtX = 3.0
            let padPtY = 3.0
            let paneMinX = alignedOriginX + CGFloat(paneBounds.0) * cellPtX
            let paneMinY = alignedOriginY + CGFloat(paneBounds.1) * cellPtY
            let paneMaxX = min(regionRect.maxX, alignedOriginX + CGFloat(paneBounds.2) * cellPtX)
            let paneMaxY = min(regionRect.maxY, alignedOriginY + CGFloat(paneBounds.3) * cellPtY)

            let approxLeftPx = originPxX + x0 * stepPx + stepPx / 2
            let approxRightPx = originPxX + x1 * stepPx + stepPx / 2
            let approxTopPx = originPxY + y0 * stepPx + stepPx / 2
            let approxBotPx = originPxY + y1 * stepPx + stepPx / 2
            let midX = max(originPxX + 2, min(originPxX + pxW - 3, (approxLeftPx + approxRightPx) / 2))
            let midY = max(originPxY + 2, min(originPxY + pxH - 3, (approxTopPx + approxBotPx) / 2))
            let spanW = max(20, approxRightPx - approxLeftPx)
            let spanH = max(20, approxBotPx - approxTopPx)

            // 沿多条采样线找到最外侧边缘像素，避免局部亮块导致边缘缩进
            func outerEdgeX(near centerPx: Int, dirOut: Int) -> Int {
                var bestOuter = centerPx
                var found = false
                let ySamples = [
                    approxTopPx + spanH / 4,
                    midY,
                    approxTopPx + (spanH * 3) / 4,
                ]
                for sy in ySamples where sy >= originPxY + 1 && sy < originPxY + pxH - 1 {
                    let start = centerPx - dirOut * maxSearchPx
                    let end = centerPx + dirOut * maxSearchPx
                    var px = end
                    while dirOut < 0 ? (px <= start) : (px >= start) {
                        let clamped = max(originPxX + 1, min(originPxX + pxW - 2, px))
                        let d = abs(pixelLuma(clamped, sy) - pixelLuma(clamped + dirOut, sy))
                        if d >= 6 {
                            if !found || (dirOut < 0 ? clamped < bestOuter : clamped > bestOuter) {
                                bestOuter = clamped
                                found = true
                            }
                            break
                        }
                        px -= dirOut
                    }
                }
                return bestOuter
            }

            func outerEdgeY(near centerPx: Int, dirOut: Int) -> Int {
                var bestOuter = centerPx
                var found = false
                let xSamples = [
                    approxLeftPx + spanW / 4,
                    midX,
                    approxLeftPx + (spanW * 3) / 4,
                ]
                for sx in xSamples where sx >= originPxX + 1 && sx < originPxX + pxW - 1 {
                    let start = centerPx - dirOut * maxSearchPx
                    let end = centerPx + dirOut * maxSearchPx
                    var py = end
                    while dirOut < 0 ? (py <= start) : (py >= start) {
                        let clamped = max(originPxY + 1, min(originPxY + pxH - 2, py))
                        let d = abs(pixelLuma(sx, clamped) - pixelLuma(sx, clamped + dirOut))
                        if d >= 6 {
                            if !found || (dirOut < 0 ? clamped < bestOuter : clamped > bestOuter) {
                                bestOuter = clamped
                                found = true
                            }
                            break
                        }
                        py -= dirOut
                    }
                }
                return bestOuter
            }

            let leftPx = outerEdgeX(near: approxLeftPx, dirOut: -1)
            let rightPx = outerEdgeX(near: approxRightPx, dirOut: 1) + 1
            let topPx = outerEdgeY(near: approxTopPx, dirOut: -1)
            let botPx = outerEdgeY(near: approxBotPx, dirOut: 1) + 1

            let leftPt = max(paneMinX, buffer.frame.minX + CGFloat(leftPx) / scaleX - padPtX)
            let topPt = max(paneMinY, buffer.frame.minY + CGFloat(topPx) / scaleY - padPtY)
            let rightPt = min(paneMaxX, buffer.frame.minX + CGFloat(rightPx) / scaleX + padPtX)
            let botPt = min(paneMaxY, buffer.frame.minY + CGFloat(botPx) / scaleY + padPtY)
            guard rightPt > leftPt + 8, botPt > topPt + 8 else {
                return toGlobalRect(x0, y0, x1, y1)
            }
            return CGRect(x: leftPt, y: topPt, width: rightPt - leftPt, height: botPt - topPt).intersection(regionRect)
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
            return (edgeRatio >= 0.93 && smoothRatio >= 0.86) ? (edgeRatio + smoothRatio) : 0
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
            return (edgeRatio >= 0.93 && smoothRatio >= 0.86) ? (edgeRatio + smoothRatio) : 0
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

        // 2. 在各分栏内部匹配闭合轮廓卡片与图片框（就近吸附圆角并校验外侧背景连续性，避免截断图片或外溢到父框）
        let minCardW = max(20, Int((100.0 / cellPt).rounded()))
        let minCardH = max(8, Int((32.0 / cellPt).rounded()))
        let baseCornerSkip = max(2, Int((6.0 / cellPt).rounded()))
        let maxCornerSearch = max(3, Int((11.0 / cellPt).rounded()))
        let maxGap = max(2, Int((4.0 / cellPt).rounded()))

        struct HRun { let y: Int; let x0: Int; let x1: Int; let strength: Int }
        var cardRects: [CGRect] = []

        for (px0, py0, px1, py1) in panes {
            let pw = px1 - px0
            let ph = py1 - py0
            guard pw >= minCardW, ph >= minCardH else { continue }

            var hRuns: [HRun] = []
            for y in (py0 + 2)..<(py1 - 2) {
                var runStart = -1
                var strength = 0
                for x in (px0 + 1)..<(px1 - 1) {
                    let idx = y * gw + x
                    let e = max(Int(edgeH[idx]), Int(edgeH[(y - 1) * gw + x]), Int(edgeH[(y + 1) * gw + x]))
                    let sOn = abs(Int(luma[idx]) - Int(luma[idx - 1])) <= 10
                    let sAbove = abs(Int(luma[(y - 1) * gw + x]) - Int(luma[(y - 1) * gw + x - 1])) <= 8
                    let sBelow = abs(Int(luma[(y + 1) * gw + x]) - Int(luma[(y + 1) * gw + x - 1])) <= 8
                    if e >= 6 && (sOn || sAbove || sBelow) {
                        if runStart < 0 { runStart = x; strength = 0 }
                        strength += Int(edgeH[idx])
                    } else if runStart >= 0 {
                        if x - runStart >= minCardW / 2 {
                            hRuns.append(HRun(y: y, x0: runStart, x1: x, strength: strength))
                        }
                        runStart = -1
                    }
                }
                if runStart >= 0 && (px1 - 1) - runStart >= minCardW / 2 {
                    hRuns.append(HRun(y: y, x0: runStart, x1: px1 - 1, strength: strength))
                }
            }

            var filteredH: [HRun] = []
            for r in hRuns {
                if let last = filteredH.last,
                   abs(last.y - r.y) <= 2 && abs(last.x0 - r.x0) <= 6 && abs(last.x1 - r.x1) <= 6 {
                    if r.strength > last.strength {
                        filteredH[filteredH.count - 1] = r
                    }
                    continue
                }
                filteredH.append(r)
            }

            func vEdgeContinuousCoverage(x: Int, y0: Int, y1: Int, skip: Int) -> (cov: Double, exactX: Int) {
                let ys = y0 + skip
                let ye = y1 - skip
                guard ye > ys + 2 else { return (0, x) }
                var hits = 0
                var curGap = 0
                var hits0 = 0
                var hitsM = 0
                var hitsP = 0
                for y in ys..<ye {
                    let c0 = (x >= 1 && x < gw - 1) ? Int(edgeV[y * gw + x]) : 0
                    let cm = (x - 1 >= 1) ? Int(edgeV[y * gw + x - 1]) : 0
                    let cp = (x + 1 < gw - 1) ? Int(edgeV[y * gw + x + 1]) : 0
                    if c0 >= 6 || cm >= 6 || cp >= 6 {
                        hits += 1
                        curGap = 0
                        if c0 >= cm && c0 >= cp { hits0 += 1 }
                        else if cm >= cp { hitsM += 1 }
                        else { hitsP += 1 }
                    } else {
                        curGap += 1
                        if curGap > maxGap { return (0, x) }
                    }
                }
                let exactX = (hitsM > hits0 && hitsM >= hitsP) ? (x - 1) : ((hitsP > hits0 && hitsP > hitsM) ? (x + 1) : x)
                return (Double(hits) / Double(ye - ys), exactX)
            }

            func hOutsideStats(y: Int, dir: Int, x0: Int, x1: Int, skip: Int) -> (clean: Bool, avgLuma: Int) {
                let oy = y + dir * 2
                guard oy >= 1, oy < gh - 1, x1 - x0 > skip * 2 + 4 else { return (true, -1) }
                var dirty = 0
                var sum = 0
                var total = 0
                for x in (x0 + skip)..<(x1 - skip) {
                    total += 1
                    let l = Int(luma[oy * gw + x])
                    sum += l
                    if abs(l - Int(luma[oy * gw + x - 1])) > 8 || edgeV[oy * gw + x] >= 8 {
                        dirty += 1
                    }
                }
                guard total > 0 else { return (true, -1) }
                return (Double(dirty) / Double(total) <= 0.18, sum / total)
            }

            func hCoverage(y: Int, x0: Int, x1: Int, skip: Int) -> Double {
                let xs = x0 + skip
                let xe = x1 - skip
                guard xe > xs + 2 else { return 0 }
                var hits = 0
                for x in xs..<xe {
                    let e = max(Int(edgeH[y * gw + x]), Int(edgeH[(y - 1) * gw + x]), Int(edgeH[(y + 1) * gw + x]))
                    if e >= 6 { hits += 1 }
                }
                return Double(hits) / Double(xe - xs)
            }

            for i in 0..<filteredH.count {
                let top = filteredH[i]
                var firstMatch: (rect: CGRect, botY: Int, clean: Bool, lumaMatch: Bool)?
                var outerMatch: (rect: CGRect, botY: Int, clean: Bool, lumaMatch: Bool)?

                for j in (i + 1)..<filteredH.count {
                    let bot = filteredH[j]
                    let ch = bot.y - top.y
                    if ch < minCardH { continue }
                    if ch > Int(Double(ph) * 0.94) { break }
                    let leftAligned = abs(top.x0 - bot.x0) <= 6
                    let rightAligned = abs(top.x1 - bot.x1) <= 6
                    guard leftAligned || rightAligned else { continue }
                    guard abs(top.x0 - bot.x0) <= 24, abs(top.x1 - bot.x1) <= 24 else { continue }

                    let lx = min(top.x0, bot.x0)
                    let rx = max(top.x1, bot.x1)
                    guard rx - lx >= minCardW else { continue }

                    let skip = min(maxCornerSearch, max(baseCornerSkip, ch / 7))

                    var bestLC = 0.0
                    var bestLX = lx
                    for d in 0...skip {
                        let candidates = (d == 0) ? [lx] : (d <= 2 ? [lx - d, lx + d] : [lx - d])
                        for cx in candidates {
                            guard cx >= px0, cx < px1 - 1 else { continue }
                            let res = vEdgeContinuousCoverage(x: cx, y0: top.y, y1: bot.y, skip: skip)
                            if res.cov >= 0.86 {
                                bestLC = res.cov
                                bestLX = res.exactX
                                break
                            }
                            if res.cov > bestLC {
                                bestLC = res.cov
                                bestLX = res.exactX
                            }
                        }
                        if bestLC >= 0.86 { break }
                    }
                    guard bestLC >= 0.80 else { continue }

                    var bestRC = 0.0
                    var bestRX = rx
                    for d in 0...skip {
                        let candidates = (d == 0) ? [rx] : (d <= 2 ? [rx + d, rx - d] : [rx + d])
                        for cx in candidates {
                            guard cx > px0 + 1, cx <= px1 else { continue }
                            let res = vEdgeContinuousCoverage(x: cx, y0: top.y, y1: bot.y, skip: skip)
                            if res.cov >= 0.86 {
                                bestRC = res.cov
                                bestRX = res.exactX
                                break
                            }
                            if res.cov > bestRC {
                                bestRC = res.cov
                                bestRX = res.exactX
                            }
                        }
                        if bestRC >= 0.86 { break }
                    }
                    guard bestRC >= 0.80, bestRX - bestLX >= minCardW else { continue }

                    let topCov = hCoverage(y: top.y, x0: bestLX, x1: bestRX, skip: skip)
                    let botCov = hCoverage(y: bot.y, x0: bestLX, x1: bestRX, skip: skip)
                    let topOut = hOutsideStats(y: top.y, dir: -1, x0: bestLX, x1: bestRX, skip: skip)
                    let botOut = hOutsideStats(y: bot.y, dir: 1, x0: bestLX, x1: bestRX, skip: skip)
                    let lumaMatch = topOut.avgLuma < 0 || botOut.avgLuma < 0 || abs(topOut.avgLuma - botOut.avgLuma) <= 22
                    let standardEdges = topCov >= 0.65 && botCov >= 0.65 && max(topCov, botCov) >= 0.82
                    let brightTopPhoto = topCov >= 0.35 && botCov >= 0.80 && bestLC >= 0.85 && bestRC >= 0.85 && topOut.clean && botOut.clean && lumaMatch
                    guard standardEdges || brightTopPhoto else { continue }

                    let rect = refineOuterBounds(
                        x0: bestLX, y0: top.y, x1: bestRX, y1: bot.y,
                        paneBounds: (px0, py0, px1, py1)
                    )
                    guard !rect.isEmpty else { continue }

                    let entry = (rect: rect, botY: bot.y, clean: botOut.clean, lumaMatch: lumaMatch)
                    if firstMatch == nil {
                        firstMatch = entry
                    } else {
                        outerMatch = entry
                    }
                }

                if let first = firstMatch {
                    if let outer = outerMatch,
                       (!first.clean || !first.lumaMatch) && outer.clean && outer.lumaMatch {
                        cardRects.append(outer.rect)
                    } else {
                        cardRects.append(first.rect)
                        if let outer = outerMatch, outer.botY - first.botY >= minCardH {
                            cardRects.append(outer.rect)
                        }
                    }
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
