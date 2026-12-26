import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public struct CapturedScreen: Sendable {
    public let pngData: Data
    public let width: Int
    public let height: Int
    public let scale: Double

    public init(pngData: Data, width: Int, height: Int, scale: Double) {
        self.pngData = pngData
        self.width = width
        self.height = height
        self.scale = scale
    }
}

public enum ScreenCaptureError: Error, Sendable {
    case noDisplay
    case invalidRegion
    case encodeFailed
}

/// The current display mode's point and pixel sizes. Scaled modes report a
/// backing scale between 1 and the panel's native factor.
public struct ScreenDisplayMode: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// Backing pixels per point for this mode. CGDisplayMode's pixel size is
    /// the real target, unlike CGDisplayPixelsWide on scaled modes.
    public var scale: Double {
        guard width > 0, pixelWidth > 0 else { return 1 }
        return Double(pixelWidth) / Double(width)
    }
}

/// One shot's geometry: display-local points and the exact output pixels.
public struct ScreenCapturePlan: Equatable, Sendable {
    public let sourceRect: CGRect
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scale: Double

    public init(sourceRect: CGRect, pixelWidth: Int, pixelHeight: Int, scale: Double) {
        self.sourceRect = sourceRect
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
    }
}

/// Pure screen-shot geometry: clips a global-points region to its display,
/// converts to display-local points, and sizes the image from the display
/// mode's real pixel scale (docs/protocol.md › screen.shot).
public enum ScreenCapturePlanner {
    public static func plan(
        displayFrame: CGRect,
        displayWidth: Int,
        displayHeight: Int,
        mode: ScreenDisplayMode,
        region: CGRect?
    ) throws -> ScreenCapturePlan {
        guard displayWidth > 0, displayHeight > 0 else {
            throw ScreenCaptureError.noDisplay
        }
        let sourceRect: CGRect
        if let region {
            let clipped = region.intersection(displayFrame)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
                throw ScreenCaptureError.invalidRegion
            }
            sourceRect = CGRect(
                x: clipped.minX - displayFrame.minX,
                y: clipped.minY - displayFrame.minY,
                width: clipped.width,
                height: clipped.height
            )
        } else {
            sourceRect = CGRect(
                x: 0,
                y: 0,
                width: CGFloat(displayWidth),
                height: CGFloat(displayHeight)
            )
        }
        let scale = mode.scale
        let pixelWidth = max(1, Int((sourceRect.width * scale).rounded()))
        let pixelHeight = max(1, Int((sourceRect.height * scale).rounded()))
        return ScreenCapturePlan(
            sourceRect: sourceRect,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scale: scale
        )
    }
}

/// The pieces of an `SCRunningApplication` the filter match needs, so checks
/// can verify Flash excludes itself without real screen content.
public struct ScreenRunningApplication: Equatable, Sendable {
    public let bundleIdentifier: String
    public let processID: Int32

    public init(bundleIdentifier: String, processID: Int32) {
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
    }
}

/// Picks the running applications that belong to Flash, so the content filter
/// excludes Flash's own notch, cursor and drawings from every shot.
public enum ScreenApplicationExclusion {
    public static func ownIndexes(
        in applications: [ScreenRunningApplication],
        bundleIdentifier: String?,
        processID: Int32
    ) -> [Int] {
        let identifier = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return applications.indices.filter { index in
            let application = applications[index]
            if !identifier.isEmpty, application.bundleIdentifier == identifier {
                return true
            }
            return processID > 0 && application.processID == processID
        }
    }
}

/// One screenshot of one display (or a region of it) through ScreenCaptureKit.
public protocol ScreenCapturing: Sendable {
    func capture(displayID: CGDirectDisplayID, region: CGRect?) async throws -> CapturedScreen
}

public struct ScreenCapture: ScreenCapturing {
    public init() {}

    public func capture(displayID: CGDirectDisplayID, region: CGRect?) async throws -> CapturedScreen {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.noDisplay
        }
        guard let rawMode = CGDisplayCopyDisplayMode(displayID) else {
            throw ScreenCaptureError.noDisplay
        }
        let mode = ScreenDisplayMode(
            width: rawMode.width,
            height: rawMode.height,
            pixelWidth: rawMode.pixelWidth,
            pixelHeight: rawMode.pixelHeight
        )
        let plan = try ScreenCapturePlanner.plan(
            displayFrame: display.frame,
            displayWidth: display.width,
            displayHeight: display.height,
            mode: mode,
            region: region
        )
        let running = content.applications.map {
            ScreenRunningApplication(
                bundleIdentifier: $0.bundleIdentifier,
                processID: $0.processID
            )
        }
        let own = ScreenApplicationExclusion.ownIndexes(
            in: running,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            processID: getpid()
        ).map { content.applications[$0] }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: own,
            exceptingWindows: []
        )
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.sourceRect = plan.sourceRect
        configuration.width = plan.pixelWidth
        configuration.height = plan.pixelHeight
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
        let pngData = try Self.pngData(from: image)
        let pointWidth = Double(plan.sourceRect.width)
        let actualScale = pointWidth > 0 ? Double(image.width) / pointWidth : plan.scale
        return CapturedScreen(
            pngData: pngData,
            width: image.width,
            height: image.height,
            scale: actualScale
        )
    }

    static func pngData(from image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ScreenCaptureError.encodeFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ScreenCaptureError.encodeFailed
        }
        return data as Data
    }
}
