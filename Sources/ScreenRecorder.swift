import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// 录制整块屏幕、选定的窗口或框选的区域，保存为「影片/浮图」里的 mp4。不含麦克风。
/// 整屏和区域走 AVFoundation 的屏幕输入，窗口用单帧抓取循环，避免出现系统控制中心里的「共享」指示。
@MainActor
final class ScreenRecorder: NSObject {
    static let shared = ScreenRecorder()

    enum Target {
        case display(NSScreen)
        case window(SCWindow)
        case region(NSScreen, CGRect)
    }

    private(set) var isRecording = false
    private var session: RecordingSession?
    private var outputURL: URL?
    private var stopCapture: (() async -> Void)?
    private var stopping = false
    private var choosing = false
    private var previousApp: NSRunningApplication?
    var onRecordingChange: ((Bool) -> Void)?

    func toggle() {
        if isRecording {
            stop()
        } else if cancelChoosing() {
            return
        } else if !stopping {
            start()
        }
    }

    /// 正在等用户选录制内容时取消（再按一次录制快捷键、按了截图快捷键，或点击了别处）。
    @discardableResult
    func cancelChoosing() -> Bool {
        if RecordingToolbar.cancelActive() { return true }
        if RecordingWindowSelector.cancelActive() { return true }
        if RecordingRegionSelector.cancelActive() { return true }
        return false
    }

    func start() {
        guard !isRecording, !stopping, !choosing else { return }
        if ScreenshotEditor.shared.hasOpenEditor {
            ScreenshotEditor.shared.focusOpenEditor()
            HUD.shared.show("请先完成或取消当前截图")
            return
        }
        ScreenshotSelector.cancelActive()
        guard CaptureHub.shared.prepareScreenCapture(feature: "录制屏幕") else { return }
        guard let screen = ScreenLocator.underMouse() ?? NSScreen.main else {
            HUD.shared.show("找不到要录制的屏幕")
            return
        }
        choosing = true
        previousApp = NSWorkspace.shared.frontmostApplication
        activateApp()
        RecordingToolbar.show(on: screen) { [weak self] choice in
            guard let self else { return }
            switch choice {
            case nil:
                self.choosing = false
                self.restorePreviousApp()
            case .display:
                self.choosing = false
                self.restorePreviousApp()
                self.begin(.display(screen))
            case .window:
                Task { [weak self] in
                    await self?.chooseWindow()
                }
            case .region:
                RecordingRegionSelector.select { [weak self] outcome in
                    guard let self else { return }
                    self.choosing = false
                    self.restorePreviousApp()
                    guard let (pickedScreen, rect) = outcome else { return }
                    self.begin(.region(pickedScreen, rect))
                }
            }
        }
    }

    func stop() {
        guard isRecording, !stopping else { return }
        stopping = true
        isRecording = false
        HotkeyCenter.shared.unregisterRecordingEscape()
        onRecordingChange?(false)
        let stopper = stopCapture
        let session = self.session
        self.stopCapture = nil
        self.session = nil
        let url = outputURL
        Task { [weak self] in
            await stopper?()
            session?.finish { [weak self] success in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.stopping = false
                        if success, let url {
                            HUD.shared.show("录制已保存到「影片/\(AppInfo.name)」")
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            HUD.shared.show("录制没有保存成功")
                        }
                    }
                }
            }
        }
    }

    private func chooseWindow() async {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            choosing = false
            restorePreviousApp()
            HUD.shared.show("无法读取窗口列表")
            return
        }

        let candidates = Self.windowCandidates(in: content)
        guard !candidates.isEmpty else {
            choosing = false
            restorePreviousApp()
            HUD.shared.show("没有找到可录制的窗口")
            return
        }
        RecordingWindowSelector.select(candidates: candidates) { [weak self] window in
            guard let self else { return }
            self.choosing = false
            self.restorePreviousApp()
            guard let window else { return }
            self.begin(.window(window))
        }
    }

    /// 按屏幕上的前后顺序列出可截取/录制的窗口（最前面的排最前），支持悬浮小窗口与浮图自身常规窗口。
    static func windowCandidates(
        in content: SCShareableContent,
        excludingWindowIDs: Set<CGWindowID> = []
    ) -> [RecordingWindowSelector.Candidate] {
        let ours = Bundle.main.bundleIdentifier
        var byID: [CGWindowID: SCWindow] = [:]
        for window in content.windows { byID[window.windowID] = window }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let screenSizes = NSScreen.screens.map { $0.frame.size }
        var candidates: [RecordingWindowSelector.Candidate] = []
        var seen = Set<CGWindowID>()
        for info in list {
            guard let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            let id = CGWindowID(number)
            guard seen.insert(id).inserted else { continue }
            guard !excludingWindowIDs.contains(id) else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            // 0 = 普通窗口，1...19 = 置顶/悬浮小窗、模态面板等；>=20 为 Dock/菜单栏/弹窗菜单/遮罩。
            guard layer >= 0, layer <= 19 else { continue }
            guard ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.01 else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let x = (bounds["X"] as? NSNumber)?.doubleValue,
                  let y = (bounds["Y"] as? NSNumber)?.doubleValue,
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue else { continue }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            guard frame.width >= 24, frame.height >= 24 else { continue }
            guard let window = byID[id], window.isOnScreen,
                  let owner = window.owningApplication,
                  !owner.bundleIdentifier.isEmpty else { continue }
            // 后台驱动、自动化工具会在最前面放一层看不见的全屏透明窗口，录它只会得到黑屏，不算可选窗口。
            guard let running = NSRunningApplication(processIdentifier: owner.processID),
                  running.activationPolicy != .prohibited else { continue }
            let app = owner.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if owner.bundleIdentifier == ours && title.isEmpty { continue }
            if layer > 0 && title.isEmpty {
                let coversScreen = screenSizes.contains { frame.width >= $0.width * 0.95 && frame.height >= $0.height * 0.95 }
                if coversScreen { continue }
            }
            let label: String
            if app.isEmpty {
                label = title
            } else if title.isEmpty {
                label = app
            } else {
                label = "\(app) — \(title)"
            }
            candidates.append(RecordingWindowSelector.Candidate(
                window: window,
                frame: frame,
                title: label.isEmpty ? "窗口" : label
            ))
        }
        return candidates
    }

    /// 选窗口或框选时程序被激活到了前台，选完把焦点还给原来那个应用。
    private func restorePreviousApp() {
        guard let app = previousApp else { return }
        previousApp = nil
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier, !app.isTerminated else { return }
        if #available(macOS 14.0, *) {
            app.activate()
        } else {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    private func begin(_ target: Target) {
        guard !isRecording, !stopping else { return }
        isRecording = true
        onRecordingChange?(true)
        Task { [weak self] in
            await self?.beginCapture(target)
        }
    }

    private func recordingStartHint(_ target: String) -> String {
        let key = HotkeyCenter.shared.symbol(for: .record)
        let keyHint = key == "未设置" ? "" : "、按 \(key)"
        return "正在录制\(target)。按 Esc\(keyHint) 或点菜单栏「停止」结束"
    }

    private func displayScale(for window: SCWindow) -> CGFloat {
        Self.bestScreen(for: window.frame)?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private static func bestScreen(for cgRect: CGRect) -> NSScreen? {
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in NSScreen.screens {
            let overlap = ScreenGeometry.cgRect(fromAppKit: screen.frame).intersection(cgRect)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if best == nil || area > best!.area {
                best = (screen, area)
            }
        }
        return best?.screen
    }

    private func beginCapture(_ target: Target) async {
        do {
            let width: Int
            let height: Int
            let startMessage: String
            let prepare: (RecordingSession) async throws -> (() async -> Void)

            switch target {
            case .display(let screen):
                let scale = screen.backingScaleFactor
                width = max(2, Int((screen.frame.width * scale).rounded()) & ~1)
                height = max(2, Int((screen.frame.height * scale).rounded()) & ~1)
                startMessage = recordingStartHint("这块屏幕")
                prepare = { session in
                    let recorder = try AVScreenRecorder(screen: screen, cropRect: nil) { session.append(sample: $0) }
                    guard await recorder.start() else { throw NSError(domain: "local.tietu.pin", code: 6) }
                    return { await recorder.stop() }
                }

            case .region(let screen, let rect):
                let scale = screen.backingScaleFactor
                width = max(2, Int((rect.width * scale).rounded()) & ~1)
                height = max(2, Int((rect.height * scale).rounded()) & ~1)
                startMessage = recordingStartHint("所选区域")
                prepare = { session in
                    let recorder = try AVScreenRecorder(screen: screen, cropRect: rect) { session.append(sample: $0) }
                    guard await recorder.start() else { throw NSError(domain: "local.tietu.pin", code: 6) }
                    return { await recorder.stop() }
                }

            case .window(let window):
                guard window.frame.width >= 2, window.frame.height >= 2 else {
                    fail("窗口太小，无法录制")
                    return
                }
                // 只录这个窗口本身：被别的窗口挡住或移出屏幕一部分也照样完整录到。
                let scale = displayScale(for: window)
                width = max(2, Int((window.frame.width * scale).rounded()) & ~1)
                height = max(2, Int((window.frame.height * scale).rounded()) & ~1)
                startMessage = recordingStartHint("所选窗口")
                prepare = { session in
                    if #available(macOS 14.0, *) {
                        let loop = WindowCaptureLoop(window: window, width: width, height: height, session: session)
                        let task = Task.detached(priority: .userInitiated) { await loop.run() }
                        return {
                            task.cancel()
                            await task.value
                        }
                    }
                    // macOS 13 没有单帧抓取接口，只能按窗口所在的屏幕区域录。
                    guard let screen = Self.bestScreen(for: window.frame) ?? ScreenLocator.underMouse() ?? NSScreen.main else {
                        throw NSError(domain: "local.tietu.pin", code: 7)
                    }
                    let cgFrame = ScreenGeometry.cgRect(fromAppKit: screen.frame)
                    let local = CGRect(
                        x: window.frame.minX - cgFrame.minX,
                        y: window.frame.minY - cgFrame.minY,
                        width: window.frame.width,
                        height: window.frame.height
                    ).intersection(CGRect(origin: .zero, size: screen.frame.size))
                    let recorder = try AVScreenRecorder(screen: screen, cropRect: local) { session.append(sample: $0) }
                    guard await recorder.start() else { throw NSError(domain: "local.tietu.pin", code: 6) }
                    return { await recorder.stop() }
                }
            }

            let url = CaptureHub.mediaFolder(pictures: false).appendingPathComponent("录屏 \(CaptureHub.mediaStamp()).mp4")
            let session = try RecordingSession(url: url, width: width, height: height)
            self.session = session
            self.outputURL = url
            let stopper = try await prepare(session)
            self.stopCapture = stopper
            HotkeyCenter.shared.registerRecordingEscape { [weak self] in
                self?.stop()
            }
            HUD.shared.show(startMessage)
        } catch {
            if !CGPreflightScreenCaptureAccess() {
                isRecording = false
                stopping = false
                HotkeyCenter.shared.unregisterRecordingEscape()
                session?.cancel()
                session = nil
                onRecordingChange?(false)
                CaptureHub.shared.screenCaptureNeedsRelaunch(feature: "录制屏幕")
            } else {
                fail("无法开始录制")
            }
        }
    }

    private func fail(_ message: String) {
        isRecording = false
        stopping = false
        HotkeyCenter.shared.unregisterRecordingEscape()
        stopCapture = nil
        session?.cancel()
        session = nil
        onRecordingChange?(false)
        HUD.shared.show(message)
    }
}

/// 整屏或区域录制：AVFoundation 的屏幕输入，不会触发系统控制中心的「共享」指示。
private final class AVScreenRecorder: NSObject, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let sampleOutput: ScreenSampleOutput
    private let queue = DispatchQueue(label: "local.tietu.pin.record.av")

    init(screen: NSScreen, cropRect: CGRect?, onSample: @escaping @Sendable (CMSampleBuffer) -> Void) throws {
        sampleOutput = ScreenSampleOutput(onSample: onSample)
        super.init()
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
        guard let input = AVCaptureScreenInput(displayID: displayID) else {
            throw NSError(domain: "local.tietu.pin", code: 3)
        }
        session.beginConfiguration()
        input.capturesCursor = true
        input.minFrameDuration = CMTime(value: 1, timescale: 30)
        input.scaleFactor = max(1, screen.backingScaleFactor)
        if let cropRect { input.cropRect = cropRect }
        guard session.canAddInput(input) else { throw NSError(domain: "local.tietu.pin", code: 4) }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(sampleOutput, queue: queue)
        guard session.canAddOutput(output) else { throw NSError(domain: "local.tietu.pin", code: 5) }
        session.addOutput(output)
        session.commitConfiguration()
    }

    func start() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.startRunning()
                continuation.resume(returning: session.isRunning)
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.stopRunning()
                continuation.resume()
            }
        }
    }
}

private final class ScreenSampleOutput: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let onSample: @Sendable (CMSampleBuffer) -> Void

    init(onSample: @escaping @Sendable (CMSampleBuffer) -> Void) {
        self.onSample = onSample
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        onSample(sampleBuffer)
    }
}

/// 窗口录制：定时调用单帧抓取接口，只拿这个窗口自己的画面。不走持续的视频流，所以系统不会显示共享指示。
@available(macOS 14.0, *)
private final class WindowCaptureLoop: @unchecked Sendable {
    private let window: SCWindow
    private let width: Int
    private let height: Int
    private let session: RecordingSession

    init(window: SCWindow, width: Int, height: Int, session: RecordingSession) {
        self.window = window
        self.width = width
        self.height = height
        self.session = session
    }

    func run() async {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.queueDepth = 1

        let clock = CMClockGetHostTimeClock()
        let start = CMClockGetTime(clock)
        var frameIndex = 0
        while !Task.isCancelled {
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) {
                let now = CMClockGetTime(clock)
                let elapsed = CMTimeGetSeconds(CMTimeSubtract(now, start))
                session.append(cgImage: image, at: CMTime(seconds: max(0, elapsed), preferredTimescale: 600))
            }
            frameIndex += 1
            let elapsed = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(clock), start))
            let target = Double(frameIndex) / 30.0
            if target > elapsed, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64((target - elapsed) * 1_000_000_000))
            }
        }
    }
}

private final class RecordingSession: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let width: Int
    private let height: Int
    private let lock = NSLock()
    private var accepting = true
    private var sessionStarted = false
    private var firstPTS: CMTime?
    private var appendedFrames = 0

    init(url: URL, width: Int, height: Int) throws {
        self.width = width
        self.height = height
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else {
            throw NSError(domain: "local.tietu.pin", code: 1)
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "local.tietu.pin", code: 2)
        }
    }

    private func writerTime(for pts: CMTime) -> CMTime {
        guard pts.isNumeric else { return .zero }
        if let firstPTS {
            return CMTimeSubtract(pts, firstPTS)
        }
        firstPTS = pts
        if !sessionStarted {
            writer.startSession(atSourceTime: .zero)
            sessionStarted = true
        }
        return .zero
    }

    func append(sample: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, sample.isValid, let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = writerTime(for: CMSampleBufferGetPresentationTimeStamp(sample))
        guard input.isReadyForMoreMediaData else { return }
        if adaptor.append(buffer, withPresentationTime: time) {
            appendedFrames += 1
        }
    }

    func append(cgImage: CGImage, at time: CMTime) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, input.isReadyForMoreMediaData else { return }
        let writeTime = writerTime(for: time)
        var pixelBuffer: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        }
        if pixelBuffer == nil {
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer)
        }
        guard let pb = pixelBuffer else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let context = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo.rawValue
        ) else { return }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        if adaptor.append(pb, withPresentationTime: writeTime) {
            appendedFrames += 1
        }
    }

    func cancel() {
        lock.lock()
        accepting = false
        lock.unlock()
    }

    func finish(_ completion: @escaping (Bool) -> Void) {
        lock.lock()
        accepting = false
        let started = sessionStarted
        let frames = appendedFrames
        lock.unlock()
        guard started, frames > 0 else {
            writer.cancelWriting()
            completion(false)
            return
        }
        input.markAsFinished()
        writer.finishWriting {
            completion(self.writer.status == .completed)
        }
    }
}
