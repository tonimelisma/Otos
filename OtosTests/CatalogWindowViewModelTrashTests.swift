import Foundation
@testable import OtosKit
import Synchronization
import Testing

/// Move to Trash acts without asking (Plan 0104 D1) and is undoable from Edit ▸ Undo
/// (APP-039): undo puts the files back from the Trash, redo moves them again. Each test's
/// Trash is a folder it owns, so a run never touches the user's Trash (ADR 0020).
@MainActor
@Suite(.testScope)
struct CatalogWindowViewModelTrashTests {
    // Validates: APP-027, APP-039
    /// Move to Trash acts without asking and moves the files into the Trash it was given and
    /// nowhere else, registering Undo Move to Trash; undo puts every item back and redo moves
    /// them again.
    @Test func moveToTrashActsWithoutAskingAndUndoAndRedoMoveTheFiles() async throws {
        try await withCatalogedLibrary(fileCount: 2, fileNamePrefix: "trash") { fixture in
            let trash = try makeTestDirectory()
            let model = makeTrashModel(store: fixture.store, trash: trash)
            model.applyState(trashWindowState(ids: fixture.ids, root: fixture.rootPath))
            model.selectAll()

            model.moveTargetedMediaToTrash()

            let paths = fixture.ids.map { fixture.path($0) }
            try await waitUntil { paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) } }
            // The files are in the Trash the model was given, and nowhere else.
            #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).count == 2)
            // Moved: no longer waiting for the queue. Its rows are kept, hidden, while the files
            // are in the Trash (ADR 0022).
            try await waitUntil { try await fixture.store.windowReads.pendingTrashItems().isEmpty }
            // Undo is registered once the items are hidden, which is not ordered against the
            // queue moving the files, and undo with nothing registered does nothing; wait for
            // the registration itself.
            try await waitUntil { model.undoMenuState.canUndo }
            #expect(model.undoMenuState.undoTitle == "Undo Move to Trash")

            model.undoLastChange()
            try await waitUntil { paths.allSatisfy { FileManager.default.fileExists(atPath: $0) } }
            try await waitUntil {
                try await Set(catalogStoreTestState(fixture.store).testAssets.map(\.id)) == Set(fixture.ids)
            }
            #expect(model.undoMenuState.redoTitle == "Redo Move to Trash")
            #expect(model.trashAlertMessage == nil)

            model.redoLastChange()
            try await waitUntil { paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) } }
            #expect(model.undoMenuState.undoTitle == "Undo Move to Trash")
        }
    }

    // MARK: - The large-download question, read when the targets change (APP-045)

    // Validates: APP-045
    @Test func aCommandWhoseTargetsWereReadHidesInTheStepThatAppliesIt() async throws {
        try await withCatalogedLibrary(fileCount: 2, fileNamePrefix: "trash") { fixture in
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory())
            model.applyState(trashWindowState(ids: fixture.ids, root: fixture.rootPath))
            model.selectAssets([fixture.ids[0]])
            try await waitUntil { model.trashQuestionReading?.files == [fixture.ids[0]] }

            model.moveTargetedMediaToTrash()

            // No suspension since the command: it read nothing and waited for nothing.
            #expect(model.trashSizingTask == nil)
            #expect(model.largeTrashDownloadPrompt == nil)
            #expect(model.gridSelection.selection == [fixture.ids[1]])
            #expect(model.undoMenuState.canUndo)
        }
    }

    // Validates: APP-045
    @Test func aCommandBeforeItsTargetsAreReadWaitsForItsOwnReadBeforeHidingAnything() async throws {
        try await withCatalogedLibrary(fileCount: 3, fileNamePrefix: "trash") { fixture in
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory())
            model.applyState(trashWindowState(ids: fixture.ids, root: fixture.rootPath))
            model.selectAssets([fixture.ids[0]])
            try await waitUntil { model.trashQuestionReading?.files == [fixture.ids[0]] }

            // The targets change and the command follows in the same main-actor step, before
            // the lane's pass for the new targets can run: the reading is of other files.
            model.selectAssets([fixture.ids[1]])
            model.moveTargetedMediaToTrash()

            #expect(model.trashQuestionReading?.files == [fixture.ids[0]])
            #expect(model.trashSizingTask != nil)
            #expect(model.gridSelection.selection == [fixture.ids[1]])
            #expect(!model.undoMenuState.canUndo)
            try await waitUntil { model.gridSelection.selection == [fixture.ids[2]] }
            #expect(model.largeTrashDownloadPrompt == nil)
        }
    }

    // Validates: APP-045
    @Test func cloudOnlyTargetsOverTheThresholdAreAskedAboutBeforeAnythingIsHidden() async throws {
        try await withSizedLibrary { fixture in
            let files = CloudOnlyFiles(["big.jpg"])
            let model = makeTrashModel(store: fixture.store, trash: nil, fileStatus: files.status)
            model.applyState(trashWindowState(ids: fixture.ids, root: fixture.rootPath))
            model.selectAssets([fixture.ids[0]])
            try await waitUntil { model.trashQuestionReading?.files == [fixture.ids[0]] }

            model.moveTargetedMediaToTrash()

            #expect(model.trashSizingTask == nil)
            #expect(model.largeTrashDownloadPrompt?.ids == [fixture.ids[0]])
            #expect(model.largeTrashDownloadPrompt?.bytes == PartialByteCount(knownBytes: 150_000_000, unknownCount: 0))
            #expect(model.gridSelection.selection == [fixture.ids[0]])
            #expect(!model.undoMenuState.canUndo)
        }
    }

    // Validates: APP-045
    /// The chosen trade-off (`docs/research/2026-11-15-trash-question-at-selection.md`): the
    /// question is answered from the targets' files as read when the targets last changed. A
    /// file macOS evicted since is moved without the question (the queue downloads it under the
    /// free-space floor, and a failed download stops and asks); a file downloaded since is still
    /// asked about, and the answer moves it.
    @Test(arguments: [true, false])
    func theQuestionIsAnsweredFromTheFilesAsReadWhenTheTargetsChanged(evictedSince: Bool) async throws {
        try await withSizedLibrary { fixture in
            let files = CloudOnlyFiles(evictedSince ? [] : ["big.jpg"])
            let model = makeTrashModel(store: fixture.store, trash: nil, fileStatus: files.status)
            model.applyState(trashWindowState(ids: fixture.ids, root: fixture.rootPath))
            model.selectAssets([fixture.ids[0]])
            try await waitUntil { model.trashQuestionReading?.files == [fixture.ids[0]] }

            if evictedSince {
                #expect(model.trashQuestionReading?.bytes == .zero)
                files.evict("big.jpg")
                model.moveTargetedMediaToTrash()
                #expect(model.largeTrashDownloadPrompt == nil)
            } else {
                files.download("big.jpg")
                model.moveTargetedMediaToTrash()
                #expect(model.largeTrashDownloadPrompt?.ids == [fixture.ids[0]])
                model.confirmLargeTrashDownload()
            }
            #expect(model.gridSelection.selection == [fixture.ids[1]])
            #expect(model.undoMenuState.canUndo)
        }
    }

    // Validates: APP-027
    /// Move to Trash leaves the window on the trashed items' survivor: the loupe moves to the
    /// next item, or to the previous one (selecting it) when the last was trashed; the grid
    /// selects the item before trailing trashed items.
    @Test(arguments: [
        TrashSurvivorCase(loupeFocus: 2, trashed: [2], survivor: 1, checksSelection: true),
        TrashSurvivorCase(loupeFocus: 1, trashed: [1], survivor: 2, checksSelection: false),
        TrashSurvivorCase(loupeFocus: nil, trashed: [1, 2], survivor: 0, checksSelection: true),
    ])
    func trashingMovesToTheSurvivor(_ act: TrashSurvivorCase) async throws {
        try await withCatalogedLibrary(fileCount: 3, fileNamePrefix: "trash") { fixture in
            let ids = fixture.ids
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory())
            model.applyState(trashWindowState(ids: ids, root: fixture.rootPath))
            let trashed = act.trashed.map { ids[$0] }
            if let focus = act.loupeFocus {
                model.openLoupe(id: ids[focus])
            } else {
                model.selectAssets(trashed)
            }

            model.moveTargetedMediaToTrash()

            if let focus = act.loupeFocus {
                try await waitUntil { model.focusedAssetID != ids[focus] }
                #expect(model.focusedAssetID == ids[act.survivor])
            } else {
                try await waitUntil { model.gridSelection.selection != Set(trashed) }
            }
            if act.checksSelection {
                #expect(model.gridSelection.selection == [ids[act.survivor]])
            }
        }
    }
}

/// Move to Trash shows its result before the Store's mark returns (DES-119, APP-085): each
/// test holds the mark at its suspension (`trashMarkHook`) and delivers the competing event
/// there — the mark landing, failing, an undo, a second Move to Trash, a scope change.
@MainActor
@Suite(.testScope)
struct CatalogWindowViewModelTrashInterleavingTests {
    // Validates: APP-085
    @Test func theItemsLeaveThePublishedGridBeforeTheMarkReturns() async throws {
        try await withCatalogedLibrary(fileCount: 3, fileNamePrefix: "trash") { fixture in
            let gate = ArrivalGate()
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory()) { await gate.arrive() }
            let order = try await startShowing(model, fixture)
            model.selectAssets([order[1]])
            // Without the large-download question there is no read before the hide: the act is
            // applied in this step.
            model.setAsksBeforeLargeTrashDownload(false)

            model.moveTargetedMediaToTrash()
            // In the step of the intent: the selection has moved on and ⌘Z is there.
            #expect(model.gridSelection.selection == [order[2]])
            #expect(model.undoMenuState.undoTitle == "Undo Move to Trash")

            await gate.waitForArrivals(1)
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == [order[0], order[2]] }
            #expect(try await fixture.store.windowReads.pendingTrashItems().isEmpty, "the mark is still held")

            await gate.open()
            let path = fixture.path(order[1])
            try await waitUntil { !FileManager.default.fileExists(atPath: path) }
            try await waitForProjectionQuiescence(model.catalogProjection)
            #expect(model.state.mediaGrid.orderedAssetIDs == [order[0], order[2]])
        }
    }

    // Validates: APP-085
    @Test func aFailedMarkBringsTheItemsBackAndSaysSo() async throws {
        try await withCatalogedLibrary(fileCount: 2, fileNamePrefix: "trash") { fixture in
            let gate = ArrivalGate()
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory()) {
                await gate.arrive()
                throw InjectedMarkFailure()
            }
            let order = try await startShowing(model, fixture)
            model.selectAssets([order[0]])

            model.moveTargetedMediaToTrash()
            await gate.waitForArrivals(1)
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == [order[1]] }

            await gate.open()
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == order }
            try await waitUntil { model.trashAlertMessage != nil }
            #expect(model.trashAlertMessage == TrashAlertCopy.moveFailedOne)
            #expect(model.gridSelection.selection == [order[0]])
            #expect(!model.undoMenuState.canUndo, "no undo for a move that did not happen")
            #expect(FileManager.default.fileExists(atPath: fixture.path(order[0])))
        }
    }

    // Validates: APP-085
    @Test func anUndoBeforeTheMarkLandsPutsBackExactlyWhatItHid() async throws {
        try await withCatalogedLibrary(fileCount: 2, fileNamePrefix: "trash") { fixture in
            let gate = ArrivalGate()
            let undoGate = ArrivalGate()
            let model = try makeTrashModel(
                store: fixture.store,
                trash: makeTestDirectory(),
                markHook: { await gate.arrive() },
                undoHook: { await undoGate.arrive() }
            )
            let order = try await startShowing(model, fixture)
            model.selectAssets([order[0]])

            model.moveTargetedMediaToTrash()
            await gate.waitForArrivals(1)
            model.undoLastChange()
            #expect(model.undoMenuState.redoTitle == "Redo Move to Trash")
            // The window shows the undo's result at once (DES-119), before the queue's work.
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == order }

            // The mark lands, and the queue may move the file to the Trash before the undo
            // reaches it: the undo then moves it back. Its hook runs once the mark has landed.
            await gate.open()
            await undoGate.waitForArrivals(1)
            await undoGate.open()
            let path = fixture.path(order[0])
            // Undone either way, the item is pending no more and its file is at its path.
            try await waitUntil {
                try await fixture.store.windowReads.pendingTrashItems().isEmpty
                    && FileManager.default.fileExists(atPath: path)
            }
            try await waitForProjectionQuiescence(model.catalogProjection)
            #expect(model.state.mediaGrid.orderedAssetIDs == order)
            #expect(FileManager.default.fileExists(atPath: fixture.path(order[0])))
            #expect(model.trashAlertMessage == nil)
        }
    }

    // Validates: APP-085
    @Test func aSecondMoveBeforeTheFirstLandsHidesBothAndUndoesEachAlone() async throws {
        try await withCatalogedLibrary(fileCount: 3, fileNamePrefix: "trash") { fixture in
            let gate = ArrivalGate()
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory()) { await gate.arrive() }
            let order = try await startShowing(model, fixture)
            model.selectAssets([order[0]])
            model.setAsksBeforeLargeTrashDownload(false)

            model.moveTargetedMediaToTrash()
            #expect(model.gridSelection.selection == [order[1]])
            await gate.waitForArrivals(1)
            // The second command acts on the survivor the first moved to, at once.
            #expect(model.canMoveTargetedMediaToTrash)
            model.moveTargetedMediaToTrash()
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == [order[2]] }

            await gate.open()
            try await waitUntil {
                !FileManager.default.fileExists(atPath: fixture.path(order[0]))
                    && !FileManager.default.fileExists(atPath: fixture.path(order[1]))
            }
            // Undo takes back the last command alone.
            model.undoLastChange()
            try await waitUntil { FileManager.default.fileExists(atPath: fixture.path(order[1])) }
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == [order[1], order[2]] }
            #expect(!FileManager.default.fileExists(atPath: fixture.path(order[0])))
        }
    }

    // Validates: APP-085
    /// A second Move to Trash right after the first, as a held mark lets it come, can be issued
    /// in the same millisecond. It once took the first command's identity, so Projection held
    /// one command's items under both and the second item stayed on the grid.
    @Test func twoCommandsIssuedInOneMillisecondHaveTwoIdentities() {
        let first = MediaTrashBatchID()
        let second = MediaTrashBatchID()
        #expect(first < second)
    }

    // Validates: APP-085
    @Test func aScopeChangedMidMarkStillShowsTheItemsGone() async throws {
        try await withCatalogedLibrary(fileCount: 2, fileNamePrefix: "trash") { fixture in
            let gate = ArrivalGate()
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory()) { await gate.arrive() }
            let order = try await startShowing(model, fixture)
            model.selectAssets([order[0]])

            model.moveTargetedMediaToTrash()
            await gate.waitForArrivals(1)
            // Away and back while the mark is held: the return answers from the order held
            // from before the mark, and the item stays off it.
            model.selectSidebar(.people)
            _ = try await waitForWindowState(model) { $0.resolvedSidebarSelection == .people }
            model.selectSidebar(.library(fixture.rootPath))
            let back = try await waitForWindowState(model) { $0.resolvedSidebarSelection == .library(fixture.rootPath) }
            #expect(back.mediaGrid.orderedAssetIDs == [order[1]], "a read from before the mark cannot bring it back")

            await gate.open()
            try await waitUntil { !FileManager.default.fileExists(atPath: fixture.path(order[0])) }
            try await waitForProjectionQuiescence(model.catalogProjection)
            #expect(model.state.mediaGrid.orderedAssetIDs == [order[1]])
        }
    }

    // Validates: APP-085
    /// Put Back shows its result before its file work (DES-119): with the undo's work held at
    /// its suspension, Undo has the item back in the window; the work, let go, puts the file
    /// back and the item stays where it is.
    @Test func undoShowsTheItemBackBeforeTheFileIsBack() async throws {
        try await withCatalogedLibrary(fileCount: 2, fileNamePrefix: "trash") { fixture in
            let gate = ArrivalGate()
            let model = try makeTrashModel(store: fixture.store, trash: makeTestDirectory(), undoHook: { await gate.arrive() })
            let order = try await startShowing(model, fixture)
            model.selectAssets([order[0]])
            model.setAsksBeforeLargeTrashDownload(false)
            model.moveTargetedMediaToTrash()
            let path = fixture.path(order[0])
            try await waitUntil { !FileManager.default.fileExists(atPath: path) }
            try await waitForProjectionQuiescence(model.catalogProjection)

            model.undoLastChange()
            await gate.waitForArrivals(1)
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == order }
            #expect(!FileManager.default.fileExists(atPath: path), "the file work is still held")

            await gate.open()
            try await waitUntil { FileManager.default.fileExists(atPath: path) }
            try await waitUntil { await model.catalogProjection.holdsNothing }
            try await waitForProjectionQuiescence(model.catalogProjection)
            #expect(model.state.mediaGrid.orderedAssetIDs == order)
            #expect(model.trashAlertMessage == nil)
        }
    }

    // Validates: APP-085
    /// A Put Back whose file cannot come back: shown at once, then gone again with the
    /// put-back alert (DES-076), the failure delivered at the undo's suspension.
    @Test func anUndoThatCannotPutTheFileBackTakesTheItemAwayAndSaysSo() async throws {
        try await withCatalogedLibrary(fileCount: 2, fileNamePrefix: "trash") { fixture in
            let gate = ArrivalGate()
            let trash = try makeTestDirectory()
            let model = makeTrashModel(store: fixture.store, trash: trash, undoHook: { await gate.arrive() })
            let order = try await startShowing(model, fixture)
            model.selectAssets([order[0]])
            model.setAsksBeforeLargeTrashDownload(false)
            model.moveTargetedMediaToTrash()
            try await waitUntil { !FileManager.default.fileExists(atPath: fixture.path(order[0])) }
            try await waitForProjectionQuiescence(model.catalogProjection)

            model.undoLastChange()
            await gate.waitForArrivals(1)
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == order }
            // The file leaves the Trash while the undo waits: there is nothing to put back.
            for name in try FileManager.default.contentsOfDirectory(atPath: trash.path) {
                try FileManager.default.removeItem(at: trash.appending(path: name))
            }

            await gate.open()
            try await waitUntil { model.trashAlertMessage != nil }
            #expect(model.trashAlertMessage == TrashAlertCopy.putBackFailedOne)
            _ = try await waitForWindowState(model) { $0.mediaGrid.orderedAssetIDs == [order[1]] }
        }
    }
}

private struct InjectedMarkFailure: Error {}

/// Starts `model` on the fixture's store and waits for the lone library's scope, the one the
/// window selects for it at launch; returns the order it shows.
@MainActor
private func startShowing(_ model: CatalogWindowViewModel, _ fixture: CatalogedLibrary) async throws -> [MediaAssetID] {
    model.start()
    let shown = try await waitForWindowState(model) { state in
        state.resolvedSidebarSelection == .library(fixture.rootPath) && state.mediaGrid.orderedAssetIDs.count == fixture.ids.count
    }
    return shown.mediaGrid.orderedAssetIDs
}

/// A model whose Trash is `trash`, a folder the test owns; `nil` refuses every move.
@MainActor
private func makeTrashModel(
    store: CatalogStore,
    trash: URL?,
    markHook: (@Sendable () async throws -> Void)? = nil,
    undoHook: (@Sendable () async -> Void)? = nil,
    fileStatus: @escaping MediaTrashCoordinator.StatusReader = { FileMaterialization.status(of: $0) }
) -> CatalogWindowViewModel {
    CatalogWindowViewModel(
        catalogStore: store,
        startsStallMonitor: false,
        startsEnrichment: false,
        startsSourceMonitoring: false,
        preferencesDomain: .suite(UUID().uuidString),
        volumeCapacity: ampleVolumeCapacity,
        trashFiles: trash.map { .folder($0) } ?? .refusing,
        trashFileStatus: fileStatus,
        trashMarkHook: markHook,
        trashUndoHook: undoHook
    )
}

/// Which files a test's provider holds only in the cloud, flipped between a reading and a
/// command the way macOS evicts or downloads a file.
private final class CloudOnlyFiles: Sendable {
    private let names: Mutex<Set<String>>

    init(_ names: Set<String>) {
        self.names = Mutex(names)
    }

    func status(_ url: URL) -> FileMaterializationStatus {
        names.withLock { $0.contains(url.lastPathComponent) } ? .dataless : .materialized
    }

    func evict(_ name: String) {
        _ = names.withLock { $0.insert(name) }
    }

    func download(_ name: String) {
        _ = names.withLock { $0.remove(name) }
    }
}

/// A library of `big.jpg`, which the catalog sizes at 150 MB (a sparse file: no bytes on
/// disk), and `small.jpg`, cataloged.
@MainActor
private func withSizedLibrary(_ body: (CatalogedLibrary) async throws -> Void) async throws {
    let root = try makeTestDirectory()
    try Data([0]).write(to: root.appending(path: "small.jpg"))
    try Data([0]).write(to: root.appending(path: "big.jpg"))
    let handle = try FileHandle(forWritingTo: root.appending(path: "big.jpg"))
    try handle.truncate(atOffset: 150_000_000)
    try handle.close()
    let rootPath = try CatalogPath.normalizedExistingDirectoryPath(for: root)
    let ids = ["big.jpg", "small.jpg"].map {
        MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: $0))
    }
    let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(5))
    do {
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 2 }
        try await body(CatalogedLibrary(store: store, root: root, rootPath: rootPath, ids: ids))
    } catch {
        await store.shutdown()
        throw error
    }
    await store.shutdown()
}

/// The lone library's scope, the one the window selects for it at launch, so the state
/// answers the window's own selection and its items are the user's to act on.
@MainActor
private func trashWindowState(ids: [MediaAssetID], root: LibraryRootPath) -> CatalogWindowState {
    CatalogWindowState(
        title: "Trash",
        libraries: [
            CatalogLibraryState(root: LibraryRoot(path: root), availability: .available, activity: .idle),
        ],
        removableSources: [],
        mediaGrid: CatalogMediaGridState(scope: .library(root), orderedAssetIDs: ids),
        filterOptions: .empty,
        resolvedSidebarSelection: .library(root),
        mediaEmptyState: .noMedia,
        deviceConnectionBanner: nil
    )
}

/// One Move to Trash, from the loupe on `loupeFocus` or from the grid's selection of `trashed`,
/// and the index of the item the window lands on.
nonisolated struct TrashSurvivorCase: Sendable {
    let loupeFocus: Int?
    let trashed: [Int]
    let survivor: Int
    let checksSelection: Bool
}
