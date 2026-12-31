import AppKit

/// `--self-test` 时运行，不联网、不碰钥匙串，文件只写到临时目录。
@MainActor
enum NoteSelfTest {
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures.append(name) }
        }

        // Markdown 和富文本来回转换不走样
        let sample = """
        # 周会记录
        ## 结论
        今天确认了 **上线时间**，*周五*之前完成 `build.sh` 改造，详见 [需求文档](https://example.com/doc)。
        - 第一点
          - 子要点
        - [ ] 待办事项
        - [x] 已完成事项
        1. 第一步
        2. 第二步
        > 引用的一句话
        ```
        let x = 1
        ```
        ---
        ~~作废~~ ==重点== <u>下划线</u> https://example.com/raw

        \\- 不是列表 5\\*3
        """
        let roundTrip = NoteMarkdown.markdown(from: NoteMarkdown.attributed(from: sample))
        check(roundTrip == sample, "markdown round trip:\n\(roundTrip)")

        // 从网页粘贴的富文本：按字号认出标题，保留粗体和链接，去掉字体和颜色
        let pasted = NSMutableAttributedString()
        pasted.append(NSAttributedString(string: "Release Notes\n", attributes: [.font: NSFont(name: "Helvetica-Bold", size: 24) ?? NSFont.boldSystemFont(ofSize: 24)]))
        pasted.append(NSAttributedString(string: "Fixed ", attributes: [.font: NSFont(name: "Helvetica", size: 12) ?? NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.black]))
        pasted.append(NSAttributedString(string: "crash", attributes: [.font: NSFont(name: "Helvetica-Bold", size: 12) ?? NSFont.boldSystemFont(ofSize: 12)]))
        pasted.append(NSAttributedString(string: " see ", attributes: [.font: NSFont(name: "Helvetica", size: 12) ?? NSFont.systemFont(ofSize: 12)]))
        pasted.append(NSAttributedString(string: "issue", attributes: [.font: NSFont(name: "Helvetica", size: 12) ?? NSFont.systemFont(ofSize: 12), .link: URL(string: "https://example.com/1")!]))
        let normalized = NoteMarkdown.markdown(from: pasted, source: .pasted)
        check(normalized == "# Release Notes\nFixed **crash** see [issue](https://example.com/1)", "pasted rich text: \(normalized)")

        // 画板存取
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tietu-note-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NoteStore(root: root)
        do {
            var board = try store.create(title: "测试画板")
            let pixel = NSImage(size: NSSize(width: 40, height: 30), flipped: false) { rect in
                NSColor.systemBlue.setFill()
                rect.fill()
                return true
            }
            let asset = ImageDecoding.cgImage(from: pixel).flatMap { store.saveImage($0, board: board.id) }
            check(asset != nil, "save image asset")
            board.items = [
                NoteItem(id: "a", kind: .text, frame: CGRect(x: 10, y: 20, width: 280, height: 60), text: "# 标题\n正文", asset: nil, ocr: nil, created: Date(timeIntervalSince1970: 1_000)),
                NoteItem(id: "b", kind: .image, frame: CGRect(x: 320, y: 20, width: 40, height: 30), text: nil, asset: asset, ocr: "图中字", created: Date(timeIntervalSince1970: 2_000)),
            ]
            try store.save(board)
            let loaded = store.load(board.id)
            check(loaded?.items == board.items, "board json round trip")
            check(store.list().map(\.id) == [board.id], "board list")
            check(store.snapshot(board) != nil, "board snapshot")
            let exported = NoteLayout.exportMarkdown(board.items) { "图片/\($0.asset ?? "")" }
            check(exported.hasPrefix("# 标题\n正文\n\n![图片](图片/"), "markdown export: \(exported)")
            failures += canvasChecks(store: store, board: board)
        } catch {
            failures.append("board storage: \(error)")
        }

        // 流式返回的解析和 <think> 过滤
        let parser = AIStreamParser()
        check(parser.parse("data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}") == .content("你好"), "stream content")
        check(parser.parse("data: [DONE]") == .done, "stream done")
        check(parser.parse(": keep-alive") == nil, "stream comment")
        if case .failure = parser.parse("data: {\"error\":{\"message\":\"quota\"}}") {} else {
            failures.append("stream error event")
        }
        var filter = ThinkFilter()
        let streamed = ["<thi", "nk>先想", "一想</th", "ink>\n# 结", "果 <", "b>"].map { filter.feed($0) }.joined() + filter.finish()
        check(streamed == "\n# 结果 <b>", "think filter: \(streamed)")
        check(AIClient.completionText(Data("{\"choices\":[{\"message\":{\"content\":\"整理好了\"}}]}".utf8)) == "整理好了", "non-stream reply")

        check(AIEndpoint.normalizedBase("https://api.openai.com") == "https://api.openai.com/v1", "base url adds v1")
        check(AIEndpoint.normalizedBase(" https://x.com/v1/chat/completions/ ") == "https://x.com/v1", "base url strips path")
        check(AIEndpoint.normalizedBase("open.bigmodel.cn/api/paas/v4") == "https://open.bigmodel.cn/api/paas/v4", "base url keeps custom path")

        let body = AIClient.requestBody(model: "m", messages: [.user([.text("看图"), .image(dataURL: "data:image/jpeg;base64,AA==")])], stream: true)
        let bodyText = String(decoding: body, as: UTF8.self)
        check(bodyText.contains("image_url") && bodyText.contains("\"stream\":true"), "request body")

        // 图片占位符：编造的去掉、重复的去掉、漏掉的补到最后
        let validation = NoteOrganizer.validate("# 笔记\n{{img-002}}\n{{img-009}}\n文字\n{{ img-002 }}", known: ["img-001", "img-002"])
        check(validation.markdown == "# 笔记\n{{img-002}}\n\n文字\n\n## 其他图片\n\n{{img-001}}", "placeholder validation: \(validation.markdown)")
        check(validation.missing == ["img-001"] && validation.unknown == ["img-009"], "placeholder report")

        // 整理结果按节排版，图片放在所属小节右侧
        let placed = NoteOrganizer.layout("# 标题\n## 一\n内容一\n{{img-001}}\n## 二\n内容二", origin: .zero, imageSizes: ["img-001": CGSize(width: 640, height: 320)]) { _, _ in 100 }
        check(placed.count == 3, "layout count \(placed.count)")
        if placed.count == 3 {
            check(placed[0].markdown == "# 标题\n\n## 一\n内容一", "layout first section: \(placed[0].markdown ?? "")")
            check(placed[1].placeholder == "img-001" && placed[1].frame == CGRect(x: 464, y: 0, width: 320, height: 160), "layout image frame \(placed[1].frame)")
            check(placed[2].frame.minY == 192, "layout next section y \(placed[2].frame.minY)")
        }

        let order = NoteLayout.readingOrder([CGRect(x: 300, y: 12, width: 100, height: 40), CGRect(x: 0, y: 0, width: 100, height: 40), CGRect(x: 0, y: 200, width: 100, height: 40)]) { $0 }
        check(order.map(\.minX) == [0, 300, 0], "reading order")

        failures += editingChecks()
        failures += historyOrderChecks()
        failures += visualRegionChecks()
        failures += editorCropChecks()
        failures += frozenBrowserPopupChecks()
        failures += attachedLabelChecks()
        failures += attachedLabelRenderChecks()
        failures += translationPlaceholderChecks()
        failures += updateCheckerChecks()
        return failures
    }

    private static func frozenBrowserPopupChecks() -> [String] {
        func window(_ frame: CGRect, pid: pid_t = 42, layer: Int = 0, title: String = "") -> [String: Any] {
            [kCGWindowBounds as String: frame.dictionaryRepresentation,
             kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowName as String: title]
        }
        let popup = CGRect(x: -150, y: 40, width: 100, height: 80)
        let browser = window(CGRect(x: -300, y: 0, width: 300, height: 240), title: "Chrome")
        let cover = window(CGRect(x: -150, y: 40, width: 20, height: 80), pid: 7, title: "遮挡")
        let cases = [0, Int(CGWindowLevelForKey(.popUpMenuWindow))]
        for layer in cases {
            let targets = FrozenBrowserPopup.detect(in: [cover, window(popup, layer: layer), browser], browserPIDs: [42])
            guard targets.count == 1, let target = targets.first, target.frame == popup,
                  !target.contains(CGPoint(x: -140, y: 60)), target.contains(CGPoint(x: -90, y: 60)),
                  !target.contains(CGPoint(x: -160, y: 60)) else {
                return ["browser popup hit testing failed for layer \(layer)"]
            }
            guard let ctx = CGContext(data: nil, width: 600, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return ["browser popup test image context failed"]
            }
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 480))
            ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 300, y: 240, width: 200, height: 160))
            guard let image = ctx.makeImage() else { return ["browser popup test image failed"] }
            let shot = ScreenshotScreenShot(frame: CGRect(x: -300, y: 0, width: 300, height: 240), scale: 2, image: image)
            guard let result = target.capture(on: shot), result.frame == popup,
                  result.image.width == 200, result.image.height == 160,
                  let pixel = NSBitmapImageRep(cgImage: result.image).colorAt(x: 100, y: 80), pixel.greenComponent > 0.9 else {
                return ["browser popup frozen screenshot crop is offset or includes the whole browser"]
            }
        }
        let unrelated = window(popup, pid: 7, layer: 3)
        let regular = window(popup, title: "独立浏览器窗口")
        let tiny = window(CGRect(x: -150, y: 40, width: 100, height: 20), layer: 3)
        guard FrozenBrowserPopup.detect(in: [unrelated, regular, tiny, browser], browserPIDs: [42]).isEmpty else {
            return ["ordinary windows and tooltips must not be treated as browser popups"]
        }
        return []
    }

    private static func updateCheckerChecks() -> [String] {
        var failures: [String] = []
        if !UpdateChecker.isNewer("1.3.8", than: "1.3.7") {
            failures.append("update compare: 1.3.8 should be newer than 1.3.7")
        }
        if UpdateChecker.isNewer("1.3.7", than: "1.3.7") {
            failures.append("update compare: equal versions should not be newer")
        }
        if UpdateChecker.compare("1.10.0", "1.9.9") <= 0 {
            failures.append("update compare: 1.10.0 should be newer than 1.9.9")
        }
        return failures
    }

    private static func translationPlaceholderChecks() -> [String] {
        var failures: [String] = []
        let tv = TranslationInputTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        var states: [Bool] = []
        tv.onTypingStateChange = { active in
            states.append(active)
        }
        tv.setMarkedText("fanyi", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        if !tv.hasMarkedText() || !tv.isTypingActive || states.first != true {
            failures.append("translation IME marked text did not hide placeholder: hasMarked=\(tv.hasMarkedText()) active=\(tv.isTypingActive) states=\(states)")
        }
        tv.unmarkText()
        if tv.hasMarkedText() || tv.isTypingActive {
            failures.append("translation unmarkText did not reset typing active")
        }
        return failures
    }

    private static func attachedLabelRenderChecks() -> [String] {
        var failures: [String] = []
        let w = 600
        let h = 400
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return ["attached render context failed"] }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let cg = ctx.makeImage()!
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.borderless], backing: .buffered, defer: false)
        let canvas = AnnotationCanvasView(cgImage: cg, frame: NSRect(x: 0, y: 0, width: w, height: h))
        window.contentView = canvas
        canvas.configureZoom(baseScale: 1)

        let box = ScreenshotMarkup.Annotation(
            kind: .rectangle, color: .systemRed, lineWidth: 4,
            start: CGPoint(x: 200, y: 120), end: CGPoint(x: 400, y: 200)
        )
        canvas.annotations = [box]

        // 统计矩形区域（底左原点图像坐标）内的红色像素与纯白像素（用于验证「实色底牌 + 白字」）
        func badgeCounts(in image: CGImage, rectBL: CGRect) -> (red: Int, white: Int) {
            let rep = NSBitmapImageRep(cgImage: image)
            let leftX = max(0, Int(floor(rectBL.minX)))
            let rightX = min(rep.pixelsWide - 1, Int(ceil(rectBL.maxX)) - 1)
            let topRow = max(0, Int(floor(CGFloat(h) - rectBL.maxY)))
            let bottomRow = min(rep.pixelsHigh - 1, Int(ceil(CGFloat(h) - rectBL.minY)) - 1)
            guard leftX <= rightX, topRow <= bottomRow else { return (0, 0) }
            var red = 0, white = 0
            for row in topRow...bottomRow {
                for col in leftX...rightX {
                    guard let c = rep.colorAt(x: col, y: row) else { continue }
                    if c.redComponent > 0.75 && c.greenComponent < 0.45 && c.blueComponent < 0.45 {
                        red += 1
                    } else if c.redComponent > 0.94 && c.greenComponent > 0.94 && c.blueComponent > 0.94 {
                        white += 1
                    }
                }
            }
            return (red, white)
        }

        // 1. 自由文字回归：修复 NSTextStorage 弱引用提前释放导致的所有文字不渲染
        let freeText = ScreenshotMarkup.Annotation(
            kind: .text, color: .systemRed, lineWidth: 2,
            start: CGPoint(x: 50, y: 300), end: CGPoint(x: 50, y: 300),
            text: "自由文字", fontSize: 18, maxWidth: 0
        )
        let freeFlat = ScreenshotMarkup.flatten(cgImage: cg, annotations: canvas.annotations + [freeText])!
        if badgeCounts(in: freeFlat, rectBL: CGRect(x: 45, y: 295, width: 120, height: 30)).red < 20 {
            failures.append("free text annotation is invisible after commit")
        }

        // 2. 完整依附输入 → 提交链路：默认同色底牌 + 白字，提交后立即可见
        canvas.beginAttachedLabel(forShapeAt: 0)
        guard let tv = canvas.activeTextViewForTest else {
            return failures + ["attached editor did not open"]
        }
        tv.insertText("提交说明", replacementRange: tv.selectedRange())
        canvas.commitText()
        guard canvas.annotations.count == 2, canvas.annotations[1].kind == .text else {
            return failures + ["attached label was not committed into annotations"]
        }
        let committed = canvas.annotations[1]
        let committedPlacement = ScreenshotMarkup.attachedLabelPlacement(
            text: committed.text, fontSize: committed.fontSize, anchor: committed.anchor,
            box: CGRect(x: 200, y: 120, width: 200, height: 80), boxLineWidth: 4,
            imageSize: CGSize(width: w, height: h), displayScale: 1
        )
        let cTextRect = CGRect(x: committedPlacement.origin.x, y: committedPlacement.origin.y, width: committedPlacement.size.width, height: committedPlacement.size.height)
        let cCounts = badgeCounts(in: ScreenshotMarkup.flatten(cgImage: cg, annotations: canvas.annotations)!, rectBL: cTextRect)
        if cCounts.red < 20 || cCounts.white < 10 {
            failures.append("attached badge should have solid red background and white glyphs after commitText: counts=\(cCounts)")
        }
        if let cr = committed.color.usingColorSpace(.sRGB)?.redComponent,
           let br = box.color.usingColorSpace(.sRGB)?.redComponent,
           abs(cr - br) > 0.01 {
            failures.append("attached badge color should default to frame color")
        }
        if abs(committedPlacement.badgeRect.minY - (200 + 2 - 0.5)) > 0.01 {
            failures.append("top badge should sit outside above top border: badgeMinY=\(committedPlacement.badgeRect.minY)")
        }
        if abs(committedPlacement.badgeRect.minX - (200 - 2)) > 0.01 {
            failures.append("top badge left edge should align with box left border: badgeMinX=\(committedPlacement.badgeRect.minX)")
        }

        // 3. 三种依附位置都是同色实心底牌 + 白字
        for anchor in ScreenshotMarkup.LabelAnchor.allCases {
            let p = ScreenshotMarkup.attachedLabelPlacement(
                text: "说明文字测试", fontSize: 18, anchor: anchor,
                box: CGRect(x: 200, y: 120, width: 200, height: 80), boxLineWidth: 4,
                imageSize: CGSize(width: w, height: h), displayScale: 1
            )
            var label = ScreenshotMarkup.Annotation(
                kind: .text, color: .systemRed, lineWidth: 2,
                start: p.origin, end: p.origin, text: "说明文字测试", fontSize: 18,
                maxWidth: p.maxWidth, attachedId: box.id, anchor: anchor
            )
            label.filled = false
            let flat = ScreenshotMarkup.flatten(cgImage: cg, annotations: [box, label])!
            let area = CGRect(x: p.origin.x, y: p.origin.y, width: p.size.width, height: p.size.height)
            let counts = badgeCounts(in: flat, rectBL: area)
            if counts.red < 20 || counts.white < 10 {
                failures.append("attached badge/white text missing for anchor \(anchor): counts=\(counts)")
            }
        }
        return failures
    }

    private static func attachedLabelChecks() -> [String] {
        var failures: [String] = []
        let box = CGRect(x: 100, y: 100, width: 200, height: 80)
        let imageSize = CGSize(width: 800, height: 600)
        let fontSize: CGFloat = 18

        let top = ScreenshotMarkup.attachedLabelPlacement(
            text: "点击此处提交",
            fontSize: fontSize,
            anchor: .top,
            box: box,
            boxLineWidth: 4,
            imageSize: imageSize,
            displayScale: 1
        )
        if abs(top.badgeRect.minY - (box.maxY + 2 - 0.5)) > 0.01 || abs(top.badgeRect.minX - (box.minX - 2)) > 0.01 {
            failures.append("attached top badge should sit above border, left-aligned and connected: badgeRect=\(top.badgeRect)")
        }

        let bottom = ScreenshotMarkup.attachedLabelPlacement(
            text: "点击此处提交",
            fontSize: fontSize,
            anchor: .bottom,
            box: box,
            boxLineWidth: 4,
            imageSize: imageSize,
            displayScale: 1
        )
        if abs(bottom.badgeRect.maxY - (box.minY - 2 + 0.5)) > 0.01 || abs(bottom.badgeRect.minX - (box.minX - 2)) > 0.01 {
            failures.append("attached bottom badge should sit below border, left-aligned and connected: badgeRect=\(bottom.badgeRect)")
        }

        let inside = ScreenshotMarkup.attachedLabelPlacement(
            text: "内部说明文字内部说明文字内部说明文字",
            fontSize: fontSize,
            anchor: .inside,
            box: box,
            boxLineWidth: 4,
            imageSize: imageSize,
            displayScale: 1
        )
        if inside.maxWidth > box.width - 10 || abs(inside.origin.y + inside.size.height / 2 - box.midY) > 0.5 {
            failures.append("attached inside placement wrap/center mismatch: maxW=\(inside.maxWidth) boxW=\(box.width) origin=\(inside.origin)")
        }

        let edgeBox = CGRect(x: 20, y: 570, width: 120, height: 25)
        let clamped = ScreenshotMarkup.attachedLabelPlacement(
            text: "顶部靠近边缘的标签",
            fontSize: 18,
            anchor: .top,
            box: edgeBox,
            boxLineWidth: 2,
            imageSize: imageSize,
            displayScale: 1
        )
        if clamped.origin.y < 0 || clamped.origin.y + clamped.size.height > imageSize.height + 0.01 {
            failures.append("attached label should stay inside image bounds: \(clamped.origin.y) height=\(clamped.size.height)")
        }

        if ScreenshotMarkup.LabelAnchor.top.next != .inside
            || ScreenshotMarkup.LabelAnchor.inside.next != .bottom
            || ScreenshotMarkup.LabelAnchor.bottom.next != .top {
            failures.append("label anchor cycle order mismatch")
        }

        var shape = ScreenshotMarkup.Annotation(kind: .rectangle, color: .red, lineWidth: 4, start: .zero, end: CGPoint(x: 100, y: 60))
        let originalId = shape.id
        shape.id = originalId
        let label = ScreenshotMarkup.Annotation(
            kind: .text, color: .red, lineWidth: 2, start: .zero, end: .zero,
            text: "说明", fontSize: 18, attachedId: shape.id, anchor: .top
        )
        if label.attachedId != shape.id || label.anchor != .top {
            failures.append("annotation attached fields not preserved")
        }
        return failures
    }

    private static func editorCropChecks() -> [String] {
        var failures: [String] = []
        let w = 200
        let h = 120
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return ["editor crop context creation failed"]
        }
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // 在图像上部 (top-down y: 10..50 -> bottom-up y: 70..110) 放一块绿色区域
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 20, y: 70, width: 60, height: 40))
        guard let cg = ctx.makeImage() else {
            return ["editor crop image creation failed"]
        }
        let canvas = AnnotationCanvasView(cgImage: cg, frame: NSRect(x: 0, y: 0, width: w, height: h))
        canvas.configureCropRect(CGRect(x: 20, y: 70, width: 60, height: 40))
        guard let exportRect = canvas.exportCropTopLeftPixels(imageWidth: w, imageHeight: h) else {
            return ["editor crop exportCropTopLeftPixels returned nil"]
        }
        if exportRect != CGRect(x: 20, y: 10, width: 60, height: 40) {
            failures.append("editor crop top-left mismatch: \(exportRect)")
        }
        if let flat = ScreenshotMarkup.flatten(cgImage: cg, annotations: []),
           let cropped = flat.cropping(to: exportRect) {
            if cropped.width != 60 || cropped.height != 40 {
                failures.append("editor crop output size: \(cropped.width)x\(cropped.height)")
            } else if let rep = NSBitmapImageRep(cgImage: cropped).colorAt(x: 30, y: 20) {
                if rep.greenComponent < 0.8 || rep.blueComponent > 0.2 {
                    failures.append("editor crop color mismatch (Y flipped?): \(rep)")
                }
            }
        } else {
            failures.append("editor crop flatten/cropping failed")
        }
        let fresh = AnnotationCanvasView(cgImage: cg, frame: NSRect(x: 0, y: 0, width: w, height: h))
        if fresh.cropRectInBottomLeftPixels() != nil || fresh.hasActiveCrop {
            failures.append("pure block canvas should start without crop overlay")
        }
        fresh.toggleCropRect()
        if !fresh.cropEditing || fresh.cropRectInBottomLeftPixels() != nil || fresh.hasActiveCrop {
            failures.append("crop toggle full-bounds state mismatch")
        }
        fresh.cropRectForTest(CGRect(x: 10, y: 20, width: 100, height: 50))
        fresh.toggleCropRect()
        if fresh.cropEditing || !fresh.hasActiveCrop || fresh.cropRectInBottomLeftPixels() != CGRect(x: 10, y: 20, width: 100, height: 50) {
            failures.append("closing crop handles should keep adjusted crop range")
        }
        return failures
    }

    private static func visualRegionChecks() -> [String] {
        var failures: [String] = []
        let size = NSSize(width: 900, height: 600)
        let img = NSImage(size: size, flipped: true) { rect in
            NSColor(white: 0.97, alpha: 1).setFill()
            rect.fill()
            // 顶部栏分隔线
            NSColor(white: 0.80, alpha: 1).setFill()
            NSRect(x: 0, y: 48, width: 900, height: 2).fill()
            // 三栏竖向分隔线
            NSRect(x: 260, y: 50, width: 2, height: 550).fill()
            NSRect(x: 560, y: 50, width: 2, height: 550).fill()
            // 左栏底部的圆角卡片框
            NSColor.white.setFill()
            let card1 = NSBezierPath(roundedRect: NSRect(x: 20, y: 460, width: 220, height: 100), xRadius: 10, yRadius: 10)
            card1.fill()
            NSColor(white: 0.72, alpha: 1).setStroke()
            card1.lineWidth = 2
            card1.stroke()
            // 中栏卡片框
            let card2 = NSBezierPath(roundedRect: NSRect(x: 280, y: 90, width: 260, height: 120), xRadius: 10, yRadius: 10)
            card2.fill()
            card2.stroke()
            return true
        }
        guard let cg = ImageDecoding.cgImage(from: img) else {
            return ["visual region cgimage failed"]
        }
        let imgScale = max(1, CGFloat(cg.width) / size.width)
        guard let buf = ScreenVisualBuffer.make(from: cg, frame: CGRect(origin: .zero, size: size), scale: imgScale) else {
            return ["visual region buffer init failed"]
        }
        let regions = VisualRegionDetector.regions(in: buf, regionRect: CGRect(origin: .zero, size: size))
        let hasTop = regions.contains { $0.title == "顶部栏" && $0.frame.height <= 70 }
        let panes = regions.filter { $0.title == "页面分栏" }
        let cards = regions.filter { $0.title == "页面卡片" }
        if !hasTop || panes.count < 2 || cards.count < 2 {
            failures.append("visual region detection: top=\(hasTop) panes=\(panes.count) cards=\(cards.count)")
        }
        return failures
    }

    /// 跨年演练会把系统时间改到 12 月 31 日再改回来；改回来之后的新截图仍然要排在最前面。
    private static func historyOrderChecks() -> [String] {
        var failures: [String] = []
        func swatch(_ hue: CGFloat) -> NSImage {
            NSImage(size: NSSize(width: 60, height: 40), flipped: false) { rect in
                NSColor(calibratedHue: hue, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                rect.fill()
                return true
            }
        }
        let hub = CaptureHub()
        let future = Date().addingTimeInterval(13 * 86_400)
        for index in 0..<8 {
            hub.remember(image: swatch(CGFloat(index) / 10), title: "演练时的图 \(index)", source: .clipboard, date: future)
        }
        let latest = swatch(0.95)
        hub.remember(image: latest, title: "改回时间后的新截图", source: .screenshot, date: Date())
        if hub.history.first?.title != "改回时间后的新截图" || hub.history.count != 8 {
            failures.append("history after clock change: \(hub.history.map(\.title))")
        }
        hub.remember(image: swatch(0), title: "又复制了一次", source: .clipboard, date: future)
        if hub.history.first?.title != "又复制了一次" {
            failures.append("history re-copied image: \(hub.history.first?.title ?? "nil")")
        }
        return failures
    }

    private static func canvasChecks(store: NoteStore, board: NoteBoard) -> [String] {
        var failures: [String] = []
        let scroll = NoteScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let canvas = NoteCanvasView(frame: NSRect(x: 0, y: 0, width: 4000, height: 3000))
        scroll.documentView = canvas
        scroll.allowsMagnification = true
        canvas.load(board, store: store)
        canvas.restoreViewport(origin: nil, magnification: 1)
        // 文字卡片的高度按内容重新计算，位置和图片尺寸要原样保留
        let restored = canvas.snapshotItems()
        if restored.map(\.frame.origin) != board.items.map(\.frame.origin) || restored.last?.frame != board.items.last?.frame {
            failures.append("canvas keeps board coordinates: \(restored.map(\.frame))")
        }
        canvas.history.groupsByEvent = false
        canvas.history.beginUndoGrouping()
        canvas.addText(NoteClipboard.plainText("新卡片"), at: NSPoint(x: 100, y: 100), name: "粘贴")
        canvas.history.endUndoGrouping()
        if canvas.itemViews.count != 3 { failures.append("canvas add") }
        canvas.history.undo()
        if canvas.itemViews.count != 2 { failures.append("canvas undo") }
        canvas.history.redo()
        if canvas.snapshotItems().last?.text != "新卡片" { failures.append("canvas redo") }
        return failures
    }

    /// 输入时的 Markdown 快捷写法、列表续行和待办。
    private static func editingChecks() -> [String] {
        var failures: [String] = []
        let item = NoteItem(id: "t", kind: .text, frame: .zero, text: "", asset: nil, ocr: nil, created: Date())
        let card = NoteTextItemView(item: item)
        card.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView?.addSubview(card)
        let text = card.textView
        func type(_ value: String) {
            text.insertText(value, replacementRange: text.selectedRange())
        }
        type("-")
        type(" ")
        type("买牛奶")
        text.insertNewline(nil)
        type("买面包")
        text.insertNewline(nil)
        text.insertNewline(nil)
        type("#")
        type("#")
        type(" ")
        type("小结")
        let markdown = card.markdown
        if markdown != "- 买牛奶\n- 买面包\n## 小结" {
            failures.append("typing shortcuts: \(markdown.debugDescription)")
        }
        text.setSelectedRange(NSRange(location: 0, length: 7))
        text.noteTodoList(nil)
        if card.markdown != "- [ ] 买牛奶\n- [ ] 买面包\n## 小结" {
            failures.append("todo list: \(card.markdown.debugDescription)")
        }
        return failures
    }
}
