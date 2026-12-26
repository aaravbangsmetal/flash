import CoreGraphics
import Design
import Foundation
import Shared

/// One drawn mark in protocol global coordinates. Its style is already
/// normalised, so only system colour names reach the renderer.
public struct OverlayMark: Identifiable, Equatable, Sendable {
    public let id: String
    public var kind: DrawKind
    public var at: CGPoint
    public var to: CGPoint?
    public var text: String?
    public var style: DrawStyle
    public let createdAt: Date
    public var expiresAt: Date?
    public var pinned: Bool

    public init(
        id: String,
        kind: DrawKind,
        at: CGPoint,
        to: CGPoint? = nil,
        text: String? = nil,
        style: DrawStyle,
        createdAt: Date,
        expiresAt: Date?,
        pinned: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.at = at
        self.to = to
        self.text = text
        self.style = style
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.pinned = pinned
    }
}

/// An on-screen text card shown near a point (docs/design.md › drawing and
/// on-screen text).
public struct OverlayText: Identifiable, Equatable, Sendable {
    public let id: String
    public var text: String
    public var anchor: CGPoint
    public var size: TextSize
    public var color: SystemColorName
    public let createdAt: Date
    public var expiresAt: Date?
    public var pinned: Bool

    public init(
        id: String,
        text: String,
        anchor: CGPoint,
        size: TextSize,
        color: SystemColorName = .primary,
        createdAt: Date,
        expiresAt: Date?,
        pinned: Bool
    ) {
        self.id = id
        self.text = text
        self.anchor = anchor
        self.size = size
        self.color = color
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.pinned = pinned
    }
}

/// An in-progress cursor move.
public struct ActiveTravel: Equatable, Sendable {
    public let from: CGPoint
    public let travel: CursorTravel
    public let startedAt: Date

    public init(from: CGPoint, travel: CursorTravel, startedAt: Date) {
        self.from = from
        self.travel = travel
        self.startedAt = startedAt
    }
}

public struct OverlayCursor: Equatable, Sendable {
    /// Hidden until Flash first points somewhere in a session.
    public var isVisible = false
    /// Where the cursor is, or will rest when a travel finishes.
    public var position: CGPoint?
    public var label: String?
    public var travel: ActiveTravel?

    public init() {}

    public func frame(at now: Date) -> CursorFrame? {
        guard isVisible else { return nil }
        if let travel {
            return travel.travel.frame(elapsed: now.timeIntervalSince(travel.startedAt))
        }
        guard let position else { return nil }
        return CursorFrame(point: position, opacity: 1, finished: true)
    }

    public func currentPoint(at now: Date) -> CGPoint? {
        frame(at: now)?.point ?? position
    }

    public func currentTravel(at now: Date) -> ActiveTravel? {
        guard let travel else { return nil }
        let frame = travel.travel.frame(elapsed: now.timeIntervalSince(travel.startedAt))
        return frame.finished ? nil : travel
    }
}

public struct OverlayRipple: Identifiable, Equatable, Sendable {
    public let id: String
    public let center: CGPoint
    public let startedAt: Date

    public init(id: String, center: CGPoint, startedAt: Date) {
        self.id = id
        self.center = center
        self.startedAt = startedAt
    }

    public func progress(at now: Date) -> Double {
        let elapsed = now.timeIntervalSince(startedAt)
        guard Tokens.Cursor.rippleDuration > 0 else { return 1 }
        return min(max(elapsed / Tokens.Cursor.rippleDuration, 0), 1)
    }

    public func frame(at now: Date, reduceMotion: Bool) -> RippleFrame {
        RippleMotion.frame(at: progress(at: now), reduceMotion: reduceMotion)
    }

    public func isFinished(at now: Date) -> Bool {
        progress(at: now) >= 1 - 1e-9
    }
}

/// Everything an overlay draws, in protocol global points. Pure: the checks
/// drive it with fixed dates, and `OverlayModel` wraps it for the views.
public struct OverlayContents: Equatable, Sendable {
    public var cursor = OverlayCursor()
    public var marks: [OverlayMark] = []
    public var texts: [OverlayText] = []
    public var ripples: [OverlayRipple] = []
    private var nextRippleNumber = 1
    private var nextTextNumber = 1

    public init() {}

    // MARK: Cursor

    /// Gives the cursor a starting point without showing it.
    public mutating func placeCursor(at point: CGPoint) {
        cursor.position = point
    }

    public mutating func showCursor() {
        cursor.isVisible = true
    }

    public mutating func hideCursor() {
        cursor.isVisible = false
        cursor.travel = nil
        cursor.label = nil
    }

    /// Moves the cursor to a global point, flying or cross-fading there and
    /// showing `label` next to it.
    public mutating func point(
        at target: CGPoint,
        label: String?,
        now: Date,
        reduceMotion: Bool
    ) {
        let wasVisible = cursor.isVisible
        cursor.isVisible = true
        cursor.label = label
        guard let current = cursor.currentPoint(at: now) else {
            cursor.position = target
            cursor.travel = nil
            return
        }
        if current == target {
            if !wasVisible {
                cursor.position = target
            }
            cursor.travel = nil
            return
        }
        let travel = CursorMotion.travel(from: current, to: target, reduceMotion: reduceMotion)
        cursor.travel = ActiveTravel(from: current, travel: travel, startedAt: now)
        cursor.position = target
    }

    // MARK: Ripple

    @discardableResult
    public mutating func addRipple(at point: CGPoint, now: Date) -> String {
        let id = "ripple-\(nextRippleNumber)"
        nextRippleNumber += 1
        ripples.append(OverlayRipple(id: id, center: point, startedAt: now))
        if !cursor.isVisible {
            cursor.isVisible = true
            cursor.position = point
            cursor.travel = nil
        }
        return id
    }

    // MARK: Marks

    /// Adds or replaces a mark by ID. Marks fade after `marks.lifetime`.
    public mutating func addMark(
        id: String,
        kind: DrawKind,
        at: CGPoint,
        to: CGPoint? = nil,
        text: String? = nil,
        style: DrawStyle? = nil,
        now: Date
    ) {
        let resolved = (style ?? .overlayDefault).normalized
        let mark = OverlayMark(
            id: id,
            kind: kind,
            at: at,
            to: to,
            text: text,
            style: resolved,
            createdAt: now,
            expiresAt: now.addingTimeInterval(Tokens.Marks.lifetime)
        )
        if let index = marks.firstIndex(where: { $0.id == id }) {
            marks[index] = mark
        } else {
            marks.append(mark)
        }
    }

    /// Restyles and/or moves an existing mark or text card by ID. Moving a
    /// mark translates the whole mark so arrows and boxes keep their shape.
    @discardableResult
    public mutating func edit(
        id: String,
        style: DrawStyle?,
        at newAnchor: CGPoint?,
        now: Date
    ) -> Bool {
        if let index = marks.firstIndex(where: { $0.id == id }) {
            if let style {
                marks[index].style = style.normalized
            }
            if let newAnchor {
                let delta = CGPoint(
                    x: newAnchor.x - marks[index].at.x,
                    y: newAnchor.y - marks[index].at.y
                )
                marks[index].at = newAnchor
                if let to = marks[index].to {
                    marks[index].to = CGPoint(x: to.x + delta.x, y: to.y + delta.y)
                }
            }
            return true
        }
        if let index = texts.firstIndex(where: { $0.id == id }) {
            if let style {
                let normalized = style.normalized
                texts[index].size = normalized.size
                texts[index].color = normalized.systemColor
            }
            if let newAnchor {
                texts[index].anchor = newAnchor
            }
            return true
        }
        return false
    }

    /// Keeps an item past `marks.lifetime` until erased.
    @discardableResult
    public mutating func pin(id: String) -> Bool {
        if let index = marks.firstIndex(where: { $0.id == id }) {
            marks[index].pinned = true
            marks[index].expiresAt = nil
            return true
        }
        if let index = texts.firstIndex(where: { $0.id == id }) {
            texts[index].pinned = true
            texts[index].expiresAt = nil
            return true
        }
        return false
    }

    /// Erases one mark or text by ID, or every mark and text when `id` is nil
    /// or `"all"`.
    public mutating func erase(id: String?) {
        guard let id, id != "all" else {
            marks.removeAll()
            texts.removeAll()
            return
        }
        marks.removeAll { $0.id == id }
        texts.removeAll { $0.id == id }
    }

    // MARK: On-screen text

    @discardableResult
    public mutating func addText(
        text: String,
        anchor: CGPoint,
        size: TextSize,
        pinned: Bool,
        now: Date
    ) -> String {
        let id = "text-\(nextTextNumber)"
        nextTextNumber += 1
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        texts.append(
            OverlayText(
                id: id,
                text: trimmed.isEmpty ? text : trimmed,
                anchor: anchor,
                size: size,
                createdAt: now,
                expiresAt: pinned ? nil : now.addingTimeInterval(Tokens.Marks.lifetime),
                pinned: pinned
            )
        )
        return id
    }

    // MARK: Restyling by voice

    /// Resolves a restyle reference. `"that"` is the item under the user's
    /// pointer when there is one, else the newest mark or on-screen card.
    public func targetID(
        _ reference: String,
        pointer: CGPoint?,
        on screen: OverlayScreen?,
        now: Date
    ) -> String? {
        guard reference == "that" || reference == "it" else {
            let known = marks.contains { $0.id == reference } || texts.contains { $0.id == reference }
            return known ? reference : nil
        }
        var candidates: [(id: String, createdAt: Date, isText: Bool, order: Int, bounds: CGRect)] = []
        for (order, mark) in marks.enumerated() where isAlive(mark.expiresAt, now: now) {
            candidates.append((
                id: mark.id,
                createdAt: mark.createdAt,
                isText: false,
                order: order,
                bounds: markBounds(mark)
            ))
        }
        for (order, text) in texts.enumerated() where isAlive(text.expiresAt, now: now) {
            candidates.append((
                id: text.id,
                createdAt: text.createdAt,
                isText: true,
                order: order,
                bounds: cardBounds(text, on: screen)
            ))
        }
        func newer(
            _ first: (id: String, createdAt: Date, isText: Bool, order: Int, bounds: CGRect),
            _ second: (id: String, createdAt: Date, isText: Bool, order: Int, bounds: CGRect)
        ) -> Bool {
            if first.createdAt != second.createdAt {
                return first.createdAt > second.createdAt
            }
            if first.isText != second.isText {
                return first.isText
            }
            return first.order > second.order
        }
        let under = pointer.map { point in
            candidates.filter { $0.bounds.contains(point) }
        } ?? []
        let pool = under.isEmpty ? candidates : under
        var best: (id: String, createdAt: Date, isText: Bool, order: Int, bounds: CGRect)?
        for candidate in pool {
            if let current = best {
                if newer(candidate, current) { best = candidate }
            } else {
                best = candidate
            }
        }
        return best?.id
    }

    /// Erases the item a restyle reference names, resolving `"that"` like
    /// `targetID`. Returns false when there is nothing to erase.
    @discardableResult
    public mutating func eraseTarget(
        _ reference: String,
        pointer: CGPoint?,
        on screen: OverlayScreen? = nil,
        now: Date
    ) -> Bool {
        guard let id = targetID(reference, pointer: pointer, on: screen, now: now) else {
            return false
        }
        erase(id: id)
        return true
    }

    /// Restyles, moves or pins a mark or on-screen card. Returns false when
    /// there is no target.
    @discardableResult
    public mutating func edit(
        _ change: OverlayEdit,
        pointer: CGPoint?,
        on screen: OverlayScreen? = nil,
        now: Date
    ) -> Bool {
        guard let id = targetID(change.id, pointer: pointer, on: screen, now: now) else {
            return false
        }
        var anchor: CGPoint?
        if case .point(let point)? = change.at {
            anchor = point
        }
        if let index = marks.firstIndex(where: { $0.id == id }) {
            if let style = change.style {
                marks[index].style = style.normalized
            }
            if let color = change.color, let named = namedColor(color) {
                marks[index].style.color = named.rawValue
            }
            if let step = change.sizeStep, step != 0 {
                marks[index].style.size = steppedSize(marks[index].style.size, by: step)
            }
            if let pinned = change.pinned {
                marks[index].pinned = pinned
                marks[index].expiresAt = pinned ? nil : now.addingTimeInterval(Tokens.Marks.lifetime)
            }
            if let move = change.move {
                switch move {
                case .pointer:
                    if let pointer {
                        translateMark(at: index, dx: pointer.x - marks[index].at.x, dy: pointer.y - marks[index].at.y)
                    }
                case .left:
                    translateMark(at: index, dx: -Tokens.Marks.moveStep, dy: 0)
                case .right:
                    translateMark(at: index, dx: Tokens.Marks.moveStep, dy: 0)
                case .up:
                    translateMark(at: index, dx: 0, dy: -Tokens.Marks.moveStep)
                case .down:
                    translateMark(at: index, dx: 0, dy: Tokens.Marks.moveStep)
                }
            }
            if let anchor {
                translateMark(at: index, dx: anchor.x - marks[index].at.x, dy: anchor.y - marks[index].at.y)
            }
            return true
        }
        if let index = texts.firstIndex(where: { $0.id == id }) {
            if let style = change.style {
                let normalized = style.normalized
                texts[index].size = normalized.size
                texts[index].color = normalized.systemColor
            }
            if let color = change.color, let named = namedColor(color) {
                texts[index].color = named
            }
            if let step = change.sizeStep, step != 0 {
                texts[index].size = steppedSize(texts[index].size, by: step)
            }
            if let pinned = change.pinned {
                texts[index].pinned = pinned
                texts[index].expiresAt = pinned ? nil : now.addingTimeInterval(Tokens.Marks.lifetime)
            }
            if let move = change.move {
                switch move {
                case .pointer:
                    if let pointer {
                        texts[index].anchor = pointer
                    }
                case .left:
                    texts[index].anchor.x -= Tokens.Marks.moveStep
                case .right:
                    texts[index].anchor.x += Tokens.Marks.moveStep
                case .up:
                    texts[index].anchor.y -= Tokens.Marks.moveStep
                case .down:
                    texts[index].anchor.y += Tokens.Marks.moveStep
                }
            }
            if let anchor {
                texts[index].anchor = anchor
            }
            return true
        }
        return false
    }

    private mutating func translateMark(at index: Int, dx: CGFloat, dy: CGFloat) {
        marks[index].at = CGPoint(x: marks[index].at.x + dx, y: marks[index].at.y + dy)
        if let to = marks[index].to {
            marks[index].to = CGPoint(x: to.x + dx, y: to.y + dy)
        }
    }

    private func isAlive(_ expiresAt: Date?, now: Date) -> Bool {
        guard let expiresAt else { return true }
        return now < expiresAt
    }

    private func markBounds(_ mark: OverlayMark) -> CGRect {
        let stroke = CursorMotion.markStroke(for: mark.style.size)
        let margin = stroke / 2 + Tokens.Marks.haloWidth
        let rect: CGRect
        switch mark.kind {
        case .arrow:
            guard let to = mark.to else {
                let head = CursorMotion.arrowHeadLength(for: mark.style.size)
                return CGRect(x: mark.at.x, y: mark.at.y, width: stroke, height: stroke)
                    .insetBy(dx: -head, dy: -head)
            }
            rect = MarkGeometry.arrowPath(
                from: mark.at,
                to: to,
                headLength: CursorMotion.arrowHeadLength(for: mark.style.size),
                headAngleDegrees: Tokens.Marks.arrowHeadAngle
            ).boundingBoxOfPath
        case .circle:
            rect = MarkGeometry.circleRect(center: mark.at, edge: mark.to, minimumRadius: stroke)
        case .box, .highlight:
            rect = MarkGeometry.rect(from: mark.at, to: mark.to, minimum: stroke)
        case .text:
            let text = mark.text ?? ""
            let scale = CursorMotion.markScale(for: mark.style.size)
            let width = min(
                Tokens.Marks.textWidth,
                max(Tokens.Spacing.xl, CGFloat(text.count) * Tokens.Spacing.s * scale)
            )
            let height = Tokens.Spacing.xl * scale
            rect = CGRect(x: mark.at.x, y: mark.at.y, width: width, height: height)
        }
        return rect.insetBy(dx: -margin, dy: -margin)
    }

    private func cardBounds(_ text: OverlayText, on screen: OverlayScreen?) -> CGRect {
        let size = estimatedCardSize(text)
        if let screen {
            let local = OverlayLayout.textFrame(anchor: text.anchor, cardSize: size, on: screen)
            return local.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
        }
        return CGRect(
            x: text.anchor.x + Tokens.Spacing.m,
            y: text.anchor.y + Tokens.Spacing.m,
            width: size.width,
            height: size.height
        )
    }

    private func estimatedCardSize(_ text: OverlayText) -> CGSize {
        let scale: CGFloat
        switch text.size {
        case .small:
            scale = Tokens.Marks.sizeSmallScale
        case .medium:
            scale = Tokens.Marks.sizeMediumScale
        case .large:
            scale = Tokens.Marks.sizeLargeScale
        case .extraLarge:
            scale = Tokens.Marks.sizeExtraLargeScale
        }
        let effective = max(scale, 1)
        let lineHeight = Tokens.Spacing.xl * effective
        let perLine = max(1, Int(Tokens.Marks.textWidth / (Tokens.Spacing.s * effective)))
        let lines = max(1, (text.text.count + perLine - 1) / perLine)
        let height = CGFloat(lines) * lineHeight + Tokens.Spacing.m * 2
        return CGSize(width: Tokens.Marks.textWidth, height: height)
    }

    private func namedColor(_ raw: String) -> SystemColorName? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return SystemColorName.allCases.first { $0.rawValue == name }
    }

    private func steppedSize(_ size: TextSize, by step: Int) -> TextSize {
        let all = TextSize.allCases
        guard let index = all.firstIndex(of: size) else { return size }
        let next = min(max(index + step, 0), all.count - 1)
        return all[next]
    }

    // MARK: Time

    /// Removes expired marks, texts and ripples, and settles a finished
    /// cursor travel.
    public mutating func tick(now: Date) {
        if let travel = cursor.travel {
            let frame = travel.travel.frame(elapsed: now.timeIntervalSince(travel.startedAt))
            if frame.finished {
                cursor.position = travel.travel.destination
                cursor.travel = nil
            }
        }
        ripples.removeAll { $0.isFinished(at: now) }
        marks.removeAll { mark in
            guard let expiresAt = mark.expiresAt else { return false }
            return now >= expiresAt
        }
        texts.removeAll { text in
            guard let expiresAt = text.expiresAt else { return false }
            return now >= expiresAt
        }
    }

    /// Opacity for an item that fades in, then out over its last moments.
    public func opacity(createdAt: Date, expiresAt: Date?, at now: Date) -> Double {
        let age = now.timeIntervalSince(createdAt)
        var value = 1.0
        if Tokens.Marks.fadeDuration > 0 {
            value = min(value, max(0, age / Tokens.Marks.fadeDuration))
            if let expiresAt {
                let remaining = expiresAt.timeIntervalSince(now)
                if remaining < Tokens.Marks.fadeDuration {
                    value = min(value, max(0, remaining / Tokens.Marks.fadeDuration))
                }
            }
        } else {
            if let expiresAt, now >= expiresAt {
                value = 0
            }
        }
        return min(max(value, 0), 1)
    }

    public func markOpacity(_ mark: OverlayMark, at now: Date) -> Double {
        opacity(createdAt: mark.createdAt, expiresAt: mark.expiresAt, at: now)
    }

    public func textOpacity(_ text: OverlayText, at now: Date) -> Double {
        opacity(createdAt: text.createdAt, expiresAt: text.expiresAt, at: now)
    }

    /// Whether anything on screen still needs frame updates at `now`.
    public func isAnimating(at now: Date) -> Bool {
        if cursor.currentTravel(at: now) != nil { return true }
        if ripples.contains(where: { !$0.isFinished(at: now) }) {
            return true
        }
        for mark in marks where isInFade(createdAt: mark.createdAt, expiresAt: mark.expiresAt, at: now) {
            return true
        }
        for text in texts where isInFade(createdAt: text.createdAt, expiresAt: text.expiresAt, at: now) {
            return true
        }
        return false
    }

    private func isInFade(createdAt: Date, expiresAt: Date?, at now: Date) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        if age >= 0, age < Tokens.Marks.fadeDuration { return true }
        if let expiresAt {
            let remaining = expiresAt.timeIntervalSince(now)
            if remaining > 0, remaining < Tokens.Marks.fadeDuration { return true }
        }
        return false
    }

    /// The next moment something changes on its own: a travel or ripple
    /// ends, a fade starts or finishes, or an item expires.
    public func nextWake(after now: Date) -> Date? {
        var candidates: [Date] = []
        if let travel = cursor.travel {
            let end = travel.startedAt.addingTimeInterval(travel.travel.duration)
            if end > now { candidates.append(end) }
        }
        for ripple in ripples {
            let end = ripple.startedAt.addingTimeInterval(Tokens.Cursor.rippleDuration)
            if end > now { candidates.append(end) }
        }
        func add(_ createdAt: Date, _ expiresAt: Date?) {
            let fadeInEnd = createdAt.addingTimeInterval(Tokens.Marks.fadeDuration)
            if fadeInEnd > now { candidates.append(fadeInEnd) }
            if let expiresAt {
                let fadeOutStart = expiresAt.addingTimeInterval(-Tokens.Marks.fadeDuration)
                if fadeOutStart > now { candidates.append(fadeOutStart) }
                if expiresAt > now { candidates.append(expiresAt) }
            }
        }
        for mark in marks {
            add(mark.createdAt, mark.expiresAt)
        }
        for text in texts {
            add(text.createdAt, text.expiresAt)
        }
        return candidates.min()
    }
}
