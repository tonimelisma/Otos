import Foundation
@testable import OtosKit
import Testing

/// Serialized because the state under test is genuinely process-global: `StagingLocation`
/// keeps one `flock` table for the whole app instance, and `releaseOwnership()` releases *every*
/// claim in it — correct for the app-quit path it exists to serve, and unusable concurrently.
///
/// Run in parallel, one test's cleanup revokes another's claim, the sweep can then take that
/// tree's lock, and it is deleted. Observed 2026-09-01 as a flaky failure of
/// `theSweepLeavesATreeALiveInstanceHolds`, which had passed in the preceding runs.
@Suite(.serialized, .testScope)
struct DeviceStagingRegistryTests {
    // Validates: APP-018
    /// A file matches a staging root only from inside it. `stagingRootURL` is a directory URL
    /// whose path already ends in "/", and a file under it still matches; a path under another
    /// root, or under a sibling whose name merely starts the same, does not.
    @Test func onlyAPathInsideTheStagingRootMatches() {
        let rootWithSlash = URL(fileURLWithPath: "/tmp/Staging/camera-1", isDirectory: true)
        #expect(rootWithSlash.path(percentEncoded: false).hasSuffix("/"))
        let file = rootWithSlash.appending(path: "2026-08-20/DSC08809.ARW", directoryHint: .notDirectory)
        #expect(DeviceStagingRegistry.stagingRelativePath(of: file, under: rootWithSlash) == "2026-08-20/DSC08809.ARW")

        let outside = URL(fileURLWithPath: "/tmp/Staging/camera-2/2026-08-20/DSC08809.ARW")
        #expect(DeviceStagingRegistry.stagingRelativePath(of: outside, under: rootWithSlash) == nil)
        let prefixNeighbour = URL(fileURLWithPath: "/tmp/Staging/camera-10/IMG.ARW")
        #expect(DeviceStagingRegistry.stagingRelativePath(of: prefixNeighbour, under: rootWithSlash) == nil)
    }

    /// Staged bytes must outlive an eject and be reused on the next attach — they are
    /// already off the camera, so re-downloading them costs the whole device again.
    /// `detachRemovableSource` is the same path the camera monitor drives when the
    /// device physically leaves the bus, so this covers the real eject without one.
    @Test func stagedBytesSurviveDetachAndAreStillThereOnReattach() async throws {
        let temp = try makeTestDirectory()
        let stagingRoot = temp.appending(path: "DeviceStaging/camera-reuse", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        let staged = stagingRoot.appending(path: "2026-08-20/DSC00001.ARW", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(
            at: staged.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 7, count: 2048).write(to: staged)

        let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        _ = try await store.attachDeviceMTP(
            stagingRootURL: stagingRoot,
            identity: .camera(id: "reuse"),
            displayName: "Camera"
        )

        try await store.detachRemovableSource(identity: .camera(id: "reuse"), reason: .disconnected)
        #expect(
            FileManager.default.fileExists(atPath: staged.path(percentEncoded: false)),
            "an eject discarded bytes that were already transferred off the camera"
        )

        _ = try await store.attachDeviceMTP(
            stagingRootURL: stagingRoot,
            identity: .camera(id: "reuse"),
            displayName: "Camera"
        )
        #expect(
            FileManager.default.fileExists(atPath: staged.path(percentEncoded: false)),
            "re-attaching must reuse staged bytes rather than start from empty"
        )
    }

    /// A camera's staging root is a path derived from its identity alone, before its tree
    /// exists: the same camera gets the same path on every launch (asset identity is the path,
    /// so a root that changed per launch would make every camera item a new asset), different
    /// cameras get different trees, deriving touches nothing on disk, and only the claim that
    /// uses the tree makes it.
    @Test func aCameraGetsTheSamePathOnEveryLaunchWithoutTouchingTheDisk() throws {
        let container = try makeTestDirectory().appending(path: "DeviceStaging", directoryHint: .isDirectory)

        let first = StagingLocation.sessionRootURL(identity: .camera(id: "abc"), inContainer: container)
        let second = StagingLocation.sessionRootURL(identity: .camera(id: "abc"), inContainer: container)
        #expect(first == second, "a camera's staging path must not depend on which process asked")
        #expect(
            first != StagingLocation.sessionRootURL(identity: .camera(id: "xyz"), inContainer: container),
            "different cameras must still get different trees"
        )

        #expect(!FileManager.default.fileExists(atPath: container.path(percentEncoded: false)))
        #expect(StagingLocation.claimOwnership(of: first))
        #expect(FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))
        StagingLocation.releaseOwnership(of: first)
    }

    /// A sweep collects every staging tree no live instance holds, and leaves one a live
    /// instance holds, since that instance may be transferring into it right now. Ownership is
    /// asked of the kernel rather than encoded in a name, so nothing has to be reconciled, and
    /// quit is the launch backstop's own operation: release the claims, then sweep.
    @Test func aSweepRemovesOnlyTheTreesNoLiveInstanceHolds() throws {
        do {
            let container = try makeTestDirectory().appending(
                path: "DeviceStaging",
                directoryHint: .isDirectory
            )
            let stale = StagingLocation.sessionRootURL(identity: .camera(id: "ended"), inContainer: container)
                .appending(path: "2020-01-01", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
            let file = stale.appending(path: "STALE.ARW", directoryHint: .notDirectory)
            try Data(repeating: 1, count: 512).write(to: file)

            StagingLocation.sweepUnownedStaging(inContainers: [container])

            #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        }

        do {
            let container = try makeTestDirectory().appending(
                path: "DeviceStaging",
                directoryHint: .isDirectory
            )
            #expect(StagingLocation.claimOwnership(of: StagingLocation.sessionRootURL(identity: .camera(id: "live"), inContainer: container)))
            defer { StagingLocation.releaseOwnership() }

            let held = StagingLocation.sessionRootURL(identity: .camera(id: "live"), inContainer: container)
            let inFlight = held.appending(path: "DSC00001.ARW", directoryHint: .notDirectory)
            try Data(repeating: 9, count: 256).write(to: inFlight)

            StagingLocation.sweepUnownedStaging(inContainers: [container])

            #expect(
                FileManager.default.fileExists(atPath: inFlight.path(percentEncoded: false)),
                "a claimed tree must survive a sweep — those bytes are being written right now"
            )
        }

        do {
            let container = try makeTestDirectory().appending(
                path: "DeviceStaging",
                directoryHint: .isDirectory
            )
            StagingLocation.claimOwnership(of: StagingLocation.sessionRootURL(identity: .camera(id: "quitting"), inContainer: container))
            let root = StagingLocation.sessionRootURL(identity: .camera(id: "quitting"), inContainer: container)
            let staged = root.appending(path: "A.ARW", directoryHint: .notDirectory)
            try Data(repeating: 3, count: 128).write(to: staged)
            #expect(StagingLocation.hasStagedBytes(inContainers: [container]))

            StagingLocation.releaseOwnership()
            StagingLocation.sweepUnownedStaging(inContainers: [container])

            #expect(!FileManager.default.fileExists(atPath: staged.path(percentEncoded: false)))
        }
    }

    // Validates: APP-064
    /// An Immich account's tree is claimed while this process holds the account, signed in
    /// or not, so another instance's sweep never deletes the originals it staged; forgetting
    /// the account releases the claim, and the sweep then collects the tree.
    @Test func anImmichAccountHoldsItsTreeUntilItIsForgotten() async throws {
        struct NoSessions: ImmichSessionStoring {
            func saveToken(_: String, for _: DeviceIdentity) throws {}
            func token(for _: DeviceIdentity) throws -> String? {
                nil
            }

            func deleteToken(for _: DeviceIdentity) throws {}
        }
        let containers = try StagingContainers(base: makeTestDirectory())
        let container = containers.url(.remote)
        let store = makeTestStore(location: .inMemory, scanCadence: .milliseconds(10), stagingContainers: containers)
        try await store.start(scansSavedLibraries: false)
        let rootPath = try await store.addImmichAccount(
            server: #require(URL(string: "https://photos.example.com")), userID: "user-1", displayName: "Family"
        )
        let staged = rootPath.url.appending(path: "a1/IMG_1.JPG", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 5, count: 64).write(to: staged)
        let accounts = ImmichAccounts(
            store: store, sessions: NoSessions(), volumeCapacity: ampleVolumeCapacity
        )

        await accounts.start()
        StagingLocation.sweepUnownedStaging(inContainers: [container])
        #expect(FileManager.default.fileExists(atPath: staged.path(percentEncoded: false)))

        let root = try #require(await store.currentLibraries().first { $0.path == rootPath }?.root)
        await accounts.forget(root)
        StagingLocation.sweepUnownedStaging(inContainers: [container])
        #expect(!FileManager.default.fileExists(atPath: staged.path(percentEncoded: false)))
        await accounts.shutdown()
        await store.shutdown()
    }

    /// Attaching a camera creates its tree whether or not anything is staged into it, and
    /// since ranged reads became the normal path that is the common case. Counting directory
    /// entries made quit defer termination and show a clearing window to delete nothing.
    @Test func anEmptyClaimedTreeIsNotStagedBytes() throws {
        let container = try makeTestDirectory().appending(
            path: "DeviceStaging",
            directoryHint: .isDirectory
        )
        StagingLocation.claimOwnership(of: StagingLocation.sessionRootURL(identity: .camera(id: "empty"), inContainer: container))
        defer { StagingLocation.releaseOwnership() }

        #expect(
            !StagingLocation.hasStagedBytes(inContainers: [container]),
            "directories alone are not bytes; quitting must not defer to delete nothing"
        )
    }

    // Validates: APP-062
    /// One owner answers where a source stages (`CatalogStore.stagingContainers`): a camera
    /// monitor given a catalog's containers names each camera's tree inside them, never the
    /// app's own Caches container, so the camera's root and the Store's are one path.
    @MainActor
    @Test func aCameraStagesUnderTheContainersItWasGiven() throws {
        let containers = try StagingContainers(base: makeTestDirectory())
        let monitor = CameraSourceMonitor(stagingContainers: containers, onAttach: { _ in }, onDetach: { _ in })
        let root = monitor.stagingRoot(for: .camera(id: "abc"))
        #expect(root == containers.sessionRoot(in: .device, identity: .camera(id: "abc")))
        #expect(StagingLocation.isInsideStaging(root, inContainers: [containers.url(.device)]))
        let app = StagingContainers.application(bundleIdentifier: Bundle.main.bundleIdentifier ?? "net.melisma.Otos")
        #expect(!StagingLocation.isInsideStaging(root, inContainers: app.urls))
    }

    // Validates: APP-062
    /// A catalog's staging containers follow its location when none is given: the app's
    /// under Caches by its bundle identifier, a catalog file's beside it, and each in-memory
    /// catalog's a temporary folder of its own; a given value wins.
    @Test func aCatalogsStagingFollowsItsLocation() throws {
        let directory = try makeTestDirectory()
        let file = makeTestStore(location: .databaseFile(directory.appending(path: "db/catalog.sqlite")))
        #expect(file.stagingContainers.base == directory.appending(path: "db/Staging", directoryHint: .isDirectory))
        let app = CatalogStore.stagingContainers(for: .application(bundleIdentifier: "net.melisma.Otos.test"))
        #expect(app.base.lastPathComponent == "net.melisma.Otos.test")
        #expect(app.base.deletingLastPathComponent().lastPathComponent == "Caches")
        #expect(makeTestStore(location: .inMemory).stagingContainers != makeTestStore(location: .inMemory).stagingContainers)
        let given = StagingContainers(base: directory)
        #expect(makeTestStore(location: .inMemory, stagingContainers: given).stagingContainers == given)
    }

    /// A1's guard: a release path outside staging is refused, never followed. The intent
    /// takes a path, and a path wrong by one component would be a delete inside the user's
    /// own media.
    @Test func onlyPathsInsideStagingCountAsReleasable() throws {
        let container = try makeTestDirectory().appending(
            path: "DeviceStaging",
            directoryHint: .isDirectory
        )
        let inside = StagingLocation.sessionRootURL(identity: .camera(id: "a"), inContainer: container)
            .appending(path: "DSC00001.ARW", directoryHint: .notDirectory)
        #expect(StagingLocation.isInsideStaging(inside, inContainers: [container]))

        #expect(!StagingLocation.isInsideStaging(
            URL(fileURLWithPath: "/Users/someone/Pictures/DSC00001.ARW"), inContainers: [container]
        ))
        #expect(!StagingLocation.isInsideStaging(
            container.deletingLastPathComponent().appending(path: "Elsewhere/DSC.ARW"), inContainers: [container]
        ))
    }

    /// A downloaded original that cannot be placed leaves no file behind: not when the
    /// destination is outside its staging root, and not when a step of the place fails.
    @Test func aPlaceThatFailsDeletesTheDownload() async throws {
        let container = try makeTestDirectory()
        let stagingRoot = container.appending(path: "account", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        func downloaded() throws -> URL {
            let file = container.appending(path: "download-\(UUID().uuidString).tmp")
            try Data("bytes".utf8).write(to: file)
            return file
        }

        let outside = try downloaded()
        await #expect(throws: (any Error).self) {
            try await StagingLocation.placeDownloaded(
                outside, at: container.appending(path: "Elsewhere/IMG.JPG"), inside: stagingRoot
            )
        }
        #expect(!FileManager.default.fileExists(atPath: outside.path(percentEncoded: false)))

        // The asset's folder is a file, so the folder cannot be made.
        let blocker = stagingRoot.appending(path: "asset")
        try Data().write(to: blocker)
        let blocked = try downloaded()
        await #expect(throws: (any Error).self) {
            try await StagingLocation.placeDownloaded(
                blocked, at: blocker.appending(path: "IMG.JPG"), inside: stagingRoot
            )
        }
        #expect(!FileManager.default.fileExists(atPath: blocked.path(percentEncoded: false)))
        let left = try FileManager.default.contentsOfDirectory(atPath: stagingRoot.path(percentEncoded: false))
        #expect(left == ["asset"])
    }
}
