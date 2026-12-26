import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Shared
import UniformTypeIdentifiers

/// What a live engine needs from the app: microphone audio at its input rate
/// and, for Gemini Live, an optional low-rate screen frame feed.
/// Provider rates and frame limits come from docs/protocol.md, not a model list.
public enum LiveMediaPolicy {
    /// OpenAI Realtime takes 24 kHz PCM16 input and answers in 24 kHz PCM16.
    public static let openaiRealtimeRate = 24_000
    /// Gemini Live takes 16 kHz PCM16 input and answers in 24 kHz PCM16.
    public static let geminiLiveRate = 16_000
    /// Cloud speech-to-text audio sent to the core: 16 kHz mono PCM16.
    public static let cloudSampleRate = 16_000
    /// A single cloud transcription is at most 60 seconds (docs/protocol.md › Speech).
    public static let cloudMaxDuration: TimeInterval = 60
    /// Gemini Live frames: at most one a second, 1,024 px on the longest side
    /// and 512 KiB of JPEG (docs/protocol.md › Screen frames for live engines).
    public static let frameInterval: TimeInterval = 1.0
    public static let frameMaxSide = 1_024
    public static let frameMaxBytes = 512 * 1_024

    /// Live engines take audio directly instead of on-device transcription.
    public static func isLive(_ kind: BrainKind?) -> Bool {
        guard let kind else { return false }
        return kind == .openaiRealtime || kind == .geminiLive
    }

    /// The microphone PCM16 rate for a live engine, or nil for a text engine.
    public static func microphoneRate(for kind: BrainKind?) -> Int? {
        guard let kind else { return nil }
        switch kind {
        case .openaiRealtime:
            return openaiRealtimeRate
        case .geminiLive:
            return geminiLiveRate
        default:
            return nil
        }
    }

    /// Only Gemini Live takes video frames, and only when the user turned the
    /// feed on in Settings › Voice.
    public static func sendsScreenFrames(kind: BrainKind?, enabled: Bool) -> Bool {
        kind == .geminiLive && enabled
    }
}

/// One encoded screen frame, within the protocol's limits.
public struct LiveFrame: Equatable, Sendable {
    public let jpeg: Data
    public let width: Int
    public let height: Int

    public init(jpeg: Data, width: Int, height: Int) {
        self.jpeg = jpeg
        self.width = width
        self.height = height
    }

    /// True when the frame fits docs/protocol.md › Screen frames for live engines.
    public var isWithinLimits: Bool {
        width > 0 && height > 0
            && max(width, height) <= LiveMediaPolicy.frameMaxSide
            && !jpeg.isEmpty
            && jpeg.count <= LiveMediaPolicy.frameMaxBytes
    }
}

/// Paces the live screen feed so the core never receives frames faster than
/// once a second. Pure and tested.
public struct LiveScreenFeed: Sendable {
    private var lastSent: TimeInterval?

    public init() {}

    public mutating func shouldSend(at now: TimeInterval) -> Bool {
        guard let lastSent else { return true }
        return now - lastSent >= LiveMediaPolicy.frameInterval - 1e-9
    }

    public mutating func markSent(at now: TimeInterval) {
        lastSent = now
    }

    public mutating func reset() {
        lastSent = nil
    }
}

/// Scales a captured image down and encodes it as JPEG under the protocol's
/// size limits. Pure, so the checks can run it on synthetic images.
public enum LiveFrameEncoder {
    /// The largest size with the same aspect ratio whose longest side fits
    /// `maxSide`, never smaller than one pixel.
    public static func targetSize(width: Int, height: Int, maxSide: Int) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > 0, maxSide > 0 else { return (max(1, width), max(1, height)) }
        guard longest > maxSide else { return (width, height) }
        let scale = Double(maxSide) / Double(longest)
        return (
            max(1, Int((Double(width) * scale).rounded())),
            max(1, Int((Double(height) * scale).rounded()))
        )
    }

    /// Encodes `image` as JPEG no larger than `maxSide` pixels and `maxBytes`.
    /// Quality steps down first, then the size halves as a last resort.
    public static func encode(image: CGImage, maxSide: Int = LiveMediaPolicy.frameMaxSide, maxBytes: Int = LiveMediaPolicy.frameMaxBytes) -> LiveFrame? {
        let attempts: [(side: Int, quality: Double)] = [
            (maxSide, 0.75),
            (maxSide, 0.60),
            (maxSide, 0.45),
            (maxSide, 0.30),
            (max(1, maxSide / 2), 0.60),
            (max(1, maxSide / 2), 0.40),
        ]
        for attempt in attempts {
            let size = targetSize(width: image.width, height: image.height, maxSide: attempt.side)
            guard let resized = resize(image, to: size),
                  let data = jpeg(resized, quality: attempt.quality),
                  !data.isEmpty, data.count <= maxBytes
            else { continue }
            return LiveFrame(jpeg: data, width: resized.width, height: resized.height)
        }
        return nil
    }

    public static func resize(_ image: CGImage, to size: (width: Int, height: Int)) -> CGImage? {
        if image.width == size.width, image.height == size.height { return image }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: size.width,
                  height: size.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    public static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// Captures one low-rate screen frame for a live engine.
public protocol LiveFrameCapturing: Sendable {
    func captureFrame() async throws -> LiveFrame?
}

/// ScreenCaptureKit capture for the live feed. It captures the main display
/// at or below 1,024 px, excludes Flash's own windows, and never includes the
/// pointer. Screen content is untrusted and is never logged.
public struct SystemLiveFrameSource: LiveFrameCapturing {
    public init() {}

    public func captureFrame() async throws -> LiveFrame? {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID })
            ?? content.displays.first
        else { return nil }
        let pixelsWide = CGDisplayPixelsWide(display.displayID)
        let pixelsHigh = CGDisplayPixelsHigh(display.displayID)
        let target = LiveFrameEncoder.targetSize(
            width: pixelsWide > 0 ? Int(pixelsWide) : Int(display.frame.width),
            height: pixelsHigh > 0 ? Int(pixelsHigh) : Int(display.frame.height),
            maxSide: LiveMediaPolicy.frameMaxSide
        )
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.width = target.width
        configuration.height = target.height
        let ownBundle = Bundle.main.bundleIdentifier
        let excluded = content.windows.filter { window in
            guard let bundle = window.owningApplication?.bundleIdentifier else { return false }
            return bundle == ownBundle
        }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
        return LiveFrameEncoder.encode(
            image: image,
            maxSide: LiveMediaPolicy.frameMaxSide,
            maxBytes: LiveMediaPolicy.frameMaxBytes
        )
    }
}
