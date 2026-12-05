import AppKit
@testable import OtosKit
import Testing

/// The corner badges a painted tile draws, read from the tile itself at grid sizes: the kind
/// badge shows at every face size and aspect, overhanging a face too small for it (APP-006,
/// DES-062); the edited mark shows where it fits beside it (APP-056, DES-099).
@MainActor
struct MediaAssetTileBadgeTests {
    /// A 98 pt tile is a six-column grid about 640 pt wide; a 9:16 face in it is 55 pt wide.
    private static let tileSide: CGFloat = 98

    // Validates: APP-006
    /// On a narrow 9:16 face a video shows its duration in the face's lower-right corner and a RAW
    /// shows its label.
    @Test func aNarrowPortraitFaceShowsItsKindBadge() {
        do {
            let tile = paintedTile(
                detail: makeDetail(path: "portrait.mp4", kind: .video, durationSeconds: 12),
                imageWidth: 144,
                imageHeight: 256
            )
            #expect(tile.face.width < 56)
            #expect(tile.view.shownKindBadge == .durationText("0:12"))
            let badge = tile.view.shownKindBadgeFrame
            #expect(badge?.maxX == tile.face.maxX)
            #expect(badge?.maxY == tile.face.maxY)
        }

        do {
            let tile = paintedTile(
                detail: makeDetail(path: "portrait.dng", kind: .raw),
                imageWidth: 144,
                imageHeight: 256
            )
            #expect(tile.view.shownKindBadge == .rawLabel)
        }
    }

    // Validates: APP-006
    /// A face narrower than the kind badge shows it overhanging the face, centered on it, its bottom
    /// on the face's and inside the tile; a face shorter than the badge shows it standing on the
    /// face's bottom edge at its right.
    @Test func aFaceSmallerThanTheBadgeStillShowsItAtTheFace() throws {
        do {
            let tile = paintedTile(
                detail: makeDetail(path: "sliver.mp4", kind: .video, durationSeconds: 12),
                imageWidth: 16,
                imageHeight: 256
            )
            #expect(tile.face.width < MediaAssetTileLayout.badgeMinWidth)
            #expect(tile.view.shownKindBadge == .durationText("0:12"))
            let badge = try #require(tile.view.shownKindBadgeFrame)
            #expect(badge.width > tile.face.width)
            #expect(abs(badge.midX - tile.face.midX) <= 0.5)
            #expect(badge.maxY == tile.face.maxY)
            #expect(tile.view.bounds.contains(badge))
        }

        do {
            let tile = paintedTile(
                detail: makeDetail(path: "panorama.mp4", kind: .video, durationSeconds: 75),
                imageWidth: 256,
                imageHeight: 16
            )
            #expect(tile.face.height < MediaAssetTileLayout.badgeHeight)
            #expect(tile.view.shownKindBadge == .durationText("1:15"))
            let badge = try #require(tile.view.shownKindBadgeFrame)
            #expect(badge.maxX == tile.face.maxX)
            #expect(badge.maxY == tile.face.maxY)
        }
    }

    // Validates: APP-056
    /// The edited mark shows beside the kind badge on a face wide enough for both, and yields to the
    /// kind badge on a face narrower than two badges.
    @Test func theEditedMarkShowsBesideTheKindBadgeOnlyWhereBothFit() {
        do {
            let tile = paintedTile(
                detail: makeDetail(path: "edited.mov", kind: .video, editRecipe: EditRecipe(exposure: 1)),
                imageWidth: 144,
                imageHeight: 256
            )
            #expect(tile.view.shownKindBadge == .filmIcon)
            #expect(tile.view.showsEditMark)
        }

        do {
            let tile = paintedTile(
                detail: makeDetail(path: "edited.mov", kind: .video, editRecipe: EditRecipe(exposure: 1)),
                imageWidth: 64,
                imageHeight: 256
            )
            #expect(tile.face.width < MediaAssetTileLayout.badgeMinWidth * 2)
            #expect(tile.view.shownKindBadge == .filmIcon)
            #expect(!tile.view.showsEditMark)
        }
    }

    // Validates: APP-006, APP-056
    @Test func theKindBadgeIsAlwaysPlacedAndTheEditedMarkOnlyWhereItFits() {
        let tile = CGRect(x: 0, y: 0, width: 98, height: 98)
        let fits = MediaAssetTileLayout.cornerBadges(
            face: CGRect(x: 21, y: 0, width: 55, height: 98),
            tileBounds: tile,
            kindBadgeWidth: 30,
            showsEditMark: true
        )
        #expect(fits == TileCornerBadges(
            kind: CGRect(x: 46, y: 78, width: 30, height: 20),
            kindOnFace: true,
            edit: CGRect(x: 21, y: 78, width: 22, height: 20)
        ))

        let crowded = MediaAssetTileLayout.cornerBadges(
            face: CGRect(x: 21, y: 0, width: 51, height: 98),
            tileBounds: tile,
            kindBadgeWidth: 30,
            showsEditMark: true
        )
        #expect(crowded.kind == CGRect(x: 42, y: 78, width: 30, height: 20))
        #expect(crowded.kindOnFace)
        #expect(crowded.edit == nil)

        let narrow = MediaAssetTileLayout.cornerBadges(
            face: CGRect(x: 43, y: 0, width: 12, height: 98),
            tileBounds: tile,
            kindBadgeWidth: 31,
            showsEditMark: true
        )
        #expect(narrow == TileCornerBadges(kind: CGRect(x: 34, y: 78, width: 31, height: 20), kindOnFace: false))

        let short = MediaAssetTileLayout.cornerBadges(
            face: CGRect(x: 0, y: 43, width: 98, height: 12),
            tileBounds: tile,
            kindBadgeWidth: 30,
            showsEditMark: true
        )
        #expect(short == TileCornerBadges(kind: CGRect(x: 68, y: 35, width: 30, height: 20), kindOnFace: false))

        let atTheTilesEdge = MediaAssetTileLayout.cornerBadges(
            face: CGRect(x: 0, y: 0, width: 4, height: 98),
            tileBounds: tile,
            kindBadgeWidth: 40,
            showsEditMark: false
        )
        #expect(atTheTilesEdge.kind == CGRect(x: 0, y: 78, width: 40, height: 20))

        let plainImage = MediaAssetTileLayout.cornerBadges(
            face: CGRect(x: 21, y: 0, width: 55, height: 98),
            tileBounds: tile,
            kindBadgeWidth: nil,
            showsEditMark: true
        )
        #expect(plainImage == TileCornerBadges(edit: CGRect(x: 21, y: 78, width: 22, height: 20)))
    }

    private struct PaintedTile {
        let view: MediaAssetTileView
        let face: CGRect
    }

    private func paintedTile(detail: MediaTileDetail, imageWidth: Int, imageHeight: Int) -> PaintedTile {
        let view = MediaAssetTileView(frame: CGRect(x: 0, y: 0, width: Self.tileSide, height: Self.tileSide))
        let image = DisplayImage.fixture(width: imageWidth, height: imageHeight)
        let key = MediaAssetTilePresentation.imageContentKey(detail)
        view.render(
            TileContent(
                detail: detail,
                imageKey: key,
                image: image,
                imageDecodedKey: key,
                formattedDuration: MediaAssetTilePresentation.videoBadgeText(detail)
            ),
            change: .firstImage
        )
        view.layoutSubtreeIfNeeded()
        let face = MediaAssetTilePresentation.thumbnailFaceRect(
            imagePixelSize: CGSize(width: imageWidth, height: imageHeight),
            bounds: view.bounds
        )
        return PaintedTile(view: view, face: face)
    }
}

private func makeDetail(
    path: String,
    kind: MediaKind,
    durationSeconds: Double? = nil,
    editRecipe: EditRecipe? = nil
) -> MediaTileDetail {
    MediaTileDetail(
        libraryRootPath: LibraryRootPath(rawValue: "/Pictures"),
        relativePath: MediaRelativePath(rawValue: path),
        thumbnailPath: "thumb.jpg",
        editRecipe: editRecipe,
        bestKind: kind,
        durationSeconds: durationSeconds
    )
}
