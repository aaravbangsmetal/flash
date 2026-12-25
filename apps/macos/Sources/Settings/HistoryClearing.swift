import Foundation

/// Where saved conversation history lives. The store module that owns history
/// clears it when this signal arrives; no key or text is logged here.
@MainActor
public protocol HistoryClearing {
    func clear()
}

@MainActor
public struct SystemHistoryClearer: HistoryClearing {
    public static let notification = Notification.Name("flash.history.clear")

    public init() {}

    public func clear() {
        NotificationCenter.default.post(name: Self.notification, object: nil)
    }
}
