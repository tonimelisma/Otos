import Foundation
@testable import OtosKit
import Testing

/// APP-097: the work an update must never interrupt, for as long as each job lasts. The
/// import journal holds one row per file, so it is empty between two files and after the
/// last one, while the run still verifies, erases and ejects the card.
@Suite(.testScope)
@MainActor
struct OperationalWorkTests {
    // Validates: APP-097
    /// On 2027-01-01 an update restarted Otos in the millisecond the last file's journal row
    /// went away: the run was still ending, and the eject it asked for next died with the app.
    @Test func anImportIsInFlightUntilItsRunHasEndedAndItsCardIsHandedToTheEject() async throws {
        let temp = try makeTestDirectory()
        let destURL = temp.appending(path: "Pictures", directoryHint: .isDirectory)
        let cardURL = temp.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cardURL, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1024).write(to: cardURL.appending(path: "f.jpg"))

        let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: destURL)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning }
        try await store.attachRemovableVolume(
            mountURL: cardURL,
            identity: .volume(uuid: "whole-run"),
            displayName: "Card",
            isEjectable: true,
            capabilities: .unknown
        )
        let cardPath = try CatalogPath.normalizedDirectoryPath(for: cardURL)
        _ = try await waitForCatalogStoreState(store) { snap in
            snap.removableSources.contains { $0.path == cardPath && !$0.isScanning }
        }

        let preferences = PreferencesDomain.suite(UUID().uuidString)
        var wanted = ImportPreferences.default
        wanted.autoEjectAfterImport = true
        ImportPreferencesStore.save(wanted, defaults: preferences.makeDefaults())
        let control = ControlledExecutionControl()
        await control.suspendNextExecution(for: cardPath)
        let duringEject = AsyncValueRecorder<Bool>()
        let coordinator = MediaOperationCoordinator(
            store: store,
            preferencesDomain: preferences,
            volumeCapacity: ampleVolumeCapacity,
            makeExecutor: { _ in ControlledImportExecutor(control: control) },
            autoEjectHandler: { _ in await duringEject.append(workIsInFlight(store)) }
        )
        await coordinator.start()
        await markEnrichmentLookedAtEveryRow(store, root: cardPath)
        try await waitUntil { await coordinator.readyPlan(for: cardPath) != nil }
        #expect(!workIsInFlight(store), "a card that only waits for Import holds nothing")

        let run = Task { await coordinator.queueImport(for: cardPath) }
        try await waitUntil { await control.pendingSources().contains(cardPath) }
        #expect(workIsInFlight(store), "the run is in flight while no file's journal row exists")

        await control.resumePending(for: cardPath, with: .completed(.nothingAttempted, incompleteItems: [], erase: nil))
        await run.value
        try await waitUntil { await duringEject.count() > 0 }
        #expect(await duringEject.snapshot() == [true], "the run holds until its card is handed to the eject")

        try await waitForCoordinatorQuiescence(coordinator)
        #expect(!workIsInFlight(store), "a run that ended holds nothing")
        await coordinator.shutdown()
        await store.shutdown()
    }

    // Validates: APP-097
    /// A click held on a card that cannot be planned waits for the user, not for work: it
    /// must not keep an update from installing for as long as the card is attached.
    @Test func aClickWhosePlanFailedHoldsNothing() async throws {
        let cardURL = try makeTestDirectory().appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cardURL, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1024).write(to: cardURL.appending(path: "f.jpg"))
        let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        try await store.attachRemovableVolume(
            mountURL: cardURL,
            identity: .volume(uuid: "no-library"),
            displayName: "Card",
            isEjectable: true,
            capabilities: .unknown
        )
        let cardPath = try CatalogPath.normalizedDirectoryPath(for: cardURL)
        let coordinator = MediaOperationCoordinator(
            store: store,
            preferencesDomain: PreferencesDomain.suite(UUID().uuidString),
            volumeCapacity: ampleVolumeCapacity,
            makeExecutor: { _ in ControlledImportExecutor(control: ControlledExecutionControl()) }
        )
        await coordinator.start()
        await coordinator.queueImport(for: cardPath)
        try await waitForCoordinatorQuiescence(coordinator)
        let state = try #require(await coordinator.currentPresentations().first { $0.sourcePath == cardPath }?.state)
        guard case .planningFailed = state else {
            Issue.record("expected a failed plan with no library to import into, got \(state)")
            return
        }
        #expect(!workIsInFlight(store))
        await coordinator.shutdown()
        await store.shutdown()
    }

    // Validates: APP-097
    @Test func anEjectIsInFlightFromTheRequestToItsOutcome() async throws {
        let store = makeTestStore(location: .inMemory)
        try await store.start(scansSavedLibraries: false)
        let model = CatalogWindowViewModel(
            catalogStore: store,
            catalogProjection: CatalogProjection(volumeCapacity: ampleVolumeCapacity),
            startsStallMonitor: false,
            startsEnrichment: false,
            startsSourceMonitoring: false,
            preferencesDomain: PreferencesDomain.suite(UUID().uuidString),
            volumeCapacity: ampleVolumeCapacity,
            trashFiles: .refusing
        )
        let identity = DeviceIdentity.volume(uuid: "gone")
        model.beginEjectingSource(identity)
        #expect(workIsInFlight(store))
        model.clearEjectingSourceIdentity(identity)
        #expect(!workIsInFlight(store))
    }

    // Validates: APP-097
    /// A reorganization's journal holds one component at a time, so its run is in flight
    /// between two components too.
    @Test func aReorganizationIsInFlightFromTheConfirmationToItsOutcome() async throws {
        try await withEditableLibrary(fileCount: 1) { library in
            let model = library.makeEditModel(ids: library.ids)
            model.reorganizationConfirmation = ReorganizationConfirmation(summary: .init(
                libraryRoot: LibraryRootPath(rawValue: "/nowhere"),
                rootRevision: 0,
                noOpCount: 0,
                relocateCount: 1,
                blockedCount: 0,
                componentCount: 1
            ))
            model.confirmReorganization()
            #expect(workIsInFlight(library.store), "a confirmed run is in flight")
            try await waitUntil { model.reorganizationTask == nil }
            #expect(!workIsInFlight(library.store))
        }
    }

    // Validates: APP-097
    @Test func anExportIsInFlightUntilItsLastFileIsWritten() async throws {
        try await withEditableLibrary(fileCount: 2) { library in
            let folder = try makeTestDirectory().appending(path: "Exports", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let model = library.makeEditModel(ids: library.ids)
            var settings = model.exportSettings
            settings.destination = folder
            model.setExportSettings(settings)
            model.selectAll()
            model.beginExport()
            model.confirmExport()
            #expect(workIsInFlight(library.store), "a submitted export is in flight")

            model.startExport()
            defer { model.exportTask?.cancel() }
            try await waitUntil { model.hasSettledExports }
            #expect(!workIsInFlight(library.store))
        }
    }
}

/// The answer the update gate waits on, as it stands now.
private func workIsInFlight(_ store: CatalogStore) -> Bool {
    store.operationalWork.isInFlight
}
