import AppKit
import CoreGraphics
import Foundation
@testable import OtosKit
import Testing

struct MediaGridZoomPolicyTests {
    /// The anchor is the tile whose center is nearest the viewport's; between equidistant
    /// tiles it is the first candidate in the array, whichever order the array is in.
    @Test func nearestToCenterPicksTheClosestTileAndTheFirstOnATie() {
        let frames = [
            MediaGridZoomPolicy.TileFrame(indexPath: path(0), frame: CGRect(x: 0, y: 0, width: 100, height: 100)),
            MediaGridZoomPolicy.TileFrame(indexPath: path(1), frame: CGRect(x: 100, y: 0, width: 100, height: 100)),
            MediaGridZoomPolicy.TileFrame(indexPath: path(2), frame: CGRect(x: 200, y: 0, width: 100, height: 100)),
        ]
        // Frame 1's center (150, 50) is nearest a viewport centered at (160, 60).
        #expect(MediaGridZoomPolicy.nearestToCenter(frames: frames, viewportCenter: CGPoint(x: 160, y: 60)) == path(1))

        // Frames 0 and 1 are equidistant from (100, 50); the first in the array wins in
        // either order, so the tie-break is order-stable rather than incidental.
        let tied = Array(frames.prefix(2))
        let viewportCenter = CGPoint(x: 100, y: 50)
        #expect(MediaGridZoomPolicy.nearestToCenter(frames: tied, viewportCenter: viewportCenter) == path(0))
        #expect(MediaGridZoomPolicy.nearestToCenter(frames: Array(tied.reversed()), viewportCenter: viewportCenter) == path(1))
    }

    // MARK: - MediaGridPinchZoomPolicy.consumeSteps

    /// A pinch in past one threshold asks for one more column; several crossings coalesce into
    /// one net delta with the remainder kept; a sub-threshold amount is kept whole, and
    /// feeding it back in with a little more crosses the threshold.
    @Test func consumeStepsTurnsWholeCrossingsIntoStepsAndKeepsTheRemainder() {
        let pinchIn = MediaGridPinchZoomPolicy.consumeSteps(accumulated: -0.3)
        #expect(pinchIn.netSteps == 1)
        #expect(pinchIn.remainder == 0)

        let coalesced = MediaGridPinchZoomPolicy.consumeSteps(accumulated: 1.0)
        #expect(coalesced.netSteps == -3) // three whole 0.3 crossings
        #expect(abs(coalesced.remainder - 0.1) < 0.0001)

        let first = MediaGridPinchZoomPolicy.consumeSteps(accumulated: 0.25)
        #expect(first.netSteps == 0)
        #expect(first.remainder == 0.25)
        let second = MediaGridPinchZoomPolicy.consumeSteps(accumulated: first.remainder + 0.1)
        #expect(second.netSteps == -1)
    }
}

private func path(_ item: Int) -> IndexPath {
    IndexPath(item: item, section: 0)
}
