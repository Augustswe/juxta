import AppKit
import ScreenCaptureKit

struct ScreenshotScreenShot {
    let frame: CGRect
    let scale: CGFloat
    let image: CGImage

    func crop(to rect: CGRect) -> CGImage? {
        let scaleX = frame.width > 0 ? CGFloat(image.width) / frame.width : scale
        let scaleY = frame.height > 0 ? CGFloat(image.height) / frame.height : scale
        let pixels = CGRect(
            x: ((rect.minX - frame.minX) * scaleX).rounded(),
            y: ((rect.minY - frame.minY) * scaleY).rounded(),
            width: (rect.width * scaleX).rounded(),
            height: (rect.height * scaleY).rounded()
        ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        return image.cropping(to: pixels)
    }
}

struct FrozenBrowserPopup {
    let frame: CGRect
    private let coveringFrames: [CGRect]

    func contains(_ point: CGPoint) -> Bool {
        frame.contains(point) && !coveringFrames.contains { $0.contains(point) }
    }

    func capture(on shot: ScreenshotScreenShot) -> (image: CGImage, frame: CGRect)? {
        let visible = frame.intersection(shot.frame)
        guard !visible.isEmpty, let image = shot.crop(to: visible) else { return nil }
        return (image, visible)
    }

    static func detect(in list: [[String: Any]], browserPIDs: Set<pid_t>) -> [FrozenBrowserPopup] {
        let windows = list.compactMap { info -> (pid: pid_t, layer: Int, frame: CGRect, title: String)? in
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.01,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  !frame.isEmpty else { return nil }
            let title = (info[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (pid, layer, frame, title)
        }
        return windows.enumerated().compactMap { index, window in
            let frame = window.frame
            // 浏览器的工具栏弹窗通常是无标题窗口，也可能位于普通窗口之上的层。
            guard browserPIDs.contains(window.pid), window.layer >= 0,
                  window.layer <= CGWindowLevelForKey(.popUpMenuWindow),
                  window.layer > 0 || window.title.isEmpty,
                  frame.width >= 48, frame.height >= 36 else { return nil }
            let area = frame.width * frame.height
            // 限定为叠在同进程较大浏览器窗口上的小窗，不把独立浏览器窗口替换成冻帧裁剪。
            let hasParentBehind = windows.dropFirst(index + 1).contains { parent in
                guard parent.pid == window.pid, parent.layer == 0,
                      parent.frame.width >= frame.width, parent.frame.height >= frame.height,
                      parent.frame.width * parent.frame.height >= area * 1.5 else { return false }
                let overlap = parent.frame.intersection(frame)
                return !overlap.isEmpty && overlap.width * overlap.height >= area * 0.5
            }
            guard hasParentBehind else { return nil }
            let coveringFrames = windows.prefix(index).filter { $0.layer >= 0 && $0.frame.intersects(frame) }.map(\.frame)
            return FrozenBrowserPopup(frame: frame, coveringFrames: coveringFrames)
        }
    }
}

struct ScreenshotTarget {
    let window: SCWindow?
    let windowFrame: CGRect
    let hitFrame: CGRect
    let windowTitle: String
    let regionTitle: String?
    let canCropFromFreeze: Bool
    var popup: FrozenBrowserPopup? = nil
}

struct CapturedWindow {
    let image: CGImage
    let localContentFrame: CGRect?
}

/// 截图选择界面：鼠标移到窗口上会高亮，单击直接截这个窗口；按住拖动则框选区域；Esc 或右键取消。
/// 浏览器窗口会拆成标签栏、地址栏、书签栏、信息栏、网页内容等区域，悬停哪块截哪块，按住 ⌥ 截整个窗口。
@MainActor
final class ScreenshotSelector: NSObject {
    enum Result {
        case window(SCWindow, String, CGRect?, CGRect, CGRect? = nil)
        case region(CGImage, CGRect, String = "截图", CGRect? = nil)
    }

    private static var active: ScreenshotSelector?

    static var isActive: Bool { active != nil }

    static func focusActive() {
        active?.focusUnderMouse()
    }

    private var panels: [ScreenshotPickerPanel] = []
    private var pickerViews: [ScreenshotPickerView] = []
    private var keyMonitor: Any?
    private var flagsMonitor: Any?
    private var completion: (@MainActor (Result?) -> Void)?

    static func begin(completion: @escaping @MainActor (Result?) -> Void) {
        guard active == nil else {
            active?.focusUnderMouse()
            return
        }
        let selector = ScreenshotSelector()
        active = selector
        selector.prepare(completion: completion)
    }

    @discardableResult
    static func cancelActive() -> Bool {
        guard let active else { return false }
        active.finish(nil)
        return true
    }

    private func focusUnderMouse() {
        activateApp()
        let mouseCG = ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation)
        for panel in panels {
            panel.orderFrontRegardless()
        }
        if let idx = pickerViews.firstIndex(where: { $0.containsCGPoint(mouseCG) }) {
            panels[idx].makeKeyAndOrderFront(nil)
            panels[idx].makeFirstResponder(pickerViews[idx])
            pickerViews[idx].refreshHover()
        } else if let firstPanel = panels.first, let firstView = pickerViews.first {
            firstPanel.makeKeyAndOrderFront(nil)
            firstPanel.makeFirstResponder(firstView)
        }
    }

    private func prepare(completion: @escaping @MainActor (Result?) -> Void) {
        self.completion = completion
        // 截图面板激活浮图时，浏览器可能关闭扩展弹窗；先记下冻帧对应的候选。
        let browserPIDs = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            guard let id = app.bundleIdentifier, BrowserRegionDetector.isBrowserBundle(id) else { return nil }
            return app.processIdentifier
        })
        let windowList = browserPIDs.isEmpty ? [] : (
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        )
        let popupTargets = FrozenBrowserPopup.detect(in: windowList, browserPIDs: browserPIDs).map { popup in
            ScreenshotTarget(window: nil, windowFrame: popup.frame, hitFrame: popup.frame, windowTitle: "浏览器弹窗",
                             regionTitle: nil, canCropFromFreeze: true, popup: popup)
        }
        let shots = Self.captureScreenShots()
        guard !shots.isEmpty else {
            finish(nil)
            return
        }
        show(targets: popupTargets, shots: shots)
        guard !self.pickerViews.isEmpty else {
            finish(nil)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard ScreenshotSelector.active === self, self.completion != nil, !self.pickerViews.isEmpty else { return }
            let excluded = Set(self.panels.compactMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
            let candidates = content.map { ScreenRecorder.windowCandidates(in: $0, excludingWindowIDs: excluded) } ?? []
            let baseTargets = candidates.map { candidate in
                ScreenshotTarget(
                    window: candidate.window,
                    windowFrame: candidate.frame,
                    hitFrame: candidate.frame,
                    windowTitle: candidate.title,
                    regionTitle: nil,
                    canCropFromFreeze: false
                )
            }
            for view in self.pickerViews {
                view.updateTargets(popupTargets + baseTargets)
            }

            var browserQueries: [(index: Int, pid: pid_t, bundleID: String, frame: CGRect, title: String)] = []
            for (index, candidate) in candidates.enumerated() {
                guard let owner = candidate.window.owningApplication,
                      BrowserRegionDetector.isBrowserBundle(owner.bundleIdentifier) else { continue }
                browserQueries.append((
                    index: index,
                    pid: owner.processID,
                    bundleID: owner.bundleIdentifier,
                    frame: candidate.window.frame,
                    title: candidate.window.title ?? ""
                ))
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let mouseCG = ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation)
            let frontMostBrowserIndices = Set(
                browserQueries
                    .filter { q in q.frame.contains(mouseCG) || !candidates.prefix(q.index).contains(where: { $0.frame.contains(CGPoint(x: q.frame.midX, y: q.frame.midY)) }) }
                    .prefix(3)
                    .map(\.index)
            )
            let windowMeta: [(index: Int, frame: CGRect, pid: pid_t, window: SCWindow, title: String)] = candidates.enumerated().map {
                ($0.offset, $0.element.frame, $0.element.window.owningApplication?.processID ?? 0, $0.element.window, $0.element.title)
            }
            let screenSnapshots = shots.map { (frame: $0.frame, scale: $0.scale, image: $0.image) }

            let enriched: [ScreenshotTarget] = await Task.detached(priority: .userInitiated) {
                let buffers = screenSnapshots.compactMap { snap -> ScreenVisualBuffer? in
                    ScreenVisualBuffer.make(from: snap.image, frame: snap.frame, scale: snap.scale)
                }

                var browserMap: [Int: [BrowserRegion]] = [:]
                for q in browserQueries where frontMostBrowserIndices.contains(q.index) {
                    if let regions = BrowserRegionDetector.regions(
                        pid: q.pid,
                        bundleID: q.bundleID,
                        frame: q.frame,
                        title: q.title
                    ), !regions.isEmpty {
                        browserMap[q.index] = regions
                    }
                }

                var result: [ScreenshotTarget] = []
                var frontFrames: [CGRect] = []
                var analyzedVisual = 0

                for item in windowMeta {
                    let winFrame = item.frame
                    var browserRegions = browserMap[item.index] ?? []
                    let webAreaIndex = browserRegions.firstIndex { $0.title == "网页内容" }
                    let webAreaFrame = webAreaIndex.map { browserRegions[$0].frame }
                    if let webAreaIndex {
                        browserRegions.remove(at: webAreaIndex)
                    }

                    // 浏览器工具栏（标签栏、地址栏、书签栏）保持在最优先
                    for region in browserRegions {
                        let unoccluded = !frontFrames.contains { $0.intersects(region.frame) }
                        result.append(ScreenshotTarget(
                            window: item.window,
                            windowFrame: winFrame,
                            hitFrame: region.frame,
                            windowTitle: item.title,
                            regionTitle: region.title,
                            canCropFromFreeze: unoccluded
                        ))
                    }

                    // 纯视觉分栏与卡片轮廓检测（零权限对浏览器及各类桌面应用均生效）
                    let eligibleForVisual = item.pid != ownPID
                        && winFrame.width >= 260
                        && winFrame.height >= 180
                        && (winFrame.contains(mouseCG) || analyzedVisual < 4)
                    if eligibleForVisual {
                        let searchRect = (webAreaFrame ?? winFrame).intersection(winFrame)
                        let occludedMostly = frontFrames.contains { front in
                            let inter = front.intersection(searchRect)
                            return !inter.isNull && inter.width * inter.height >= searchRect.width * searchRect.height * 0.90
                        }
                        if !occludedMostly,
                           let bestBuffer = buffers.max(by: { a, b in
                               a.frame.intersection(searchRect).size.areaValue < b.frame.intersection(searchRect).size.areaValue
                           }) {
                            analyzedVisual += 1
                            let visualRegions = VisualRegionDetector.regions(in: bestBuffer, regionRect: searchRect)
                            for vr in visualRegions {
                                let center = CGPoint(x: vr.frame.midX, y: vr.frame.midY)
                                if frontFrames.contains(where: { $0.contains(center) }) {
                                    continue
                                }
                                let unoccluded = !frontFrames.contains { $0.intersects(vr.frame) }
                                result.append(ScreenshotTarget(
                                    window: item.window,
                                    windowFrame: winFrame,
                                    hitFrame: vr.frame,
                                    windowTitle: item.title,
                                    regionTitle: vr.title,
                                    canCropFromFreeze: unoccluded
                                ))
                            }
                        }
                    }

                    if let webAreaFrame {
                        let unoccluded = !frontFrames.contains { $0.intersects(webAreaFrame) }
                        result.append(ScreenshotTarget(
                            window: item.window,
                            windowFrame: winFrame,
                            hitFrame: webAreaFrame,
                            windowTitle: item.title,
                            regionTitle: "网页内容",
                            canCropFromFreeze: unoccluded
                        ))
                    }

                    result.append(ScreenshotTarget(
                        window: item.window,
                        windowFrame: winFrame,
                        hitFrame: winFrame,
                        windowTitle: item.title,
                        regionTitle: nil,
                        canCropFromFreeze: false
                    ))
                    frontFrames.append(winFrame)
                }
                return result
            }.value

            guard ScreenshotSelector.active === self, self.completion != nil, !enriched.isEmpty else { return }
            for view in self.pickerViews {
                view.updateTargets(popupTargets + enriched)
            }
        }
    }

    private static func captureScreenShots() -> [ScreenshotScreenShot] {
        var shots: [ScreenshotScreenShot] = []
        for screen in NSScreen.screens {
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let image = CGDisplayCreateImage(displayID) else { continue }
            shots.append(ScreenshotScreenShot(
                frame: ScreenGeometry.cgRect(fromAppKit: screen.frame),
                scale: max(1, screen.backingScaleFactor),
                image: image
            ))
        }
        return shots
    }

    private func show(targets: [ScreenshotTarget], shots: [ScreenshotScreenShot]) {
        let mouseCG = ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation)
        var createdPanels: [ScreenshotPickerPanel] = []
        var createdViews: [ScreenshotPickerView] = []

        for shot in shots {
            let panelFrame = ScreenGeometry.appKitRect(fromCG: shot.frame)
            let panel = ScreenshotPickerPanel(
                contentRect: panelFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.animationBehavior = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isReleasedWhenClosed = false
            panel.setFrame(panelFrame, display: false)

            let root = NSView(frame: NSRect(origin: .zero, size: panelFrame.size))
            root.wantsLayer = true
            let frozenView = NSView(frame: root.bounds)
            frozenView.wantsLayer = true
            frozenView.autoresizingMask = [.width, .height]
            let layer = CALayer()
            layer.frame = root.bounds
            layer.contents = shot.image
            layer.contentsScale = shot.scale
            layer.contentsGravity = .resize
            layer.isOpaque = true
            frozenView.layer?.addSublayer(layer)
            root.addSubview(frozenView)

            let view = ScreenshotPickerView(
                frame: root.bounds,
                targets: targets,
                contentOrigin: shot.frame.origin,
                shots: [shot]
            )
            view.autoresizingMask = [.width, .height]
            view.onPick = { [weak self] result in self?.finish(result) }
            view.onCancel = { [weak self] in self?.finish(nil) }
            root.addSubview(view)
            panel.contentView = root

            createdPanels.append(panel)
            createdViews.append(view)
        }

        panels = createdPanels
        pickerViews = createdViews

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self?.finish(nil) }
                return nil
            }
            return event
        }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                self?.pickerViews.forEach { $0.needsDisplay = true }
            }
            return event
        }

        for view in pickerViews {
            view.refreshHover()
        }
        for panel in panels {
            panel.orderFrontRegardless()
        }
        activateApp()
        if let idx = pickerViews.firstIndex(where: { $0.containsCGPoint(mouseCG) }) {
            panels[idx].makeKeyAndOrderFront(nil)
            panels[idx].makeFirstResponder(pickerViews[idx])
        } else if let firstPanel = panels.first, let firstView = pickerViews.first {
            firstPanel.makeKeyAndOrderFront(nil)
            firstPanel.makeFirstResponder(firstView)
        }
    }

    private func finish(_ result: Result?) {
        let callback = completion
        completion = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        pickerViews.removeAll()
        if ScreenshotSelector.active === self {
            ScreenshotSelector.active = nil
        }
        callback?(result)
    }

    /// 按窗口自身清晰度抓取这个窗口，不受被别的窗口遮挡影响。crop 是窗口本地坐标（左上角原点，单位点）。
    static func captureWindow(_ window: SCWindow, crop: CGRect? = nil) async -> CapturedWindow? {
        if #available(macOS 14.0, *) {
            let scale = windowScale(for: window)
            let width = max(2, Int((window.frame.width * scale).rounded()) & ~1)
            let height = max(2, Int((window.frame.height * scale).rounded()) & ~1)
            let configuration = SCStreamConfiguration()
            configuration.width = width
            configuration.height = height
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.showsCursor = false
            configuration.queueDepth = 1
            let filter = SCContentFilter(desktopIndependentWindow: window)
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) {
                return finalizeWindowImage(image, windowFrame: window.frame, localCrop: crop)
            }
        }
        guard let full = captureWindowFromScreen(window) else { return nil }
        return finalizeWindowImage(full, windowFrame: window.frame, localCrop: crop)
    }

    private static func finalizeWindowImage(_ image: CGImage, windowFrame: CGRect, localCrop: CGRect?) -> CapturedWindow? {
        if let localCrop {
            guard let cropped = croppingWindow(image, windowFrame: windowFrame, localCrop: localCrop) else { return nil }
            return CapturedWindow(image: cropped, localContentFrame: nil)
        }
        if let (trimmed, pixelRect) = trimmingTransparentBorder(image) {
            let scaleX = CGFloat(image.width) / max(1, windowFrame.width)
            let scaleY = CGFloat(image.height) / max(1, windowFrame.height)
            let local = CGRect(
                x: pixelRect.minX / scaleX,
                y: pixelRect.minY / scaleY,
                width: pixelRect.width / scaleX,
                height: pixelRect.height / scaleY
            )
            return CapturedWindow(image: trimmed, localContentFrame: local)
        }
        return CapturedWindow(image: image, localContentFrame: nil)
    }

    /// ScreenCaptureKit 对某些窗口（例如浏览器插件弹窗）会在图像边缘留下大片透明像素；裁掉透明边框，避免编辑器显示一大圈空白。
    private static func trimmingTransparentBorder(_ image: CGImage) -> (CGImage, CGRect)? {
        let width = image.width
        let height = image.height
        guard width > 1, height > 1 else { return nil }
        let bytesPerRow = width * 4
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let raw = context.data else { return nil }
        let pixels = raw.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)
        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1
        for y in 0..<height {
            let row = y * bytesPerRow
            for x in 0..<width where pixels[row + x * 4 + 3] > 0 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        if minX == 0, minY == 0, maxX == width - 1, maxY == height - 1 { return nil }
        let rect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        guard let cropped = image.cropping(to: rect) else { return nil }
        return (cropped, rect)
    }

    private static func croppingWindow(_ image: CGImage, windowFrame: CGRect, localCrop: CGRect?) -> CGImage? {
        guard let localCrop else { return image }
        guard windowFrame.width > 0, windowFrame.height > 0 else { return image }
        let scaleX = CGFloat(image.width) / windowFrame.width
        let scaleY = CGFloat(image.height) / windowFrame.height
        let pixels = CGRect(
            x: localCrop.minX * scaleX,
            y: localCrop.minY * scaleY,
            width: localCrop.width * scaleX,
            height: localCrop.height * scaleY
        ).integral.intersection(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard pixels.width >= 1, pixels.height >= 1 else { return image }
        return image.cropping(to: pixels) ?? image
    }

    private static func windowScale(for window: SCWindow) -> CGFloat {
        var best: (scale: CGFloat, area: CGFloat)?
        for screen in NSScreen.screens {
            let overlap = ScreenGeometry.cgRect(fromAppKit: screen.frame).intersection(window.frame)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if best == nil || area > best!.area {
                best = (screen.backingScaleFactor, area)
            }
        }
        return best?.scale ?? NSScreen.main?.backingScaleFactor ?? 1
    }

    private static func captureWindowFromScreen(_ window: SCWindow) -> CGImage? {
        var best: (screen: NSScreen, area: CGFloat)?
        for candidate in NSScreen.screens {
            let overlap = ScreenGeometry.cgRect(fromAppKit: candidate.frame).intersection(window.frame)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if best == nil || area > best!.area {
                best = (candidate, area)
            }
        }
        guard let screen = best?.screen else { return nil }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let full = CGDisplayCreateImage(displayID) else { return nil }
        let screenCG = ScreenGeometry.cgRect(fromAppKit: screen.frame)
        let scale = max(1, screen.backingScaleFactor)
        let local = CGRect(
            x: window.frame.minX - screenCG.minX,
            y: window.frame.minY - screenCG.minY,
            width: window.frame.width,
            height: window.frame.height
        )
        let pixels = CGRect(
            x: local.minX * scale,
            y: local.minY * scale,
            width: local.width * scale,
            height: local.height * scale
        ).integral.intersection(CGRect(x: 0, y: 0, width: CGFloat(full.width), height: CGFloat(full.height)))
        guard !pixels.isEmpty else { return nil }
        return full.cropping(to: pixels)
    }
}

private final class ScreenshotPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class ScreenshotPickerView: NSView {
    var onPick: ((ScreenshotSelector.Result) -> Void)?
    var onCancel: (() -> Void)?

    private var targets: [ScreenshotTarget]
    private let contentOrigin: CGPoint
    private let shots: [ScreenshotScreenShot]
    private var hovered: ScreenshotTarget?
    private var trackingAreaRef: NSTrackingArea?
    private var anchorLocal: NSPoint?
    private var dragRect: NSRect?
    private var dragging = false
    private var mouseLocal: NSPoint = .zero

    init(frame: NSRect, targets: [ScreenshotTarget], contentOrigin: CGPoint, shots: [ScreenshotScreenShot]) {
        self.targets = targets
        self.contentOrigin = contentOrigin
        self.shots = shots
        super.init(frame: frame)
    }

    func updateTargets(_ targets: [ScreenshotTarget]) {
        self.targets = targets
        if !dragging {
            refreshHover()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    func containsCGPoint(_ cg: CGPoint) -> Bool {
        shots.contains { $0.frame.contains(cg) }
    }

    func refreshHover() {
        let cg = ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation)
        mouseLocal = NSPoint(x: cg.x - contentOrigin.x, y: cg.y - contentOrigin.y)
        hovered = containsCGPoint(cg) ? target(atCG: cg) : nil
        if containsCGPoint(cg) {
            updateCursor()
        }
        needsDisplay = true
    }

    private var optionHeld: Bool {
        NSEvent.modifierFlags.contains(.option)
    }

    private func updateCursor() {
        NSCursor.crosshair.set()
    }

    private func target(atCG point: CGPoint) -> ScreenshotTarget? {
        targets.first { $0.popup?.contains(point) ?? $0.hitFrame.contains(point) }
    }

    private func target(at event: NSEvent) -> ScreenshotTarget? {
        let local = convert(event.locationInWindow, from: nil)
        return target(atCG: CGPoint(x: local.x + contentOrigin.x, y: local.y + contentOrigin.y))
    }

    private func highlightFrame(for target: ScreenshotTarget) -> CGRect {
        if optionHeld, target.regionTitle != nil {
            return target.windowFrame
        }
        return target.hitFrame
    }

    private func viewRect(for cgRect: CGRect) -> NSRect {
        NSRect(
            x: cgRect.minX - contentOrigin.x,
            y: cgRect.minY - contentOrigin.y,
            width: cgRect.width,
            height: cgRect.height
        ).integral
    }

    private func shot(at localRect: NSRect) -> ScreenshotScreenShot? {
        let center = CGPoint(
            x: localRect.midX + contentOrigin.x,
            y: localRect.midY + contentOrigin.y
        )
        if let match = shots.first(where: { $0.frame.contains(center) }) {
            return match
        }
        return shots.max { a, b in
            a.frame.intersection(localRect.offsetBy(dx: contentOrigin.x, dy: contentOrigin.y)).size.areaValue
                < b.frame.intersection(localRect.offsetBy(dx: contentOrigin.x, dy: contentOrigin.y)).size.areaValue
        }
    }

    private func cropRegion(localRect: NSRect) -> CGImage? {
        guard let shot = shot(at: localRect) else { return nil }
        return shot.crop(to: localRect.offsetBy(dx: contentOrigin.x, dy: contentOrigin.y))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        if dragging, let rect = dragRect {
            let selection = rect.intersection(bounds)
            guard selection.width > 1, selection.height > 1 else {
                fillScrim(in: context, excluding: nil)
                return
            }
            fillScrim(in: context, excluding: selection)
            context.setStrokeColor(NSColor.white.cgColor)
            context.setLineWidth(1.5)
            context.stroke(selection.insetBy(dx: 0.75, dy: 0.75))

            let scale = shot(at: selection)?.scale ?? 1
            let size = "\(Int((selection.width * scale).rounded())) × \(Int((selection.height * scale).rounded()))"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let textSize = (size as NSString).size(withAttributes: attributes)
            let labelX = min(bounds.maxX - textSize.width - 8, selection.minX + 8)
            let labelY: CGFloat
            if selection.minY - textSize.height - 12 >= 4 {
                labelY = selection.minY - textSize.height - 8
            } else {
                labelY = selection.minY + 8
            }
            let background = NSRect(x: labelX, y: labelY, width: textSize.width, height: textSize.height).insetBy(dx: -6, dy: -3)
            context.setFillColor(NSColor.black.withAlphaComponent(0.65).cgColor)
            context.fill(background)
            (size as NSString).draw(at: NSPoint(x: labelX, y: labelY), withAttributes: attributes)
            return
        }

        if let hovered {
            let rect = viewRect(for: highlightFrame(for: hovered)).intersection(bounds)
            if !rect.isEmpty {
                fillScrim(in: context, excluding: rect)
                context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor)
                context.fill(rect)
                context.setStrokeColor(NSColor.controlAccentColor.cgColor)
                context.setLineWidth(3)
                context.stroke(rect.insetBy(dx: 1.5, dy: 1.5))
            } else {
                fillScrim(in: context, excluding: nil)
            }
        } else {
            fillScrim(in: context, excluding: nil)
        }
        drawHint(in: context)
    }

    private func fillScrim(in context: CGContext, excluding cutout: CGRect?) {
        context.saveGState()
        if let cutout = cutout?.intersection(bounds), !cutout.isEmpty {
            context.beginPath()
            context.addRect(bounds)
            context.addRect(cutout)
            context.clip(using: .evenOdd)
        }
        context.setFillColor(NSColor.black.withAlphaComponent(0.18).cgColor)
        context.fill(bounds)
        context.restoreGState()
    }

    private func drawHint(in context: CGContext) {
        guard bounds.contains(mouseLocal) else { return }
        let hint: String
        if let hovered {
            if optionHeld, hovered.regionTitle != nil {
                hint = "单击截取整个窗口，拖动框选"
            } else if let region = hovered.regionTitle {
                hint = "单击截取\(region)，拖动框选 · ⌥ 截整窗"
            } else {
                hint = "单击截窗口，拖动框选区域"
            }
        } else {
            hint = "拖动框选区域，Esc 取消"
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (hint as NSString).size(withAttributes: attributes)
        let pillSize = NSSize(width: textSize.width + 16, height: textSize.height + 8)
        var x = mouseLocal.x + 16
        var y = mouseLocal.y + 18
        if x + pillSize.width > bounds.maxX - 8 { x = mouseLocal.x - pillSize.width - 16 }
        if y + pillSize.height > bounds.maxY - 8 { y = mouseLocal.y - pillSize.height - 18 }
        x = max(8, min(x, bounds.maxX - pillSize.width - 8))
        y = max(8, min(y, bounds.maxY - pillSize.height - 8))
        let pill = NSRect(origin: NSPoint(x: x, y: y), size: pillSize)
        context.setFillColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        context.addPath(CGPath(roundedRect: pill, cornerWidth: 6, cornerHeight: 6, transform: nil))
        context.fillPath()
        (hint as NSString).draw(at: NSPoint(x: x + 8, y: y + 4), withAttributes: attributes)
    }

    override func mouseMoved(with event: NSEvent) {
        guard anchorLocal == nil else { return }
        if window?.isKeyWindow == false {
            window?.makeKey()
        }
        mouseLocal = convert(event.locationInWindow, from: nil)
        hovered = target(at: event)
        updateCursor()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        guard anchorLocal == nil else { return }
        if window?.isKeyWindow == false {
            window?.makeKey()
        }
        refreshHover()
    }

    override func flagsChanged(with event: NSEvent) {
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard anchorLocal == nil else { return }
        mouseLocal = NSPoint(x: -1, y: -1)
        hovered = nil
        needsDisplay = true
        NSCursor.crosshair.set()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        mouseLocal = point
        anchorLocal = point
        dragRect = NSRect(origin: point, size: .zero)
        dragging = false
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = anchorLocal else { return }
        let point = convert(event.locationInWindow, from: nil)
        let rect = NSRect(
            x: min(anchor.x, point.x),
            y: min(anchor.y, point.y),
            width: abs(point.x - anchor.x),
            height: abs(point.y - anchor.y)
        )
        dragRect = rect
        if rect.width >= 3 || rect.height >= 3 {
            dragging = true
            hovered = nil
        }
        updateCursor()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let anchor = anchorLocal else { return }
        anchorLocal = nil
        let point = convert(event.locationInWindow, from: nil)
        let rect = NSRect(
            x: min(anchor.x, point.x),
            y: min(anchor.y, point.y),
            width: abs(point.x - anchor.x),
            height: abs(point.y - anchor.y)
        )
        let wasDragging = dragging && rect.width >= 4 && rect.height >= 4
        dragging = false
        dragRect = nil
        needsDisplay = true

        if wasDragging {
            if let image = cropRegion(localRect: rect) {
                let frame = CGRect(
                    x: rect.minX + contentOrigin.x,
                    y: rect.minY + contentOrigin.y,
                    width: rect.width,
                    height: rect.height
                )
                onPick?(.region(image, frame))
            } else {
                onCancel?()
            }
            return
        }
        guard let target = target(at: event) else {
            onCancel?()
            return
        }
        if let popup = target.popup {
            guard let shot = shots.first, let result = popup.capture(on: shot) else {
                onCancel?()
                return
            }
            onPick?(.region(result.image, result.frame, target.windowTitle))
            return
        }
        guard let window = target.window else {
            onCancel?()
            return
        }
        if optionHeld, target.regionTitle != nil {
            onPick?(.window(window, target.windowTitle, nil, target.windowFrame, nil))
            return
        }
        if let region = target.regionTitle {
            if target.canCropFromFreeze {
                let local = viewRect(for: target.hitFrame).intersection(bounds)
                if local.width >= 4, local.height >= 4, let image = cropRegion(localRect: local) {
                    let frame = CGRect(
                        x: local.minX + contentOrigin.x,
                        y: local.minY + contentOrigin.y,
                        width: local.width,
                        height: local.height
                    )
                    onPick?(.region(image, frame, "\(target.windowTitle) · \(region)"))
                    return
                }
            }
            let crop = CGRect(
                x: target.hitFrame.minX - target.windowFrame.minX,
                y: target.hitFrame.minY - target.windowFrame.minY,
                width: target.hitFrame.width,
                height: target.hitFrame.height
            )
            onPick?(.window(window, "\(target.windowTitle) · \(region)", crop, target.hitFrame, nil))
        } else {
            onPick?(.window(window, target.windowTitle, nil, target.windowFrame, nil))
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}

private extension CGSize {
    var areaValue: CGFloat { width * height }
}
