import AppKit
import CoreGraphics
import ImageIO
@testable import OtosKit
import QuartzCore
import Testing

extension AppKitWindowTests {
    /// Regression for APP-015: a painted visible tile must keep its
    /// image across detail-query merges and structural recycle of other IDs. The
    /// invariant lives in `TileContentStore` (pin + cost budget); the tile is a pure
    /// renderer, so these tests assert through the controller → store → tile path.
    /// Its tests host real windows, so it is nested in `AppKitWindowTests`.
    @MainActor
    struct MediaGridPaintInvariantTests {
        // Validates: ARC-023, APP-015, APP-022, ENR-010
        @Test func detailQueryMergeDoesNotBlankPaintedVisibleTile() throws {
            let harness = try PaintInvariantHarness(itemCount: 4)
            let visible = harness.ids[0]
            harness.paintThumbnail(for: visible, pixelSize: CGSize(width: 64, height: 48))
            let before = try harness.requirePaintedSize(for: visible)

            // Detail-query style merge for the same visible id (badge-only change) plus
            // another id must pin visible first and never nil the painted image.
            let refreshed = MediaTileDetail(
                libraryRootPath: visible.libraryRootPath,
                relativePath: visible.relativePath,
                thumbnailPath: "test-\(visible.relativePath.rawValue)",
                bestKind: .image,
                durationSeconds: nil,
                renderedSourceSize: 64 * 48,
                renderedSourceMTimeSeconds: 1
            )
            let other = harness.ids[1]
            let otherDetail = MediaTileDetail(
                libraryRootPath: other.libraryRootPath,
                relativePath: other.relativePath,
                thumbnailPath: "other.jpg",
                bestKind: .image,
                durationSeconds: nil,
                renderedSourceSize: 10,
                renderedSourceMTimeSeconds: 1
            )
            harness.controller.mergeTileDetails(
                [visible: refreshed, other: otherDetail],
                reason: "detailQuery"
            )
            harness.reconfigureVisible(visible)

            let after = try harness.requirePaintedSize(for: visible)
            #expect(after == before)
            #expect(harness.controller.tileContents.content(for: visible)?.image != nil)
        }

        @Test func structuralPruneOfOtherIDDoesNotBlankPaintedVisibleTile() throws {
            let harness = try PaintInvariantHarness(itemCount: 6)
            let visible = harness.ids[0]
            let recycled = harness.ids[5]
            harness.paintThumbnail(for: visible, pixelSize: CGSize(width: 80, height: 60))
            harness.paintThumbnail(for: recycled, pixelSize: CGSize(width: 32, height: 32))
            let before = try harness.requirePaintedSize(for: visible)

            // Simulate structural apply completion: prune to live IDs that still include
            // the painted visible id, drop the recycled off-screen id, and re-pin.
            let live = Set(harness.ids.prefix(4))
            harness.controller.tileContents.pinVisible([visible])
            harness.controller.tileContents.prune(keeping: live.contains)
            harness.controller.tileContents.pinVisible([visible])
            harness.reconfigureVisible(visible)

            let after = try harness.requirePaintedSize(for: visible)
            #expect(after == before)
            #expect(harness.controller.tileContents.content(for: visible)?.image != nil)
            #expect(harness.controller.tileContents.content(for: recycled) == nil)
        }

        // Validates: APP-015
        /// A photo that changes the file it shows, as when its RAW's conversion lands, keeps its
        /// picture on screen until that file's own decodes. A burst that collapses onto another
        /// frame is another photo, and hands nothing over.
        @Test(arguments: [PhotoStackKind.capture, .burst])
        func aTileThatShowsAnotherFileOfItsPhotoKeepsItsPicture(kind: PhotoStackKind) async throws {
            let root = LibraryRootPath(rawValue: "/Pictures")
            let ids = ["a.arw", "b.jpg", "a (Otos).heic"].map {
                MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: $0))
            }
            let raw = ids[0], other = ids[1], converted = ids[2]
            let harness = try PaintInvariantHarness(ids: [raw, other])
            harness.paintThumbnail(for: raw, pixelSize: CGSize(width: 64, height: 48))
            let before = try harness.requirePaintedSize(for: raw)

            let stack = PhotoStack(
                id: PhotoStackID(kind: kind, libraryRootPath: root, key: "a"), members: [raw, converted], key: converted,
                keyChoice: .notRated, rawMembers: [raw], photos: [converted]
            )
            harness.controller.receive(CatalogMediaGridState(
                descriptor: CatalogQueryDescriptor(scope: .allMedia),
                orderedAssetIDs: [converted, other],
                stacks: CatalogGridStacks(
                    tiles: [converted: kind == .burst ? TileStacks(burst: stack) : TileStacks(photo: stack)],
                    shownForHiddenMember: [raw: converted]
                )
            ))

            try await waitUntil { harness.controller.structure.indexPath(of: converted) != nil }
            harness.controller.view.layoutSubtreeIfNeeded()

            let content = harness.controller.tileContents.content(for: converted)
            guard kind == .capture else {
                #expect(content?.image == nil)
                return
            }
            #expect(try harness.requirePaintedSize(for: converted) == before)
            // Its own thumbnail, once the catalog names it, is asked for and takes over.
            let own = MediaTileDetail(
                libraryRootPath: root, relativePath: converted.relativePath, thumbnailPath: "own.jpg", bestKind: .image,
                durationSeconds: nil, renderedSourceSize: nil, renderedSourceMTimeSeconds: nil
            )
            #expect(harness.controller.tileContents.mergeDetail(own) == .awaitingDecode(retainsImage: true))
        }

        // Validates: APP-030
        /// DES-069 regression: an enrichment correcting a capture date moves an asset
        /// between day sections (same membership, same relative order, different
        /// section assignment) — the painted tile must survive exactly like any other
        /// structural churn, per APP-015.
        @Test func dayBucketChangeBetweenAppliesDoesNotBlankPaintedVisibleTile() throws {
            let harness = try PaintInvariantHarness(itemCount: 4)
            let visible = harness.ids[0]
            harness.paintThumbnail(for: visible, pixelSize: CGSize(width: 64, height: 48))
            let before = try harness.requirePaintedSize(for: visible)

            let dayOne = Date(timeIntervalSince1970: 0)
            let dayTwo = Date(timeIntervalSince1970: 86400)
            harness.controller.show(MediaGridStructure(
                orderedIDs: harness.ids,
                dayBuckets: [dayTwo, dayOne, dayOne, dayOne]
            ))
            harness.controller.tileContents.pinVisible([visible])
            harness.controller.tileContents.prune(keeping: Set(harness.ids).contains)
            harness.reconfigureVisible(visible)

            let after = try harness.requirePaintedSize(for: visible)
            #expect(after == before)
            #expect(harness.controller.tileContents.content(for: visible)?.image != nil)
        }

        // Validates: ARC-023
        /// APP-015 regression: a light/dark switch redisplays every view in the window,
        /// and the painted thumbnail must survive it. AppKit updates layers for that
        /// redisplay when the transaction commits, so each switch is flushed before the
        /// thumbnail layer is read.
        @Test func appearanceChangeDoesNotBlankPaintedVisibleTile() throws {
            let harness = try PaintInvariantHarness(itemCount: 2)
            let visible = harness.ids[0]
            harness.window.appearance = NSAppearance(named: .aqua)
            harness.paintThumbnail(for: visible, pixelSize: CGSize(width: 64, height: 48))
            harness.commitDisplay()
            let painted = try harness.requireDisplayedThumbnail(for: visible)

            harness.window.appearance = NSAppearance(named: .darkAqua)
            harness.commitDisplay()
            #expect(try harness.requireDisplayedThumbnail(for: visible) === painted)

            harness.window.appearance = NSAppearance(named: .aqua)
            harness.commitDisplay()
            #expect(try harness.requireDisplayedThumbnail(for: visible) === painted)
        }

        // Validates: ENR-010
        /// ENR-010: a stored thumbnail decoded through the grid's own path is held once. The
        /// tile's layer shows the very image the tile store holds, at the stored thumbnail's
        /// size, and that image's bytes are its own pixels at most: no second image drawn from
        /// it, and none larger than the stored file.
        @Test func aShownThumbnailIsTheOneImageTheStoreHolds() async throws {
            let directory = try makeTestDirectory()
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(
                data: nil, width: 256, height: 192, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 192))
            let destination = try #require(CGImageDestinationCreateWithURL(
                ThumbnailStore.url(for: "stored.jpg", in: directory) as CFURL, "public.jpeg" as CFString, 1, nil
            ))
            try CGImageDestinationAddImage(destination, #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(destination))

            let harness = try PaintInvariantHarness(itemCount: 1)
            harness.controller.thumbnailDirectory = directory
            let id = harness.ids[0]
            let detail = MediaTileDetail(
                libraryRootPath: id.libraryRootPath, relativePath: id.relativePath, thumbnailPath: "stored.jpg",
                bestKind: .image, durationSeconds: nil, renderedSourceSize: 1, renderedSourceMTimeSeconds: 1
            )
            harness.controller.mergeTileDetails([id: detail], reason: "test")
            harness.reconfigureVisible(id)
            try await waitUntil { harness.controller.tileContents.content(for: id)?.image != nil }
            harness.reconfigureVisible(id)
            harness.commitDisplay()
            let held = try #require(harness.controller.tileContents.content(for: id)?.image)
            #expect(try harness.requireDisplayedThumbnail(for: id) === held.cgImage)
            #expect(held.width == 256 && held.height == 192)
            #expect(held.cgImage.bytesPerRow * held.height <= 256 * 4 * 192)
        }

        // Validates: ARC-023
        @Test func repeatedVisibleIDsSkipScrollDetailQuery() throws {
            let harness = try PaintInvariantHarness(itemCount: 4)
            // Four tiles in an 800×600 window are all on screen.
            let visibleIDs = harness.controller.visibleAssetIDs()
            try #require(visibleIDs == harness.ids)
            #expect(harness.controller.wouldStartVisibleDetailQuery(for: visibleIDs))
            _ = harness.controller.requestVisibleDetails(reason: "scroll")
            #expect(!harness.controller.wouldStartVisibleDetailQuery(for: visibleIDs))
        }

        // Validates: ARC-059, APP-015
        /// APP-015 and ADR 0032 rule 4: a visible-detail query that fails merges nothing,
        /// so the painted tile keeps its thumbnail, and it leaves the request outstanding,
        /// so the next scroll flush over the same tiles asks again and merges the rows.
        @Test func failedDetailQueryKeepsThePaintedTileAndAsksAgain() async throws {
            try await withEditableLibrary(fileCount: 2) { library in
                let harness = try PaintInvariantHarness(ids: library.ids)
                harness.controller.detailReader = MediaTileDetailReader(store: library.store)
                let visible = library.ids[0]
                harness.paintThumbnail(for: visible, pixelSize: CGSize(width: 64, height: 48))
                let before = try harness.requirePaintedSize(for: visible)
                let visibleIDs = harness.controller.visibleAssetIDs()
                try #require(visibleIDs == library.ids)
                let hidden = try await HiddenCatalogTable("asset_metadata", in: library.databaseURL)

                #expect(harness.controller.requestVisibleDetails(reason: "scroll") == visibleIDs.count)
                await harness.controller.detailQueryTask?.value
                #expect(try harness.requirePaintedSize(for: visible) == before)
                #expect(harness.controller.tileContents.content(for: visible)?.detail.byteSize == nil)
                #expect(harness.controller.wouldStartVisibleDetailQuery(for: visibleIDs))

                try await hidden.restore()
                _ = harness.controller.requestVisibleDetails(reason: "scroll")
                await harness.controller.detailQueryTask?.value
                #expect(harness.controller.tileContents.content(for: visible)?.detail.byteSize != nil)
                #expect(try harness.requirePaintedSize(for: visible) == before)
                #expect(!harness.controller.wouldStartVisibleDetailQuery(for: visibleIDs))
            }
        }
    }
}

@MainActor
private final class PaintInvariantHarness {
    let controller: MediaGridViewController
    let ids: [MediaAssetID]
    let window: NSWindow

    convenience init(itemCount: Int) throws {
        try self.init(ids: (0 ..< itemCount).map { index in
            MediaAssetID(
                libraryRootPath: LibraryRootPath(rawValue: "/Pictures"),
                relativePath: MediaRelativePath(rawValue: "asset-\(index).jpg")
            )
        })
    }

    init(ids: [MediaAssetID]) throws {
        controller = MediaGridViewController()
        _ = controller.view

        self.ids = ids
        controller.show(MediaGridStructure(orderedIDs: ids))

        let grid = CatalogMediaGridState(scope: .allMedia, orderedAssetIDs: ids)
        _ = controller.mutationGate.receive(grid)
        _ = controller.mutationGate.completeStructuralApply(applied: grid)

        window = orderedInTestWindow(width: 800, height: 600, contentView: controller.view)
        controller.view.layoutSubtreeIfNeeded()
        controller.collectionView.layoutSubtreeIfNeeded()
    }

    /// Closes the window deterministically: `makeKeyAndOrderFront` adds it to
    /// AppKit's window list, which retains it, so letting the harness go out of
    /// scope leaks a live key window instead of releasing it. `isolated deinit`
    /// runs the close on the main actor, where NSWindow requires it.
    isolated deinit {
        window.close()
    }

    func paintThumbnail(for id: MediaAssetID, pixelSize: CGSize) {
        let detail = MediaTileDetail(
            libraryRootPath: id.libraryRootPath,
            relativePath: id.relativePath,
            thumbnailPath: "test-\(id.relativePath.rawValue)",
            bestKind: .image,
            durationSeconds: nil,
            renderedSourceSize: Int64(pixelSize.width * pixelSize.height),
            renderedSourceMTimeSeconds: 1
        )
        let key = MediaAssetTilePresentation.imageContentKey(detail)
        controller.mergeTileDetails([id: detail], reason: "test")
        let image = makePaintImage(width: Int(pixelSize.width), height: Int(pixelSize.height))
        _ = controller.tileContents.applyDecoded(image, key: key, for: id)
        reconfigureVisible(id)
    }

    func reconfigureVisible(_ id: MediaAssetID) {
        controller.tileContents.pinVisible(Set([id]))
        _ = controller.ensureContentAndMaybeDecode(for: id)
        if let indexPath = controller.structure.indexPath(of: id),
           let item = controller.collectionView.item(at: indexPath) as? MediaGridItem
        {
            item.render(
                content: controller.tileContents.content(for: id),
                change: .unchanged
            )
        }
    }

    func requirePaintedSize(for id: MediaAssetID) throws -> CGSize {
        let indexPath = try #require(controller.structure.indexPath(of: id))
        let item = try #require(controller.collectionView.item(at: indexPath) as? MediaGridItem)
        let tileView = try #require(item.view as? MediaAssetTileView)
        return try #require(tileView.paintedImagePixelSize, "Tile has no decoded thumbnail")
    }

    /// Runs the window's pending display and commits it, which is where AppKit
    /// updates view layers after an appearance change.
    func commitDisplay() {
        window.displayIfNeeded()
        CATransaction.flush()
    }

    func requireDisplayedThumbnail(for id: MediaAssetID) throws -> CGImage {
        let indexPath = try #require(controller.structure.indexPath(of: id))
        let item = try #require(controller.collectionView.item(at: indexPath) as? MediaGridItem)
        let tileView = try #require(item.view as? MediaAssetTileView)
        return try #require(tileView.displayedThumbnail, "Tile layer shows no thumbnail")
    }
}

@MainActor
private func makePaintImage(width: Int, height: Int) -> DisplayImage {
    DisplayImage.fixture(width: width, height: height)
}
