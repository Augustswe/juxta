import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// 录制鼠标所在的整块屏幕，保存为「影片/贴图工具」里的 mp4。不含麦克风。
@MainActor
final class ScreenRecorder: NSObject, SCStreamDelegate {
    static let shared = ScreenRecorder()

    private(set) var isRecording = false
    private var stream: SCStream?
    private var output: RecorderOutput?
    private var session: RecordingSession?
    private var outputURL: URL?
    private let sampleQueue = DispatchQueue(label: "local.tietu.pin.record")
    private var stopping = false
    var onRecordingChange: ((Bool) -> Void)?

    func toggle() {
        if isRecording {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRecording, !stopping else { return }
        guard CaptureHub.shared.prepareScreenCapture(feature: "录制屏幕") else { return }
        isRecording = true
        onRecordingChange?(true)
        Task { [weak self] in
            await self?.beginCapture()
        }
    }

    func stop() {
        guard isRecording, !stopping else { return }
        stopping = true
        isRecording = false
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

    private func beginCapture() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let screen = ScreenLocator.underMouse() ?? NSScreen.main,
                  let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                fail("找不到要录制的屏幕")
                return
            }
            let bundleID = Bundle.main.bundleIdentifier
            let ours = content.windows.filter { $0.owningApplication?.bundleIdentifier == bundleID }
            let filter = SCContentFilter(display: display, excludingWindows: ours)
            let width = max(2, Int(display.width) & ~1)
            let height = max(2, Int(display.height) & ~1)
            let configuration = SCStreamConfiguration()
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
            HUD.shared.show("正在录制这块屏幕。点菜单栏的「停止」，或再按一次快捷键。")
        } catch {
            let nsError = error as NSError
            let denied = !CGPreflightScreenCaptureAccess() || nsError.code == -3801
            if denied {
                isRecording = false
                stopping = false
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
