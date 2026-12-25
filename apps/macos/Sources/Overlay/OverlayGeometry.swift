import AppKit
import CoreGraphics
import Foundation

/// One display in protocol coordinates: global points with the origin at the
/// main display's top-left corner, x right and y down (docs/protocol.md ›
/// Tools). AppKit screens use the same origin with y up, so the conversion
/// happens once, here.
public struct OverlayScreen: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    /// The display's frame in protocol global points.
    public let frame: CGRect
    /// Backing scale, used to keep strokes sharp on Retina displays.
    public let scale: CGFloat
    /// The part apps may use, in protocol global points: below the menu bar
    /// and the notch, above the Dock. Labels and cards stay inside it.
    public let visibleFrame: CGRect

    public init(
        displayID: CGDirectDisplayID,
        frame: CGRect,
        scale: CGFloat,
        visibleFrame: CGRect? = nil
    ) {
        self.displayID = displayID
        self.frame = frame
        self.scale = scale
        self.visibleFrame = visibleFrame.map { $0.intersection(frame) }
            .flatMap { $0.isNull || $0.isEmpty ? nil : $0 } ?? frame
    }

    /// `visibleFrame` in the screen's local top-left points.
    public var localVisibleFrame: CGRect {
        visibleFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }
}

/// Pure conversions between protocol global points and each screen's local
/// top-left points, which is SwiftUI's coordinate space inside an overlay.
public enum OverlayGeometry {
    /// AppKit's primary display sits at the origin with y up; its top edge is
    /// the height protocol points are measured down from.
    public static func primaryHeight(appKitFrames: [CGRect]) -> CGFloat {
        if let primary = appKitFrames.first(where: { $0.origin == .zero }) {
            return primary.maxY
        }
        return appKitFrames.map(\.maxY).max() ?? 0
    }

    /// Converts an AppKit screen frame (bottom-left origin, y up) to protocol
    /// coordinates (top-left origin, y down).
    public static func topLeftFrame(appKitFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: appKitFrame.minX,
            y: primaryHeight - appKitFrame.maxY,
            width: appKitFrame.width,
            height: appKitFrame.height
        )
    }

    /// Converts an AppKit global point, such as `NSEvent.mouseLocation`, to
    /// protocol coordinates.
    public static func topLeftPoint(appKitPoint: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
    }

    /// The screen whose frame contains `point`, or nil in a gap between
    /// displays.
    public static func screen(
        containing point: CGPoint,
        in screens: [OverlayScreen]
    ) -> OverlayScreen? {
        screens.first { screen in
            point.x >= screen.frame.minX && point.x < screen.frame.maxX
                && point.y >= screen.frame.minY && point.y < screen.frame.maxY
        }
    }

    /// The closest screen to a point outside every display, so a target that
    /// lands in a gap or on a disconnected display still has somewhere to go.
    public static func nearestScreen(
        to point: CGPoint,
        in screens: [OverlayScreen]
    ) -> OverlayScreen? {
        func squaredDistance(to frame: CGRect) -> CGFloat {
            let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
            return dx * dx + dy * dy
        }
        return screens.min { first, second in
            let a = squaredDistance(to: first.frame)
            let b = squaredDistance(to: second.frame)
            if a == b {
                return first.displayID < second.displayID
            }
            return a < b
        }
    }

    /// Converts a protocol top-left frame back to an AppKit window frame.
    public static func appKitFrame(fromTopLeftFrame frame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: frame.minX,
            y: primaryHeight - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    /// Protocol global point to the screen's local top-left point.
    public static func localPoint(_ globalPoint: CGPoint, on screen: OverlayScreen) -> CGPoint {
        CGPoint(
            x: globalPoint.x - screen.frame.minX,
            y: globalPoint.y - screen.frame.minY
        )
    }

    /// Screen-local top-left point back to protocol global coordinates.
    public static func globalPoint(_ localPoint: CGPoint, on screen: OverlayScreen) -> CGPoint {
        CGPoint(
            x: localPoint.x + screen.frame.minX,
            y: localPoint.y + screen.frame.minY
        )
    }

    /// A global rect in the screen's local top-left space.
    public static func localRect(_ globalRect: CGRect, on screen: OverlayScreen) -> CGRect {
        CGRect(
            x: globalRect.minX - screen.frame.minX,
            y: globalRect.minY - screen.frame.minY,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    /// Whether a global rect touches a screen at all.
    public static func intersects(_ globalRect: CGRect, screen: OverlayScreen) -> Bool {
        globalRect.intersects(screen.frame)
    }
}

/// Reads the live display set from AppKit. Runtime only; the arithmetic above
/// is what the checks exercise.
@MainActor
public enum ScreenGeometry {
    public static func currentScreens() -> [OverlayScreen] {
        let appKitFrames = NSScreen.screens.map(\.frame)
        let primaryHeight = OverlayGeometry.primaryHeight(appKitFrames: appKitFrames)
        return NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else {
                return nil
            }
            return OverlayScreen(
                displayID: CGDirectDisplayID(number.uint32Value),
                frame: OverlayGeometry.topLeftFrame(
                    appKitFrame: screen.frame,
                    primaryHeight: primaryHeight
                ),
                scale: screen.backingScaleFactor,
                visibleFrame: OverlayGeometry.topLeftFrame(
                    appKitFrame: screen.visibleFrame,
                    primaryHeight: primaryHeight
                )
            )
        }
    }

    /// AppKit's primary display top edge, for converting overlay frames.
    public static func primaryHeight() -> CGFloat {
        OverlayGeometry.primaryHeight(appKitFrames: NSScreen.screens.map(\.frame))
    }

    /// Where the user's pointer is in protocol coordinates, the place Flash's
    /// cursor starts from when a session begins.
    public static func pointerLocation() -> CGPoint? {
        let appKitFrames = NSScreen.screens.map(\.frame)
        guard !appKitFrames.isEmpty else { return nil }
        let primaryHeight = OverlayGeometry.primaryHeight(appKitFrames: appKitFrames)
        let location = NSEvent.mouseLocation
        guard location.x.isFinite, location.y.isFinite else { return nil }
        return OverlayGeometry.topLeftPoint(appKitPoint: location, primaryHeight: primaryHeight)
    }
}
