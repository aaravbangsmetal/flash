import Carbon
import Foundation
import Shared

/// Registers every tool in docs/protocol.md › Tools. Dependencies are
/// injectable so checks can run the handlers with fake permissions, input,
/// overlay and screen capture.
@MainActor
public enum FlashTools {
    private static var screenshotStores: [ScreenshotStore] = []
    private static var elementStores: [ElementStore] = []

    /// Ends a session's tool state: deletes every screenshot taken in this
    /// process and drops the last `screen.read`'s element references, so a
    /// later session can't act on a stale `#N`. The coordinator calls this
    /// when a session ends (docs/protocol.md › screen.shot).
    public static func cleanUpTemporaryFiles() {
        // Stores stay registered so the next session's screenshots are cleaned too.
        for store in screenshotStores {
            store.cleanup()
        }
        for store in elementStores {
            store.removeAll()
        }
    }

    public static func registerAll(
        in registry: ToolRegistry,
        overlay: (any OverlayPresenting)? = nil,
        permissions: (any ToolPermissions)? = nil,
        reader: (any AXTreeReading)? = nil,
        screenshotStore: ScreenshotStore? = nil,
        capturer: (any ScreenCapturing)? = nil,
        input: (any InputPosting)? = nil,
        sleeper: ToolSleeper = .live,
        secureInput: (@MainActor () -> Bool)? = nil,
        elementStore: ElementStore? = nil
    ) {
        let permissions = permissions ?? SystemToolPermissions()
        let store = elementStore ?? ElementStore()
        elementStores.append(store)
        let treeReader = reader ?? LiveAXTreeReader()
        let screenshots = screenshotStore ?? ScreenshotStore()
        screenshotStores.append(screenshots)
        let screenCapturer = capturer ?? ScreenCapture()
        let driver = InputDriver(poster: input ?? SystemInputPosting())
        let secure = secureInput ?? { IsSecureEventInputEnabled() }

        registry.register(
            ScreenReadTool(permissions: permissions, store: store, reader: treeReader, sleeper: sleeper)
        )
        registry.register(ScreenShotTool(permissions: permissions, store: screenshots, capturer: screenCapturer))
        registry.register(PressTool(permissions: permissions, store: store, driver: driver))
        registry.register(
            SetValueTool(permissions: permissions, store: store, driver: driver, secureInput: secure)
        )
        registry.register(FocusTool(permissions: permissions, store: store))
        registry.register(ClickTool(permissions: permissions, store: store, driver: driver))
        registry.register(TypeTool(permissions: permissions, driver: driver, secureInput: secure))
        registry.register(KeysTool(permissions: permissions, driver: driver, secureInput: secure))
        registry.register(ScrollTool(permissions: permissions, store: store, driver: driver))
        registry.register(DragTool(permissions: permissions, store: store, driver: driver))
        registry.register(MoveTool(permissions: permissions, store: store, driver: driver))
        registry.register(WindowListTool(permissions: permissions))
        registry.register(WindowArrangeTool(permissions: permissions, sleeper: sleeper))
        registry.register(WindowFocusTool(permissions: permissions, sleeper: sleeper))
        registry.register(
            AppOpenTool(
                sleeper: sleeper,
                blockedApps: { SettingsKeys.blockedApps.read() }
            )
        )
        registry.register(URLOpenTool())
        registry.register(CursorPointTool(overlay: overlay))
        registry.register(DrawMarkTool(overlay: overlay))
        registry.register(DrawTextTool(overlay: overlay))
        registry.register(DrawEditTool(overlay: overlay))
        registry.register(DrawEraseTool(overlay: overlay))
        registry.register(WaitTool(permissions: permissions, store: store, sleeper: sleeper))
    }
}
