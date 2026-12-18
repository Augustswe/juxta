import AppKit
import UniformTypeIdentifiers

/// 按住 ⌘ 或 Control 滚动滚轮缩放，和贴图一致。
@MainActor
final class NoteScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) || flags.contains(.control), let document = documentView else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.08
        guard delta != 0 else { return }
        let point = document.convert(event.locationInWindow, from: nil)
        let target = min(maxMagnification, max(minMagnification, magnification * (1 + delta)))
        setMagnification(target, centeredAt: point)
    }
}

/// 无限画板。画板坐标存进文件；视图坐标 = 画板坐标 + boardOffset，往左上扩展时只改 boardOffset。
@MainActor
final class NoteCanvasView: NSView, NSMenuItemValidation {
    var store: NoteStore?
    private(set) var boardID = ""
    var onChange: (() -> Void)?
    var onSelectionChange: (() -> Void)?
    let history = UndoManager()

    private(set) var boardOffset = CGPoint(x: 1600, y: 1600)
    private var dragState: DragState?
    private var rubberView: NoteRubberBandView?
    private var adjustingExtent = false
    private var menuPoint = NSPoint.zero
    private weak var menuTarget: NoteItemView?

    private enum DragState {
        case pending(start: NSPoint, create: Bool)
        case rubber(start: NSPoint, base: Set<ObjectIdentifier>)
        case move(start: NSPoint, frames: [(NoteItemView, CGRect)], moved: Bool)
        case resize(view: NoteItemView, start: NSPoint, frame: CGRect)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(NoteClipboard.dropTypes)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var undoManager: UndoManager? { history }

    var itemViews: [NoteItemView] { subviews.compactMap { $0 as? NoteItemView } }
    var selectedViews: [NoteItemView] { itemViews.filter(\.isSelected) }
    var isEmptyBoard: Bool { itemViews.isEmpty }

    // MARK: - 载入与保存

    func load(_ board: NoteBoard, store: NoteStore) {
        self.store = store
        boardID = board.id
        history.removeAllActions()
        dragState = nil
        rubberView?.removeFromSuperview()
        rubberView = nil
        for view in itemViews { view.removeFromSuperview() }
        let content = board.items.reduce(CGRect.null) { $0.union($1.frame) }
        let pad: CGFloat = 1600
        boardOffset = content.isNull ? CGPoint(x: pad, y: pad) : CGPoint(x: pad - content.minX, y: pad - content.minY)
        for item in board.items {
            let view = makeView(for: item)
            view.canvas = self
            addSubview(view)
            view.frame = viewRect(item.frame)
            (view as? NoteTextItemView)?.fitHeight()
        }
        ensureExtent()
        needsDisplay = true
        onSelectionChange?()
    }

    func snapshotItems() -> [NoteItem] {
        itemViews.map { snapshot(of: $0) }
    }

    func snapshot(of view: NoteItemView) -> NoteItem {
        var item = view.item
        item.frame = boardRect(view.frame)
        if let card = view as? NoteTextItemView {
            item.text = card.markdown
        }
        return item
    }

    func image(for item: NoteItem) -> NSImage? {
        guard let store, let asset = item.asset else { return nil }
        return NSImage(contentsOf: store.assetURL(board: boardID, name: asset))
    }

    private func makeView(for item: NoteItem) -> NoteItemView {
        switch item.kind {
        case .text:
            return NoteTextItemView(item: item)
        case .image:
            return NoteImageItemView(item: item, image: image(for: item))
        }
    }

    func setOCR(_ text: String, for id: String) {
        guard let view = itemViews.first(where: { $0.item.id == id }), view.item.ocr != text else { return }
        view.item.ocr = text
        changed()
    }

    // MARK: - 坐标与范围

    func viewRect(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: boardOffset.x, dy: boardOffset.y) }
    func boardRect(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -boardOffset.x, dy: -boardOffset.y) }

    var viewOrigin: CGPoint {
        guard let clip = enclosingScrollView?.contentView else { return .zero }
        return CGPoint(x: clip.bounds.minX - boardOffset.x, y: clip.bounds.minY - boardOffset.y)
    }

    func restoreViewport(origin: CGPoint?, magnification: CGFloat?) {
        guard let scroll = enclosingScrollView else { return }
        scroll.magnification = min(scroll.maxMagnification, max(scroll.minMagnification, magnification ?? 1))
        ensureExtent()
        let content = itemViews.reduce(CGRect.null) { $0.union($1.frame) }
        let target: NSPoint
        if let origin {
            target = NSPoint(x: origin.x + boardOffset.x, y: origin.y + boardOffset.y)
        } else if !content.isNull {
            target = NSPoint(x: content.minX - 40, y: content.minY - 40)
        } else {
            target = NSPoint(x: boardOffset.x - 40, y: boardOffset.y - 40)
        }
        scroll.contentView.setBoundsOrigin(target)
        scroll.reflectScrolledClipView(scroll.contentView)
        ensureExtent()
    }

    /// 内容或可见区域靠近边缘时扩大画板，让它用起来没有边。
    func ensureExtent() {
        guard !adjustingExtent, let clip = enclosingScrollView?.contentView else { return }
        adjustingExtent = true
        defer { adjustingExtent = false }
        let visible = clip.bounds
        let content = itemViews.reduce(CGRect.null) { $0.union($1.frame) }
        let core = content.isNull ? visible : content.union(visible)
        let margin = max(1200, max(visible.width, visible.height) * 1.5)
        let shiftX = core.minX < margin * 0.5 ? ceil(margin - core.minX) : 0
        let shiftY = core.minY < margin * 0.5 ? ceil(margin - core.minY) : 0
        let width = max(frame.width, core.maxX + shiftX + margin)
        let height = max(frame.height, core.maxY + shiftY + margin)
        if width != frame.width || height != frame.height {
            setFrameSize(NSSize(width: width, height: height))
        }
        guard shiftX > 0 || shiftY > 0 else { return }
        boardOffset.x += shiftX
        boardOffset.y += shiftY
        for view in subviews {
            view.setFrameOrigin(NSPoint(x: view.frame.minX + shiftX, y: view.frame.minY + shiftY))
        }
        clip.setBoundsOrigin(NSPoint(x: visible.minX + shiftX, y: visible.minY + shiftY))
        enclosingScrollView?.reflectScrolledClipView(clip)
        needsDisplay = true
    }

    func boundsChanged() {
        ensureExtent()
        if isEmptyBoard { needsDisplay = true }
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        let magnification = enclosingScrollView?.magnification ?? 1
        if magnification >= 0.45 {
            let spacing: CGFloat = 24
            let dot: CGFloat = 1.6
            let path = NSBezierPath()
            var y = floor((dirtyRect.minY - boardOffset.y) / spacing) * spacing + boardOffset.y
            while y <= dirtyRect.maxY + spacing {
                var x = floor((dirtyRect.minX - boardOffset.x) / spacing) * spacing + boardOffset.x
                while x <= dirtyRect.maxX + spacing {
                    path.appendOval(in: NSRect(x: x - dot / 2, y: y - dot / 2, width: dot, height: dot))
                    x += spacing
                }
                y += spacing
            }
            NSColor.tertiaryLabelColor.withAlphaComponent(0.4).setFill()
            path.fill()
        }
        if isEmptyBoard, let visible = enclosingScrollView?.contentView.bounds {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineSpacing = 6
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.tertiaryLabelColor,
                .paragraphStyle: style,
            ]
            let hint = "点任意位置开始写字\n⌘V 粘贴图片或文字，也可以把图片拖进来\n在别的应用里复制后按 \(HotkeyCenter.shared.symbol(for: .collectToNote)) 也能记到这里"
            let rect = NSRect(x: visible.midX - 220, y: visible.midY - 40, width: 440, height: 90)
            (hint as NSString).draw(with: rect, options: [.usesLineFragmentOrigin], attributes: attrs)
        }
    }

    // MARK: - 空白处的鼠标

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let hadSelection = !selectedViews.isEmpty
        window?.makeFirstResponder(self)
        if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command) {
            dragState = .rubber(start: point, base: Set(selectedViews.map(ObjectIdentifier.init)))
        } else {
            setSelection([])
            dragState = .pending(start: point, create: !hadSelection)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch dragState {
        case .pending(let start, _):
            guard hypot(point.x - start.x, point.y - start.y) > 3 else { return }
            dragState = .rubber(start: start, base: [])
            updateRubber(from: start, to: point, base: [])
        case .rubber(let start, let base):
            updateRubber(from: start, to: point, base: base)
        default:
            break
        }
        autoscroll(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if case .pending(_, let create) = dragState, create, event.clickCount == 1 {
            createTextCard(at: point)
        }
        dragState = nil
        rubberView?.removeFromSuperview()
        rubberView = nil
    }

    private func updateRubber(from start: NSPoint, to point: NSPoint, base: Set<ObjectIdentifier>) {
        let rect = NSRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y))
        if rubberView == nil {
            let band = NoteRubberBandView(frame: rect)
            addSubview(band)
            rubberView = band
        }
        rubberView?.frame = rect
        for view in itemViews {
            view.isSelected = base.contains(ObjectIdentifier(view)) || view.frame.intersects(rect)
        }
        onSelectionChange?()
    }

    // MARK: - 卡片和图片上的鼠标

    func itemMouseDown(_ view: NoteItemView, event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        if event.modifierFlags.contains(.shift) {
            view.isSelected.toggle()
            onSelectionChange?()
            dragState = nil
            return
        }
        if !view.isSelected { setSelection([view]) }
        if event.clickCount == 2 {
            dragState = nil
            itemDoubleClicked(view)
            return
        }
        let local = view.convert(event.locationInWindow, from: nil)
        if view.resizeHandleRect.contains(local) {
            dragState = .resize(view: view, start: point, frame: view.frame)
        } else {
            dragState = .move(start: point, frames: selectedViews.map { ($0, $0.frame) }, moved: false)
        }
    }

    func itemMouseDragged(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch dragState {
        case .move(let start, let frames, _):
            for (view, frame) in frames {
                view.setFrameOrigin(NSPoint(x: round(frame.minX + point.x - start.x), y: round(frame.minY + point.y - start.y)))
            }
            dragState = .move(start: start, frames: frames, moved: true)
        case .resize(let view, let start, let frame):
            view.resize(from: frame, by: NSSize(width: point.x - start.x, height: point.y - start.y))
        default:
            break
        }
        autoscroll(with: event)
    }

    func itemMouseUp(_ view: NoteItemView, event: NSEvent) {
        switch dragState {
        case .move(_, let frames, true):
            registerFrames(frames.map { ($0.0, boardRect($0.1)) }, name: "移动")
            changed()
            ensureExtent()
        case .resize(let target, _, let frame) where target.frame != frame:
            registerFrames([(target, boardRect(frame))], name: "调整大小")
            changed()
            ensureExtent()
        default:
            break
        }
        dragState = nil
    }

    private func itemDoubleClicked(_ view: NoteItemView) {
        if let card = view as? NoteTextItemView {
            beginEditing(card)
        } else if let picture = view as? NoteImageItemView, let image = picture.image {
            CaptureHub.shared.pinExternal(image: image, title: "速记图片")
        }
    }

    // MARK: - 选择与编辑

    func setSelection(_ views: [NoteItemView]) {
        let chosen = Set(views.map(ObjectIdentifier.init))
        for view in itemViews {
            view.isSelected = chosen.contains(ObjectIdentifier(view))
        }
        onSelectionChange?()
    }

    func beginEditing(_ card: NoteTextItemView, atEnd: Bool = true) {
        setSelection([])
        window?.makeFirstResponder(card.textView)
        if atEnd {
            card.textView.setSelectedRange(NSRange(location: (card.textView.string as NSString).length, length: 0))
        }
        scrollToVisible(card.frame.insetBy(dx: -20, dy: -20))
    }

    func endEditing(select card: NoteTextItemView) {
        window?.makeFirstResponder(self)
        if card.superview === self, !card.isEmpty {
            setSelection([card])
        }
    }

    func createTextCard(at point: NSPoint) {
        let item = NoteItem(id: NoteItem.makeID(), kind: .text, frame: .zero, text: "", asset: nil, ocr: nil, created: Date())
        let card = NoteTextItemView(item: item)
        card.canvas = self
        let origin = NoteTextItemView.caretOffset
        card.frame = NSRect(x: round(point.x - origin.x), y: round(point.y - origin.y), width: NoteTextItemView.defaultWidth, height: 40)
        card.fitHeight()
        addItemOnTop(card)
        beginEditing(card)
    }

    func itemContentChanged(_ card: NoteTextItemView) {
        changed()
    }

    /// 点在别处时，没写字的卡片自动消失，不留撤销记录。
    func textCardDidEndEditing(_ card: NoteTextItemView) {
        guard card.isEmpty else {
            changed()
            return
        }
        DispatchQueue.main.async { [weak self, weak card] in
            MainActor.assumeIsolated {
                guard let self, let card, card.superview === self, card.isEmpty,
                      self.window?.firstResponder !== card.textView else { return }
                card.removeFromSuperview()
                self.changed()
                self.needsDisplay = true
            }
        }
    }

    // MARK: - 增删改（可撤销）

    private func addItemOnTop(_ view: NoteItemView) {
        view.canvas = self
        if let rubberView {
            addSubview(view, positioned: .below, relativeTo: rubberView)
        } else {
            addSubview(view)
        }
        needsDisplay = true
    }

    private func insert(_ views: [NoteItemView], name: String) {
        for view in views { addItemOnTop(view) }
        history.registerUndo(withTarget: self) { canvas in
            canvas.remove(views, name: name)
        }
        history.setActionName(name)
        changed()
        ensureExtent()
    }

    func remove(_ views: [NoteItemView], name: String) {
        if let responder = window?.firstResponder as? NSView, views.contains(where: { responder.isDescendant(of: $0) }) {
            window?.makeFirstResponder(self)
        }
        let entries = views
            .compactMap { view in subviews.firstIndex(of: view).map { (view, $0) } }
            .sorted { $0.1 < $1.1 }
        guard !entries.isEmpty else { return }
        for (view, _) in entries.reversed() {
            view.isSelected = false
            view.removeFromSuperview()
        }
        history.registerUndo(withTarget: self) { canvas in
            canvas.restore(entries, name: name)
        }
        history.setActionName(name)
        changed()
        onSelectionChange?()
        needsDisplay = true
    }

    private func restore(_ entries: [(NoteItemView, Int)], name: String) {
        for (view, index) in entries {
            view.canvas = self
            if index < subviews.count {
                addSubview(view, positioned: .below, relativeTo: subviews[index])
            } else {
                addSubview(view)
            }
        }
        history.registerUndo(withTarget: self) { canvas in
            canvas.remove(entries.map(\.0), name: name)
        }
        history.setActionName(name)
        setSelection(entries.map(\.0))
        changed()
        ensureExtent()
    }

    private func registerFrames(_ old: [(NoteItemView, CGRect)], name: String) {
        history.registerUndo(withTarget: self) { canvas in
            let current = old.map { ($0.0, canvas.boardRect($0.0.frame)) }
            for (view, frame) in old {
                view.frame = canvas.viewRect(frame)
                (view as? NoteTextItemView)?.fitHeight()
            }
            canvas.registerFrames(current, name: name)
            canvas.changed()
            canvas.ensureExtent()
        }
        history.setActionName(name)
    }

    private func reorder(_ views: [NoteItemView], toFront: Bool) {
        window?.makeFirstResponder(self)
        let before = itemViews
        for view in views { view.removeFromSuperview() }
        if toFront {
            for view in views { addItemOnTop(view) }
        } else {
            for view in views.reversed() { addSubview(view, positioned: .below, relativeTo: nil) }
        }
        registerOrder(before, name: toFront ? "置于顶层" : "置于底层")
        changed()
    }

    private func registerOrder(_ order: [NoteItemView], name: String) {
        history.registerUndo(withTarget: self) { canvas in
            let current = canvas.itemViews
            for view in order where view.superview === canvas {
                view.removeFromSuperview()
                canvas.addItemOnTop(view)
            }
            canvas.registerOrder(current, name: name)
            canvas.changed()
        }
        history.setActionName(name)
    }

    /// AI 整理后替换：旧的拿掉、新的放上，一步撤销。
    func replace(_ old: [NoteItemView], with items: [NoteItem], name: String) {
        let views = items.map(makeView(for:))
        for (view, item) in zip(views, items) {
            view.frame = viewRect(item.frame)
            (view as? NoteTextItemView)?.fitHeight()
        }
        remove(old, name: name)
        insert(views, name: name)
        setSelection([])
    }

    func changed() {
        onChange?()
    }

    // MARK: - 新内容

    @discardableResult
    func addText(_ text: NSAttributedString, at point: NSPoint, name: String, select: Bool = true) -> NoteTextItemView {
        let item = NoteItem(id: NoteItem.makeID(), kind: .text, frame: .zero, text: NoteMarkdown.markdown(from: text), asset: nil, ocr: nil, created: Date())
        let card = NoteTextItemView(item: item)
        card.frame = NSRect(x: round(point.x), y: round(point.y), width: NoteTextItemView.preferredWidth(for: text), height: 40)
        card.fitHeight()
        insert([card], name: name)
        if select { setSelection([card]) }
        return card
    }

    @discardableResult
    func addImages(_ images: [NSImage], at point: NSPoint, name: String, ocr: [String?] = [], select: Bool = true) -> [NoteImageItemView] {
        guard let store else { return [] }
        var views: [NoteImageItemView] = []
        var origin = NSPoint(x: round(point.x), y: round(point.y))
        for (index, image) in images.enumerated() {
            guard let cgImage = ImageDecoding.cgImage(from: image),
                  let asset = store.saveImage(cgImage, board: boardID) else { continue }
            let size = NoteImageItemView.displaySize(for: image, pixelWidth: cgImage.width)
            let item = NoteItem(
                id: NoteItem.makeID(), kind: .image, frame: .zero, text: nil, asset: asset,
                ocr: index < ocr.count ? ocr[index] : nil, created: Date()
            )
            let view = NoteImageItemView(item: item, image: ImageDecoding.stableImage(cgImage: cgImage))
            view.frame = NSRect(origin: origin, size: size)
            views.append(view)
            origin.x += size.width + 16
        }
        guard !views.isEmpty else {
            HUD.shared.show("无法读取这张图片")
            return []
        }
        insert(views, name: name)
        if select { setSelection(views) }
        return views
    }

    @discardableResult
    func paste(_ content: NoteClipboard.Content, at point: NSPoint, name: String, select: Bool = true) -> [NoteItemView] {
        switch content {
        case .images(let images):
            return addImages(images, at: point, name: name, select: select)
        case .text(let text, let images):
            let card = addText(text, at: point, name: name, select: select)
            guard !images.isEmpty else { return [card] }
            let pictures = addImages(images, at: NSPoint(x: card.frame.minX, y: card.frame.maxY + 12), name: name, select: false)
            return [card] + pictures
        }
    }

    /// 在卡片里粘贴图片：图片放在卡片下面，再在图片下面开一张新卡片，可以接着写。
    func pasteImages(_ images: [NSImage], from card: NoteTextItemView) {
        let empty = card.isEmpty
        let origin = empty ? card.frame.origin : NSPoint(x: card.frame.minX, y: card.frame.maxY + 12)
        window?.makeFirstResponder(self)
        if empty { card.removeFromSuperview() }
        let pictures = addImages(images, at: origin, name: "粘贴图片", select: false)
        guard let bottom = pictures.map(\.frame.maxY).max() else { return }
        let caret = NoteTextItemView.caretOffset
        createTextCard(at: NSPoint(x: origin.x + caret.x, y: bottom + 16 + caret.y))
    }

    /// 速记收集：放在现有内容的最下方，和内容左边对齐。
    @discardableResult
    func append(_ content: NoteClipboard.Content, name: String = "记到速记") -> [NoteItemView] {
        let added = paste(content, at: collectPoint(), name: name, select: false)
        if let first = added.first {
            scrollToVisible(first.frame.insetBy(dx: -24, dy: -24))
        }
        return added
    }

    func collectPoint() -> NSPoint {
        let content = itemViews.reduce(CGRect.null) { $0.union($1.frame) }
        if content.isNull {
            let visible = enclosingScrollView?.contentView.bounds ?? bounds
            return NSPoint(x: visible.minX + 40, y: visible.minY + 40)
        }
        return NSPoint(x: content.minX, y: content.maxY + 20)
    }

    func insertionPoint() -> NSPoint {
        guard let window, let clip = enclosingScrollView?.contentView else {
            return NSPoint(x: boardOffset.x + 40, y: boardOffset.y + 40)
        }
        let mouse = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let visible = clip.bounds.insetBy(dx: 20, dy: 20)
        if visible.contains(mouse) { return mouse }
        return NSPoint(x: visible.minX + 40, y: visible.minY + 40)
    }

    func addTextAtVisibleArea() {
        guard let clip = enclosingScrollView?.contentView else { return }
        let visible = clip.bounds
        let content = itemViews.reduce(CGRect.null) { $0.union($1.frame) }
        var point = NSPoint(x: visible.minX + 60, y: visible.minY + 60)
        if !content.isNull, visible.intersects(content) {
            point = NSPoint(x: content.minX + NoteTextItemView.caretOffset.x, y: min(content.maxY, visible.maxY - 80) + 24)
        }
        createTextCard(at: point)
    }

    // MARK: - 缩放

    func zoom(by factor: CGFloat) {
        guard let scroll = enclosingScrollView else { return }
        let visible = scroll.contentView.bounds
        let target = min(scroll.maxMagnification, max(scroll.minMagnification, scroll.magnification * factor))
        scroll.setMagnification(target, centeredAt: NSPoint(x: visible.midX, y: visible.midY))
        ensureExtent()
    }

    func zoomToActualSize() {
        guard let scroll = enclosingScrollView else { return }
        let visible = scroll.contentView.bounds
        scroll.setMagnification(1, centeredAt: NSPoint(x: visible.midX, y: visible.midY))
        ensureExtent()
    }

    func zoomToFit() {
        guard let scroll = enclosingScrollView else { return }
        let content = itemViews.reduce(CGRect.null) { $0.union($1.frame) }
        guard !content.isNull else {
            zoomToActualSize()
            return
        }
        scroll.magnify(toFit: content.insetBy(dx: -40, dy: -40))
        if scroll.magnification > 1 {
            scroll.setMagnification(1, centeredAt: NSPoint(x: content.midX, y: content.midY))
        }
        ensureExtent()
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        let selected = selectedViews
        let code = event.keyCode
        if !selected.isEmpty, code == 51 || code == 117 {
            remove(selected, name: "删除")
        } else if !selected.isEmpty, (123...126).contains(code) {
            nudge(selected, keyCode: code, step: event.modifierFlags.contains(.shift) ? 10 : 1)
        } else if code == 36 || code == 76, selected.count == 1, let card = selected.first as? NoteTextItemView {
            beginEditing(card)
        } else if code == 53, !selected.isEmpty {
            setSelection([])
        } else {
            super.keyDown(with: event)
        }
    }

    private func nudge(_ views: [NoteItemView], keyCode: UInt16, step: CGFloat) {
        registerFrames(views.map { ($0, boardRect($0.frame)) }, name: "移动")
        let delta: CGVector
        switch keyCode {
        case 123: delta = CGVector(dx: -step, dy: 0)
        case 124: delta = CGVector(dx: step, dy: 0)
        case 125: delta = CGVector(dx: 0, dy: step)
        default: delta = CGVector(dx: 0, dy: -step)
        }
        for view in views {
            view.setFrameOrigin(NSPoint(x: view.frame.minX + delta.dx, y: view.frame.minY + delta.dy))
        }
        changed()
    }

    // MARK: - 编辑菜单

    @objc func undo(_ sender: Any?) {
        history.undo()
    }

    @objc func redo(_ sender: Any?) {
        history.redo()
    }

    @objc func copy(_ sender: Any?) {
        let views = NoteLayout.readingOrder(selectedViews) { $0.frame }
        guard !views.isEmpty else {
            NSSound.beep()
            return
        }
        let text = NSMutableAttributedString()
        var images: [NSImage] = []
        for view in views {
            if let card = view as? NoteTextItemView, let storage = card.textView.textStorage, storage.length > 0 {
                if text.length > 0 { text.append(NSAttributedString(string: "\n\n", attributes: NoteStyle.bodyAttributes)) }
                text.append(storage)
            } else if let picture = view as? NoteImageItemView, let image = picture.image {
                images.append(image)
            }
        }
        NoteClipboard.write(text: text, images: images)
    }

    @objc func cut(_ sender: Any?) {
        let views = selectedViews
        guard !views.isEmpty else { return }
        copy(sender)
        remove(views, name: "剪切")
    }

    @objc func paste(_ sender: Any?) {
        guard let content = NoteClipboard.read(NSPasteboard.general) else {
            NSSound.beep()
            return
        }
        paste(content, at: insertionPoint(), name: "粘贴")
    }

    @objc func delete(_ sender: Any?) {
        remove(selectedViews, name: "删除")
    }

    override func selectAll(_ sender: Any?) {
        setSelection(itemViews)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): return history.canUndo
        case #selector(redo(_:)): return history.canRedo
        case #selector(copy(_:)), #selector(cut(_:)), #selector(delete(_:)): return !selectedViews.isEmpty
        case #selector(paste(_:)): return NSPasteboard.general.types?.isEmpty == false
        case #selector(selectAll(_:)): return !isEmptyBoard
        default: return true
        }
    }

    // MARK: - 右键菜单

    override func menu(for event: NSEvent) -> NSMenu? {
        menuPoint = convert(event.locationInWindow, from: nil)
        menuTarget = nil
        let menu = NSMenu()
        menu.addItem(menuItem("在这里写字", #selector(writeHereAction)))
        menu.addItem(menuItem("粘贴到这里", #selector(pasteHereAction)))
        menu.addItem(.separator())
        menu.addItem(menuItem("全选", #selector(selectAll(_:))))
        menu.addItem(menuItem("显示全部内容", #selector(fitAction)))
        menu.addItem(menuItem("实际大小", #selector(actualSizeAction)))
        return menu
    }

    func contextMenu(for view: NoteItemView, event: NSEvent) -> NSMenu? {
        if !view.isSelected { setSelection([view]) }
        window?.makeFirstResponder(self)
        menuTarget = view
        let menu = NSMenu()
        if view is NoteImageItemView {
            menu.addItem(menuItem("贴到屏幕上", #selector(pinImageAction)))
            menu.addItem(menuItem("复制图片", #selector(copy(_:))))
            menu.addItem(menuItem("识别图中文字", #selector(recognizeTextAction)))
            menu.addItem(menuItem("原始大小", #selector(naturalSizeAction)))
        } else {
            menu.addItem(menuItem("编辑文字", #selector(editAction)))
            menu.addItem(menuItem("复制", #selector(copy(_:))))
        }
        menu.addItem(.separator())
        menu.addItem(menuItem("置于顶层", #selector(bringToFrontAction)))
        menu.addItem(menuItem("置于底层", #selector(sendToBackAction)))
        menu.addItem(.separator())
        menu.addItem(menuItem("删除", #selector(delete(_:))))
        return menu
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func writeHereAction() { createTextCard(at: menuPoint) }

    @objc private func pasteHereAction() {
        guard let content = NoteClipboard.read(NSPasteboard.general) else {
            NSSound.beep()
            return
        }
        paste(content, at: menuPoint, name: "粘贴")
    }

    @objc private func fitAction() { zoomToFit() }
    @objc private func actualSizeAction() { zoomToActualSize() }

    @objc private func editAction() {
        if let card = menuTarget as? NoteTextItemView { beginEditing(card) }
    }

    @objc private func pinImageAction() {
        if let picture = menuTarget as? NoteImageItemView, let image = picture.image {
            CaptureHub.shared.pinExternal(image: image, title: "速记图片")
        }
    }

    @objc private func naturalSizeAction() {
        guard let picture = menuTarget as? NoteImageItemView, let image = picture.image,
              let cgImage = ImageDecoding.cgImage(from: image) else { return }
        registerFrames([(picture, boardRect(picture.frame))], name: "原始大小")
        let scale = picture.window?.backingScaleFactor ?? 2
        picture.setFrameSize(NSSize(width: CGFloat(cgImage.width) / scale, height: CGFloat(cgImage.height) / scale))
        changed()
        ensureExtent()
    }

    @objc private func bringToFrontAction() { reorder(selectedViews, toFront: true) }
    @objc private func sendToBackAction() { reorder(selectedViews, toFront: false) }

    @objc private func recognizeTextAction() {
        guard let picture = menuTarget as? NoteImageItemView, let image = picture.image,
              let cgImage = ImageDecoding.cgImage(from: image) else { return }
        HUD.shared.show("正在识别文字…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak picture] in
            let text = OCRService.recognize(cgImage: cgImage).map(\.text).joined(separator: "\n")
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let picture, picture.superview === self else { return }
                    guard !text.isEmpty else {
                        HUD.shared.show("没有识别到文字")
                        return
                    }
                    picture.item.ocr = text
                    self.addText(NoteClipboard.plainText(text), at: NSPoint(x: picture.frame.maxX + 16, y: picture.frame.minY), name: "识别文字")
                }
            }
        }
    }

    // MARK: - 拖放

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let content = NoteClipboard.read(sender.draggingPasteboard) else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        window?.makeFirstResponder(self)
        paste(content, at: point, name: "拖入")
        return true
    }
}

@MainActor
final class NoteRubberBandView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        bounds.fill()
        NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1
        path.stroke()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 画板上的一项。子类决定外观和缩放方式。
@MainActor
class NoteItemView: NSView {
    var item: NoteItem
    weak var canvas: NoteCanvasView?

    var isSelected = false {
        didSet { if isSelected != oldValue { refreshChrome() } }
    }

    var isHovered = false {
        didSet { if isHovered != oldValue { refreshChrome() } }
    }

    init(item: NoteItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { true }

    var resizeHandleRect: NSRect {
        NSRect(x: bounds.maxX - 16, y: bounds.maxY - 16, width: 16, height: 16)
    }

    func refreshChrome() {}

    func resize(from frame: CGRect, by delta: NSSize) {}

    func applyBorder(width: CGFloat, color: NSColor, fill: NSColor?) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.borderWidth = width
            self.layer?.borderColor = color.cgColor
            self.layer?.backgroundColor = fill?.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshChrome()
    }

    override func mouseDown(with event: NSEvent) { canvas?.itemMouseDown(self, event: event) }
    override func mouseDragged(with event: NSEvent) { canvas?.itemMouseDragged(event) }
    override func mouseUp(with event: NSEvent) { canvas?.itemMouseUp(self, event: event) }
    override func menu(for event: NSEvent) -> NSMenu? { canvas?.contextMenu(for: self, event: event) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}

@MainActor
final class NoteTextItemView: NoteItemView, NSTextViewDelegate {
    static let defaultWidth: CGFloat = 280
    static let handleHeight: CGFloat = 14
    static let inset: CGFloat = 6
    /// 新建卡片时，让光标正好出现在鼠标点的位置。
    static var caretOffset: NSPoint { NSPoint(x: inset + 4, y: handleHeight + 10) }

    let textView: NoteTextView
    private let textUndo = UndoManager()
    private let grip = NSImageView()
    private var cachedMarkdown: String?
    private(set) var isEditing = false

    override init(item: NoteItem) {
        textView = NoteTextView(usingTextLayoutManager: false)
        super.init(item: item)
        configure()
        textView.textStorage?.setAttributedString(NoteMarkdown.attributed(from: item.text ?? ""))
        cachedMarkdown = item.text ?? ""
        refreshChrome()
    }

    required init?(coder: NSCoder) {
        nil
    }

    var markdown: String {
        if let cachedMarkdown { return cachedMarkdown }
        let value = NoteMarkdown.markdown(from: textView.textStorage ?? NSAttributedString())
        cachedMarkdown = value
        return value
    }

    var isEmpty: Bool {
        textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func preferredWidth(for text: NSAttributedString) -> CGFloat {
        let natural = text.boundingRect(with: NSSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin]).width
        return min(480, max(180, ceil(natural) + inset * 2 + 16))
    }

    /// 和卡片同样的排版，算出一段文字需要的高度。
    static func measuredHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width - inset * 2 - 4, height: 1_000_000))
        container.lineFragmentPadding = 2
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = max(manager.usedRect(for: container).height, manager.defaultLineHeight(for: NoteStyle.font()))
        return ceil(handleHeight + used + 4 + inset)
    }

    private func configure() {
        textView.owner = self
        textView.delegate = self
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainerInset = NSSize(width: 2, height: 2)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: 200, height: 1_000_000)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = true
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.typingAttributes = NoteStyle.bodyAttributes
        textView.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        addSubview(textView)

        grip.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "拖动")
        grip.contentTintColor = .tertiaryLabelColor
        grip.isHidden = true
        addSubview(grip)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        textView.frame = NSRect(
            x: Self.inset,
            y: Self.handleHeight,
            width: max(40, bounds.width - Self.inset * 2),
            height: max(20, bounds.height - Self.handleHeight - Self.inset)
        )
        grip.frame = NSRect(x: bounds.midX - 10, y: 1, width: 20, height: Self.handleHeight - 2)
    }

    @discardableResult
    func fitHeight() -> Bool {
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return false }
        manager.ensureLayout(for: container)
        let font = textView.typingAttributes[.font] as? NSFont ?? NoteStyle.font()
        let used = max(manager.usedRect(for: container).height, manager.defaultLineHeight(for: font))
        let height = ceil(Self.handleHeight + used + textView.textContainerInset.height * 2 + Self.inset)
        guard abs(height - frame.height) > 0.5 else { return false }
        setFrameSize(NSSize(width: frame.width, height: height))
        return true
    }

    override func resize(from frame: CGRect, by delta: NSSize) {
        setFrameSize(NSSize(width: max(120, round(frame.width + delta.width)), height: frame.height))
        fitHeight()
    }

    func setEditing(_ editing: Bool) {
        isEditing = editing
        refreshChrome()
    }

    override func refreshChrome() {
        if isSelected {
            applyBorder(width: 2, color: .controlAccentColor, fill: NSColor.controlAccentColor.withAlphaComponent(0.06))
        } else if isEditing {
            applyBorder(width: 1, color: NSColor.controlAccentColor.withAlphaComponent(0.55), fill: NSColor.textBackgroundColor.withAlphaComponent(0.9))
        } else if isHovered {
            applyBorder(width: 1, color: .separatorColor, fill: NSColor.textBackgroundColor.withAlphaComponent(0.7))
        } else {
            applyBorder(width: 0, color: .clear, fill: nil)
        }
        grip.isHidden = !(isHovered || isSelected || isEditing)
    }

    func textDidChange(_ notification: Notification) {
        cachedMarkdown = nil
        fitHeight()
        canvas?.itemContentChanged(self)
    }

    func textDidEndEditing(_ notification: Notification) {
        canvas?.textCardDidEndEditing(self)
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        textUndo
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            canvas?.endEditing(select: self)
            return true
        }
        return false
    }
}

@MainActor
final class NoteImageItemView: NoteItemView {
    let image: NSImage?
    private let imageView = NSImageView()
    private let handle = NSView()

    init(item: NoteItem, image: NSImage?) {
        self.image = image
        super.init(item: item)
        layer?.cornerRadius = 3
        layer?.masksToBounds = true
        imageView.image = image ?? NSImage(systemSymbolName: "photo", accessibilityDescription: "图片文件不见了")
        imageView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imageView)
        handle.wantsLayer = true
        handle.layer?.cornerRadius = 2
        handle.isHidden = true
        addSubview(handle)
        toolTip = "双击贴到屏幕上，右键可以识别图中文字"
        refreshChrome()
    }

    required init?(coder: NSCoder) {
        nil
    }

    static func displaySize(for image: NSImage, pixelWidth: Int) -> NSSize {
        var size = image.size
        if size.width >= CGFloat(pixelWidth) - 1, pixelWidth > 800 {
            size = NSSize(width: size.width / 2, height: size.height / 2)
        }
        let scale = min(1, 420 / max(size.width, 1), 420 / max(size.height, 1))
        return NSSize(width: max(24, round(size.width * scale)), height: max(24, round(size.height * scale)))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        imageView.frame = bounds
        handle.frame = NSRect(x: bounds.maxX - 11, y: bounds.maxY - 11, width: 9, height: 9)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func refreshChrome() {
        applyBorder(width: isSelected ? 2 : (isHovered ? 1 : 0), color: isSelected ? .controlAccentColor : .separatorColor, fill: nil)
        handle.isHidden = !isSelected
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.handle.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }

    override func resize(from frame: CGRect, by delta: NSSize) {
        let aspect = frame.height > 0 ? frame.width / frame.height : 1
        let width = max(40, round(frame.width + delta.width))
        setFrameSize(NSSize(width: width, height: round(width / aspect)))
    }
}
