import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ScreenCaptureKit
import Shared

/// A low-rate live ScreenCaptureKit stream over the main display while Flash
/// is running. It keeps screen access warm (one frame a second), excludes
/// Flash's own windows, and lets macOS show its Screen Recording indicator.
public final class ScreenStreamKeeper: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public static let shared = ScreenStreamKeeper()

    private let lock = NSLock()
    private var stream: SCStream?
    private var starting = false
    private var latest: CGImage?
    private let context = CIContext(options: [.useSoftwareRenderer: false])

    private override init() {
        super.init()
    }

    public func start() {
        Task.detached(priority: .utility) { [weak self] in
            await self?.startIfNeeded()
        }
    }

    public func stop() {
        let running = lock.withLock {
            let current = stream
            stream = nil
            return current
        }
        if let running {
            Task.detached { try? await running.stopCapture() }
        }
    }

    /// The latest low-rate frame, if the stream is running.
    public func latestFrame() -> CGImage? {
        lock.withLock { latest }
    }

    private func startIfNeeded() async {
        let claimed = lock.withLock {
            if stream != nil || starting { return false }
            starting = true
            return true
        }
        guard claimed else { return }
        defer { lock.withLock { starting = false } }
        guard CGPreflightScreenCaptureAccess() else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID })
                ?? content.displays.first
            else { return }
            let own = content.applications.filter { app in
                app.processID == getpid()
                    || (Bundle.main.bundleIdentifier != nil
                        && app.bundleIdentifier == Bundle.main.bundleIdentifier)
            }
            let filter = SCContentFilter(
                display: display,
                excludingApplications: own,
                exceptingWindows: []
            )
            let configuration = SCStreamConfiguration()
            let width = min(display.width, 1280)
            configuration.width = max(1, width)
            configuration.height = max(
                1,
                Int((Double(display.height) * Double(width) / Double(max(display.width, 1))).rounded())
            )
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            configuration.showsCursor = false
            configuration.queueDepth = 2
            let new = SCStream(filter: filter, configuration: configuration, delegate: self)
            try new.addStreamOutput(
                self,
                type: .screen,
                sampleHandlerQueue: DispatchQueue(label: "io.github.aaravbangsmetal.flash.screenstream")
            )
            try await new.startCapture()
            lock.withLock { stream = new }
            FlashLog.tools.info("screen stream started fps=1")
        } catch {
            FlashLog.tools.error("screen stream failed code=start")
        }
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let rendered = context.createCGImage(image, from: image.extent) else { return }
        lock.withLock { latest = rendered }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock {
            if self.stream === stream {
                self.stream = nil
            }
        }
    }
}
