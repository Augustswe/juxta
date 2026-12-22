import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// 录制整块屏幕、选定的窗口或框选的区域，保存为「影片/贴图工具」里的 mp4。不含麦克风。
@MainActor
final class ScreenRecorder: NSObject, SCStreamDelegate {
    static let shared = ScreenRecorder()

    enum Target {
        case display(NSScreen)
        case window(SCWindow)
        case region(NSScreen, CGRect)
    }

    private(set) var isRecording = false
    private var stream: SCStream?
    private var output: RecorderOutput?
    private var session: RecordingSession?
    private var outputURL: URL?
    private let sampleQueue = DispatchQueue(label: "local.tietu.pin.record")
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
                RecordingRegionSelector.select(on: screen) { [weak self] rect in
                    guard let self else { return }
                    self.choosing = false
                    self.restorePreviousApp()
                    guard let rect else { return }
                    self.begin(.region(screen, rect))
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
        let stream = self.stream
        let session = self.session
        self.stream = nil
        self.session = nil
        let url = outputURL
        Task { [weak self] in
            try? await stream?.stopCapture()
            session?.finish { [weak self] success in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.stopping = false
                        if success, let url {
                            HUD.shared.show("录制已保存到「影片/贴图工具」")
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

    /// 按屏幕上的前后顺序列出可录制的窗口（最前面的排最前），由鼠标指向的窗口决定选哪个。
    static func windowCandidates(in content: SCShareableContent) -> [RecordingWindowSelector.Candidate] {
        let ours = Bundle.main.bundleIdentifier
        var byID: [CGWindowID: SCWindow] = [:]
        for window in content.windows { byID[window.windowID] = window }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var candidates: [RecordingWindowSelector.Candidate] = []
        var seen = Set<CGWindowID>()
        for info in list {
            guard let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            let id = CGWindowID(number)
            guard seen.insert(id).inserted else { continue }
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else { continue }
            guard ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0 else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let x = (bounds["X"] as? NSNumber)?.doubleValue,
                  let y = (bounds["Y"] as? NSNumber)?.doubleValue,
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue else { continue }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            guard frame.width >= 80, frame.height >= 60 else { continue }
            guard let window = byID[id], window.isOnScreen,
                  let owner = window.owningApplication,
                  !owner.bundleIdentifier.isEmpty, owner.bundleIdentifier != ours else { continue }
            // 后台驱动、自动化工具会在最前面放一层看不见的全屏透明窗口，录它只会得到黑屏，不算可选窗口。
            guard let running = NSRunningApplication(processIdentifier: owner.processID),
                  running.activationPolicy != .prohibited else { continue }
            let app = owner.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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

    private func display(for screen: NSScreen, in content: SCShareableContent) -> SCDisplay? {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return content.displays.first(where: { $0.displayID == id }) ?? content.displays.first
    }

    private func excludedOurWindows(in content: SCShareableContent) -> [SCWindow] {
        let bundleID = Bundle.main.bundleIdentifier
        var excludeIDs: Set<CGWindowID> = []
        if let number = HUD.shared.windowNumber, let id = CGWindowID(exactly: number) {
            excludeIDs.insert(id)
        }
        return content.windows.filter { window in
            window.owningApplication?.bundleIdentifier == bundleID && excludeIDs.contains(window.windowID)
        }
    }

    /// 开始录制的提示。macOS 自己的「共享」提示关不掉，这里说明一下怎么停、不用管它。
    private func recordingStartHint(_ target: String) -> String {
        let key = HotkeyCenter.shared.symbol(for: .record)
        let stop = key == "未设置" ? "按 Esc" : "按 Esc 或 \(key)"
        return "正在录制\(target)。\(stop) 停止；系统「共享」提示可忽略"
    }

    private func displayScale(for window: SCWindow) -> CGFloat {
        var best: (scale: CGFloat, area: CGFloat)?
        for screen in NSScreen.screens {
            let overlap = ScreenGeometry.cgRect(fromAppKit: screen.frame).intersection(window.frame)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if best == nil || area > best!.area {
                best = (screen.backingScaleFactor, area)
            }
        }
        return best?.scale ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func beginCapture(_ target: Target) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let ours = excludedOurWindows(in: content)
            let filter: SCContentFilter
            let width: Int
            let height: Int
            var sourceRect: CGRect?
            let startMessage: String

            switch target {
            case .display(let screen):
                guard let display = display(for: screen, in: content) else {
                    fail("找不到要录制的屏幕")
                    return
                }
                filter = SCContentFilter(display: display, excludingWindows: ours)
                width = max(2, Int(display.width) & ~1)
                height = max(2, Int(display.height) & ~1)
                startMessage = recordingStartHint("这块屏幕")

            case .window(let window):
                guard window.frame.width >= 2, window.frame.height >= 2 else {
                    fail("窗口太小，无法录制")
                    return
                }
                // 只录这个窗口本身：被别的窗口挡住或移出屏幕一部分也照样完整录到，和系统自带录制一样。
                let scale = displayScale(for: window)
                filter = SCContentFilter(desktopIndependentWindow: window)
                width = max(2, Int((window.frame.width * scale).rounded()) & ~1)
                height = max(2, Int((window.frame.height * scale).rounded()) & ~1)
                startMessage = recordingStartHint("所选窗口")

            case .region(let screen, let rect):
                guard let display = display(for: screen, in: content) else {
                    fail("找不到要录制的屏幕")
                    return
                }
                filter = SCContentFilter(display: display, excludingWindows: ours)
                let local = CGRect(
                    x: rect.minX,
                    y: screen.frame.height - rect.maxY,
                    width: rect.width,
                    height: rect.height
                )
                sourceRect = local
                let scale = screen.backingScaleFactor
                width = max(2, Int((rect.width * scale).rounded()) & ~1)
                height = max(2, Int((rect.height * scale).rounded()) & ~1)
                startMessage = recordingStartHint("所选区域")
            }

            let configuration = SCStreamConfiguration()
            if let sourceRect {
                configuration.sourceRect = sourceRect
            }
            configuration.width = width
            configuration.height = height
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.showsCursor = true
            configuration.queueDepth = 6
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)

            let url = CaptureHub.mediaFolder(pictures: false).appendingPathComponent("录屏 \(CaptureHub.mediaStamp()).mp4")
            let session = try RecordingSession(url: url, width: width, height: height)
            self.session = session
            self.outputURL = url

            let output = RecorderOutput { sample in
                session.append(sample)
            }
            self.output = output
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
            self.stream = stream
            HotkeyCenter.shared.registerRecordingEscape { [weak self] in
                self?.stop()
            }
            HUD.shared.show(startMessage)
        } catch {
            let nsError = error as NSError
            let denied = !CGPreflightScreenCaptureAccess() || nsError.code == -3801
            if denied {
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
        session?.cancel()
        session = nil
        onRecordingChange?(false)
        HUD.shared.show(message)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.isRecording else { return }
                self.stop()
            }
        }
    }

}

private final class RecordingSession: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let lock = NSLock()
    private var accepting = true
    private var sessionStarted = false

    init(url: URL, width: Int, height: Int) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        guard writer.canAdd(input) else {
            throw NSError(domain: "local.tietu.pin", code: 1)
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "local.tietu.pin", code: 2)
        }
    }

    func append(_ sample: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, sample.isValid else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        if !sessionStarted {
            writer.startSession(atSourceTime: time)
            sessionStarted = true
        }
        guard input.isReadyForMoreMediaData, let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        adaptor.append(buffer, withPresentationTime: time)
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
        lock.unlock()
        guard started else {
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

private final class RecorderOutput: NSObject, SCStreamOutput {
    private let handler: (CMSampleBuffer) -> Void

    init(handler: @escaping (CMSampleBuffer) -> Void) {
        self.handler = handler
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        handler(sampleBuffer)
    }
}
