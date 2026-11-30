import CoreGraphics
import Foundation
import GRDB
import ImageIO
@testable import OtosKit
import Synchronization
import Testing
import UniformTypeIdentifiers

extension CatalogStore {
    /// How many assets are owed a search embedding, as the index's own backlog walk finds
    /// them, page after page from the newest capture.
    func owedSearchEmbeddingCount() async throws -> Int {
        var owed = 0
        var cursor: CaptureOrderCursor?
        repeat {
            let page = try await backgroundReads.searchEmbeddingCandidates(after: cursor, limit: 256)
            owed += page.candidates.count
            cursor = page.next
        } while cursor != nil
        return owed
    }
}

/// ADR 0048: a search embedding is read from the stored thumbnail it names, is stale when
/// that thumbnail changes, and the index answers a query from what it has read.
// Serialized: every case builds its own index, which loads the image and text models
// (hundreds of megabytes) and Vision's readers. Run side by side they took the test host
// past its 2 GB ceiling (2,142 MB) under the full suite.
@Suite(.serialized, .testScope)
struct PhotoSearchIndexTests {
    private struct Catalog {
        let store: CatalogStore
        let thumbnails: URL
        /// Where the index keeps its vector file.
        let vectors: URL
        let red: MediaAssetID
        let blue: MediaAssetID
        let assets: [MediaAsset]
    }

    /// A library of two stills whose stored thumbnails are a red and a blue picture, with
    /// `broken`, a third, the newest, whose stored thumbnail does not decode, and with `green`, a
    /// still whose thumbnail is a green picture.
    private func makeCatalog(broken: Bool = false, green: Bool = false, onDisk: Bool = false) async throws -> Catalog {
        let temp = try makeTestDirectory()
        let library = temp.appending(path: "Pictures", directoryHint: .isDirectory)
        let thumbnails = temp.appending(path: "Thumbnails", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        try writeCatalogStoreFile(library.appending(path: "red.jpg"), contents: "jpeg red")
        try writeCatalogStoreFile(library.appending(path: "blue.jpg"), contents: "jpeg blue")
        try Self.writeJPEG(SearchModelTests.solid(red: 1, green: 0, blue: 0), to: thumbnails.appending(path: "red-thumb.jpg"))
        try Self.writeJPEG(SearchModelTests.solid(red: 0, green: 0, blue: 1), to: thumbnails.appending(path: "blue-thumb.jpg"))
        if broken {
            try writeCatalogStoreFile(library.appending(path: "broken.jpg"), contents: "jpeg broken")
            try Data("not an image".utf8).write(to: thumbnails.appending(path: "broken-thumb.jpg"))
        }
        if green {
            try writeCatalogStoreFile(library.appending(path: "green.jpg"), contents: "jpeg green")
            try Self.writeJPEG(SearchModelTests.solid(red: 0, green: 1, blue: 0), to: thumbnails.appending(path: "green-thumb.jpg"))
        }
        let count = 2 + (broken ? 1 : 0) + (green ? 1 : 0)
        let store = makeTestStore(
            location: onDisk ? .databaseFile(Self.database(in: temp)) : .inMemory,
            scanCadence: .milliseconds(10),
            stagingContainers: onDisk ? StagingContainers(base: temp.appending(path: "Staging", directoryHint: .isDirectory)) : nil
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: library)
        let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == count }
        var ids: [String: MediaAssetID] = [:]
        for asset in scanned.testAssets {
            let name = asset.id.relativePath.rawValue.replacingOccurrences(of: ".jpg", with: "")
            ids[name] = asset.id
            // The broken one is the newest (2096), so it heads every page of one.
            let captured = name == "broken" ? Date(timeIntervalSince1970: 4_000_000_000) : nil
            try await enrich(store, asset, thumbnail: "\(name)-thumb.jpg", captured: captured)
        }
        return try Catalog(
            store: store, thumbnails: thumbnails, vectors: temp.appending(path: "SearchIndex", directoryHint: .isDirectory),
            red: #require(ids["red"]), blue: #require(ids["blue"]), assets: scanned.testAssets
        )
    }

    private func enrich(
        _ store: CatalogStore, _ asset: MediaAsset, thumbnail: String?, captured: Date? = nil, preview: String? = nil
    ) async throws {
        _ = await store.applyEnrichmentBatch([EnrichmentResult(
            id: asset.id,
            metadata: AssetMetadata.absoluteCapture(instant: captured),
            enrichedKind: .image,
            thumbnailPath: thumbnail,
            sourceSize: asset.byteSize ?? 0,
            sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt),
            contentHash: nil,
            previewPath: preview
        )])
    }

    /// Counts the recognitions a reader attempts and fails the first `failing` of them with
    /// `error`.
    private final class Recognitions: Sendable {
        private let count = Mutex(0)
        private let failing: Int
        private let error: any Error

        init(failing: Int, with error: any Error) {
            self.failing = failing
            self.error = error
        }

        var attempted: Int {
            count.withLock { $0 }
        }

        func recognize(_: CGImage) throws -> TextReading {
            let attempt = count.withLock {
                $0 += 1
                return $0
            }
            if attempt <= failing {
                throw error
            }
            return TextReading([RecognizedTextLine(text: "OPEN", confidence: 1)])
        }
    }

    /// Gives the red and blue stills decodable stored previews, so each is owed a text reading.
    private func givePreviews(_ catalog: Catalog) async throws {
        for (name, id) in [("red", catalog.red), ("blue", catalog.blue)] {
            let asset = try #require(catalog.assets.first { $0.id == id })
            try Self.writeJPEG(SearchModelTests.solid(red: 0.5, green: 0.5, blue: 0.5), to: catalog.thumbnails.appending(path: "\(name)-preview.jpg"))
            try await enrich(catalog.store, asset, thumbnail: "\(name)-thumb.jpg", preview: "\(name)-preview.jpg")
        }
        #expect(try await catalog.store.backgroundReads.searchTextCandidates(limit: 10).candidates.count == 2)
    }

    // Validates: ENR-028
    /// A text reading that loses Vision's reader for its session's process ends the pass's
    /// reading with every still not read owed, and the retry after the backoff reads them in a
    /// new session: Otos reads text again without a relaunch.
    @Test func aSessionThatEndsIsReplacedAndTheRetryReadsTheRest() async throws {
        let catalog = try await makeCatalog()
        try await givePreviews(catalog)
        let lost = Recognitions(failing: 1, with: SearchReadingTests.readerLostError)
        let reader = SearchTextReader { RecognizingSession(lost.recognize) }
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: Bundle(for: CatalogWindowViewModel.self),
            cutoff: .none, backoff: (.zero, .zero), textReader: reader
        )
        await index.start()
        try await waitUntil { try await catalog.store.backgroundReads.searchTextCandidates(limit: 10).candidates.isEmpty }
        #expect(lost.attempted == 3)
        #expect(await reader.sessionsStarted == 2)
        #expect(await index.retriesScheduled > 0)
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: ENR-028
    /// A recognition that fails about one picture leaves that still owed and the pass reads
    /// the rest; a retry reads it again.
    @Test func aFailedRecognitionStaysOwedAndARetryReadsIt() async throws {
        let catalog = try await makeCatalog()
        try await givePreviews(catalog)
        let once = Recognitions(failing: 1, with: NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError))
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: Bundle(for: CatalogWindowViewModel.self),
            cutoff: .none, backoff: (.zero, .zero), textReader: SearchTextReader { RecognizingSession(once.recognize) }
        )
        await index.start()
        try await waitUntil { try await catalog.store.backgroundReads.searchTextCandidates(limit: 10).candidates.isEmpty }
        #expect(once.attempted == 3)
        #expect(await index.retriesScheduled > 0)
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: ENR-028
    /// The index's shutdown while a text reading is in flight ends that reading's child and
    /// returns once it is gone, and the still being read, like every still not yet read, stays
    /// owed: it is not stamped as holding no text. `cat` stands in for a child mid-reading: it
    /// keeps its output open (as descriptor 3) and never answers, and exits at its input's end.
    @Test func aReadingCutShortByShutdownStaysOwed() async throws {
        let catalog = try await makeCatalog()
        try await givePreviews(catalog)
        let started = Mutex<[Int32]>([])
        let reader = SearchTextReader {
            let child = try SearchTextChild(executable: URL(filePath: "/bin/sh"), arguments: ["-c", "exec cat 3>&1 > /dev/null"])
            started.withLock { $0.append(child.processIdentifier) }
            return child
        }
        defer {
            for pid in started.withLock({ $0 }) {
                kill(pid, SIGKILL)
            }
        }
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: Bundle(for: CatalogWindowViewModel.self),
            cutoff: .none, backoff: (.zero, .zero), textReader: reader
        )
        await index.start()
        let pid = try await waitForValue { started.withLock { $0.first } }

        await index.shutdown()
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(started.withLock { $0.count } == 1)
        #expect(try await catalog.store.backgroundReads.searchTextCandidates(limit: 10).candidates.count == 2)
        await catalog.store.shutdown()
    }

    static func writeJPEG(_ image: CGImage, to url: URL) throws {
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    // Validates: ENR-027
    /// An embedding is written only for the thumbnail it was read from; once written the asset
    /// is no longer owed one and is current.
    @Test func anEmbeddingIsWrittenOnlyForTheThumbnailItWasReadFrom() async throws {
        let catalog = try await makeCatalog()
        let store = catalog.store
        let candidates = try await store.backgroundReads.searchEmbeddingCandidates(limit: 10).candidates
        #expect(Set(candidates.map(\.id)) == [catalog.red, catalog.blue])
        #expect(try await store.owedSearchEmbeddingCount() == 2)
        let red = try #require(candidates.first { $0.id == catalog.red })
        let vector = [Float](repeating: 0.5, count: SearchEmbedding.dimensions)

        let stale = try await store.applySearchEmbeddings([SearchEmbeddingResult(id: red.id, source: "stale", embedding: vector)])
        #expect(stale.isEmpty)
        let written = try await store.applySearchEmbeddings([SearchEmbeddingResult(id: red.id, source: red.source, embedding: vector)])
        #expect(written.map(\.id) == [catalog.red])

        #expect(try await store.backgroundReads.searchEmbeddingCandidates(limit: 10).candidates.map(\.id) == [catalog.blue])
        #expect(try await store.owedSearchEmbeddingCount() == 1)
        let current = try await store.backgroundReads.currentSearchEmbeddings(for: [catalog.red, catalog.blue])
        #expect(current.map(\.id) == [catalog.red])
        #expect(current.first.flatMap { SearchEmbeddingStorage.embedding(from: $0.vector) } == vector)
        #expect(try await store.backgroundReads.currentSearchEmbeddingIDs().ids == [catalog.red])
        await store.shutdown()
    }

    // Validates: ENR-027
    /// A new thumbnail — a changed file, an edit — makes the embedding stale: the asset is
    /// owed one again and its old vector no longer counts.
    @Test func aNewThumbnailMakesTheEmbeddingStale() async throws {
        let catalog = try await makeCatalog()
        let store = catalog.store
        let red = try #require(try await store.backgroundReads.searchEmbeddingCandidates(limit: 10).candidates.first { $0.id == catalog.red })
        _ = try await store.applySearchEmbeddings([
            SearchEmbeddingResult(id: red.id, source: red.source, embedding: [Float](repeating: 1, count: SearchEmbedding.dimensions)),
        ])
        let asset = try #require(catalog.assets.first { $0.id == catalog.red })
        try await enrich(store, asset, thumbnail: "red-thumb-2.jpg")

        #expect(try await store.backgroundReads.currentSearchEmbeddings(for: [catalog.red]).isEmpty)
        #expect(try await Set(store.backgroundReads.searchEmbeddingCandidates(limit: 10).candidates.map(\.id)) == [catalog.red, catalog.blue])
        await store.shutdown()
    }

    // Validates: ENR-027
    /// ADR 0005, "Keyed re-reads": a change that names its rows costs reads of those rows, never of the
    /// library. Once the index has settled, a new thumbnail for one photo is embedded again
    /// through reads by key: no whole-library currency read, no backlog walk and no text
    /// currency read runs for it, however large the library, and the new embedding supersedes
    /// the old one's slot.
    @Test func aChangeThatNamesItsRowsCostsReadsOfThoseRows() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let store = catalog.store
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        await index.start()
        try await waitUntil {
            let embedded = await index.embeddedCount
            let answered = await index.answeredEveryRequest
            return embedded == 2 && answered
        }
        let settled = await index.passesFinished
        func count(_ operation: String) -> Int {
            store.use().connections.holds.filter { $0.operation == operation }.reduce(0) { $0 + $1.count }
        }
        let wholeReads = [
            "currentSearchEmbeddingIDs()", "searchEmbeddingCandidates(after:limit:)", "searchTextCandidates(after:limit:)",
        ]
        var before: [String: Int] = [:]
        for operation in wholeReads {
            before[operation] = count(operation)
        }
        let keyedBefore = count("searchEmbeddingCandidatesByKey")
        let slotsBefore = try #require(await index.vectorFileSlots?.slots)

        try Self.writeJPEG(SearchModelTests.solid(red: 0.9, green: 0.1, blue: 0), to: catalog.thumbnails.appending(path: "red-thumb-2.jpg"))
        let asset = try #require(catalog.assets.first { $0.id == catalog.red })
        try await enrich(store, asset, thumbnail: "red-thumb-2.jpg")
        try await waitUntil {
            let passes = await index.passesFinished
            // Both current again, read by key: the backlog's walk and the index's keyed reads are
            // what this test counts.
            let current = try await store.backgroundReads.currentSearchEmbeddings(for: [catalog.red, catalog.blue])
            let answered = await index.answeredEveryRequest
            return passes > settled && current.count == 2 && answered
        }

        for operation in wholeReads {
            #expect(count(operation) == before[operation], "\(operation) read the library for one named row")
        }
        #expect(count("searchEmbeddingCandidatesByKey") > keyedBefore)
        #expect(await index.wholePasses == 1)
        #expect(await index.embeddedCount == 2)
        #expect(await index.vectorFileSlots?.slots == slotsBefore + 1)
        #expect(try await store.backgroundReads.currentSearchEmbeddings(for: [catalog.red]).count == 1)
        await index.shutdown()
    }

    // Validates: ENR-028
    /// ADR 0048, "Text in the photo": the index's launch pass reads no text reading. A query's
    /// words are matched by the catalog's text index, so the pass that opens the vectors and
    /// reconciles the embeddings visits no row of the readings, of their folded text or of
    /// their words, however many there are; what it owes a reading it finds from the readings'
    /// source index alone. The same query is answered from the index once the catalog is open.
    @Test func theLaunchPassReadsNoTextReading() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let store = catalog.store
        for (name, id) in [("red", catalog.red), ("blue", catalog.blue)] {
            let asset = try #require(catalog.assets.first { $0.id == id })
            try await giveReading(store, asset, preview: "\(name)-preview.heic", text: "Policy \(name == "red" ? "ZQUORX" : "VLIMTAR")")
        }
        try await StatementVisits.counting(on: store) { visits in
            let index = PhotoSearchIndex(
                store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
                bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none, textReader: .readingNoText()
            )
            await index.start()
            try await waitUntil {
                let embedded = await index.embeddedCount
                let answered = await index.answeredEveryRequest
                return embedded == 2 && answered
            }
            let loops = visits.take().byLoop
            #expect(!loops.isEmpty, "the pass's reads were counted")
            let textTables = ["search_text", "sqlite_autoindex_search_text_1", "search_text_folded", "search_text_word"]
            #expect(loops.keys.filter { name in textTables.contains { name == $0 || name.hasPrefix("\($0) ") } }.isEmpty, "\(loops)")
            let query = try await SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self)).englishEncoding(of: "zquorx")
            let matches = try await index.matches(query, facts: nil, among: [catalog.red, catalog.blue])
            #expect((matches.scores?[catalog.red] ?? 0) > PhotoSearchIndex.textMatchScore - 1)
            #expect((matches.scores?[catalog.blue] ?? 0) < PhotoSearchIndex.textMatchScore - 1)
            await index.shutdown()
        }
        await store.shutdown()
    }

    /// ADR 0048, "The first query": the intent to search reads the scope's slots ahead, so the
    /// first query over that scope reuses them, and loads the encoder, which reports it is loaded.
    /// Counts the encoder's loads, and whether each query found it loaded.
    private actor CountingEncoder {
        private(set) var loads = 0
        private(set) var loadedBeforeEncoding: [Bool] = []
        private var loaded = false

        func load() {
            loads += 1
            loaded = true
        }

        func encode(_ request: SearchQueryRequest) -> SearchQueryEncoding {
            loadedBeforeEncoding.append(loaded)
            if !loaded {
                load()
            }
            return SearchQueryReaderTests.encoding(request.text)
        }
    }

    private func indexWithCountingEncoder(_ catalog: Catalog, admission: LoadAdmission) -> (PhotoSearchIndex, CountingEncoder) {
        let encoder = CountingEncoder()
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            queries: SearchQueryReader(prepare: { await encoder.load() }) { await encoder.encode($0) },
            textReader: .readingNoText(), admission: admission
        )
        return (index, encoder)
    }

    // Validates: APP-068
    /// ADR 0048, "The first query": with no intent to search, the window's first grid readies
    /// the first query as the last admitted load, so a query typed at once finds the encoder
    /// loaded and loads nothing itself.
    @Test func theFirstGridReadiesTheFirstQueryAsTheLastLoad() async throws {
        let catalog = try await makeCatalog()
        let admission = LoadAdmission()
        let (index, encoder) = indexWithCountingEncoder(catalog, admission: admission)
        await index.start()
        index.prepareWhenAdmitted()
        try await waitUntil { admission.snapshot.waiting.contains { $0.load == .searchPrepare } }
        #expect(await encoder.loads == 0, "nothing is readied before the first grid")
        admission.open()
        try await waitUntil { await index.preparationsMade == 1 }
        try await waitUntil { await encoder.loads == 1 }

        let dog = SearchQueryRequest(text: "dog")
        _ = await index.queries.status(for: dog)
        try await waitUntil { await index.queries.status(for: dog) == .read(SearchQueryReaderTests.encoding("dog")) }
        #expect(await encoder.loadedBeforeEncoding == [true])
        #expect(await encoder.loads == 1)
        await index.shutdown()
        admission.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: ARC-065
    /// The first grid's readying loads the encoder inside its own turn: while it loads, the
    /// admission runs it and grants no other load beside it.
    @Test func theFirstGridsReadyingLoadsTheEncoderInsideItsTurn() async throws {
        let catalog = try await makeCatalog()
        let admission = LoadAdmission()
        let seenByLoads = Mutex<[LoadAdmissionMachine]>([])
        let prepared = Mutex(false)
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            queries: SearchQueryReader(
                prepare: {
                    seenByLoads.withLock { $0.append(admission.snapshot) }
                    prepared.withLock { $0 = true }
                },
                isPrepared: { prepared.withLock { $0 } },
                admission: admission
            ) { SearchQueryReaderTests.encoding($0.text) },
            textReader: .readingNoText(), admission: admission
        )
        await index.start()
        index.prepareWhenAdmitted()
        try await waitUntil { admission.snapshot.waiting.contains { $0.load == .searchPrepare } }
        admission.open()
        try await waitUntil { await index.preparationsMade == 1 }
        let seen = seenByLoads.withLock { $0 }
        #expect(seen.count == 1)
        #expect(seen.first?.running?.load == .searchPrepare)
        #expect(seen.first?.runningForUser.isEmpty == true)
        await index.shutdown()
        admission.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: APP-068
    /// A shutdown while the admitted preparation waits for its turn starts nothing: the request
    /// withdraws, and opening the admission afterwards grants nothing.
    @Test func aShutdownWhileThePreparationWaitsStartsNothing() async throws {
        let catalog = try await makeCatalog()
        let admission = LoadAdmission()
        let (index, encoder) = indexWithCountingEncoder(catalog, admission: admission)
        await index.start()
        index.prepareWhenAdmitted()
        try await waitUntil { admission.snapshot.waiting.contains { $0.load == .searchPrepare } }

        await index.shutdown()
        try await waitUntil { !admission.snapshot.waiting.contains { $0.load == .searchPrepare } }
        admission.open()
        try await waitUntil { admission.snapshot.running == nil }
        #expect(await index.preparationsMade == 0)
        #expect(await encoder.loads == 0)
        admission.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: APP-068
    /// The intent to search loads the encoder and reads no scope ahead: a query's scope is the
    /// projection's. A query's readings over an unchanged scope and memory read its slots once,
    /// with the first match, so neither the words reading nor the picture's does it again.
    @Test func theIntentToSearchReadiesTheEncoderAndAQueryReadsItsScopeOnce() async throws {
        let catalog = try await makeCatalog()
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        await index.start()
        try await waitUntil {
            let embedded = await index.embeddedCount
            let answered = await index.answeredEveryRequest
            return embedded == 2 && answered
        }
        let read = await index.scopeRowsRead
        index.prepareForSearch()
        try await waitUntil { await index.preparationsMade == 1 }
        try await waitUntil { await index.queries.preparationsLoaded == 1 }
        #expect(await index.scopeRowsRead == read, "the intent reads no scope")
        // The next focus finds the tower prepared and warms it once, a fact the index reports.
        index.prepareForSearch()
        await index.searchIntentReadied()
        #expect(await index.queries.warmsStarted == 1)
        #expect(await index.queries.preparationsLoaded == 1)

        let scope = [catalog.red, catalog.blue]
        let encoder = SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self))
        let words = try #require(try await encoder.wordsReading(SearchQueryRequest(text: "a red picture")))
        _ = try await index.matches(words, facts: nil, among: scope)
        let picture = try await encoder.englishEncoding(of: "a red picture")
        let matches = try await index.matches(picture, facts: nil, among: scope)
        #expect(matches.searchedCount == 2)
        #expect(await index.scopeRowsRead == read + 1, "the query's two readings read its slots once")
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: APP-068
    /// The encoder loads only when asked, and an idle one lets its model go under memory
    /// pressure; the next reading loads it again.
    @Test func theEncoderLoadsWhenAskedAndLetsGoWhenIdle() async throws {
        let encoder = SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self))
        #expect(await !encoder.isLoaded)
        try await encoder.prepare()
        #expect(await encoder.isLoaded)
        await encoder.releaseIfIdle()
        #expect(await !encoder.isLoaded)
        let again = try await encoder.englishEncoding(of: "a dog on a beach")
        #expect(again.embedding?.count == SearchEmbedding.dimensions)
        #expect(await encoder.isLoaded)
    }

    /// Counts the namings of a vector file and holds the one a test chose at `gate`.
    private final class Namings: Sendable {
        private let count = Mutex(0)
        let gate = ArrivalGate()
        private let holding: Int

        /// Holds the `holding`th naming of a file (not of none).
        init(holding: Int) {
            self.holding = holding
        }

        func naming(_ state: SearchVectorFileState?) async {
            guard state != nil else { return }
            let naming = count.withLock {
                $0 += 1
                return $0
            }
            if naming == holding {
                await gate.arrive()
            }
        }
    }

    // Validates: ENR-027
    /// ADR 0032 rule 1: a compaction writes the live slots into a new file while memory keeps
    /// answering from the old one, and memory takes the new file in one step with its revision.
    /// A query answered while the compaction awaits the catalog's naming of the new file reads
    /// the old file's slots; the next query over the same scope is answered from the new file's
    /// slots, never from the old file's slot numbers read against the new file's rows, which
    /// would credit one photo's score to another or run past the smaller file's end.
    @Test func aQueryAfterACompactionReadsTheNewFilesSlots() async throws {
        let catalog = try await makeCatalog(green: true)
        let store = catalog.store
        // Red, blue and green in that order, one a page: slots 0, 1 and 2.
        let captures = ["red.jpg": 2_000_000_000.0, "blue.jpg": 1_900_000_000.0, "green.jpg": 1_800_000_000.0]
        for asset in catalog.assets {
            let name = asset.id.relativePath.rawValue
            try await enrich(
                store, asset, thumbnail: name.replacingOccurrences(of: ".jpg", with: "-thumb.jpg"),
                captured: Date(timeIntervalSince1970: #require(captures[name]))
            )
        }
        let namings = Namings(holding: 2)
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), pageSize: 1, cutoff: .none,
            backoff: (.seconds(86400), .seconds(86400)),
            textReader: .readingNoText(),
            nameVectorFile: { state in
                await namings.naming(state)
                try await store.setSearchVectorFileState(state)
            },
            compactionFloor: 1
        )
        await index.start()
        try await waitUntil {
            let embedded = await index.embeddedCount
            let answered = await index.answeredEveryRequest
            return embedded == 3 && answered
        }
        let query = try await SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self)).englishEncoding(of: "a picture")
        #expect(try await index.matches(query, facts: nil, among: [catalog.blue]).scores.map { Set($0.keys) } == [catalog.blue])

        // Red's thumbnail changes to one that does not decode: its slot dies, a third of the
        // slots, and the compaction that follows writes blue and green into slots 0 and 1.
        let red = try #require(catalog.assets.first { $0.id == catalog.red })
        try Data("not an image".utf8).write(to: catalog.thumbnails.appending(path: "red-thumb-2.jpg"))
        try await enrich(store, red, thumbnail: "red-thumb-2.jpg", captured: Date(timeIntervalSince1970: 2_000_000_000))
        await namings.gate.waitForArrivals(1)

        let during = try await index.matches(query, facts: nil, among: [catalog.blue])
        #expect(during.scores.map { Set($0.keys) } == [catalog.blue])
        let passes = await index.passesFinished
        await namings.gate.open()
        try await waitUntil { await index.passesFinished > passes }
        #expect(await index.vectorFileSlots?.slots == 2)

        let after = try await index.matches(query, facts: nil, among: [catalog.blue])
        #expect(after.indexRevision != during.indexRevision)
        #expect(after.scores.map { Set($0.keys) } == [catalog.blue])
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: ENR-027
    /// A thumbnail that does not decode is no reading: nothing is recorded, it stays owed, and
    /// a pass pages past it, so the newest asset failing does not stop the rest being read.
    @Test func anUndecodableThumbnailStaysOwedAndDoesNotHoldUpTheRest() async throws {
        let catalog = try await makeCatalog(broken: true)
        let store = catalog.store
        let broken = try #require(catalog.assets.first { $0.id.relativePath.rawValue == "broken.jpg" })
        let first = try await store.backgroundReads.searchEmbeddingCandidates(limit: 1)
        #expect(first.candidates.map(\.id) == [broken.id])
        let second = try await store.backgroundReads.searchEmbeddingCandidates(after: first.next, limit: 1)
        #expect(second.candidates.count == 1 && second.candidates.first?.id != broken.id)

        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: Bundle(for: CatalogWindowViewModel.self),
            pageSize: 1, cutoff: .none, backoff: (.seconds(86400), .seconds(86400)),
            textReader: .readingNoText()
        )
        await index.start()
        try await waitUntil { await index.retriesScheduled > 0 }
        #expect(await index.embeddedCount == 2)
        #expect(try await store.backgroundReads.searchEmbeddingCandidates(limit: 10).candidates.map(\.id) == [broken.id])
        #expect(try await store.owedSearchEmbeddingCount() == 1)
        #expect(try await store.windowReads.photoInfoOverlay(for: broken.id)?.sceneLabels == nil)
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: ENR-027
    /// The index reads every thumbnail with the bundled model and answers a query from what
    /// it read: the red picture is the better match for a red one.
    @Test func aReadThatFailedIsRetriedWithoutACatalogChange() async throws {
        let catalog = try await makeCatalog()
        // A bundle whose image model points at nothing until the first pass has failed: the
        // model cannot load, as on a full disk, and the catalog does not change afterwards.
        let real = try #require(Bundle(for: CatalogWindowViewModel.self).resourceURL)
        let temp = try makeTestDirectory()
        let folder = temp.appending(path: "Resources", directoryHint: .isDirectory)
        let later = temp.appending(path: "Later", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
        let model = "SigLIP2Image.mlmodelc"
        for name in try FileManager.default.contentsOfDirectory(atPath: real.path) {
            let target = name == model ? later.appending(path: name) : real.appending(path: name)
            try FileManager.default.createSymbolicLink(at: folder.appending(path: name), withDestinationURL: target)
        }
        let bundle = try #require(Bundle(url: folder))
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle, cutoff: .none,
            backoff: (.zero, .zero),
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        try await waitUntil { await index.retriesScheduled > 0 }
        #expect(await index.embeddedCount == 0)
        try FileManager.default.createSymbolicLink(at: later.appending(path: model), withDestinationURL: real.appending(path: model))
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        #expect(await index.embeddedCount == 2)
        await index.shutdown()
    }

    private static func database(in temp: URL) -> URL {
        temp.appending(path: "Catalog/catalog.sqlite")
    }

    /// Runs `sql` on an on-disk catalog no store has open.
    private static func execute(_ sql: String, on catalog: Catalog) throws {
        let queue = try makeTestDatabaseQueue(path: database(in: catalog.vectors.deletingLastPathComponent()).path(percentEncoded: false))
        try queue.write { try $0.execute(sql: sql) }
        try queue.close()
    }

    /// A store and index over `catalog`'s file, started, after their first pass.
    private func reopen(_ catalog: Catalog) async throws -> (CatalogStore, PhotoSearchIndex) {
        let store = makeTestStore(
            location: .databaseFile(Self.database(in: catalog.vectors.deletingLastPathComponent())),
            stagingContainers: StagingContainers(base: catalog.vectors.deletingLastPathComponent().appending(path: "Staging"))
        )
        try await store.start()
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        await index.start()
        try await waitUntil { await index.passesFinished > 0 }
        return (store, index)
    }

    // Validates: ENR-027
    /// ADR 0048, "The index": a launch with the vector file the catalog names maps it and reads
    /// no stored vector — with every stored vector zeroed, it still tells red from blue — and a
    /// file short of the catalog's count (a crash between a commit and its append) is never
    /// trusted: it is rebuilt from the catalog, under a new name, and the old pair is removed.
    @Test func aCurrentFileIsMappedAndOneShortOfTheCatalogsCountIsRebuilt() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let query = try await SearchQueryEncoder(bundle: bundle).englishEncoding(of: "a red picture")
        let first = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle, cutoff: .none,
            textReader: .readingNoText()
        )
        let changes = await first.changes()
        await first.start()
        for await _ in changes where await first.embeddedCount == 2 {
            break
        }
        #expect(await first.loadedFrom == .rebuilt)
        let built = try #require(await first.vectorFileSlots)
        #expect(built.slots == 2)
        await first.shutdown()
        await catalog.store.shutdown()

        try Self.execute("UPDATE search_embedding SET embedding = zeroblob(\(SearchEmbedding.dimensions * 4))", on: catalog)
        let (store, mapped) = try await reopen(catalog)
        #expect(await mapped.loadedFrom == .file)
        #expect(await mapped.vectorFileSlots?.id == built.id)
        let fromFile = try await mapped.matches(query, facts: nil, among: [catalog.red, catalog.blue])
        #expect(try #require(fromFile.scores?[catalog.red]) > #require(fromFile.scores?[catalog.blue]))
        await mapped.shutdown()
        await store.shutdown()

        try Self.execute(SearchVectorFileState.addSlotsSQL.replacingOccurrences(of: "?", with: "1"), on: catalog)
        let (rebuiltStore, rebuilt) = try await reopen(catalog)
        #expect(await rebuilt.loadedFrom == .rebuilt)
        let replaced = try #require(await rebuilt.vectorFileSlots)
        #expect(replaced.id != built.id && replaced.slots == 2)
        // Rebuilt from the zeroed rows: nothing tells red from blue now.
        let fromCatalog = try await rebuilt.matches(query, facts: nil, among: [catalog.red, catalog.blue])
        #expect(fromCatalog.scores?[catalog.red] == 0 && fromCatalog.scores?[catalog.blue] == 0)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: catalog.vectors.path(percentEncoded: false)))
        let urls = SearchVectorFormat.urls(directory: catalog.vectors, id: replaced.id)
        #expect(names == [urls.vectors.lastPathComponent, urls.keys.lastPathComponent])
        await rebuilt.shutdown()
        await rebuiltStore.shutdown()
    }

    /// A torn file — a header byte changed, or vectors cut short — is rebuilt, never read.
    /// The free space a test's volume reports: plenty until `fill(after:)`, then none once the
    /// given number of further answers have been given.
    private final class Space: Sendable {
        private let roomLeft = Mutex<Int?>(nil)

        /// After `answers` more answers of plenty, the volume is at the floor.
        func fill(after answers: Int) {
            roomLeft.withLock { $0 = answers }
        }

        func clear() {
            roomLeft.withLock { $0 = nil }
        }

        func available(_: URL) -> Int64? {
            roomLeft.withLock { left in
                guard let remaining = left else { return Int64.max / 2 }
                left = max(remaining - 1, 0)
                return remaining > 0 ? Int64.max / 2 : 0
            }
        }
    }

    // Validates: ENR-027
    /// ADR 0027: the floor is asked before the catalog commits slots, never after. A disk that
    /// reaches the floor between the ask and the file's write leaves the write to go ahead: the
    /// catalog and the file agree, the index keeps its file and the new embedding is in it,
    /// and search is never emptied by a rebuild the full disk then refuses.
    @Test func aDiskThatFillsAfterTheCommitKeepsTheIndex() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let space = Space()
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none, backoff: (.seconds(86400), .seconds(86400)),
            textReader: .readingNoText(),
            availableBytes: space.available
        )
        await index.start()
        try await waitUntil {
            let embedded = await index.embeddedCount
            let answered = await index.answeredEveryRequest
            return embedded == 2 && answered
        }
        let before = try #require(await index.vectorFileSlots)
        let settled = await index.passesFinished

        // Red gets a new thumbnail; the pass asks the floor once, before it commits, and the
        // disk is full from then on.
        space.fill(after: 1)
        try Self.writeJPEG(SearchModelTests.solid(red: 0.9, green: 0.1, blue: 0), to: catalog.thumbnails.appending(path: "red-thumb-2.jpg"))
        let red = try #require(catalog.assets.first { $0.id == catalog.red })
        try await enrich(catalog.store, red, thumbnail: "red-thumb-2.jpg")
        try await waitUntil {
            let passes = await index.passesFinished
            let answered = await index.answeredEveryRequest
            return passes > settled && answered
        }

        #expect(try await catalog.store.owedSearchEmbeddingCount() == 0)
        #expect(await index.embeddedCount == 2)
        #expect(await index.vectorFileSlots?.id == before.id)
        #expect(await index.vectorFileSlots?.slots == before.slots + 1)
        #expect(try await catalog.store.backgroundReads.searchVectorFileState() == SearchVectorFileState(id: before.id, slots: before.slots + 1))
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: ENR-027
    /// A rebuild the floor refuses removes only its own file: the one the catalog names stays
    /// on the disk until a replacement is complete, and the retry once there is room builds it.
    @Test func aRebuildTheFloorRefusesLeavesTheOldFile() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let first = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        let changes = await first.changes()
        await first.start()
        for await _ in changes where await first.embeddedCount == 2 {
            break
        }
        await first.shutdown()
        await catalog.store.shutdown()
        try Self.execute(SearchVectorFileState.addSlotsSQL.replacingOccurrences(of: "?", with: "1"), on: catalog)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: catalog.vectors.path(percentEncoded: false)))

        let store = makeTestStore(
            location: .databaseFile(Self.database(in: catalog.vectors.deletingLastPathComponent())),
            stagingContainers: StagingContainers(base: catalog.vectors.deletingLastPathComponent().appending(path: "Staging"))
        )
        try await store.start()
        let space = Space()
        space.fill(after: 0)
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none, backoff: (.seconds(86400), .seconds(86400)),
            textReader: .readingNoText(),
            availableBytes: space.available
        )
        await index.start()
        try await waitUntil { await index.retriesScheduled > 0 }
        #expect(await index.loadedFrom == nil)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: catalog.vectors.path(percentEncoded: false))) == names)

        // Room again, and a change asks for a pass: it builds the file.
        space.clear()
        try await giveRedANewThumbnail(store, catalog)
        try await waitUntil {
            let from = await index.loadedFrom
            let embedded = await index.embeddedCount
            return from == .rebuilt && embedded == 2
        }
        #expect(await index.embeddedCount == 2)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: catalog.vectors.path(percentEncoded: false))).isDisjoint(with: names))
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: ENR-027
    /// A file pair a crash left beside the current one (a compaction or a build cut short) is
    /// removed when the current one opens, and a second index over the same folder — another
    /// Otos over the same Application Support — writes nothing there until the first lets go.
    @Test func leftoversGoAtOpenAndASecondWriterWaitsForTheFolder() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let first = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        let changes = await first.changes()
        await first.start()
        for await _ in changes where await first.embeddedCount == 2 {
            break
        }
        let built = try #require(await first.vectorFileSlots)
        await first.shutdown()
        await catalog.store.shutdown()
        let leftover = SearchVectorFormat.urls(directory: catalog.vectors, id: UUID())
        try Data("cut short".utf8).write(to: leftover.vectors)
        try Data("cut short".utf8).write(to: leftover.keys)

        let (store, mapped) = try await reopen(catalog)
        #expect(await mapped.loadedFrom == .file)
        let current = SearchVectorFormat.urls(directory: catalog.vectors, id: built.id)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: catalog.vectors.path(percentEncoded: false)))
            == [current.vectors.lastPathComponent, current.keys.lastPathComponent])

        let second = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none, backoff: (.seconds(86400), .seconds(86400)),
            textReader: .readingNoText()
        )
        await second.start()
        try await waitUntil { await second.retriesScheduled > 0 }
        #expect(await second.loadedFrom == nil)

        // The first lets the folder go; the next change the second hears loads it.
        await mapped.shutdown()
        try await giveRedANewThumbnail(store, catalog)
        try await waitUntil {
            let from = await second.loadedFrom
            let embedded = await second.embeddedCount
            return from == .file && embedded == 2
        }
        await second.shutdown()
        await store.shutdown()
    }

    /// Gives the red still a new decodable thumbnail: a change a search pass reads.
    private func giveRedANewThumbnail(_ store: CatalogStore, _ catalog: Catalog) async throws {
        try Self.writeJPEG(SearchModelTests.solid(red: 0.8, green: 0, blue: 0.1), to: catalog.thumbnails.appending(path: "red-thumb-3.jpg"))
        let red = try #require(catalog.assets.first { $0.id == catalog.red })
        try await enrich(store, red, thumbnail: "red-thumb-3.jpg")
    }

    // Validates: ENR-027
    @Test func aTornFileIsRebuilt() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let first = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        let changes = await first.changes()
        await first.start()
        for await _ in changes where await first.embeddedCount == 2 {
            break
        }
        let built = try #require(await first.vectorFileSlots)
        await first.shutdown()
        await catalog.store.shutdown()

        let vectors = SearchVectorFormat.urls(directory: catalog.vectors, id: built.id).vectors
        let handle = try FileHandle(forWritingTo: vectors)
        try handle.truncate(atOffset: UInt64(SearchVectorFormat.vectorsLength(slots: 2) - 100))
        try handle.close()
        let (store, index) = try await reopen(catalog)
        #expect(await index.loadedFrom == .rebuilt)
        #expect(await index.embeddedCount == 2)
        #expect(await index.vectorFileSlots?.id != built.id)
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: ENR-027
    @Test func theIndexEmbedsThumbnailsAndRanksAQuery() async throws {
        let catalog = try await makeCatalog()
        let index = PhotoSearchIndex(
            store: catalog.store,
            thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self),
            cutoff: .none,
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }

        let query = try await SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self)).englishEncoding(of: "a red picture")
        let matches = try await index.matches(query, facts: nil, among: [catalog.red, catalog.blue])
        #expect(matches.searchedCount == 2)
        let red = try #require(matches.scores?[catalog.red])
        let blue = try #require(matches.scores?[catalog.blue])
        #expect(red > blue)
        #expect(try await catalog.store.owedSearchEmbeddingCount() == 0)
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: APP-068
    /// The cut follows the best match in the scope searched, not in the library: a scope whose
    /// best photo scores below the library's best still shows it.
    @Test func theCutFollowsTheBestMatchInTheScope() async throws {
        let catalog = try await makeCatalog()
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: Bundle(for: CatalogWindowViewModel.self),
            cutoff: SearchCutoff(floor: -1, margin: 0.0001),
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let query = try await SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self)).englishEncoding(of: "a red picture")
        #expect(try await index.matches(query, facts: nil, among: [catalog.red, catalog.blue]).scores.map { Set($0.keys) } == [catalog.red])
        let blueOnly = try await index.matches(query, facts: nil, among: [catalog.blue])
        #expect(blueOnly.scores.map { Set($0.keys) } == [catalog.blue])
        #expect(blueOnly.searchedCount == 1)
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: APP-068
    /// A descriptor's search narrows the published grid to what the index matches; a
    /// search that matches nothing says so; ending it shows the whole scope again.
    @Test func aSearchNarrowsThePublishedGrid() async throws {
        let catalog = try await makeCatalog()
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        // Read as English: the window's path is under test, not the Mac's recogniser.
        let encoder = SearchQueryEncoder(bundle: bundle)
        let english: SearchQueryReader.Encode = { try await encoder.englishEncoding(of: $0.text) }
        // A margin this small keeps only the best photo.
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: -1, margin: 0.0001), queries: SearchQueryReader(encode: english),
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: catalog.store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        let red = catalog.red, blueID = catalog.blue
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }

        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a red picture")))
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [red] }
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a blue picture")))
        let blue = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [blueID] }.last
        #expect(blue?.mediaGrid.dayBuckets.isEmpty == true)

        // One index writes the vector folder at a time (`SearchVectorDirectoryClaim`): the
        // first lets it go before the second takes over the window.
        await index.shutdown()
        let nothing = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: 2, margin: 0), queries: SearchQueryReader(encode: english),
            textReader: .readingNoText()
        )
        let nothingChanges = await nothing.changes()
        await nothing.start()
        for await _ in nothingChanges where await nothing.embeddedCount == 2 {
            break
        }
        await projection.attachSearchIndex(nothing)
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a dog")))
        let empty = await recorder.waitForValues {
            $0.last?.mediaEmptyState == .noSearchResults("a dog", stillReading: 0)
        }.last
        #expect(empty?.mediaGrid.orderedAssetIDs.isEmpty == true)

        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia))
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 && $0.last?.queryDescriptor.search == nil }
        await nothing.shutdown()
        await catalog.store.shutdown()
    }

    /// A window showing "a red picture" over the red and blue library, settled: the grid shows
    /// the red one and no pass is owed.
    private struct ShownSearch {
        let catalog: Catalog
        let index: PhotoSearchIndex
        let projection: CatalogProjection
        let recorder: AsyncValueRecorder<CatalogWindowState>
        let recording: Task<Void, Never>

        func tearDown() async {
            recording.cancel()
            await index.shutdown()
            await catalog.store.shutdown()
        }
    }

    private func showRedSearch() async throws -> ShownSearch {
        let catalog = try await makeCatalog()
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let english: SearchQueryReader.Encode = { try await encoder.englishEncoding(of: $0.text) }
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: -1, margin: 0.0001), queries: SearchQueryReader(encode: english),
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(
            store: catalog.store,
            initialDescriptor: CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a red picture"))
        )
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        let red = catalog.red
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [red] }
        _ = try await waitForProjectionQuiescence(projection, recordedBy: recorder)
        return ShownSearch(catalog: catalog, index: index, projection: projection, recorder: recorder, recording: recording)
    }

    // Validates: ARC-022
    /// A search narrows the order after it is read, so typing another search and clearing it
    /// read no order: the order read for the scope answers every search over it. On the
    /// reference catalog each search and its clear read the 164,762-row order again.
    @Test func aSearchAndItsClearReadNoOrder() async throws {
        let shown = try await showRedSearch()
        let projection = shown.projection
        let ordered = await projection.orderQueryCount

        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a blue picture")))
        _ = await shown.recorder.waitForValues {
            $0.last?.queryDescriptor.search?.text == "a blue picture" && $0.last?.searchPhase == .read
        }
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia))
        _ = await shown.recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }
        try await waitForProjectionQuiescence(projection)

        #expect(await projection.orderQueryCount == ordered)
        await shown.tearDown()
    }

    // Validates: ARC-018
    /// A lap that takes up only a fact the search does not read — a choice the user made,
    /// which reads the order again — publishes from the answer it holds: the index is not
    /// asked to match again.
    @Test func aLapWithFactsTheSearchDoesNotReadMatchesNothingAgain() async throws {
        let shown = try await showRedSearch()
        let projection = shown.projection
        let matched = await projection.searchMatchCount
        let ordered = await projection.orderQueryCount
        let revision = await shown.index.revision
        let refreshed = await shown.recorder.snapshot().last?.mediaGrid.detailRefreshGeneration ?? 0

        _ = try await shown.catalog.store.setMediaChoice(.liked, for: [shown.catalog.blue])
        let lap = await shown.recorder.waitForValues { ($0.last?.mediaGrid.detailRefreshGeneration ?? 0) > refreshed }.last
        try await waitForProjectionQuiescence(projection)

        #expect(lap?.mediaGrid.orderedAssetIDs == [shown.catalog.red])
        #expect(await projection.orderQueryCount > ordered)
        #expect(await shown.index.revision == revision)
        #expect(await projection.searchMatchCount == matched)
        await shown.tearDown()
    }

    // Validates: ARC-018
    /// A new thumbnail moves what the index holds: the red photo's embedding is stale and read
    /// again, its revision moves, and the window asks the index to match again.
    @Test func aLapAfterTheIndexMovedMatchesAgain() async throws {
        let shown = try await showRedSearch()
        let projection = shown.projection
        let matched = await projection.searchMatchCount
        let revision = await shown.index.revision
        let red = try #require(shown.catalog.assets.first { $0.id == shown.catalog.red })

        try Self.writeJPEG(
            SearchModelTests.solid(red: 0.9, green: 0, blue: 0),
            to: shown.catalog.thumbnails.appending(path: "red-thumb-2.jpg")
        )
        try await enrich(shown.catalog.store, red, thumbnail: "red-thumb-2.jpg")
        try await waitUntil { await projection.searchMatchCount > matched }

        #expect(await shown.index.revision > revision)
        let redID = shown.catalog.red
        _ = await shown.recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [redID] }
        await shown.tearDown()
    }

    // Validates: APP-068
    /// A query being read (here a wedged Translation, held at its suspension) keeps what the
    /// window shows and says it is searching, for as long as the reading lasts: a filter change
    /// delivered while it is held publishes nothing else, never the scope unsearched; ending
    /// the search publishes the whole scope at once; and the answer goes out when the reading
    /// ends.
    /// ADR 0048: a query whose full reading waits on Translation shows its reading as typed at
    /// once, still searching, and the full reading replaces it when it ends: two publications,
    /// in that order, and never an empty grid between them. An English query, which has no
    /// first reading, publishes its matches once.
    @Test func aTranslatedQueryShowsItsFirstReadingThenItsFullOne() async throws {
        let catalog = try await makeCatalog()
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let (gate, open) = AsyncStream<Void>.makeStream()
        // "järvi" stands for a query Translation reads: as typed it finds the blue picture, and
        // its full reading, held until the test opens the gate, the red one.
        let reader = SearchQueryReader(first: { request in
            request.text == "järvi" ? try await encoder.englishEncoding(of: "a blue picture", shown: request.text) : nil
        }) { request in
            guard request.text == "järvi" else { return try await encoder.englishEncoding(of: request.text) }
            for await _ in gate {
                break
            }
            return try await encoder.englishEncoding(of: "a red picture", shown: request.text)
        }
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: -1, margin: 0.0001), queries: reader,
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: catalog.store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        let red = catalog.red, blue = catalog.blue
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }

        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "järvi")))
        let firstShown = await recorder.waitForValues {
            $0.last?.mediaGrid.orderedAssetIDs == [blue] && $0.last?.searchPhase == .refining
        }
        open.yield()
        let fullShown = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [red] && $0.last?.searchPhase == .read }
        for state in fullShown[firstShown.count - 1 ..< fullShown.count] {
            #expect(!state.mediaGrid.orderedAssetIDs.isEmpty, "the grid emptied between the two readings")
        }
        #expect(await reader.firstReadings == 1)

        let before = await recorder.count()
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a blue picture")))
        let english = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [blue] && $0.last?.searchPhase == .read }
        let shown = english[before...].filter { $0.mediaGrid.orderedAssetIDs == [blue] }
        #expect(shown.allSatisfy { $0.searchPhase == .read })
        #expect(await reader.firstReadings == 1)
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: APP-068
    @Test func aQueryBeingReadKeepsWhatTheWindowShowsAndSaysSo() async throws {
        let catalog = try await makeCatalog()
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let reader = SearchQueryReader { request in
            if request.text == "järvi" {
                for await _ in gate {
                    break
                }
            }
            return try await encoder.englishEncoding(of: request.text)
        }
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: -1, margin: 0.0001), queries: reader,
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: catalog.store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        let red = catalog.red
        let lake = CatalogSearch(text: "järvi")
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a red picture")))
        let answered = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [red] }
        #expect(answered.last?.searchPhase == .read)

        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: lake))
        let marked = await recorder.waitForValues { $0.last?.searchPhase == .reading }
        let firstMark = marked.count - 1
        #expect(marked.last?.mediaGrid.orderedAssetIDs == [red])
        // Delivered while the reading is held at its suspension.
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(
            scope: .allMedia, filter: MediaFilter(kinds: [.image]), search: lake
        ))
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, filter: MediaFilter(kinds: [.image])))
        let ended = await recorder.waitForValues { $0.last?.queryDescriptor.search == nil }
        #expect(ended.last?.mediaGrid.orderedAssetIDs.count == 2)
        #expect(ended.last?.searchPhase == nil)
        for state in ended[firstMark ..< ended.count - 1] {
            #expect(state.searchPhase == .reading)
            #expect(state.mediaGrid.orderedAssetIDs == [red])
        }

        // Searched again while the first reading is still held: the whole scope shown is kept.
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(
            scope: .allMedia, filter: MediaFilter(kinds: [.image]), search: lake
        ))
        let remarked = await recorder.waitForValues { $0.last?.searchPhase == .reading && $0.last?.queryDescriptor.search == nil }
        let secondMark = remarked.count - 1
        #expect(remarked.last?.mediaGrid.orderedAssetIDs.count == 2)
        open.yield()
        open.finish()
        let read = await recorder.waitForValues { $0.last?.searchPhase == .read && $0.last?.queryDescriptor.search == lake }
        for state in read[secondMark ..< read.count - 1] {
            #expect(state.searchPhase == .reading)
        }
        await index.shutdown()
        await catalog.store.shutdown()
    }

    /// A Translation that fails until the test lets it succeed.
    private actor ReadingFailure {
        private(set) var failing = true

        func stop() {
            failing = false
        }
    }

    // Validates: APP-068
    /// A query whose reading fails is never answered with the scope unsearched: the grid holds
    /// the empty state that says the search could not be made, and the answer replaces it when
    /// a retry reads the query.
    @Test func aQueryThatCannotBeReadSaysSoAndNeverShowsTheScopeUnsearched() async throws {
        let catalog = try await makeCatalog()
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let failure = ReadingFailure()
        let reader = SearchQueryReader(backoff: (.zero, .zero)) { request in
            if await failure.failing {
                throw CocoaError(.featureUnsupported)
            }
            return try await encoder.englishEncoding(of: request.text)
        }
        let index = PhotoSearchIndex(
            store: catalog.store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: -1, margin: 0.0001), queries: reader,
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: catalog.store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }

        let red = CatalogSearch(text: "a red picture")
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: red))
        let failed = await recorder.waitForValues { $0.last?.searchPhase == .failed }.last
        #expect(failed?.mediaEmptyState == .searchFailed("a red picture"))
        #expect(failed?.mediaGrid.orderedAssetIDs.isEmpty == true)

        await failure.stop()
        let read = await recorder.waitForValues { $0.last?.searchPhase == .read }
        #expect(read.last?.mediaGrid.orderedAssetIDs == [catalog.red])
        for state in read where state.queryDescriptor.search == red {
            #expect(state.searchPhase != nil)
            #expect(state.searchPhase == .read || state.mediaGrid.orderedAssetIDs.isEmpty)
        }
        await index.shutdown()
        await catalog.store.shutdown()
    }

    // Validates: APP-074
    /// A query about words puts the photo whose text holds them first; the picture alone
    /// would not find it.
    @Test func aWordQueryRanksThePhotoHoldingTheWordFirst() async throws {
        let catalog = try await makeCatalog()
        let store = catalog.store
        let blue = try #require(catalog.assets.first { $0.id == catalog.blue })
        _ = await store.applyEnrichmentBatch([EnrichmentResult(
            id: blue.id, metadata: AssetMetadata(), enrichedKind: .image, thumbnailPath: "blue-thumb.jpg",
            sourceSize: blue.byteSize ?? 0, sourceMTimeSeconds: MediaAsset.mtimeSeconds(blue.contentModifiedAt), contentHash: nil,
            previewPath: "blue-preview.heic"
        )])
        let candidate = try #require(try await store.backgroundReads.searchTextCandidates(limit: 10).candidates.first { $0.id == catalog.blue })
        _ = try await store.applySearchTexts([SearchTextResult(
            id: blue.id, source: candidate.source, reading: TextReading([RecognizedTextLine(text: "Proof of Insurance", confidence: 1)])
        )])
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let query = try await SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self)).englishEncoding(of: "insurance")
        let matches = try await index.matches(query, facts: nil, among: [catalog.red, catalog.blue])
        let scores = try #require(matches.scores)
        #expect(try #require(scores[catalog.blue]) > PhotoSearchIndex.textMatchScore - 1)
        #expect(try #require(scores[catalog.blue]) > (scores[catalog.red] ?? -1))
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: APP-068
    /// ADR 0048, "The words first": the words reading is made with no text tower loaded, and
    /// matches only the photo showing its words: the picture it has not read narrows to them,
    /// never to every photo.
    @Test func theWordsReadingMatchesOnlyThePhotosShowingItsWordsWithNoTowerLoaded() async throws {
        let catalog = try await makeCatalog()
        let store = catalog.store
        let blue = try #require(catalog.assets.first { $0.id == catalog.blue })
        try await giveReading(store, blue, preview: "blue-preview.heic", text: "Proof of Insurance")
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors,
            bundle: Bundle(for: CatalogWindowViewModel.self), cutoff: .none,
            textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let encoder = SearchQueryEncoder(bundle: Bundle(for: CatalogWindowViewModel.self))
        let words = try #require(try await encoder.wordsReading(SearchQueryRequest(text: "insurance")))
        #expect(words.picture == .unread)
        #expect(await !encoder.isLoaded, "the words reading asks the text tower nothing")
        let matches = try await index.matches(words, facts: nil, among: [catalog.red, catalog.blue])
        #expect(matches.scores == [catalog.blue: PhotoSearchIndex.textMatchScore])
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: APP-068
    /// ADR 0048, the first search while the text tower loads: a query typed while the first
    /// grid's readying holds the tower's load at its suspension publishes the photo showing its
    /// words at once, still searching, and the picture's answer when the load is let go: the
    /// first publication never waits on the load, and the grid never empties between them.
    @Test func aQueryTypedWhileTheTowerLoadsShowsItsWordsFirst() async throws {
        let catalog = try await makeCatalog()
        let store = catalog.store
        let blue = try #require(catalog.assets.first { $0.id == catalog.blue })
        try await giveReading(store, blue, preview: "blue-preview.heic", text: "Proof of Insurance")
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let load = ArrivalGate()
        let prepared = Mutex(false)
        let encodings = Mutex(0)
        let reader = SearchQueryReader(
            words: { try await encoder.wordsReading($0) },
            prepare: {
                await load.arrive()
                prepared.withLock { $0 = true }
            },
            isPrepared: { prepared.withLock { $0 } }
        ) { request in
            encodings.withLock { $0 += 1 }
            return try await encoder.englishEncoding(of: request.text)
        }
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: -1, margin: 0.0001), queries: reader, textReader: .readingNoText()
        )
        let changes = await index.changes()
        await index.start()
        for await _ in changes where await index.embeddedCount == 2 {
            break
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }

        // The first grid's readying: its load is held at its suspension.
        let readying = Task { await reader.prepareWhileAdmitted() }
        await load.waitForArrivals(1)
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "insurance")))
        let wordsShown = await recorder.waitForValues {
            $0.last?.mediaGrid.orderedAssetIDs == [catalog.blue] && $0.last?.searchPhase == .refining
        }
        #expect(!prepared.withLock { $0 }, "the words were published while the load was held")
        #expect(encodings.withLock { $0 } == 0)
        #expect(await reader.wordsReadings == 1)

        await load.open()
        await readying.value
        let pictureShown = await recorder.waitForValues {
            $0.last?.mediaGrid.orderedAssetIDs.contains(catalog.blue) == true && $0.last?.searchPhase == .read
        }
        for state in pictureShown[wordsShown.count - 1 ..< pictureShown.count] {
            #expect(!state.mediaGrid.orderedAssetIDs.isEmpty, "the grid emptied between the two readings")
        }
        #expect(encodings.withLock { $0 } == 1)
        #expect(await reader.preparationsLoaded == 1)
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: APP-068
    /// ADR 0048, the first search of a session: a query typed while the text tower loads and
    /// the index's first pass is still at its vectors (here the build of the file, held as it
    /// names it) publishes the photo whose words match at once, still searching. The words are
    /// matched by the catalog's text index, which the index's pass never loads, so the words
    /// reading finds them whatever the embedding side still owes.
    @Test func aQueryTypedBeforeTheVectorsAreInShowsThePhotosShowingItsWords() async throws {
        let catalog = try await makeCatalog()
        let store = catalog.store
        let blue = try #require(catalog.assets.first { $0.id == catalog.blue })
        try await giveReading(store, blue, preview: "blue-preview.heic", text: "Proof of Insurance")
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let load = ArrivalGate(), naming = ArrivalGate()
        let prepared = Mutex(false)
        let reader = SearchQueryReader(
            words: { try await encoder.wordsReading($0) },
            prepare: {
                await load.arrive()
                prepared.withLock { $0 = true }
            },
            isPrepared: { prepared.withLock { $0 } }
        ) { try await encoder.englishEncoding(of: $0.text) }
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: .none, queries: reader, textReader: .readingNoText(),
            nameVectorFile: { state in
                await naming.arrive()
                try await store.setSearchVectorFileState(state)
            }
        )
        await index.start()
        // The first pass builds the vector file (none is current) and is held as it names it.
        await naming.waitForArrivals(1)
        #expect(await index.embeddedCount == 0)

        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        let unsearched = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "insurance")))
        let shown = await recorder.waitForValues { $0.last?.searchPhase == .refining }
        let answered = shown[unsearched.count...].filter { $0.searchPhase != nil && $0.searchPhase != .reading }
        #expect(answered.count == 1, "one publication answers the words reading")
        #expect(answered.first?.mediaGrid.orderedAssetIDs == [catalog.blue])
        #expect(await reader.wordsReadings == 1)
        #expect(await load.arrivalCount == 1, "the tower's load is held")
        #expect(await naming.arrivalCount == 1, "the vector file's build is held")

        await load.open()
        await naming.open()
        await index.shutdown()
        await store.shutdown()
    }

    // Validates: APP-068
    /// A words reading that matches nothing is no answer: the pass that matched it publishes
    /// nothing and reads nothing more, not the count of photos search has not read, which an
    /// empty answer shows and which took 1.1 s on the reference catalog.
    @Test func aWordsReadingThatMatchesNothingReadsNoOwedCount() async throws {
        let catalog = try await makeCatalog(onDisk: true)
        let store = catalog.store
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let load = ArrivalGate()
        let prepared = Mutex(false)
        let reader = SearchQueryReader(
            words: { try await encoder.wordsReading($0) },
            prepare: {
                await load.arrive()
                prepared.withLock { $0 = true }
            },
            isPrepared: { prepared.withLock { $0 } }
        ) { try await encoder.englishEncoding(of: $0.text) }
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: .none, queries: reader, textReader: .readingNoText()
        )
        await index.start()
        try await waitUntil {
            let embedded = await index.embeddedCount
            let answered = await index.answeredEveryRequest
            return embedded == 2 && answered
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        let unsearched = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }
        func unreadCounts() -> Int {
            store.use().connections.holds.filter { $0.operation.hasPrefix("assetsWithNoThumbnailComing") }.reduce(0) { $0 + $1.count }
        }
        let before = unreadCounts()

        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "zebra")))
        // The words reading is matched while the load is held; then the load ends, and the
        // picture's answer (every photo, with no cut) is published by the pass after it.
        try await waitUntil { await projection.searchMatchCount == 1 }
        #expect(await reader.wordsReadings == 1)
        await load.open()
        let states = await recorder.waitForValues { $0.last?.searchPhase == .read }
        #expect(await projection.searchMatchCount == 2)
        #expect(unreadCounts() == before, "no pass read what search has not read")
        #expect(states[unsearched.count...].allSatisfy { $0.mediaGrid.orderedAssetIDs.count == 2 }, "the grid kept what it showed")

        await index.shutdown()
        await store.shutdown()
    }

    // Validates: APP-068
    /// DES-108, ADR 0048: an answer that matches nothing says how many of the scope's photos
    /// search has not read yet — one whose thumbnail does not decode, still owed — and not the
    /// one that will get no thumbnail, which search never reads. The index knows the first of
    /// the scope it just searched; the one read made visits only the rows with no thumbnail
    /// coming. No count of the whole scope is read: neither its cataloged count nor its
    /// unfiltered one, which only the other empty states are told by (1.05 s for both at
    /// 160,000 photos).
    @Test func anEmptyAnswerReadsNoCountOfTheWholeScope() async throws {
        let catalog = try await makeCatalog(broken: true, green: true, onDisk: true)
        let store = catalog.store
        let green = try #require(catalog.assets.first { $0.id.relativePath.rawValue == "green.jpg" })
        let broken = try #require(catalog.assets.first { $0.id.relativePath.rawValue == "broken.jpg" })
        // Rendering ran and found no thumbnail.
        try await enrich(store, green, thumbnail: nil)
        #expect(try await store.windowReads.assetsWithNoThumbnailComing() == [green.id])
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            // No photo scores above the floor: every answer is empty.
            cutoff: SearchCutoff(floor: 2, margin: 0),
            backoff: (.seconds(86400), .seconds(86400)),
            queries: SearchQueryReader { try await encoder.englishEncoding(of: $0.text) },
            textReader: .readingNoText()
        )
        await index.start()
        try await waitUntil {
            let embedded = await index.embeddedCount
            let retries = await index.retriesScheduled
            return embedded == 2 && retries > 0
        }
        #expect(try await store.backgroundReads.searchEmbeddingCandidates(limit: 10).candidates.map(\.id) == [broken.id])
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 4 }
        func reads(_ operation: String) -> Int {
            store.use().connections.holds.filter { $0.operation.hasPrefix(operation) }.reduce(0) { $0 + $1.count }
        }
        let wholeScopeCounts = ["catalogedAssetCount", "visibleAssetCount"]
        let before = wholeScopeCounts.map(reads)
        let neverReadBefore = reads("assetsWithNoThumbnailComing")

        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "a dog")))
        let empty = await recorder.waitForValues { $0.last?.searchPhase == .read }.last
        #expect(empty?.mediaGrid.orderedAssetIDs.isEmpty == true)
        #expect(empty?.mediaEmptyState == .noSearchResults("a dog", stillReading: 1))
        #expect(wholeScopeCounts.map(reads) == before, "an empty answer read a count of the whole scope")
        #expect(reads("assetsWithNoThumbnailComing") > neverReadBefore)

        await index.shutdown()
        await store.shutdown()
    }

    // Validates: ENR-028
    /// ADR 0048, "Text in the photo": a search shown follows the catalog's text readings as
    /// they are written. A reading written while the search is shown joins its answer, and one
    /// whose preview changes (stale until it is read again) leaves it: the held answer is not reused once a kind of fact the text match reads moved
    /// (`CatalogChangedFacts.searchTextInputs`).
    @Test func aShownSearchFollowsTheTextReadingsAsTheyAreWritten() async throws {
        let catalog = try await makeCatalog()
        let store = catalog.store
        let bundle = Bundle(for: CatalogWindowViewModel.self)
        let encoder = SearchQueryEncoder(bundle: bundle)
        let reader = SearchQueryReader(
            words: { try await encoder.wordsReading($0) }, prepare: {}, isPrepared: { true }
        ) { try await encoder.englishEncoding(of: $0.text) }
        let index = PhotoSearchIndex(
            store: store, thumbnailDirectory: catalog.thumbnails, vectorDirectory: catalog.vectors, bundle: bundle,
            cutoff: SearchCutoff(floor: 10, margin: 0), queries: reader, textReader: .readingNoText()
        )
        await index.start()
        try await waitUntil {
            let embedded = await index.embeddedCount
            let answered = await index.answeredEveryRequest
            return embedded == 2 && answered
        }
        let projection = CatalogProjection(volumeCapacity: ampleVolumeCapacity, cadence: .milliseconds(10))
        await projection.attachSearchIndex(index)
        let stream = await projection.states(store: store, initialDescriptor: .default)
        let recorder = AsyncValueRecorder<CatalogWindowState>()
        let recording = Task {
            for await state in stream {
                await recorder.append(state)
            }
        }
        defer { recording.cancel() }
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.count == 2 }
        // No picture clears a floor of 10, so only a photo whose text says it is shown.
        await projection.updateQueryDescriptor(CatalogQueryDescriptor(scope: .allMedia, search: CatalogSearch(text: "insurance")))
        _ = await recorder.waitForValues { $0.last?.searchPhase == .read && $0.last?.mediaGrid.orderedAssetIDs.isEmpty == true }

        let blue = try #require(catalog.assets.first { $0.id == catalog.blue })
        try await giveReading(store, blue, preview: "blue-preview.heic", text: "Proof of Insurance")
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs == [catalog.blue] }

        _ = await store.applyEnrichmentBatch([EnrichmentResult(
            id: blue.id, metadata: AssetMetadata(), enrichedKind: .image, thumbnailPath: "blue-thumb.jpg",
            sourceSize: blue.byteSize ?? 0, sourceMTimeSeconds: MediaAsset.mtimeSeconds(blue.contentModifiedAt), contentHash: nil,
            previewPath: "blue-preview-2.heic"
        )])
        _ = await recorder.waitForValues { $0.last?.mediaGrid.orderedAssetIDs.isEmpty == true && $0.last?.searchPhase == .read }
        #expect(try await store.windowReads.searchTextMatches([SearchTextQuery("insurance")]).ids.isEmpty, "a stale reading matches nothing")
        await index.shutdown()
        await store.shutdown()
    }

    /// Gives `asset` a stored preview named `preview` and a text reading of it.
    private func giveReading(_ store: CatalogStore, _ asset: MediaAsset, preview: String, text: String) async throws {
        let thumbnail = asset.id.relativePath.rawValue.replacingOccurrences(of: ".jpg", with: "-thumb.jpg")
        _ = await store.applyEnrichmentBatch([EnrichmentResult(
            id: asset.id, metadata: AssetMetadata(), enrichedKind: .image, thumbnailPath: thumbnail,
            sourceSize: asset.byteSize ?? 0, sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt), contentHash: nil,
            previewPath: preview
        )])
        let candidate = try #require(try await store.backgroundReads.searchTextCandidates(limit: 10).candidates.first { $0.id == asset.id })
        _ = try await store.applySearchTexts([SearchTextResult(
            id: asset.id, source: candidate.source, reading: TextReading([RecognizedTextLine(text: text, confidence: 1)])
        )])
    }

    // Validates: APP-068
    /// Relevance order is best match first, ties in the scope's order, and ungrouped; the
    /// scope's own order keeps its day grouping. Unmatched items leave either way.
    @Test func searchedScopesKeepOrDropTheirOrder() {
        let ids = (0 ..< 4).map { MediaAssetID(libraryRootPath: LibraryRootPath(rawValue: "/L"), relativePath: MediaRelativePath(rawValue: "\($0).jpg")) }
        let days: [Date?] = [Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 0), nil, Date(timeIntervalSince1970: 86400)]
        let scores: [MediaAssetID: Float] = [ids[0]: 0.1, ids[2]: 0.3, ids[3]: 0.1]

        let relevance = CatalogWindowPolicy.searched(ids: ids, dayBuckets: days, coordinates: [], scores: scores, order: .relevance)
        #expect(relevance.ids == [ids[2], ids[0], ids[3]])
        #expect(relevance.dayBuckets.isEmpty)

        let sorted = CatalogWindowPolicy.searched(ids: ids, dayBuckets: days, coordinates: [], scores: scores, order: .sort)
        #expect(sorted.ids == [ids[0], ids[2], ids[3]])
        #expect(sorted.dayBuckets == [days[0], days[2], days[3]])
    }

    // Validates: APP-068
    /// The cut follows the best match, and never falls below the floor.
    @Test func theCutoffFollowsTheBestMatch() {
        let cutoff = SearchCutoff(floor: 0.08, margin: 0.04)
        #expect(cutoff.threshold(best: 0.20) == 0.16)
        #expect(cutoff.threshold(best: 0.10) == 0.08)
    }

    // Validates: APP-068
    @Test func blankTextIsNoSearch() {
        #expect(CatalogSearch(text: "  \n ") == nil)
        #expect(CatalogSearch(text: "  dog ")?.text == "dog")
    }
}
