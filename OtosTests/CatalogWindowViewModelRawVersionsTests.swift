import Foundation
@testable import OtosKit
import Testing

/// Photo ▸ Manage RAW Versions… (ADR 0089): what its sheet says it will do, and that what it
/// did is one undo of the window's. Each test's Trash is a folder it owns (ADR 0020).
@MainActor
@Suite(.testScope)
struct CatalogWindowViewModelRawVersionsTests {
    private static let root = LibraryRootPath(rawValue: "/lib")

    private static func id(_ path: String) -> MediaAssetID {
        MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: path))
    }

    /// Two shots: one the camera also wrote a JPEG of, whose RAW holds an edit, and a RAW alone.
    private static func sheet(download: Int64 = 0) -> RawVersionSheet {
        RawVersionSheet(
            shots: [
                ManagedRawShot(shot: RawShot(raw: id("1.ARW"), camera: [id("1.JPG")]), hasEdit: true, byteSize: 10),
                ManagedRawShot(shot: RawShot(raw: id("2.ARW")), hasEdit: false, byteSize: 10),
            ],
            download: PartialByteCount(knownBytes: download, unknownCount: 0),
            choice: RawVersionChoice(converts: .heif, keeps: .all)
        )
    }

    // Validates: APP-117
    @Test func theSheetSaysWhatItWillDoBeforeItDoesIt() {
        var sheet = Self.sheet()
        #expect(sheet.title == "Manage RAW Versions of 2 Photos")
        #expect(sheet.summary.sentence == "Convert 2 photos.")
        #expect(sheet.actionTitle == "Convert")

        sheet.choice.keeps = .processed
        #expect(sheet.summary.sentence == "Convert 2 photos. Move 2 RAWs and 1 camera file to the Trash.")
        #expect(sheet.notes(look: .vivid) == ["Unedited photos are converted with Vivid Auto."], "the conversion shows the edit")
        #expect(sheet.notes(look: nil) == ["Unedited photos are converted without Auto."])

        sheet.choice.converts = nil
        #expect(sheet.summary.sentence == "Move 1 RAW to the Trash.")
        #expect(sheet.actionTitle == "Move to Trash")
        #expect(sheet.changed.map(\.raw) == [Self.id("1.ARW")])
        #expect(sheet.notes(look: .vivid) == ["The edits of 1 photo are on its RAW and go to the Trash with it."])

        sheet.choice.keeps = .all
        #expect(sheet.summary.sentence == "Nothing to change.")
        #expect(sheet.changed.isEmpty)
    }

    // Validates: APP-118
    @Test func theSheetSaysWhenRawsAreDownloadedFirst() {
        #expect(Self.sheet(download: 2_300_000_000).notes(look: .normal) == [
            "Unedited photos are converted with Normal Auto.", "2.3 GB of RAWs is downloaded, a few at a time.",
        ])
        #expect(Self.sheet(download: 50_000_000).notes(look: .normal).count == 1)
        var sheet = Self.sheet(download: 2_300_000_000)
        sheet.choice.converts = nil
        #expect(sheet.notes(look: .normal).isEmpty, "nothing is asked for, so nothing is downloaded")
    }

    // Validates: APP-118
    /// A photo still waiting to be converted is one the sheet changes even with a choice that
    /// changes nothing else: it ends the wait and keeps the photo as it is.
    @Test func theSheetKeepsAWaitingPhotoAsItIs() {
        var sheet = RawVersionSheet(
            shots: [
                ManagedRawShot(shot: RawShot(raw: Self.id("1.ARW"), camera: [Self.id("1.JPG")]), hasEdit: false, byteSize: 10, isWaiting: true),
                ManagedRawShot(shot: RawShot(raw: Self.id("2.ARW")), hasEdit: false, byteSize: 10),
            ],
            download: nil,
            choice: RawVersionChoice(converts: nil, keeps: .all)
        )
        let changed = sheet.changed.map(\.raw)
        #expect(changed == [Self.id("1.ARW")])
        #expect(sheet.actionTitle == "Keep As Is")
        #expect(sheet.notes(look: .normal) == ["1 photo waiting to be converted is kept as it is."])
        sheet.choice.converts = .heif
        #expect(sheet.actionTitle == "Convert")
        #expect(sheet.notes(look: .normal) == ["Unedited photos are converted with Normal Auto."])
    }

    // Validates: APP-120
    /// The status bar while RAWs convert offers Pause; once every one left is paused it says
    /// how many wait, and offers Resume.
    @Test func theConvertingBarPausesAndResumes() {
        let running = RawConversionBar(RawVersionCoordinator.Progress(finished: 2, total: 280, paused: 0))
        #expect(running.title == "Converting 280 RAW photos")
        #expect(running.detail == nil)
        #expect(running.action == .pause)
        #expect(running.action.title == "Pause")

        let one = RawConversionBar(RawVersionCoordinator.Progress(finished: 0, total: 1, paused: 0))
        #expect(one.title == "Converting 1 RAW photo")

        let paused = RawConversionBar(RawVersionCoordinator.Progress(finished: 2, total: 2, paused: 278))
        #expect(paused.title == "Converting paused")
        #expect(paused.detail == "278 RAW photos waiting")
        #expect(paused.action == .resume)
        #expect(paused.action.title == "Resume")
        #expect(paused.completed == 2 && paused.total == 280)

        let full = RawConversionBar(RawVersionCoordinator.Progress(finished: 2, total: 2, paused: 278, pausedForSpace: true))
        #expect(full.detail == "Not enough free space. 278 RAW photos waiting")
        #expect(full.action == .resume)

        let mixed = RawConversionBar(RawVersionCoordinator.Progress(finished: 1, total: 3, paused: 5))
        #expect(mixed.action == .pause, "photos still converting come first")
        #expect(mixed.detail == "5 more paused")
    }

    // Validates: APP-118
    /// The command reaches the shots behind the photos chosen, moves what is not kept to the
    /// Trash it was given, and one undo brings it back.
    @Test func whatTheCommandMovedIsOneUndo() async throws {
        let folder = try makeTestDirectory(), trash = try makeTestDirectory()
        for name in ["DSC1.ARW", "DSC1.JPG", "DSC2.ARW", "P.JPG"] {
            try writeCatalogStoreFile(folder.appending(path: name), contents: name)
        }
        let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(5))
        try await store.addLibrary(url: folder)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 4 }
        let root = try CatalogPath.normalizedExistingDirectoryPath(for: folder)
        let ids = ["DSC1.JPG", "DSC1.ARW", "DSC2.ARW", "P.JPG"].map {
            MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: $0))
        }
        let model = CatalogWindowViewModel(
            catalogStore: store, startsStallMonitor: false, startsEnrichment: false, startsSourceMonitoring: false,
            preferencesDomain: .suite(UUID().uuidString), volumeCapacity: ampleVolumeCapacity, trashFiles: .folder(trash)
        )
        model.applyState(CatalogWindowState(
            title: "Library",
            libraries: [CatalogLibraryState(root: LibraryRoot(path: root), availability: .available, activity: .idle)],
            removableSources: [],
            mediaGrid: CatalogMediaGridState(scope: .library(root), orderedAssetIDs: ids),
            filterOptions: .empty, resolvedSidebarSelection: .library(root), mediaEmptyState: .noMedia, deviceConnectionBanner: nil
        ))
        model.startMediaTrash()
        model.startRawVersions()

        model.selectAssets([ids[3]])
        #expect(!model.canManageRawVersions, "a photo without a RAW")
        model.selectAll()
        #expect(model.canManageRawVersions)
        model.beginManagingRawVersions()
        try await waitUntil { model.rawVersionSheet != nil }
        var sheet = try #require(model.rawVersionSheet)
        #expect(sheet.shots.map(\.shot.raw.relativePath.rawValue) == ["DSC1.ARW", "DSC2.ARW"])
        sheet.choice.converts = nil
        sheet.choice.keeps = .processed
        model.setRawVersionSheet(sheet)
        model.confirmRawVersions()

        let raw = ids[1].fileURL.path
        try await waitUntil { !FileManager.default.fileExists(atPath: raw) }
        try await waitUntil { model.undoMenuState.canUndo }
        let trashed = try FileManager.default.contentsOfDirectory(atPath: trash.path)
        #expect(trashed.count == 1 && trashed[0].hasSuffix("DSC1.ARW"))
        #expect(FileManager.default.fileExists(atPath: ids[2].fileURL.path), "a RAW that is the only version stays")
        model.undoLastChange()
        try await waitUntil { FileManager.default.fileExists(atPath: raw) }
        #expect(model.rawVersionReport == nil)
        await model.rawVersionCoordinator.shutdown()
        await store.shutdown()
    }

    // Validates: APP-118
    /// Show Photos selects the tiles on screen: a RAW behind its JPEG by the JPEG, and nothing
    /// for a photo another scope shows.
    @Test func showPhotosSelectsTheTilesTheScopeShows() {
        let model = CatalogWindowViewModel(
            catalogStore: makeTestStore(location: .inMemory), startsStallMonitor: false, startsEnrichment: false,
            startsSourceMonitoring: false, preferencesDomain: .suite(UUID().uuidString),
            volumeCapacity: ampleVolumeCapacity, trashFiles: .refusing
        )
        let raw = Self.id("1.ARW"), jpeg = Self.id("1.JPG"), alone = Self.id("2.ARW")
        model.applyState(CatalogWindowState(
            title: "Library",
            libraries: [CatalogLibraryState(root: LibraryRoot(path: Self.root), availability: .available, activity: .idle)],
            removableSources: [],
            mediaGrid: CatalogMediaGridState(
                descriptor: CatalogQueryDescriptor(scope: .library(Self.root)), orderedAssetIDs: [jpeg, alone],
                stacks: CatalogGridStacks(tiles: [:], shownForHiddenMember: [raw: jpeg])
            ),
            filterOptions: .empty, resolvedSidebarSelection: .library(Self.root), mediaEmptyState: .noMedia,
            deviceConnectionBanner: nil
        ))
        model.rawVersionReport = RawVersionReport(failures: [raw: .undecodable, Self.id("other/9.ARW"): .undecodable])
        model.showRawVersionFailures()
        #expect(model.gridSelection.selection == [jpeg])
        #expect(model.rawVersionReport == nil)
        model.rawVersionReport = RawVersionReport(failures: [Self.id("other/9.ARW"): .undecodable])
        #expect(model.shownRawVersionFailures.isEmpty, "the alert offers OK alone")
    }
}
