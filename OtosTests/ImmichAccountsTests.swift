import Foundation
@testable import OtosKit
import Synchronization
import Testing

/// ADR 0046 §5, §6: adding an account logs in and starts its sync; each account's
/// status is what its server last answered; forgetting one ends its session. The server
/// is a stubbed transport per test host; sessions live in memory.
@Suite(.testScope)
struct ImmichAccountsTests {
    private final class MemorySessions: ImmichSessionStoring, Sendable {
        private let tokens = Mutex<[DeviceIdentity: String]>([:])

        func saveToken(_ token: String, for account: DeviceIdentity) throws {
            tokens.withLock { $0[account] = token }
        }

        func token(for account: DeviceIdentity) throws -> String? {
            tokens.withLock { $0[account] }
        }

        func deleteToken(for account: DeviceIdentity) throws {
            _ = tokens.withLock { $0.removeValue(forKey: account) }
        }

        var all: [DeviceIdentity: String] {
            tokens.withLock { $0 }
        }
    }

    /// A server that answers like Immich 3.3.6, with one asset in its stream. `streams`
    /// scripts each sync request's status in turn; past the script it answers 200.
    private final class FakeServer: Sendable {
        let host: String
        private let streams: Mutex<[Int]>
        private let requests = Mutex<[String]>([])
        let major: Int

        init(host: String, streams: [Int] = [], major: Int = 3) {
            self.host = host
            self.streams = Mutex(streams)
            self.major = major
        }

        var paths: [String] {
            requests.withLock { $0 }
        }

        /// Whether each sync request asked the server to discard the cursor (`reset`).
        var streamResets: [Bool] {
            resets.withLock { $0 }
        }

        private let resets = Mutex<[Bool]>([])

        func session() -> URLSession {
            ImmichStubProtocol.session(host: host) { [self] request, body in
                let path = request.url?.path ?? ""
                requests.withLock { $0.append(path) }
                switch path {
                case "/api/server/version":
                    return (200, Data(#"{"major":\#(major),"minor":3,"patch":6}"#.utf8))
                case "/api/auth/login":
                    let sent = try JSONSerialization.jsonObject(with: body ?? Data()) as? [String: String]
                    guard sent?["password"] == "right" else {
                        return (401, Data(#"{"message":"Incorrect email or password"}"#.utf8))
                    }
                    let reply = #"{"accessToken":"tok","userId":"u1","userEmail":"a@example.com","name":"Family"}"#
                    return (201, Data(reply.utf8))
                case "/api/sync/stream":
                    let sent = try JSONSerialization.jsonObject(with: body ?? Data()) as? [String: Any]
                    resets.withLock { $0.append(sent?["reset"] as? Bool ?? false) }
                    let status = streams.withLock { $0.isEmpty ? 200 : $0.removeFirst() }
                    if status == Self.noAnswer {
                        throw URLError(.cannotConnectToHost)
                    }
                    guard status == 200 else {
                        return (status, Data())
                    }
                    return (200, Data(Self.stream.utf8))
                case "/api/sync/ack", "/api/auth/logout":
                    return (204, Data())
                case "/api/assets/a1/original":
                    return (200, Self.original)
                case "/api/assets/silent/original":
                    throw URLError(.timedOut)
                default:
                    return (404, Data())
                }
            }
        }

        /// A scripted stream request that reaches no server.
        static let noAnswer = 0

        static let original = Data((0 ..< 4096).map { UInt8($0 % 251) })

        private static let stream: String = {
            let asset: [String: Any] = [
                "id": "a1", "originalFileName": "IMG_1.JPG", "type": "IMAGE", "visibility": "timeline",
                "deletedAt": NSNull(), "fileCreatedAt": "2026-01-01T00:00:00.000Z",
                "fileModifiedAt": "2026-01-01T00:00:00.000Z",
            ]
            let lines: [[String: Any]] = [
                ["type": "AssetV2", "data": asset, "ack": "AssetV2|1"],
                ["type": "AssetExifV1", "data": ["assetId": "a1", "fileSizeInByte": 42], "ack": "AssetExifV1|1"],
                ["type": "SyncCompleteV1", "data": [String: Any](), "ack": "SyncCompleteV1|1"],
            ]
            return lines.compactMap { line in
                (try? JSONSerialization.data(withJSONObject: line)).flatMap { String(bytes: $0, encoding: .utf8) }
            }.joined(separator: "\n")
        }()
    }

    private static let quick = ImmichAccounts.Schedule(poll: .seconds(3600), backoff: [.zero])

    private func makeStore() async throws -> CatalogStore {
        let store = try makeTestStore(
            location: .inMemory, scanCadence: .milliseconds(10), stagingContainers: StagingContainers(base: makeTestDirectory())
        )
        try await store.start(scansSavedLibraries: false)
        return store
    }

    /// Reads statuses until `path`'s matches `expected`. The stream keeps only the newest
    /// dictionary and never repeats one, so each wait names a change still to come, or
    /// one condition over every account (`waitForStatuses`).
    private func waitForStatus(
        _ expected: ImmichAccountStatus.Reach,
        of path: LibraryRootPath,
        in accounts: ImmichAccounts
    ) async {
        await waitForStatuses(in: accounts) { $0[path]?.reach == expected }
    }

    /// Reads statuses until `path`'s first pass has applied its listing to the stream's end:
    /// the account is online from the server's first line, before any row is written.
    private func waitForListing(of path: LibraryRootPath, in accounts: ImmichAccounts) async {
        await waitForStatuses(in: accounts) { $0[path]?.lastSynced != nil }
    }

    private func waitForStatuses(
        in accounts: ImmichAccounts,
        until condition: ([LibraryRootPath: ImmichAccountStatus]) -> Bool
    ) async {
        for await statuses in accounts.statuses where condition(statuses) {
            return
        }
    }

    private func assetPaths(_ store: CatalogStore, _ rootPath: LibraryRootPath) async throws -> [String] {
        try await store.windowReads.orderedAssetIDs(
            for: CatalogQueryDescriptor(scope: .library(rootPath)), availableLibraryPaths: [rootPath]
        ).ids.map(\.relativePath.rawValue)
    }

    // Validates: APP-064
    @Test func addingAnAccountSavesItsSessionAndSyncsIt() async throws {
        let server = FakeServer(host: "add.test")
        let store = try await makeStore()
        let sessions = MemorySessions()
        let accounts = try ImmichAccounts(
            store: store, sessions: sessions, urlSession: server.session(), schedule: Self.quick,
            volumeCapacity: ampleVolumeCapacity
        )

        let outcome = try await accounts.add(
            server: #require(URL(string: "http://add.test/")), email: "a@example.com", password: "right"
        )
        guard case let .added(rootPath) = outcome else {
            Issue.record("Expected the account added, got \(outcome)")
            return
        }
        await waitForListing(of: rootPath, in: accounts)
        #expect(try await assetPaths(store, rootPath) == ["a1/IMG_1.JPG"])
        #expect(Array(sessions.all.values) == ["tok"])
        let account = try #require(await store.currentLibraries().first { $0.path == rootPath })
        #expect(account.displayName == "Family")
        #expect(account.root.remoteBaseURL == URL(string: "http://add.test"))
        await accounts.shutdown()
        await store.shutdown()
    }

    // Validates: APP-064
    @Test func aRefusedAddLeavesNoAccount() async throws {
        let store = try await makeStore()
        let sessions = MemorySessions()
        let wrong = FakeServer(host: "wrong.test")
        let old = FakeServer(host: "old.test", major: 2)
        let wrongAccounts = try ImmichAccounts(
            store: store, sessions: sessions, urlSession: wrong.session(),
            volumeCapacity: ampleVolumeCapacity
        )
        let oldAccounts = try ImmichAccounts(
            store: store, sessions: sessions, urlSession: old.session(),
            volumeCapacity: ampleVolumeCapacity
        )

        #expect(try await wrongAccounts.add(server: #require(URL(string: "http://wrong.test")), email: "a", password: "bad")
            == .wrongCredentials)
        #expect(try await oldAccounts.add(server: #require(URL(string: "http://old.test")), email: "a", password: "right")
            == .unsupportedVersion(major: 2))
        #expect(try await wrongAccounts.add(server: #require(URL(string: "http://nobody.test")), email: "a", password: "right")
            == .unreachable)
        #expect(try await wrongAccounts.add(server: #require(URL(string: "ftp://wrong.test")), email: "a", password: "right")
            == .invalidServer)
        #expect(await store.currentLibraries().isEmpty)
        #expect(sessions.all.isEmpty)
        await store.shutdown()
    }

    // Validates: APP-064
    /// Offline is learned from a request that reached no server and left on the next one
    /// that answers; a refused session is signed out.
    @Test func statusFollowsWhatTheServerLastAnswered() async throws {
        let server = FakeServer(host: "flaky.test", streams: [200, FakeServer.noAnswer, 200, 401])
        let store = try await makeStore()
        // Nothing rings on its own: each pass here is rung by signing in again, so each
        // status is read before the next pass can replace it.
        let asked = ImmichAccounts.Schedule(poll: .seconds(3600), backoff: [.seconds(3600)])
        let accounts = try ImmichAccounts(
            store: store, sessions: MemorySessions(), urlSession: server.session(), schedule: asked,
            volumeCapacity: ampleVolumeCapacity
        )
        let address = try #require(URL(string: "http://flaky.test"))
        guard case let .added(rootPath) = await accounts.add(server: address, email: "a", password: "right") else {
            Issue.record("Expected the account added")
            return
        }
        await waitForStatus(.online, of: rootPath, in: accounts)
        // Online means the server answered, not that its listing is written: the next sign-in
        // rings a pass that may replace this one before its row lands.
        await waitForListing(of: rootPath, in: accounts)
        _ = await accounts.add(server: address, email: "a", password: "right")
        await waitForStatus(.offline, of: rootPath, in: accounts)
        _ = await accounts.add(server: address, email: "a", password: "right")
        await waitForStatus(.online, of: rootPath, in: accounts)
        _ = await accounts.add(server: address, email: "a", password: "right")
        await waitForStatus(.signedOut, of: rootPath, in: accounts)
        #expect(try await assetPaths(store, rootPath) == ["a1/IMG_1.JPG"])
        await accounts.shutdown()
        await store.shutdown()
    }

    // Validates: APP-064
    /// A new session's cursor is empty and its server sends it no reset, so its first pass
    /// is a resync read from zero: signing in again purges a row the server no longer
    /// lists, such as one deleted while the account was signed out.
    @Test func signingInAgainResyncsFromZero() async throws {
        let server = FakeServer(host: "again.test")
        let store = try await makeStore()
        let accounts = try ImmichAccounts(
            store: store, sessions: MemorySessions(), urlSession: server.session(), schedule: Self.quick,
            volumeCapacity: ampleVolumeCapacity
        )
        let address = try #require(URL(string: "http://again.test"))
        guard case let .added(rootPath) = await accounts.add(server: address, email: "a", password: "right") else {
            Issue.record("Expected the account added")
            return
        }
        // The first pass has ended, so no listing lease is held.
        await waitForStatuses(in: accounts) { $0[rootPath]?.reach == .online && $0[rootPath]?.isSyncing == false }
        #expect(try await store.backgroundReads.sourceResyncOwed(rootPath: rootPath) == nil)

        // A row the server no longer has, as one deleted while signed out would be.
        let scan = try await store.beginSourceListing(rootPath: rootPath)
        try await store.applySourceListingChanges(SourceListingChanges(listed: [SourceListedItem(
            file: ScannedMediaFile(
                relativePath: MediaRelativePath(rawValue: "gone/IMG.JPG"), name: "IMG.JPG",
                contentTypeIdentifier: "public.jpeg", byteSize: 1,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                contentModifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            sourceItemID: "gone", isInSourceTrash: false, sourceHasProducts: false
        )]), scan: scan)
        await store.endSourceListing(scan: scan)
        #expect(try await assetPaths(store, rootPath).sorted() == ["a1/IMG_1.JPG", "gone/IMG.JPG"])

        _ = await accounts.add(server: address, email: "a", password: "right")
        try await waitUntil { await (try? assetPaths(store, rootPath)) == ["a1/IMG_1.JPG"] }
        #expect(server.streamResets == [true, true])
        try await waitUntil { await (try? store.backgroundReads.sourceResyncOwed(rootPath: rootPath)) == .some(nil) }
        await accounts.shutdown()
        await store.shutdown()
    }

    // Validates: APP-064
    /// Only a request that reached no server makes an account offline. A server that
    /// answered with a failure, a stream cut short, a reset loop or the catalog's own failure
    /// leaves what the server last answered standing, and a stopped pass says nothing.
    @Test func onlyAServerThatDoesNotAnswerIsOffline() {
        let everyReach: [ImmichAccountStatus.Reach] = [.connecting, .online, .offline, .signedOut]
        for current in everyReach {
            #expect(ImmichAccounts.reach(after: .synced(listed: 0, deleted: 0, full: false), was: current) == .online)
            #expect(ImmichAccounts.reach(after: .serverFailed(.unauthorized), was: current) == .signedOut)
            #expect(ImmichAccounts.reach(after: .serverFailed(.unreachable(.timedOut)), was: current) == .offline)
            for standing: ImmichSyncPassOutcome in [
                .serverFailed(.refused(status: 503)), .serverFailed(.malformedResponse), .resetLoop,
                .catalogFailed, .noLease, .stopped,
            ] {
                #expect(ImmichAccounts.reach(after: standing, was: current) == current)
            }
        }
    }

    // Validates: APP-064
    /// A finished pass is kept as the account's last sync, so a launch whose server does not
    /// answer still says when it last synced. A pass is syncing between its server's answer
    /// and its end.
    @Test func theLastSyncIsKeptAcrossLaunches() async throws {
        let store = try await makeStore()
        let sessions = MemorySessions()
        let up = FakeServer(host: "kept.test")
        let first = try ImmichAccounts(
            store: store, sessions: sessions, urlSession: up.session(), schedule: Self.quick,
            volumeCapacity: ampleVolumeCapacity
        )
        let before = Date()
        guard case let .added(rootPath) = try await first.add(
            server: #require(URL(string: "http://kept.test")), email: "a", password: "right"
        ) else {
            Issue.record("Expected the account added")
            return
        }
        await waitForStatuses(in: first) { $0[rootPath]?.lastSynced != nil }
        await first.shutdown()
        let kept = try #require(try await store.backgroundReads.sourceLastSynced(rootPath: rootPath))
        #expect(kept >= before.addingTimeInterval(-1))

        let down = FakeServer(host: "kept.test", streams: [FakeServer.noAnswer])
        let asked = ImmichAccounts.Schedule(poll: .seconds(3600), backoff: [.seconds(3600)])
        let second = try ImmichAccounts(
            store: store, sessions: sessions, urlSession: down.session(), schedule: asked,
            volumeCapacity: ampleVolumeCapacity
        )
        await second.start()
        // The offline status that ends the wait is the kept sync's, not a syncing one.
        await waitForStatuses(in: second) {
            $0[rootPath] == ImmichAccountStatus(reach: .offline, isSyncing: false, lastSynced: kept)
        }
        await second.shutdown()
        await store.shutdown()
    }

    // Validates: APP-064
    /// The walk over the server's images runs beside the listing passes (ADR 0046 §5): a pass
    /// that answers, lists and ends during it leaves the account syncing with the walk's
    /// count, and the walk's end with no pass running ends the sync.
    @Test func anAccountSyncsWhileItsPassOrItsWalkRuns() {
        var work = ImmichSyncWork()
        #expect(!work.isSyncing)

        work.apply(.progress(.listing(listed: 3)))
        #expect(!work.isSyncing, "a pass whose server has not answered is not syncing")
        work.apply(.answered)
        work.apply(.progress(.listing(listed: 4)))
        #expect(work.isSyncing && work.progress == .listing(listed: 4))
        work.apply(.listed)
        work.apply(.progress(.images(done: 0, total: 25)))
        work.apply(.ended(.synced(listed: 4, deleted: 0, full: false)))
        #expect(work.isSyncing && work.progress == .images(done: 0, total: 25), "the walk runs on")

        // The poll's pass during the walk: the walk's count stays shown.
        work.apply(.answered)
        work.apply(.progress(.listing(listed: 1)))
        work.apply(.progress(.images(done: 64, total: 25)))
        #expect(work.progress == .images(done: 64, total: 25))
        work.apply(.ended(.synced(listed: 1, deleted: 0, full: false)))
        #expect(work.isSyncing && work.progress == .images(done: 64, total: 25))

        work.apply(.walkEnded)
        #expect(!work.isSyncing && work.progress == nil)

        // A walk that ends while a pass lists leaves the pass's count.
        work.apply(.progress(.images(done: 0, total: 2)))
        work.apply(.answered)
        work.apply(.progress(.listing(listed: 7)))
        work.apply(.walkEnded)
        #expect(work.isSyncing && work.progress == .listing(listed: 7))
    }

    // Validates: APP-064
    /// Settings says when an account last synced rather than whether it is connected.
    @Test func anAccountsStatusSaysWhenItLastSynced() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        calendar.timeZone = .gmt
        let threeMinutes = now.addingTimeInterval(-180)
        #expect(ImmichAccountStatus(reach: .connecting).label(now: now) == "Connecting…")
        #expect(ImmichAccountStatus(reach: .offline).label(now: now) == "Can’t reach server")
        #expect(ImmichAccountStatus(reach: .online, isSyncing: true, lastSynced: threeMinutes).label(now: now)
            == "Syncing…")
        #expect(ImmichAccountStatus(reach: .signedOut, lastSynced: threeMinutes).label(now: now) == "Signed Out")
        #expect(ImmichAccountStatus(reach: .online, lastSynced: now.addingTimeInterval(-20)).label(now: now)
            == "Synced just now")
        #expect(ImmichAccountStatus.ago(threeMinutes, now: now, calendar: calendar) == "3m ago")
        #expect(ImmichAccountStatus.ago(now.addingTimeInterval(-86400), now: now, calendar: calendar) == "yesterday")
        #expect(ImmichAccountStatus.ago(now.addingTimeInterval(-20 * 86400), now: now, calendar: calendar)
            .hasPrefix("on "))
        let offline = ImmichAccountStatus(reach: .offline, lastSynced: threeMinutes)
        #expect(offline.label(now: now).hasPrefix("Synced "))
        #expect(offline.unreachableHelp(server: URL(string: "https://photos.example.com"), now: now)
            .hasPrefix("Can’t reach photos.example.com. Last synced "))
    }

    // Validates: APP-064
    /// At launch, an account with a saved session syncs, and one without is signed out.
    @Test func startResumesSavedSessionsAndSignsOutTheRest() async throws {
        let server = FakeServer(host: "resume.test")
        let store = try await makeStore()
        let sessions = MemorySessions()
        let saved = try await store.addImmichAccount(
            server: #require(URL(string: "http://resume.test")), userID: "u1", displayName: "Saved"
        )
        let unsaved = try await store.addImmichAccount(
            server: #require(URL(string: "http://resume.test")), userID: "u2", displayName: "Unsaved"
        )
        let identity = try #require(await store.currentLibraries().first { $0.path == saved }?.root.deviceIdentity)
        try sessions.saveToken("tok", for: identity)
        let accounts = try ImmichAccounts(
            store: store, sessions: sessions, urlSession: server.session(), schedule: Self.quick,
            volumeCapacity: ampleVolumeCapacity
        )

        await accounts.start()
        await waitForStatuses(in: accounts) { $0[saved]?.lastSynced != nil && $0[unsaved]?.reach == .signedOut }
        #expect(try await assetPaths(store, saved) == ["a1/IMG_1.JPG"])
        await accounts.shutdown()
        await store.shutdown()
    }

    // Validates: APP-064
    /// Forgetting an account logs its session out and deletes its Keychain item.
    @Test func forgettingAnAccountEndsItsSession() async throws {
        let server = FakeServer(host: "forget.test")
        let store = try await makeStore()
        let sessions = MemorySessions()
        let accounts = try ImmichAccounts(
            store: store, sessions: sessions, urlSession: server.session(), schedule: Self.quick,
            volumeCapacity: ampleVolumeCapacity
        )
        guard case let .added(rootPath) = try await accounts.add(
            server: #require(URL(string: "http://forget.test")), email: "a", password: "right"
        ) else {
            Issue.record("Expected the account added")
            return
        }
        await waitForStatus(.online, of: rootPath, in: accounts)
        let root = try #require(await store.currentLibraries().first { $0.path == rootPath }?.root)

        await accounts.forget(root)
        #expect(sessions.all.isEmpty)
        #expect(server.paths.contains("/api/auth/logout"))
        #expect(try await store.removeLibrary(path: rootPath) == .removed)
        await accounts.shutdown()
        await store.shutdown()
    }

    // MARK: - Originals (ADR 0046 §4, §7)

    // Validates: APP-067
    /// The user's work downloads an original into the account's staging folder and offers
    /// it to enrichment for every product; background demand is refused, and a server that
    /// does not answer is reported as unavailable.
    @Test func anOriginalIsDownloadedOnlyForTheUsersWork() async throws {
        let server = FakeServer(host: "original.test")
        let store = try await makeStore()
        let accounts = try ImmichAccounts(
            store: store, sessions: MemorySessions(), urlSession: server.session(), schedule: Self.quick,
            volumeCapacity: ampleVolumeCapacity
        )
        guard case let .added(rootPath) = try await accounts.add(
            server: #require(URL(string: "http://original.test")), email: "a", password: "right"
        ) else {
            Issue.record("Expected the account added")
            return
        }
        await waitForListing(of: rootPath, in: accounts)
        let id = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "a1/IMG_1.JPG"))
        func request(_ priority: MaterializationCoordinator.Priority) -> MaterializationCoordinator.Request {
            MaterializationCoordinator.Request(id: id, sourceSize: 42, isVideo: false, priority: priority)
        }

        #expect(await accounts.downloadOriginal(request(.background)).outcome == .requestFailed)
        #expect(!FileManager.default.fileExists(atPath: id.fileURL.path(percentEncoded: false)))

        #expect(await accounts.downloadOriginal(request(.interactive)).outcome == .materialized)
        #expect(FileManager.default.contents(atPath: id.fileURL.path(percentEncoded: false)) == FakeServer.original)
        // Offered ahead of other work, for every product it owes: a rendering, not just metadata.
        let offered = try await store.enrichmentCandidates(limit: 4, room: .unlimited, videoFaces: .admitted)
        #expect(offered.map(\.asset.id) == [id])
        #expect(offered.first?.scope.contains(.rendering) == true)

        let missing = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "zz/NONE.JPG"))
        let refused = await accounts.downloadOriginal(
            MaterializationCoordinator.Request(id: missing, sourceSize: 1, isVideo: false, priority: .interactive)
        )
        #expect(refused.outcome == .requestFailed)

        // ADR 0046 §6: a server that does not answer is a state of the source, not a
        // provider failure, and is reported as one.
        let silent = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "silent/IMG_2.JPG"))
        let scan = try await store.beginSourceListing(rootPath: rootPath)
        try await store.applySourceListingChanges(SourceListingChanges(listed: [SourceListedItem(
            file: ScannedMediaFile(
                relativePath: silent.relativePath, name: "IMG_2.JPG", contentTypeIdentifier: "public.jpeg",
                byteSize: 1, createdAt: nil, contentModifiedAt: nil
            ),
            sourceItemID: "silent",
            isInSourceTrash: false,
            sourceHasProducts: true
        )]), scan: scan)
        await store.endSourceListing(scan: scan)
        let unanswered = await accounts.downloadOriginal(
            MaterializationCoordinator.Request(id: silent, sourceSize: 1, isVideo: false, priority: .interactive)
        )
        #expect(unanswered.outcome == .serverUnreachable)

        // A listed asset whose original the server answers 404 for: its answer about the
        // asset, not the server failing now.
        let gone = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "gone/IMG_3.JPG"))
        let goneScan = try await store.beginSourceListing(rootPath: rootPath)
        try await store.applySourceListingChanges(SourceListingChanges(listed: [SourceListedItem(
            file: ScannedMediaFile(
                relativePath: gone.relativePath, name: "IMG_3.JPG", contentTypeIdentifier: "public.jpeg",
                byteSize: 1, createdAt: nil, contentModifiedAt: nil
            ),
            sourceItemID: "gone",
            isInSourceTrash: false,
            sourceHasProducts: true
        )]), scan: goneScan)
        await store.endSourceListing(scan: goneScan)
        let absent = await accounts.downloadOriginal(
            MaterializationCoordinator.Request(id: gone, sourceSize: 1, isVideo: false, priority: .interactive)
        )
        #expect(absent.outcome == .absentAtSource)
        await accounts.shutdown()
        await store.shutdown()
    }

    // Validates: APP-067
    /// A row on screen that its server lists without previews has its original downloaded
    /// through the materializer the window binds, the loupe's path, and staged where it lives:
    /// with no row opened and no product of the server's to draw.
    @Test func aRowOnScreenTheServerHasNoPreviewsOfHasItsOriginalStaged() async throws {
        let server = FakeServer(host: "screen.test")
        let store = try await makeStore()
        let accounts = try ImmichAccounts(
            store: store, sessions: MemorySessions(), urlSession: server.session(), schedule: Self.quick,
            volumeCapacity: ampleVolumeCapacity
        )
        let materializer = MaterializationCoordinator(
            store: store,
            executor: { [weak accounts] request, report in
                await accounts?.downloadOriginal(request, report: report)
                    ?? MaterializationResult(outcome: .requestFailed, rerequestCount: 0, elapsedMs: 0)
            },
            volumeCapacity: ampleVolumeCapacity
        )
        accounts.bindOriginals(materializer)
        await materializer.start()
        // The fake stream lists its one asset without a thumbhash.
        guard case let .added(rootPath) = try await accounts.add(
            server: #require(URL(string: "http://screen.test")), email: "a", password: "right"
        ) else {
            Issue.record("Expected the account added")
            return
        }
        await waitForListing(of: rootPath, in: accounts)
        let id = MediaAssetID(libraryRootPath: rootPath, relativePath: MediaRelativePath(rawValue: "a1/IMG_1.JPG"))
        #expect(!server.paths.contains("/api/assets/a1/original"), "off screen, nothing is downloaded")

        await accounts.showVisible([id])
        try await waitUntil { FileManager.default.fileExists(atPath: id.fileURL.path(percentEncoded: false)) }
        #expect(FileManager.default.contents(atPath: id.fileURL.path(percentEncoded: false)) == FakeServer.original)
        #expect(!server.paths.contains("/api/assets/a1/preview"), "the server said it has none")
        await accounts.shutdown()
        await materializer.shutdown()
        await store.shutdown()
    }

    // Validates: APP-067
    @Test func onlyMetadataIsReadInRanges() {
        #expect(EnrichmentScope.metadata.isReadableInRanges)
        #expect(EnrichmentScope([.metadata, .provisionalThumbnail]).isReadableInRanges)
        #expect(!EnrichmentScope([.metadata, .rendering]).isReadableInRanges)
        #expect(!EnrichmentScope.hash.isReadableInRanges)
    }
}
