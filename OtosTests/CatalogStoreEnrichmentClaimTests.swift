import Foundation
import GRDB
@testable import OtosKit
import Testing

@Suite(.testScope)
struct CatalogStoreEnrichmentClaimTests {
    // Validates: ENR-009
    @Test func startupClearsAbandonedEnrichmentClaims() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = temp.appending(path: "db/catalog.sqlite")
        let rel = MediaRelativePath(rawValue: "a.jpg")

        let store = makeTestStore(
            location: .databaseFile(databaseURL),
            scanner: claimTestSingleFileScanner(rel)
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }

        let firstClaim = try await store.enrichmentCandidates(limit: 1, room: .unlimited, videoFaces: .admitted)
        #expect(firstClaim.map(\.asset.relativePath) == [rel])
        let blockedByLease = try await store.enrichmentCandidates(limit: 1, room: .unlimited, videoFaces: .admitted)
        #expect(blockedByLease.isEmpty)
        #expect(try await enrichmentClaimedRowCount(databaseURL: databaseURL) == 1)

        let reloaded = makeTestStore(location: .databaseFile(databaseURL))
        try await reloaded.start(scansSavedLibraries: false)

        #expect(try await enrichmentClaimedRowCount(databaseURL: databaseURL) == 0)
    }

    // Validates: ENR-001, ENR-018
    @Test func priorityClaimingSkipsRowsAlreadyClaimed() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = makeTestStore(
            location: .inMemory,
            scanner: claimTestMultiFileScanner([
                EnrichmentClaimScanFixture(name: "claimed.jpg", modifiedAt: 1000),
                EnrichmentClaimScanFixture(name: "visible-second.jpg", modifiedAt: 3000),
                EnrichmentClaimScanFixture(name: "visible-third.jpg", modifiedAt: 2000),
                EnrichmentClaimScanFixture(name: "fallback-newest.jpg", modifiedAt: 4000),
            ])
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 4 }
        let idsByName = Dictionary(uniqueKeysWithValues: scanned.testAssets.map { ($0.relativePath.rawValue, $0.id) })
        let claimedID = try #require(idsByName["claimed.jpg"])
        let visibleSecondID = try #require(idsByName["visible-second.jpg"])
        let visibleThirdID = try #require(idsByName["visible-third.jpg"])

        let firstClaim = try await store.priorityEnrichmentCandidates([claimedID], videoFaces: .admitted).claimed
        #expect(firstClaim.map(\.asset.relativePath.rawValue) == ["claimed.jpg"])

        let visibleClaims = try await store.priorityEnrichmentCandidates(
            [claimedID, visibleSecondID, visibleThirdID],
            videoFaces: .admitted
        ).claimed

        #expect(visibleClaims.map(\.asset.relativePath.rawValue) == ["visible-second.jpg", "visible-third.jpg"])
    }

    // Validates: ENR-001
    @Test func fallbackEnrichmentClaimsUseNewestBestDateOrder() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pics", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = makeTestStore(
            location: .inMemory,
            scanner: claimTestMultiFileScanner([
                EnrichmentClaimScanFixture(name: "old.jpg", modifiedAt: 1000),
                EnrichmentClaimScanFixture(name: "newest.jpg", modifiedAt: 3000),
                EnrichmentClaimScanFixture(name: "middle.jpg", modifiedAt: 2000),
            ])
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 3 }

        let claims = try await store.enrichmentCandidates(limit: 3, room: .unlimited, videoFaces: .admitted)

        #expect(claims.map(\.asset.relativePath.rawValue) == ["newest.jpg", "middle.jpg", "old.jpg"])
    }

    // Validates: ENR-001, ENR-011
    @Test func fallbackEnrichmentClaimsRemovableSourcesBeforeFixedLibraries() async throws {
        let temp = try makeTestDirectory()
        let fixedRoot = temp.appending(path: "Pictures", directoryHint: .isDirectory)
        let removableRoot = temp.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fixedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: removableRoot, withIntermediateDirectories: true)
        let removableRawPath = try CatalogPath.normalizedDirectoryPath(for: removableRoot).rawValue
        let scanner = CatalogScanner { rootPath, _, batchHandler in
            let fixture = rootPath.rawValue == removableRawPath
                ? EnrichmentClaimScanFixture(name: "card-old.jpg", modifiedAt: 1000)
                : EnrichmentClaimScanFixture(name: "fixed-new.jpg", modifiedAt: 3000)
            let file = ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: fixture.name),
                name: fixture.name,
                contentTypeIdentifier: "public.jpeg",
                byteSize: 100,
                createdAt: Date(timeIntervalSince1970: fixture.modifiedAt),
                contentModifiedAt: Date(timeIntervalSince1970: fixture.modifiedAt)
            )
            try await batchHandler([file])
            return .mediaOnly([file.relativePath])
        }
        let store = makeTestStore(
            location: .inMemory,
            scanner: scanner,
            scanCadence: .milliseconds(10)
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: fixedRoot)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }
        try await store.attachRemovableVolume(
            mountURL: removableRoot,
            identity: .volume(uuid: "claim-card"),
            displayName: "Card",
            isEjectable: false,
            capabilities: .unknown
        )
        _ = try await waitForCatalogStoreState(store) { snapshot in
            !snapshot.isScanning
                && snapshot.removableSources.first?.path.rawValue == removableRawPath
                && snapshot.removableSources.first?.availability == .available
        }

        let claims = try await store.enrichmentCandidates(limit: 2, room: .unlimited, videoFaces: .admitted)

        #expect(claims.map(\.asset.relativePath.rawValue) == ["card-old.jpg", "fixed-new.jpg"])
    }

    /// Two libraries of three rows each, the older's captured before the newer's.
    private func twoLibraries() async throws -> (store: CatalogStore, older: LibraryRootPath, newer: LibraryRootPath) {
        let temp = try makeTestDirectory()
        let older = temp.appending(path: "Older", directoryHint: .isDirectory)
        let newer = temp.appending(path: "Newer", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newer, withIntermediateDirectories: true)
        let olderRawPath = try CatalogPath.normalizedDirectoryPath(for: older).rawValue
        let scanner = CatalogScanner { rootPath, _, batchHandler in
            let isOlder = rootPath.rawValue == olderRawPath
            let files = (0 ..< 3).map { index in
                let modifiedAt: TimeInterval = (isOlder ? 1000 : 5000) + TimeInterval(index)
                let name = "\(isOlder ? "older" : "newer")-\(index).jpg"
                return ScannedMediaFile(
                    relativePath: MediaRelativePath(rawValue: name),
                    name: name,
                    contentTypeIdentifier: "public.jpeg",
                    byteSize: 100,
                    createdAt: Date(timeIntervalSince1970: modifiedAt),
                    contentModifiedAt: Date(timeIntervalSince1970: modifiedAt)
                )
            }
            try await batchHandler(files)
            return .mediaOnly(Set(files.map(\.relativePath)))
        }
        let store = makeTestStore(location: .inMemory, scanner: scanner, scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: older)
        try await store.addLibrary(url: newer)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 6 }

        return try (
            store,
            CatalogPath.normalizedDirectoryPath(for: older),
            CatalogPath.normalizedDirectoryPath(for: newer)
        )
    }

    // Validates: ENR-001
    /// Fixed sources share a claim window: with two libraries owing work, a window of two
    /// takes one row from each, whatever their dates, so a source whose rows wait on
    /// downloads never holds back another. Room a source does not fill goes to the others.
    @Test func fixedSourcesShareTheClaimWindow() async throws {
        let (store, _, _) = try await twoLibraries()
        let window = try await store.enrichmentCandidates(limit: 2, room: .unlimited, videoFaces: .admitted)
        #expect(Set(window.map { $0.asset.relativePath.rawValue.prefix(5) }) == ["older", "newer"])

        // The newer library has two rows left and the older two: a window of five takes all.
        let rest = try await store.enrichmentCandidates(limit: 5, room: .unlimited, videoFaces: .admitted)
        #expect(rest.count == 4)
    }

    // Validates: ENR-009
    /// ENR-009: each root is claimed only into its own room. A root whose window is full is
    /// claimed nothing, and the claim's room goes to the roots that have some, up to theirs.
    @Test func aRootWithAFullWindowIsNotClaimed() async throws {
        let (store, older, newer) = try await twoLibraries()
        let room = EnrichmentClaimRoom(perRoot: 2, claimed: [newer: 2])

        let claims = try await store.enrichmentCandidates(limit: 4, room: room, videoFaces: .admitted)

        #expect(claims.map(\.asset.id.libraryRootPath) == [older, older])
    }

    // Validates: ENR-009
    /// ENR-009: RAWs to develop fill a window of their own, so a library whose RAWs wait is
    /// still claimed for its other photos, and for no RAW more than that window holds.
    @Test(arguments: [(claimedRAWs: 0, offered: ["a0.dng", "a1.dng", "z.jpg"]), (claimedRAWs: 2, offered: ["z.jpg"])])
    func rawsToDevelopFillOnlyTheirOwnWindow(claimedRAWs: Int, offered: [String]) async throws {
        let folder = try makeTestDirectory().appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let raws = (0 ..< 4).map { ("a\($0).dng", Int64(100), "com.adobe.raw-image") }
        let store = makeTestStore(location: .inMemory, scanner: fixedScanner(raws + [("z.jpg", 100, "public.jpeg")]))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: folder)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 5 }
        let root = try CatalogPath.normalizedDirectoryPath(for: folder)

        // Three of the limit's eight rows at most: the window's two RAWs, and the photo.
        let room = EnrichmentClaimRoom(perRoot: 3, claimed: [:], claimedRAWs: [root: claimedRAWs + 1])
        let claims = try await store.enrichmentCandidates(limit: 8, room: room, videoFaces: .admitted)

        #expect(claims.map(\.asset.id.relativePath.rawValue) == offered)
    }
}

private struct EnrichmentClaimScanFixture {
    let name: String
    let modifiedAt: TimeInterval
}

private func enrichmentClaimedRowCount(databaseURL: URL) async throws -> Int {
    try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
        try Int.fetchOne(
            db,
            sql: """
            SELECT COUNT(*)
            FROM media_asset
            WHERE enrichment_claimed IS NOT NULL
            """
        ) ?? 0
    }
}

private func claimTestSingleFileScanner(_ rel: MediaRelativePath) -> CatalogScanner {
    CatalogScanner { _, _, batchHandler in
        try await batchHandler([
            ScannedMediaFile(
                relativePath: rel,
                name: "a.jpg",
                contentTypeIdentifier: "public.jpeg",
                byteSize: 100,
                createdAt: Date(timeIntervalSince1970: 500),
                contentModifiedAt: Date(timeIntervalSince1970: 1000)
            ),
        ])
        return .mediaOnly([rel])
    }
}

private func claimTestMultiFileScanner(_ fixtures: [EnrichmentClaimScanFixture]) -> CatalogScanner {
    CatalogScanner { _, _, batchHandler in
        let files = fixtures.map { fixture in
            ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: fixture.name),
                name: fixture.name,
                contentTypeIdentifier: "public.jpeg",
                byteSize: 100,
                createdAt: Date(timeIntervalSince1970: fixture.modifiedAt),
                contentModifiedAt: Date(timeIntervalSince1970: fixture.modifiedAt)
            )
        }
        try await batchHandler(files)
        return .mediaOnly(Set(files.map(\.relativePath)))
    }
}
