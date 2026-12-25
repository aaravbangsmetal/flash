import CoreGraphics
import Foundation
import Shared

/// `screen.shot`: capture a display or region with ScreenCaptureKit and write a
/// PNG to a mode-0600 temporary file.
@MainActor
public final class ScreenShotTool: ToolHandling {
    public let name = "screen.shot"
    private let permissions: any ToolPermissions
    private let store: ScreenshotStore
    private let capturer: any ScreenCapturing
    private let displayID: @Sendable (Int?) -> CGDirectDisplayID?

    public init(
        permissions: any ToolPermissions,
        store: ScreenshotStore,
        capturer: any ScreenCapturing = ScreenCapture(),
        displayID: @escaping @Sendable (Int?) -> CGDirectDisplayID? = { DisplayLookup.displayID(for: $0) }
    ) {
        self.permissions = permissions
        self.store = store
        self.capturer = capturer
        self.displayID = displayID
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasScreenRecording else {
            return .permissionMissing("screen_recording")
        }
        var displayNumber: Int?
        if let raw = args["display"] {
            guard let value = raw.intValue, value >= 1 else {
                return .badArguments("display must be a positive integer")
            }
            displayNumber = value
        }
        var region: CGRect?
        if let raw = args["region"] {
            guard let object = raw.objectValue,
                  let x = object["x"]?.doubleValue,
                  let y = object["y"]?.doubleValue,
                  let width = object["width"]?.doubleValue,
                  let height = object["height"]?.doubleValue,
                  x.isFinite, y.isFinite, width.isFinite, height.isFinite,
                  width > 0, height > 0
            else {
                return .badArguments("region must be {x, y, width, height}")
            }
            region = CGRect(x: x, y: y, width: width, height: height)
        }
        guard let targetID = displayID(displayNumber) else {
            return .badArguments("display not found")
        }
        let captured: CapturedScreen
        do {
            captured = try await capturer.capture(displayID: targetID, region: region)
        } catch ScreenCaptureError.invalidRegion {
            return .badArguments("region is outside the display")
        } catch {
            if !permissions.hasScreenRecording {
                return .permissionMissing("screen_recording")
            }
            return .failure(.blockedByOs, message: "screen capture failed")
        }
        do {
            let url = try store.write(captured.pngData)
            return ToolResult(
                ok: true,
                output: .object([
                    "path": .string(url.path),
                    "width": .number(Double(captured.width)),
                    "height": .number(Double(captured.height)),
                    "scale": .number(captured.scale),
                ])
            )
        } catch {
            return .failure(.badMessage, message: "could not write screenshot")
        }
    }
}
