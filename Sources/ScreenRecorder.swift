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
    var onRecordingChange: ((Bool) -> Void)?

    func toggle() {
        if isRecording {
            stop()
        } else if !stopping {
            start()
        }
    }

    func start() {
        guard !isRecording, !stopping, !choosing else { return }
        guard CaptureHub.shared.prepareScreenCapture(feature: "录制屏幕") else { return }
        guard let screen = ScreenLocator.underMouse() ?? NSScreen.main else {
            HUD.shared.show("找不到要录制的屏幕")
            return
        }
        choosing = true
        activateApp()
        let alert = NSAlert()
        alert.messageText = "录制什么？"
        alert.informativeText = "可以录制鼠标所在的整块屏幕、一个窗口，或拖动框选一块区域。录制中再按一次快捷键，或点菜单栏的「停止」结束。视频不含麦克风。"
        alert.addButton(withTitle: "整块屏幕")
        alert.addButton(withTitle: "选择窗口…")
        alert.addButton(withTitle: "框选区域…")
        alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            choosing = false
            begin(.display(screen))
        case .alertSecondButtonReturn:
            Task { [weak self] in
                await self?.chooseWindow()
            }
        case .alertThirdButtonReturn:
            RecordingRegionSelector.select(on: screen) { [weak self] rect in
                guard let self else { return }
                self.choosing = false
                guard let rect else { return }
                self.begin(.region(screen, rect))
            }
        default:
            choosing = false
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
            HUD.shared.show("无法读取窗口列表")
            return
        }

        let bundleID = Bundle.main.bundleIdentifier
        let order = frontToBackOrder()
        var candidates = content.windows.filter { window in
            guard window.isOnScreen, window.windowLayer == 0 else { return false }
            guard window.owningApplication?.bundleIdentifier != bundleID else { return false }
            guard window.frame.width >= 80, window.frame.height >= 60 else { return false }
            return true
        }
        candidates.sort { (order[$0.windowID] ?? Int.max) < (order[$1.windowID] ?? Int.max) }
        if candidates.count > 30 {
            candidates.removeLast(candidates.count - 30)
        }
        guard !candidates.isEmpty else {
            choosing = false
            HUD.shared.show("没有找到可录制的窗口")
            return
        }

        activateApp()
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 28), pullsDown: false)
        for window in candidates {
            popup.addItem(withTitle: windowLabel(window))
        }
        let alert = NSAlert()
        alert.messageText = "选择要录制的窗口"
        alert.informativeText = "列出的是当前屏幕上的窗口，排在前面的通常在最前面。"
        alert.accessoryView = popup
        alert.addButton(withTitle: "开始录制")
        alert.addButton(withTitle: "取消")
        let response = alert.runModal()
        choosing = false
        guard response == .alertFirstButtonReturn else { return }
        let index = popup.indexOfSelectedItem
        guard index >= 0, index < candidates.count else { return }
        begin(.window(candidates[index]))
    }

    private func windowLabel(_ window: SCWindow) -> String {
        let app = window.owningApplication?.applicationName ?? "窗口"
        let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let full = title.isEmpty ? app : "\(app) — \(title)"
        return full.count <= 60 ? full : String(full.prefix(60)) + "…"
    }

    private func frontToBackOrder() -> [CGWindowID: Int] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var order: [CGWindowID: Int] = [:]
        for (index, info) in list.enumerated() {
            if let number = info[kCGWindowNumber as String] as? NSNumber {
                order[CGWindowID(number.uint32Value)] = index
            }
        }
        return order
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

    private func beginCapture(_ target: Target) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let bundleID = Bundle.main.bundleIdentifier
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
                startMessage = "正在录制这块屏幕。点菜单栏的「停止」、按 Esc，或再按一次快捷键。"

            case .window(let window):
                guard window.frame.width >= 2, window.frame.height >= 2 else {
                    fail("窗口太小，无法录制")
                    return
                }
                if let targetApp = window.owningApplication,
                   let ourApp = content.applications.first(where: { $0.bundleIdentifier == bundleID }),
                   let display = content.displays.first(where: { !$0.frame.intersection(window.frame).isNull }) {
                    var apps = [targetApp]
                    if targetApp.bundleIdentifier != bundleID {
                        apps.append(ourApp)
                    }
                    let visible = window.frame.intersection(display.frame)
                    if visible.width >= 2, visible.height >= 2 {
                        filter = SCContentFilter(display: display, including: apps, exceptingWindows: ours)
                        sourceRect = CGRect(
                            x: visible.minX - display.frame.minX,
                            y: visible.minY - display.frame.minY,
                            width: visible.width,
                            height: visible.height
                        )
                        width = max(2, Int(visible.width) & ~1)
                        height = max(2, Int(visible.height) & ~1)
                    } else {
                        filter = SCContentFilter(desktopIndependentWindow: window)
                        width = max(2, Int(window.frame.width) & ~1)
                        height = max(2, Int(window.frame.height) & ~1)
                    }
                } else {
                    filter = SCContentFilter(desktopIndependentWindow: window)
                    width = max(2, Int(window.frame.width) & ~1)
                    height = max(2, Int(window.frame.height) & ~1)
                }
                startMessage = "正在录制所选窗口。点菜单栏的「停止」、按 Esc，或再按一次快捷键。"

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
                width = max(2, Int(rect.width) & ~1)
                height = max(2, Int(rect.height) & ~1)
                startMessage = "正在录制所选区域。点菜单栏的「停止」、按 Esc，或再按一次快捷键。"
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
