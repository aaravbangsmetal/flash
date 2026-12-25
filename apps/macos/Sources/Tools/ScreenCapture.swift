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
        let frame = display.frame
        let pointRect: CGRect
        let sourceRect: CGRect
        if let region {
            let clipped = region.intersection(frame)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
                throw ScreenCaptureError.invalidRegion
            }
            pointRect = clipped
            // sourceRect is in the display's logical coordinates.
            sourceRect = CGRect(
                x: clipped.minX - frame.minX,
                y: clipped.minY - frame.minY,
                width: clipped.width,
                height: clipped.height
            )
        } else {
            pointRect = frame
            sourceRect = CGRect(origin: .zero, size: frame.size)
        }
        let pixelsWide = CGDisplayPixelsWide(displayID)
        let scale = frame.width > 0 ? Double(pixelsWide) / Double(frame.width) : 1
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.sourceRect = sourceRect
        configuration.width = max(1, Int((sourceRect.width * scale).rounded()))
        configuration.height = max(1, Int((sourceRect.height * scale).rounded()))
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
        let pngData = try Self.pngData(from: image)
        let pointWidth = Double(pointRect.width)
        let actualScale = pointWidth > 0 ? Double(image.width) / pointWidth : scale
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
