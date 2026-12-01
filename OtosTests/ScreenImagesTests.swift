import CoreGraphics
import Foundation
@testable import OtosKit
import Synchronization
import Testing

/// ADR 0064: the rows on screen with no image get one fast, from their provider or by a
/// download the materializer starts first. The provider is a fake (`ScriptedProvider`); which
/// files are dataless is the test's (`FileStates`).
@Suite(.testScope)
struct ScreenImagesTests {
    // Validates: ENR-037
    /// A cloud-only row on screen paints from its provider's image, stored as the source's
    /// products; a row off screen is not asked about.
    @Test func aCloudOnlyRowOnScreenPaintsFromItsProvidersImage() async throws {
        let library = try await Library(names: ["a.jpg", "b.jpg", "c.jpg"])
        let provider = ScriptedProvider()
        let files = FileStates(dataless: ["a.jpg", "b.jpg", "c.jpg"])
        let screen = library.screenImages(provider: provider, files: files)
        await screen.start()

        screen.showVisible([library.id("a.jpg"), library.id("b.jpg")])
        try await waitUntil {
            let first = try await library.thumbnailPath("a.jpg")
            let second = try await library.thumbnailPath("b.jpg")
            return first != nil && second != nil
        }

        #expect(await Set(provider.askedNames()) == ["a.jpg", "b.jpg"])
        #expect(try await library.thumbnailPath("c.jpg") == nil)
        #expect(try await library.isRendered("a.jpg") == false, "the source's products, not a rendering")
        await screen.shutdown()
        await library.shutdown()
    }

    // Validates: ENR-037
    /// A row the provider has no image of is the screen's download: the materializer is told,
    /// in screen order, and the rows it imaged are not.
    @Test func aRowTheProviderHasNoImageOfIsTheScreensDownload() async throws {
        let library = try await Library(names: ["still.jpg", "big.mov"])
        let provider = ScriptedProvider(none: ["big.mov"])
        let files = FileStates(dataless: ["still.jpg", "big.mov"])
        let screen = library.screenImages(provider: provider, files: files)
        await screen.start()

        screen.showVisible([library.id("big.mov"), library.id("still.jpg")])
        try await waitUntil { await library.materializer.screenRows == [library.id("big.mov")] }
        try await waitUntil { try await library.thumbnailPath("still.jpg") != nil }
        _ = try await screen.untilQuiescent()
        #expect(await library.materializer.screenRows == [library.id("big.mov")])
        await screen.shutdown()
        await library.shutdown()
    }

    // Validates: ENR-037
    /// A row whose download enrichment already queued as backlog is still asked of its provider:
    /// left to wait for the queued download, it would have neither an image nor the screen's
    /// download priority.
    @Test func aRowWhoseDownloadIsQueuedIsStillAskedOfItsProvider() async throws {
        // The download is held in flight until the screen has asked: a transfer that ended at
        // once left the row with no transfer to see before the wait for one began.
        let transfers = ArrivalGate()
        let library = try await Library(names: ["queued.jpg"], transfers: transfers)
        let provider = ScriptedProvider()
        let screen = library.screenImages(provider: provider, files: FileStates(dataless: ["queued.jpg"]))
        let queued = Task {
            await library.materializer.materialize(MaterializationCoordinator.Request(
                id: library.id("queued.jpg"), sourceSize: 1, isVideo: false, priority: .background
            ))
        }
        await transfers.waitForArrivals(1)
        #expect(await library.materializer.hasTransfer(for: library.id("queued.jpg")))
        await screen.start()

        screen.showVisible([library.id("queued.jpg")])
        try await waitUntil { try await library.thumbnailPath("queued.jpg") != nil }
        #expect(await provider.askedNames() == ["queued.jpg"])
        await screen.shutdown()
        await transfers.open()
        queued.cancel()
        _ = await queued.value
        await library.shutdown()
    }

    // Validates: ENR-037
    /// A file already local is left to enrichment, which renders it from its bytes: the provider
    /// is not asked and nothing is downloaded for the screen.
    @Test func aLocalFileIsLeftToEnrichment() async throws {
        let library = try await Library(names: ["local.jpg"])
        let provider = ScriptedProvider()
        let screen = library.screenImages(provider: provider, files: FileStates(dataless: []))
        await screen.start()

        screen.showVisible([library.id("local.jpg")])
        _ = try await screen.untilQuiescent()
        #expect(await provider.askedNames().isEmpty)
        #expect(await library.materializer.screenRows.isEmpty)
        await screen.shutdown()
        await library.shutdown()
    }

    // Validates: ENR-037
    /// Asking a provider for its image must never download the file. A provider that did is
    /// not asked again for its library in this process, and that library's rows on screen
    /// become the screen's downloads.
    @Test func aProviderThatDownloadedAFileToAnswerIsNotAskedAgain() async throws {
        let library = try await Library(names: ["first.jpg", "second.jpg"])
        let files = FileStates(dataless: ["first.jpg", "second.jpg"])
        let provider = ScriptedProvider(downloads: files)
        let screen = library.screenImages(provider: provider, files: files)
        await screen.start()

        screen.showVisible([library.id("first.jpg")])
        try await waitUntil { await provider.askedNames() == ["first.jpg"] }
        _ = try await screen.untilQuiescent()
        screen.showVisible([library.id("second.jpg")])
        try await waitUntil { await library.materializer.screenRows == [library.id("second.jpg")] }
        #expect(await provider.askedNames() == ["first.jpg"])
        await screen.shutdown()
        await library.shutdown()
    }

    // Validates: ENR-037
    /// A library whose provider is not one measured to serve images is the screen's download
    /// at once.
    @Test func aLibraryWhoseProviderServesNoImagesIsTheScreensDownload() async throws {
        let library = try await Library(names: ["photo.jpg"])
        let provider = ScriptedProvider()
        let screen = library.screenImages(provider: provider, files: FileStates(dataless: ["photo.jpg"]), serves: false)
        await screen.start()

        screen.showVisible([library.id("photo.jpg")])
        try await waitUntil { await library.materializer.screenRows == [library.id("photo.jpg")] }
        #expect(await provider.askedNames().isEmpty)
        await screen.shutdown()
        await library.shutdown()
    }

    // Validates: ENR-037
    /// Late binding: when the screen moves while the provider is asked about the old one, the
    /// pass asks nothing more of the old screen, and the new screen's rows are asked next.
    @Test func aScrollMidPassAsksTheNewScreenNext() async throws {
        let before = (0 ..< ScreenImages.window + 4).map { "before-\($0).jpg" }
        let after = ["after-0.jpg", "after-1.jpg"]
        let library = try await Library(names: before + after)
        let provider = ScriptedProvider(held: true)
        let screen = library.screenImages(provider: provider, files: FileStates(dataless: Set(before + after)))
        await screen.start()

        screen.showVisible(before.map { library.id($0) })
        try await waitUntil { await provider.askedNames().count == ScreenImages.window }
        screen.showVisible(after.map { library.id($0) })
        await provider.release()
        try await waitUntil { await Set(provider.askedNames()).isSuperset(of: Set(after)) }

        let asked = await provider.askedNames()
        #expect(asked.count == ScreenImages.window + after.count, "nothing more of the screen it left")
        #expect(Set(asked.suffix(after.count)) == Set(after))
        await screen.shutdown()
        await library.shutdown()
    }

    // Validates: ENR-037
    /// Only a folder of a provider measured to serve its images without downloading counts:
    /// OneDrive's, under the user's CloudStorage folder.
    @Test func onlyMeasuredProvidersServeImages() {
        let cloud = URL(fileURLWithPath: "/Users/someone/Library/CloudStorage", isDirectory: true)
        func serves(_ path: String) -> Bool {
            ProviderImageSources.serves(LibraryRootPath(rawValue: path), cloudStorage: cloud)
        }
        #expect(serves("/Users/someone/Library/CloudStorage/OneDrive-Personal/Pictures"))
        #expect(serves("/Users/someone/Library/CloudStorage/OneDrive-Contoso"))
        #expect(!serves("/Users/someone/Library/CloudStorage/GoogleDrive-someone@example.com/Photos"))
        #expect(!serves("/Users/someone/Library/CloudStorage"))
        #expect(!serves("/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/Photos"))
        #expect(!serves("/Volumes/Card/DCIM"))
    }
}

// MARK: - Fixtures

/// A catalog with one library of the given files, and a materializer that downloads nothing.
private struct Library: Sendable {
    let store: CatalogStore
    let root: LibraryRootPath
    let materializer: MaterializationCoordinator

    /// `transfers`, when given, holds each download in flight until the test opens it.
    init(names: [String], transfers: ArrivalGate? = nil) async throws {
        let temp = try makeTestDirectory()
        let folder = temp.appending(path: "Library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = makeTestStore(
            location: .databaseFile(temp.appending(path: "db/catalog.sqlite")),
            scanner: fixedScanner(names)
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: folder)
        let state = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == names.count }
        root = try #require(state.testAssets.first).id.libraryRootPath
        materializer = MaterializationCoordinator(
            store: store,
            executor: { _, _ in
                await transfers?.arrive()
                return MaterializationResult(outcome: .cancelled, rerequestCount: 0, elapsedMs: 0)
            },
            volumeCapacity: ampleVolumeCapacity
        )
    }

    func id(_ name: String) -> MediaAssetID {
        MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: name))
    }

    func screenImages(provider: ScriptedProvider, files: FileStates, serves: Bool = true) -> ScreenImages {
        ScreenImages(
            store: store,
            materializer: materializer,
            imaging: provider,
            serves: { _ in serves },
            status: { files.status(of: $0) }
        )
    }

    func thumbnailPath(_ name: String) async throws -> String? {
        try await store.windowReads.mediaAssets(for: [id(name)])[id(name)]?.thumbnailPath
    }

    func isRendered(_ name: String) async throws -> Bool {
        try await store.windowReads.mediaAssets(for: [id(name)])[id(name)]?.renderingStale == false
    }

    func shutdown() async {
        await materializer.shutdown()
    }
}

/// Which files are dataless, by name; a provider that downloads turns its file local.
private final nonisolated class FileStates: Sendable {
    private let dataless: Mutex<Set<String>>

    init(dataless: Set<String>) {
        self.dataless = Mutex(dataless)
    }

    func status(of url: URL) -> FileMaterializationStatus {
        dataless.withLock { $0.contains(url.lastPathComponent) } ? .dataless : .materialized
    }

    func download(_ url: URL) {
        _ = dataless.withLock { $0.remove(url.lastPathComponent) }
    }
}

/// A provider that answers an image for every file but those it has none of, records what it
/// was asked in order, can download the file it is asked about, and can hold its answers until
/// released.
private actor ScriptedProvider: ProviderImaging {
    private let none: Set<String>
    private let downloads: FileStates?
    private var holding: Bool
    private var asked: [String] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(none: Set<String> = [], downloads: FileStates? = nil, held: Bool = false) {
        self.none = none
        self.downloads = downloads
        holding = held
    }

    func image(of url: URL) async -> ProviderImageAnswer {
        asked.append(url.lastPathComponent)
        if holding {
            await withCheckedContinuation { waiting.append($0) }
        }
        downloads?.download(url)
        guard !none.contains(url.lastPathComponent) else {
            return .none
        }
        do {
            return try .image(FaceAnalyzerTests.solidImage(width: 64, height: 48, red: 200, green: 120, blue: 40))
        } catch {
            return .failed(String(describing: error))
        }
    }

    func askedNames() -> [String] {
        asked
    }

    /// Answers everything held and everything asked from now on.
    func release() {
        holding = false
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
}
