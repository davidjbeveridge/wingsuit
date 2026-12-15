import CoreGraphics
import Foundation

/// Eight fixed edge/corner dock positions around the display perimeter.
public enum PillDockPosition: String, Codable, Sendable, CaseIterable, Identifiable {
    case topLeft = "top_left"
    case topCenter = "top_center"
    case topRight = "top_right"
    case middleLeft = "middle_left"
    case middleRight = "middle_right"
    case bottomLeft = "bottom_left"
    case bottomCenter = "bottom_center"
    case bottomRight = "bottom_right"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .topLeft: return "Top Left"
        case .topCenter: return "Top Center"
        case .topRight: return "Top Right"
        case .middleLeft: return "Center Left (Vertical)"
        case .middleRight: return "Center Right (Vertical)"
        case .bottomLeft: return "Bottom Left"
        case .bottomCenter: return "Bottom Center"
        case .bottomRight: return "Bottom Right"
        }
    }

    public var isVertical: Bool {
        self == .middleLeft || self == .middleRight
    }

    /// Grid coordinates `(col, row)` in `{-1, 0, 1} x {-1, 0, 1}` where `col = -1` left, `+1` right; `row = -1` bottom, `+1` top.
    public var gridCoordinate: (col: Int, row: Int) {
        switch self {
        case .topLeft: return (-1, 1)
        case .topCenter: return (0, 1)
        case .topRight: return (1, 1)
        case .middleLeft: return (-1, 0)
        case .middleRight: return (1, 0)
        case .bottomLeft: return (-1, -1)
        case .bottomCenter: return (0, -1)
        case .bottomRight: return (1, -1)
        }
    }

    public static func from(col: Int, row: Int) -> PillDockPosition? {
        switch (col, row) {
        case (-1, 1): return .topLeft
        case (0, 1): return .topCenter
        case (1, 1): return .topRight
        case (-1, 0): return .middleLeft
        case (1, 0): return .middleRight
        case (-1, -1): return .bottomLeft
        case (0, -1): return .bottomCenter
        case (1, -1): return .bottomRight
        default: return nil
        }
    }
}

public enum PillPlacement: Codable, Sendable, Equatable {
    case docked(PillDockPosition)
    case freeform(x: Double, y: Double)
}

/// Pure geometry and two-finger swipe fling math for Wingsuit's floating pill.
public enum PillPositionEngine {
    public static let verticalRailSize = CGSize(width: 48, height: 244)

    public static func size(
        for position: PillDockPosition?,
        isCompact: Bool,
        isInputFocused: Bool,
        tokens: DesignTokens
    ) -> CGSize {
        if let position, position.isVertical && !isInputFocused {
            return verticalRailSize
        }
        let width = isCompact
            ? tokens.geometry.floatingPill.widthCompactPt
            : tokens.geometry.floatingPill.widthDefaultPt
        let height = tokens.geometry.floatingPill.heightPt
        return CGSize(width: width, height: height)
    }

    /// Computes exact AppKit frame (bottom-left origin) for one of the 8 perimeter slots.
    public static func frame(
        for position: PillDockPosition,
        in visibleFrame: CGRect,
        size: CGSize,
        edgeMargin: CGFloat = 12
    ) -> CGRect {
        let minX = visibleFrame.minX + edgeMargin
        let midX = visibleFrame.midX - size.width / 2.0
        let maxX = visibleFrame.maxX - edgeMargin - size.width

        let minY = visibleFrame.minY + edgeMargin
        let midY = visibleFrame.midY - size.height / 2.0
        let maxY = visibleFrame.maxY - edgeMargin - size.height

        let (col, row) = position.gridCoordinate
        let x: CGFloat
        switch col {
        case -1: x = minX
        case 1: x = max(minX, maxX)
        default: x = midX
        }

        let y: CGFloat
        switch row {
        case -1: y = minY
        case 1: y = max(minY, maxY)
        default: y = midY
        }

        return CGRect(x: round(x), y: round(y), width: size.width, height: size.height)
    }

    public static func clampFrame(_ frame: CGRect, to visibleFrame: CGRect, margin: CGFloat = 8) -> CGRect {
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - margin - frame.width)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - margin - frame.height)

        return CGRect(
            x: min(max(frame.origin.x, minX), maxX),
            y: min(max(frame.origin.y, minY), maxY),
            width: frame.width,
            height: frame.height
        )
    }

    /// Normalizes AppKit `NSEvent` scroll deltas into physical finger swipe direction in AppKit screen space (`+x` right, `+y` up).
    public static func screenSpaceVector(
        scrollingDeltaX: CGFloat,
        scrollingDeltaY: CGFloat,
        isDirectionInvertedFromDevice: Bool
    ) -> CGVector {
        // Under natural scrolling (`isDirectionInvertedFromDevice == true`), moving fingers UP emits negative scrollingDeltaY,
        // while moving fingers RIGHT emits positive scrollingDeltaX. Classic scrolling inverts both.
        let dx = isDirectionInvertedFromDevice ? scrollingDeltaX : -scrollingDeltaX
        let dy = isDirectionInvertedFromDevice ? -scrollingDeltaY : scrollingDeltaY
        return CGVector(dx: dx, dy: dy)
    }

    /// Resolves the target perimeter dock position from a swipe vector (`+dx` right, `+dy` up).
    public static func nextPosition(
        from current: PillDockPosition?,
        swipeVector: CGVector,
        minSwipeDistance: CGFloat = 28,
        strongFlingDistance: CGFloat = 120
    ) -> PillDockPosition? {
        let magnitude = hypot(swipeVector.dx, swipeVector.dy)
        guard magnitude >= minSwipeDistance else { return nil }

        // Quantize angle into 8 octants (22.5 deg slices).
        let angle = atan2(swipeVector.dy, swipeVector.dx) // [-pi, pi]
        let octant = Int(round(angle / (.pi / 4.0)))
        let step: (dx: Int, dy: Int)
        switch octant {
        case 0: step = (1, 0)      // East
        case 1: step = (1, 1)      // North-East
        case 2: step = (0, 1)      // North
        case 3: step = (-1, 1)     // North-West
        case 4, -4: step = (-1, 0) // West
        case -3: step = (-1, -1)   // South-West
        case -2: step = (0, -1)    // South
        case -1: step = (1, -1)    // South-East
        default: step = (0, 0)
        }

        guard step != (0, 0) else { return nil }

        // Strong fling or starting from freeform jumps directly to that perimeter edge/corner.
        if current == nil || magnitude >= strongFlingDistance {
            return PillDockPosition.from(col: step.dx, row: step.dy)
        }

        let origin = current!.gridCoordinate
        var nextCol = min(1, max(-1, origin.col + step.dx))
        var nextRow = min(1, max(-1, origin.row + step.dy))

        // Skip center (0, 0) by continuing one more step in the swipe direction.
        if nextCol == 0 && nextRow == 0 {
            nextCol = min(1, max(-1, nextCol + step.dx))
            nextRow = min(1, max(-1, nextRow + step.dy))
        }

        return PillDockPosition.from(col: nextCol, row: nextRow)
    }
}
