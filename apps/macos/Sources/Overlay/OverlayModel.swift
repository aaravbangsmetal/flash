import CoreGraphics
import Foundation
import Observation
import Shared

/// The observable state the overlay views read. Every change goes through a
/// copy-and-assign so SwiftUI sees it immediately.
@MainActor
@Observable
public final class OverlayModel {
    public var contents: OverlayContents

    public init(contents: OverlayContents = OverlayContents()) {
        self.contents = contents
    }

    public func update(_ body: (inout OverlayContents) -> Void) {
        var next = contents
        body(&next)
        contents = next
    }
}
