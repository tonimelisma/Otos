import Foundation
import GRDB
import MediaMetadata
@testable import OtosKit
import Testing

/// A video's recorded exposure (ENR-039): what its camera wrote frame by frame, stored as
/// MediaMetadata reports it and put back unchanged (ADR 0039).
@Suite(.testScope)
struct VideoExposureRecordTests {
    // Validates: ENR-039
    /// An iPhone-style clip AVFoundation wrote: scene illuminance per frame (400, 800 and 600
    /// lux), ISO 800 at 1/50 s, and an F1.80 iris. Its record holds the library's medians:
    /// 600 lux and EV100 = log2(1.8² × 50) − 3.
    @Test func aVideosRecordedExposureIsStoredAsTheLibraryReportsIt() async throws {
        let url = try makeTestDirectory().appending(path: "exposed.mov")
        try await ExposureClipFixtures.write(
            to: url, milliLux: [400_000, 800_000, 600_000], iso: "800", shutter: "1/50", fNumber: "F1.80"
        )
        let result = MediaMetadataReader.read(url: url)
        let exposure = try #require(result.video?.exposure)
        let record = try #require(MediaEnricher.map(result).videoExposure)
        #expect(record.videoExposure == exposure)
        #expect(record.samplesRead == 3)
        #expect(record.sceneIlluminanceLux == 600)
        #expect(record.isoSensitivity == 800)
        #expect(record.fNumber == 1.8)
        let ev100 = try #require(record.exposureValue100)
        #expect(abs(ev100 - (log2(1.8 * 1.8 * 50) - 3)) < 1e-9)
    }

    // Validates: ENR-039
    /// The record is part of the metadata JSON; one written before it existed reads as none.
    @Test func theRecordRoundTripsThroughTheStoredJSON() throws {
        let record = VideoExposureRecord(
            samplesRead: 64, fNumber: 1.4, shutterSeconds: 1.0 / 30, isoSensitivity: 12800,
            masterGainDecibels: 40, exposureValue100: -0.76
        )
        let metadata = AssetMetadata(family: "isoBMFF", videoExposure: record)
        let decoded = try JSONDecoder().decode(AssetMetadata.self, from: JSONEncoder().encode(metadata))
        #expect(decoded.videoExposure == record)
        let older = #"{"family":"isoBMFF","timestamps":[],"locations":[]}"#
        #expect(try CatalogStore.decodeMetadataExtraJSON(older).videoExposure == nil)
    }

    // Validates: ENR-039
    /// A camera item's parse reads none of its timed-metadata samples — each would be another
    /// ~40–90 ms ranged read over MTP — and keeps the clip-level iris.
    @Test func aCameraParseReadsNoTimedSamples() async throws {
        let url = try makeTestDirectory().appending(path: "camera.mov")
        try await ExposureClipFixtures.write(
            to: url, milliLux: [400_000, 800_000, 600_000], iso: "800", shutter: "1/50", fNumber: "F1.80"
        )
        let parsed = try CameraMetadataReader.parse(InMemoryByteSource(bytes: Data(contentsOf: url)), filenameHint: "camera.mov")
        let exposure = try #require(parsed.video?.exposure)
        #expect(exposure.samplesRead == 0)
        #expect(exposure.fNumber == 1.8)
        #expect(exposure.sceneIlluminanceLux == nil)
    }

    // Validates: ENR-039
    /// A video enriched before the library read exposure gains it when its record is refreshed
    /// from its local bytes (ADR 0039): no download, no re-enrichment.
    @Test func aRefreshedVideoGainsItsRecordedExposure() async throws {
        let clip = try makeTestDirectory().appending(path: "source.mov")
        try await ExposureClipFixtures.write(
            to: clip, milliLux: [500_000], iso: "400", shutter: "1/100", fNumber: "F2.8"
        )
        try await withEditableLibrary(fileCount: 1, fileExtension: "mov", write: { url in
            try FileManager.default.copyItem(at: clip, to: url)
        }) { library in
            let state = try await catalogStoreTestState(library.store)
            let older = MediaMetadataReader.extractionRevision(for: .isoBMFF) - 1
            let read = try state.testAssets.map { asset in
                try EnrichmentResult(
                    id: asset.id,
                    metadata: AssetMetadata(family: MediaFormat.Family.isoBMFF.rawValue, extractionRevision: older),
                    enrichedKind: .video,
                    thumbnailPath: nil,
                    sourceSize: #require(asset.byteSize),
                    sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt),
                    contentHash: .empty
                )
            }
            _ = await library.store.applyEnrichmentBatch(read)
            #expect(try await storedExposure(library.databaseURL) == nil)

            let summary = await MetadataRefresher(store: library.store, locality: { _ in .local }).refresh()

            #expect(summary.written == 1)
            let stored = try #require(try await storedExposure(library.databaseURL))
            #expect(stored.sceneIlluminanceLux == 500)
            #expect(stored.isoSensitivity == 400)
            #expect(stored.fNumber == 2.8)
        }
    }

    // Validates: ENR-039
    /// `op=metadata.videoExposure` is one line per video read: its values when it records
    /// exposure, `none` when it records none, and nothing for a still — an animated HEIF too,
    /// whose movie header gives it the library's video facts.
    @Test func theExposureLogLineIsOnePerVideoRead() async throws {
        let directory = try makeTestDirectory()
        let id = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/Lib"), relativePath: MediaRelativePath(rawValue: "a.mov")
        )
        let exposed = directory.appending(path: "exposed.mov")
        try await ExposureClipFixtures.write(
            to: exposed, milliLux: [400_000], iso: "800", shutter: "1/50", fNumber: "F1.80"
        )
        let line = MediaEnricher.videoExposureLogLine(MediaMetadataReader.read(url: exposed), id: id, path: .local)
        let read = try #require(line)
        #expect(read.phase == "read")
        #expect(read.fields["lux"] == "400")
        #expect(read.fields["samples"] == "1")
        #expect(read.fields["path"] == "local")

        let plain = fixtureDirectory.appending(path: "mov-no-embedded-capture-date.mov")
        let none = MediaEnricher.videoExposureLogLine(MediaMetadataReader.read(url: plain), id: id, path: .local)
        #expect(none?.phase == "none")

        let sequence = directory.appending(path: "sequence.heics")
        try ExposureClipFixtures.writeImageSequence(to: sequence)
        let still = MediaMetadataReader.read(url: sequence)
        #expect(still.video != nil, "the library gives an image sequence video facts")
        #expect(MediaEnricher.videoExposureLogLine(still, id: id, path: .local) == nil)
    }

    private var fixtureDirectory: URL {
        SourceTree.mediaFixtures
    }

    private func storedExposure(_ databaseURL: URL) async throws -> VideoExposureRecord? {
        let json = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
            try String.fetchOne(db, sql: "SELECT metadata_extra_json FROM asset_metadata")
        }
        return try json.flatMap { try CatalogStore.decodeMetadataExtraJSON($0).videoExposure }
    }
}

/// A `MediaByteSource` over bytes in memory, answering every in-range read exactly.
private final nonisolated class InMemoryByteSource: MediaByteSource {
    let bytes: Data
    var size: UInt64 {
        UInt64(bytes.count)
    }

    init(bytes: Data) {
        self.bytes = bytes
    }

    func data(offset: UInt64, length: Int) throws -> Data? {
        guard length >= 0, offset <= UInt64(bytes.count), length <= bytes.count - Int(offset) else {
            return nil
        }
        return bytes.subdata(in: Int(offset) ..< (Int(offset) + length))
    }

    func close() {}
}
