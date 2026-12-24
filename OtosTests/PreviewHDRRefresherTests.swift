import Foundation
import GRDB
import ImageIO
@testable import OtosKit
import Testing

/// ADR 0087: a preview rendered before previews kept HDR gains its gain map from an original on
/// this Mac, once, and nothing is downloaded for it.
@Suite(.testScope)
@MainActor
struct PreviewHDRRefresherTests {
    /// Gives each row the SDR preview an Otos without HDR stored.
    private static func storeSDRPreviews(_ library: EditableLibrary, owingHDR: Bool = false) async throws {
        let state = try await catalogStoreTestState(library.store)
        let image = try #require(gradientImage(width: 48, height: 32))
        for asset in state.testAssets {
            let directory = library.thumbnailDirectory
            let id = asset.id
            let (thumbnail, preview) = try await ThumbnailStore.offThePool {
                try (
                    ThumbnailStore.stage(image, finalRelativeName: ThumbnailStore.relativeName(for: id), in: directory),
                    ThumbnailStore.stagePreview(
                        image, gain: nil, finalRelativeName: ThumbnailStore.previewRelativeName(for: id), in: directory
                    )
                )
            }
            let outcome = await library.store.applyEnrichmentBatch([EnrichmentResult(
                id: id, metadata: nil,
                rendering: EnrichedRendering(
                    thumbnailPath: thumbnail.finalRelativePath, generatedThumbnail: thumbnail,
                    previewPath: preview.finalRelativePath, generatedPreview: preview, owesHDR: owingHDR
                ),
                sourceSize: asset.byteSize, sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt), contentHash: nil
            )])
            #expect(outcome == .applied(count: 1))
        }
        let stillOwed = owingHDR ? state.testAssets.map(\.id.relativePath.rawValue).sorted() : []
        #expect(try await owed(library) == stillOwed, "a rendering answers for itself, unless its HDR was not rendered")
        guard !owingHDR else { return }
        try await database(library).write { db in
            try db.execute(sql: "UPDATE media_asset SET preview_hdr_owed = 1")
        }
    }

    private static func database(_ library: EditableLibrary) throws -> DatabaseQueue {
        try makeTestDatabaseQueue(path: library.databaseURL.path(percentEncoded: false))
    }

    private static func owed(_ library: EditableLibrary) async throws -> [String] {
        try await database(library).read { db in
            try String.fetchAll(db, sql: "SELECT relative_path FROM media_asset WHERE preview_hdr_owed = 1 ORDER BY relative_path")
        }
    }

    /// What everything read from a thumbnail knows it by.
    private static func identities(_ library: EditableLibrary) async throws -> [String] {
        try await database(library).read { db in
            try String.fetchAll(
                db, sql: "SELECT \(StoredThumbnailSQL.identity("media_asset")) FROM media_asset ORDER BY relative_path"
            )
        }
    }

    private static func gain(_ id: MediaAssetID, in library: EditableLibrary) -> GainMap? {
        DisplayImage.decodePreview(
            library.thumbnailDirectory.appending(path: ThumbnailStore.previewRelativeName(for: id)), maxPixelEdge: 2560
        )?.gain
    }

    private static func writeHDR(_ url: URL) throws {
        let made = try HDRLookTests.original(.heicMap, in: makeTestDirectory())
        try FileManager.default.copyItem(at: made, to: url)
    }

    // Validates: ENR-041
    @Test func aPreviewGainsItsHDROnceItsOriginalIsHere() async throws {
        try await withEditableLibrary(fileCount: 2, fileExtension: "heic", write: Self.writeHDR) { library in
            try await Self.storeSDRPreviews(library)
            let (local, cloud) = (library.ids[0], library.ids[1])
            let before = try await Self.identities(library)

            let first = await PreviewHDRRefresher(
                store: library.store, thumbnailDirectory: library.thumbnailDirectory,
                locality: { $0 == local ? .local : .fetchable }, pageSize: 1
            ).refresh()

            #expect(first == PreviewHDRRefreshSummary(rendered: 1, settled: 0, skipped: 1))
            #expect(Self.gain(local, in: library) != nil)
            #expect(Self.gain(cloud, in: library) == nil)
            #expect(try await Self.owed(library) == [cloud.relativePath.rawValue])
            #expect(try await Self.identities(library) == before, "nothing read from a thumbnail is made again")

            // The next launch, the original now here: only it is read.
            let second = await PreviewHDRRefresher(
                store: library.store, thumbnailDirectory: library.thumbnailDirectory, locality: { _ in .local }
            ).refresh()
            #expect(second == PreviewHDRRefreshSummary(rendered: 1, settled: 0, skipped: 0))
            #expect(Self.gain(cloud, in: library) != nil)
            #expect(try await Self.owed(library) == [])
        }
    }

    // Validates: ENR-041
    /// One photo is settled on request, as a RAW downloaded to be converted is before it leaves.
    @Test func onePhotoIsSettledWhileItsOriginalIsHere() async throws {
        try await withEditableLibrary(fileCount: 2, fileExtension: "heic", write: Self.writeHDR) { library in
            try await Self.storeSDRPreviews(library)
            let (asked, other) = (library.ids[0], library.ids[1])
            let refresher = PreviewHDRRefresher(
                store: library.store, thumbnailDirectory: library.thumbnailDirectory, locality: { _ in .local }
            )
            await refresher.refresh(asked)
            #expect(Self.gain(asked, in: library) != nil)
            #expect(Self.gain(other, in: library) == nil)
            #expect(try await Self.owed(library) == [other.relativePath.rawValue])
        }
    }

    // Validates: ENR-041
    /// A preview stored without the HDR that could not be rendered is asked for again, whether
    /// enrichment made it or a saved edit did.
    @Test func aPreviewWhoseHDRWasNotRenderedStaysOwed() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "heic", write: Self.writeHDR) { library in
            let id = library.ids[0]
            try await Self.storeSDRPreviews(library, owingHDR: true)
            let result = try await library.store.setEditRecipe(EditRecipe(exposure: 0.5), for: id)
            let image = try #require(gradientImage(width: 48, height: 32).flatMap(DisplayImage.shown))
            let made = try await RenderedEditImages.staging(image, id: id, directory: library.thumbnailDirectory)
            #expect(try await library.store.applyRenderedEditProducts(RenderedEditProducts(
                id: id, revision: #require(result.saved).revision, sourceSize: result.sourceSize,
                sourceMTimeSeconds: result.sourceMTimeSeconds, thumbnail: made.thumbnail, preview: made.preview,
                owesHDR: image.lit(by: RenderedHDR(#require(RenderedHDR.NotRendered(HDRLookTests.graphicsTimeout)))).owesHDR
            )))
            #expect(try await Self.owed(library) == [id.relativePath.rawValue])

            await PreviewHDRRefresher(
                store: library.store, thumbnailDirectory: library.thumbnailDirectory, locality: { _ in .local }
            ).refresh()
            #expect(Self.gain(id, in: library) != nil)
            #expect(try await Self.owed(library) == [])
        }
    }

    // Validates: ENR-041, ARC-075
    /// Asked for alone or in the walk, a photo's preview is drawn with the framing its files share.
    @Test func onePhotoIsReadWithItsFraming() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "heic", write: Self.writeHDR) { library in
            var turned = EditRecipe.neutral
            turned.quarterTurns = 1
            try await Self.storeSDRPreviews(library)
            _ = try await library.store.setEditRecipe(turned, for: library.ids[0])
            try await Self.database(library).write { db in
                try db.execute(sql: "UPDATE media_asset SET rendered_revision = edit_revision, preview_hdr_owed = 1")
            }
            let reads = library.store.backgroundReads
            let one = try #require(try await reads.previewHDRCandidate(for: library.ids[0]))
            #expect(one.recipe.quarterTurns == 1)
            #expect(try await reads.previewHDRCandidates(after: nil, limit: 10) == [one])
        }
    }

    // Validates: ENR-041
    /// A RAW owed its HDR is rendered again whether it gets any or not: the preview
    /// it has may show another, which must not stay.
    @Test func aRAWNearBlackLosesTheHDRItHad() async throws {
        try await withEditableLibrary(fileCount: 1, fileExtension: "dng", write: { url in
            try RAWFixtures.linearDNG(width: 300, height: 200) { _, _ in SIMD3(repeating: 0.002) }.write(to: url)
        }) { library in
            try await Self.storeSDRPreviews(library)
            let id = library.ids[0], directory = library.thumbnailDirectory
            let image = try #require(gradientImage(width: 48, height: 32))
            let lifted = try #require(GainMap(pixels: Data(repeating: 128, count: 24 * 16), width: 24, height: 16, headroom: 4.6))
            let staged = try await ThumbnailStore.offThePool {
                try ThumbnailStore.stagePreview(
                    image, gain: lifted, finalRelativeName: ThumbnailStore.previewRelativeName(for: id), in: directory
                )
            }
            let preview = directory.appending(path: ThumbnailStore.previewRelativeName(for: id))
            _ = try FileManager.default.replaceItemAt(preview, withItemAt: directory.appending(path: staged.stagedRelativePath))
            #expect(Self.gain(id, in: library) != nil)

            let summary = await PreviewHDRRefresher(
                store: library.store, thumbnailDirectory: directory, locality: { _ in .local }
            ).refresh()
            #expect(summary == PreviewHDRRefreshSummary(rendered: 1, settled: 0, skipped: 0))
            #expect(Self.gain(id, in: library) == nil)
            #expect(try await Self.owed(library) == [])
        }
    }

    // Validates: ENR-041
    /// An SDR photo is settled by its header: its preview is not written again.
    @Test func anSDRPhotoKeepsItsPreview() async throws {
        try await withEditableLibrary(fileCount: 1) { library in
            try await Self.storeSDRPreviews(library)
            let url = library.thumbnailDirectory.appending(path: ThumbnailStore.previewRelativeName(for: library.ids[0]))
            let before = try Data(contentsOf: url)
            let refresher = PreviewHDRRefresher(
                store: library.store, thumbnailDirectory: library.thumbnailDirectory, locality: { _ in .local }
            )
            #expect(await refresher.refresh() == PreviewHDRRefreshSummary(rendered: 0, settled: 1, skipped: 0))
            #expect(try Data(contentsOf: url) == before)
            #expect(try await Self.owed(library) == [])
        }
    }
}
