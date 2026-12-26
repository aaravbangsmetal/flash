import Foundation
import Observation
import Shared
import Sparkle

/// What Settings › About needs from the updater.
@MainActor
public protocol UpdateChecking: AnyObject {
    var isConfigured: Bool { get }
    func checkForUpdates()
}

/// Owns Sparkle's standard updater. `FlashApp` calls `start()` once at launch.
@MainActor
@Observable
public final class Updater: NSObject, UpdateChecking, SPUUpdaterDelegate {
    public static let shared = Updater()

    public let configuration: UpdateConfiguration
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var started = false

    public var isConfigured: Bool { configuration.isConfigured }

    public init(configuration: UpdateConfiguration = .current) {
        self.configuration = configuration
        super.init()
    }

    /// Starts Sparkle only when the bundle has a valid feed URL and public key.
    /// Local dev builds have neither, so they never show Sparkle's setup alert.
    public func start() {
        guard !started, configuration.isConfigured else { return }
        started = true
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
    }

    public func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    public nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return UpdateChannelPolicy.allowedChannels(forVersion: version ?? "0.0.0")
    }
}
