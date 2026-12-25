import Design
import SwiftUI

/// The notch and pill silhouette. Top corners are square where the shape joins
/// the hardware notch; every other corner follows the continuous token radius.
public struct NotchShape: Shape {
    public enum Style: Equatable, Sendable {
        case notched
        case pill
    }

    public let style: Style
    public let cornerRadius: CGFloat

    public init(style: Style, cornerRadius: CGFloat = Tokens.Notch.cornerRadius) {
        self.style = style
        self.cornerRadius = cornerRadius
    }

    public func path(in rect: CGRect) -> Path {
        let top = style == .notched ? 0 : cornerRadius
        return UnevenRoundedRectangle(
            topLeadingRadius: top,
            bottomLeadingRadius: cornerRadius,
            bottomTrailingRadius: cornerRadius,
            topTrailingRadius: top,
            style: .continuous
        ).path(in: rect)
    }
}
