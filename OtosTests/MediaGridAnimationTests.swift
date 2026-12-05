@testable import OtosKit
import Testing

struct MediaGridAnimationTests {
    // Validates: APP-033
    /// Import arrivals left of the strip's anchored tile shift it, and the restore scrolls the
    /// strip by their width, so animating the survivors would draw a lurch the restore already
    /// cancelled: that animation is suppressed. A change that keeps the anchored tile at its
    /// index, or removes the anchor, scrolls nothing, so its animation is kept.
    @Test func theStripAnimatesUnlessArrivalsShiftTheAnchoredTile() {
        let ids = assetIDs(10)
        #expect(
            MediaGridAnimation.suppressesAnchoredStripAnimation(
                anchorID: ids[4],
                previousOrderedIDs: ids,
                nextOrderedIDs: assetIDs(3, prefix: "fresh") + ids
            )
        )
        #expect(
            !MediaGridAnimation.suppressesAnchoredStripAnimation(
                anchorID: ids[4],
                previousOrderedIDs: ids,
                nextOrderedIDs: ids.filter { $0 != ids[7] }
            )
        )
        #expect(
            !MediaGridAnimation.suppressesAnchoredStripAnimation(
                anchorID: ids[4],
                previousOrderedIDs: ids,
                nextOrderedIDs: ids.filter { $0 != ids[4] }
            )
        )
    }
}

private func assetIDs(_ count: Int, prefix: String = "asset") -> [MediaAssetID] {
    (0 ..< count).map {
        MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/Pictures"),
            relativePath: MediaRelativePath(rawValue: "\(prefix)-\($0).jpg")
        )
    }
}
