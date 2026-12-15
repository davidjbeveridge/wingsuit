import CoreGraphics
import Testing
@testable import WingsuitCore

@Suite("PillPositionEngine")
struct PillPositionEngineTests {
    @Test("Vertical layout applies only to middleLeft and middleRight when unfocused")
    func verticalLayoutDetectionAndSizing() {
        let tokens = DesignTokens.default

        for pos in PillDockPosition.allCases {
            let expectedVertical = (pos == .middleLeft || pos == .middleRight)
            #expect(pos.isVertical == expectedVertical)

            let size = PillPositionEngine.size(for: pos, isCompact: false, isInputFocused: false, tokens: tokens)
            if expectedVertical {
                #expect(size == PillPositionEngine.verticalRailSize)
                #expect(size.height > size.width)
            } else {
                #expect(size.width == CGFloat(tokens.geometry.floatingPill.widthDefaultPt))
                #expect(size.height == CGFloat(tokens.geometry.floatingPill.heightPt))
            }

            // Focusing inline text input temporarily expands vertical rails horizontally.
            let focusedSize = PillPositionEngine.size(for: pos, isCompact: false, isInputFocused: true, tokens: tokens)
            #expect(focusedSize.width == CGFloat(tokens.geometry.floatingPill.widthDefaultPt))
        }
    }

    @Test("All 8 dock frames fit inside visibleFrame without overlapping center")
    func eightDockFramesLayout() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let tokens = DesignTokens.default

        for pos in PillDockPosition.allCases {
            let sz = PillPositionEngine.size(for: pos, isCompact: false, isInputFocused: false, tokens: tokens)
            let frame = PillPositionEngine.frame(for: pos, in: visible, size: sz, edgeMargin: 12)
            #expect(visible.contains(frame))
        }

        let topLeft = PillPositionEngine.frame(for: .topLeft, in: visible, size: CGSize(width: 540, height: 42), edgeMargin: 12)
        let bottomRight = PillPositionEngine.frame(for: .bottomRight, in: visible, size: CGSize(width: 540, height: 42), edgeMargin: 12)
        #expect(topLeft.minX == 12)
        #expect(topLeft.maxY == visible.maxY - 12)
        #expect(bottomRight.maxX == visible.maxX - 12)
        #expect(bottomRight.minY == 12)
    }

    @Test("Two-finger swipe flings and gentle steps resolve all 8 perimeter positions")
    func swipeFlingAndGentleSteps() {
        // Jitter ignored
        #expect(PillPositionEngine.nextPosition(from: .topCenter, swipeVector: CGVector(dx: 10, dy: -8)) == nil)

        // Strong fling from freeform (nil) hits all 8 octants directly
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: 0, dy: 180)) == .topCenter)
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: 160, dy: 160)) == .topRight)
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: 180, dy: 0)) == .middleRight)
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: 160, dy: -160)) == .bottomRight)
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: 0, dy: -180)) == .bottomCenter)
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: -160, dy: -160)) == .bottomLeft)
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: -180, dy: 0)) == .middleLeft)
        #expect(PillPositionEngine.nextPosition(from: nil, swipeVector: CGVector(dx: -160, dy: 160)) == .topLeft)

        // Gentle step from topCenter -> left moves to topLeft; down skips center to bottomCenter
        #expect(PillPositionEngine.nextPosition(from: .topCenter, swipeVector: CGVector(dx: -50, dy: 0)) == .topLeft)
        #expect(PillPositionEngine.nextPosition(from: .topCenter, swipeVector: CGVector(dx: 0, dy: -50)) == .bottomCenter)

        // Gentle step from middleLeft -> right skips center to middleRight
        #expect(PillPositionEngine.nextPosition(from: .middleLeft, swipeVector: CGVector(dx: 55, dy: 0)) == .middleRight)
    }

    @Test("Normalizes natural and classic trackpad deltas into screen-space swipe direction")
    func trackpadDirectionNormalization() {
        // Natural scrolling: fingers swipe UP -> deltaY < 0 -> +dy; fingers swipe RIGHT -> deltaX > 0 -> +dx
        let naturalUpRight = PillPositionEngine.screenSpaceVector(scrollingDeltaX: 60, scrollingDeltaY: -80, isDirectionInvertedFromDevice: true)
        #expect(naturalUpRight.dx == 60)
        #expect(naturalUpRight.dy == 80)

        let naturalLeft = PillPositionEngine.screenSpaceVector(scrollingDeltaX: -60, scrollingDeltaY: 0, isDirectionInvertedFromDevice: true)
        #expect(naturalLeft.dx == -60)

        // Classic scrolling: fingers swipe UP -> deltaY > 0 -> +dy; fingers swipe RIGHT -> deltaX < 0 -> +dx
        let classicUpRight = PillPositionEngine.screenSpaceVector(scrollingDeltaX: -60, scrollingDeltaY: 80, isDirectionInvertedFromDevice: false)
        #expect(classicUpRight.dx == 60)
        #expect(classicUpRight.dy == 80)
    }

    @Test("Auto-orientation picks vertical near left/right edges, respects manual override, and anchors cleanly")
    func edgeAutoOrientationAndAnchoring() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let tokens = DesignTokens.default

        // Near left edge (x: 16, y: 400 -> leftDist=16 < top/bottom=430) => vertical
        let nearLeft = CGRect(x: 16, y: 400, width: 540, height: 42)
        #expect(PillPositionEngine.autoOrientation(for: nearLeft, in: visible) == .vertical)

        // Near right edge (maxX = 1428 -> rightDist=12 < top/bottom=430) => vertical
        let nearRight = CGRect(x: 888, y: 400, width: 540, height: 42)
        #expect(PillPositionEngine.autoOrientation(for: nearRight, in: visible) == .vertical)

        // Near top edge (maxY = 863 -> topDist=12 < left=450) => horizontal
        let nearTop = CGRect(x: 450, y: 821, width: 540, height: 42)
        #expect(PillPositionEngine.autoOrientation(for: nearTop, in: visible) == .horizontal)

        // Override beats autoOrientation unless inline text input is focused
        let overridden = PillPositionEngine.size(
            for: .topCenter,
            isCompact: false,
            isInputFocused: false,
            orientationOverride: .vertical,
            autoOrientation: .horizontal,
            tokens: tokens
        )
        #expect(overridden == PillPositionEngine.verticalRailSize)

        let anchoredLeft = PillPositionEngine.anchoredFrame(
            from: nearLeft,
            newSize: PillPositionEngine.verticalRailSize,
            in: visible,
            margin: 12
        )
        #expect(anchoredLeft.minX == 12)
        #expect(visible.contains(anchoredLeft))
    }
}
