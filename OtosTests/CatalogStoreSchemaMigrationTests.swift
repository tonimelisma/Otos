import Foundation
import GRDB
import MediaMetadata
@testable import OtosKit
import Synchronization
import Testing

struct CaptureWallClockTests {
    // Validates: ARC-030, ENR-012
    @Test func selectsLocalFloatingOriginalOverAbsoluteQuickTime() {
        let records = [
            CaptureTimestampRecord(
                role: "quickTimeCreation",
                instant: Date(timeIntervalSince1970: 1_700_000_000),
                utcOffsetSeconds: 0,
                precision: "absolute",
                year: 2023,
                month: 11,
                day: 14,
                hour: 22,
                minute: 13,
                second: 20
            ),
            CaptureTimestampRecord(
                role: "original",
                instant: nil,
                utcOffsetSeconds: nil,
                precision: "localFloating",
                year: 2026,
                month: 1,
                day: 1,
                hour: 12,
                minute: 0,
                second: 0
            ),
        ]

        let wall = CaptureWallClock.select(from: records)
        #expect(wall?.compact == 20_260_101_120_000)
        #expect(wall?.precision == "localFloating")
    }

    // Validates: ENR-012
    /// ADR 0039: the wall clock follows the library's `wallClockPrecedence`, so an AVI's
    /// RIFF recording date (ICRD/IDIT) names it when no earlier role is local, rather than
    /// the mtime-less-duration fallback. A later role never outranks an earlier one.
    @Test func aRiffRecordingDateNamesTheFileWhenNoEarlierRoleIsLocal() {
        let riff = CaptureTimestampRecord(
            role: "riffRecording", instant: nil, utcOffsetSeconds: nil, precision: "localFloating",
            year: 2010, month: 6, day: 5, hour: 14, minute: 3, second: 9
        )
        #expect(CaptureWallClock.select(from: [riff])?.compact == 20_100_605_140_309)
        let original = CaptureTimestampRecord(
            role: "original", instant: nil, utcOffsetSeconds: nil, precision: "localFloating",
            year: 2011, month: 1, day: 2, hour: 3, minute: 4, second: 5
        )
        #expect(CaptureWallClock.select(from: [riff, original])?.compact == 20_110_102_030_405)
    }

    // Validates: ENR-012
    /// A local record whose components are not a real wall clock is left out, so the next
    /// role in `wallClockPrecedence` names the file.
    @Test func anInvalidLocalRecordFallsToTheNextRole() {
        let invalid = CaptureTimestampRecord(
            role: "original", instant: nil, utcOffsetSeconds: nil, precision: "localFloating",
            year: 2026, month: 2, day: 30, hour: 25, minute: 0, second: 0
        )
        let digitized = CaptureTimestampRecord(
            role: "digitized", instant: nil, utcOffsetSeconds: nil, precision: "localFloating",
            year: 2026, month: 1, day: 2, hour: 3, minute: 4, second: 5
        )
        #expect(CaptureWallClock.select(from: [invalid, digitized])?.compact == 20_260_102_030_405)
    }

    @Test func rejectsAbsoluteOnlyCandidates() {
        let records = [
            CaptureTimestampRecord(
                role: "original",
                instant: Date(),
                utcOffsetSeconds: 0,
                precision: "absolute",
                year: 2026,
                month: 1,
                day: 1,
                hour: 0,
                minute: 0,
                second: 0
            ),
            CaptureTimestampRecord(
                role: "gps",
                instant: Date(),
                utcOffsetSeconds: 0,
                precision: "absolute",
                year: 2026,
                month: 1,
                day: 1,
                hour: 0,
                minute: 0,
                second: 0
            ),
        ]
        #expect(CaptureWallClock.select(from: records) == nil)
    }
}

@Suite(.testScope)
struct CatalogStoreSchemaMigrationTests {
    // Validates: APP-090
    /// The open applies a catalog's pending migrations one at a time, saying which of how
    /// many runs before each starts, and applies nothing to a current catalog (DES-121).
    @Test func pendingMigrationsRunOneAtATimeAndSayWhichOfHowMany() async throws {
        let queue = try DatabaseQueue()
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.captureDayMigrationIdentifier)

        let steps = StepLog()
        let run = try CatalogStore.applyPendingMigrations(queue) { step, total in
            steps.record("\(step)/\(total)")
        }
        #expect(steps.recorded == (1 ... 41).map { "\($0)/41" })
        #expect(run.applied == 41)
        let applied = try await queue.read { db in try CatalogStore.migrator.appliedIdentifiers(db) }
        #expect(applied == Set(CatalogStore.knownMigrationIdentifiers))

        let again = StepLog()
        let rerun = try CatalogStore.applyPendingMigrations(queue) { step, total in
            again.record("\(step)/\(total)")
        }
        #expect(again.recorded.isEmpty)
        #expect(rerun.applied == 0)
    }

    /// A history with a gap — a later migration recorded and an earlier one not, as a
    /// catalog a branch's build migrated can hold — has what is missing applied.
    @Test func aGapInTheHistoryIsFilled() async throws {
        let queue = try DatabaseQueue()
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.captureDayMigrationIdentifier)
        try await queue.write { db in
            try db.execute(sql: "DROP INDEX \(AnniversaryMatch.indexName)")
            try db.execute(sql: "ALTER TABLE media_asset DROP COLUMN capture_month")
            try db.execute(sql: "ALTER TABLE media_asset DROP COLUMN capture_day")
            try db.execute(
                sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                arguments: [CatalogSchema.captureDayMigrationIdentifier]
            )
            try db.execute(
                sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)",
                arguments: [CatalogSchema.locationIndexMigrationIdentifier]
            )
        }
        let steps = StepLog()
        let run = try CatalogStore.applyPendingMigrations(queue) { step, total in
            steps.record("\(step)/\(total)")
        }
        #expect(steps.recorded == (1 ... 41).map { "\($0)/41" })
        #expect(run.applied == 41)
    }

    private final class StepLog: Sendable {
        private let steps = Mutex<[String]>([])

        var recorded: [String] {
            steps.withLock { $0 }
        }

        func record(_ step: String) {
            steps.withLock { $0.append(step) }
        }
    }

    /// A new catalog file opens through every migration from the baseline, and what it holds
    /// then is what every other test's store starts from: the test support's current-schema
    /// copy and the in-memory catalog's.
    @Test func aNewCatalogOpensToTheSchemaTestStoresStartFrom() async throws {
        let directory = try makeTestDirectory()
        func schema(_ reader: some DatabaseReader) throws -> [String] {
            try reader.read { db in
                try String.fetchAll(db, sql: "SELECT type || ' ' || name || ' ' || IFNULL(sql, '') FROM sqlite_master ORDER BY name")
                    + String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            }
        }
        let newURL = directory.appending(path: "new/catalog.sqlite")
        let new = makeTestStore(location: .databaseFile(newURL), startingFrom: .nothing)
        try await new.start(scansSavedLibraries: false)
        await new.shutdown()
        let copyURL = directory.appending(path: "copy/catalog.sqlite")
        let copy = makeTestStore(location: .databaseFile(copyURL))
        try await copy.start(scansSavedLibraries: false)
        await copy.shutdown()

        let opened = try schema(makeTestDatabaseQueue(path: newURL.path(percentEncoded: false)))
        #expect(opened.count > CatalogStore.knownMigrationIdentifiers.count)
        #expect(try schema(makeTestDatabaseQueue(path: copyURL.path(percentEncoded: false))) == opened)
        #expect(try schema(CatalogStore.emptyCatalogAtCurrentSchema.get()) == opened)
    }

    // Validates: APP-090
    /// The open reports the libraries and accounts it holds, read before any migration runs,
    /// and finishes its reports when the catalog has opened (DES-121).
    @Test func theOpenReportsTheLibrariesItHoldsBeforeUpdating() async throws {
        let databaseURL = try makeTestDirectory().appending(path: "catalog.sqlite")
        do {
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.captureDayMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: """
                INSERT INTO library_root (id, path, kind) VALUES
                    (1, '/Missing/Pictures', 'library'), (2, '/Missing/Archive', 'library'),
                    (3, '/Volumes/CARD', 'removableVolume')
                """)
            }
            try queue.close()
        }
        let store = makeTestStore(location: .databaseFile(databaseURL))
        try await store.start(scansSavedLibraries: false)

        var reports: [CatalogOpening] = []
        for await opening in store.openings {
            reports.append(opening)
        }
        #expect(reports == [CatalogOpening(phase: .opening, memberRootCount: 2)], "the newest report, then the end")
        let newCatalogRoots = try await DatabaseQueue().read { db in try CatalogStore.memberRootCount(db) }
        #expect(newCatalogRoots == 0, "a new catalog holds none")
    }

    // Validates: ARC-043, ENR-004
    /// ARC-043: a catalog whose migration history this build does not know — one a newer
    /// Otos wrote, or one from before the schema baseline — is refused unopened, and
    /// nothing in it or beside it is erased.
    @Test(arguments: ["v999_future_history", "v21_enrichment_claim_is_a_process_fact"])
    func aCatalogWithUnknownHistoryIsRefusedWithoutErase(identifier: String) async throws {
        let fixture = try await Self.makeUnknownHistoryFixture(identifier: identifier)
        let store = makeTestStore(location: .databaseFile(fixture.databaseURL))

        do {
            try await store.start(scansSavedLibraries: false)
            Issue.record("Expected unsupportedCatalogSchema")
        } catch let CatalogStoreError.unsupportedCatalogSchema(problem) {
            #expect(problem == .writtenByOtherOtos)
        }

        let reader = try makeTestDatabaseQueue(path: fixture.databaseURL.path(percentEncoded: false))
        let (rootCount, applied) = try await reader.read { db in
            let rootCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM library_root") ?? 0
            let applied = try String.fetchSet(db, sql: "SELECT identifier FROM grdb_migrations")
            return (rootCount, applied)
        }
        #expect(rootCount == 1)
        #expect(applied.contains(identifier))
        #expect(FileManager.default.fileExists(atPath: fixture.thumbnail.path(percentEncoded: false)))
    }

    // Validates: ARC-043
    /// A refused catalog cannot say whether a persisted root is registered, so a
    /// namespace lease for that root reports the catalog, never the root, as missing.
    /// ARC-043: a catalog written at the baseline opens through the additive
    /// `file_identifier` migration and keeps its rows.
    @Test func aBaselineCatalogGainsTheFileIdentifierColumnAndKeepsItsRows() async throws {
        let temp = try makeTestDirectory()
        let databaseURL = temp.appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
            for statement in CatalogSchema.baselineStatements {
                try db.execute(sql: statement)
            }
            try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
            try db.execute(
                sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)",
                arguments: [CatalogSchema.baselineMigrationIdentifier]
            )
            try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
            try db.execute(sql: """
            INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key)
            VALUES (1, 'a.jpg', 'a.jpg', 'a.jpg', 'a.jpg')
            """)
        }

        let store = makeTestStore(location: .databaseFile(databaseURL))
        try await store.start(scansSavedLibraries: false)
        await store.shutdown()

        let (applied, columns, rows) = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
            try (
                String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"),
                Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('media_asset')")),
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_asset") ?? 0
            )
        }
        #expect(applied == [
            CatalogSchema.baselineMigrationIdentifier, CatalogSchema.fileIdentifierMigrationIdentifier,
            CatalogSchema.previewPathMigrationIdentifier, CatalogSchema.editRecipeMigrationIdentifier,
            CatalogSchema.heifOrientationMigrationIdentifier,
            CatalogSchema.extractionRevisionMigrationIdentifier,
            CatalogSchema.familyRevisionMigrationIdentifier,
            CatalogSchema.captureInstantMigrationIdentifier,
            CatalogSchema.contentIdentifierMigrationIdentifier,
            CatalogSchema.trashPathMigrationIdentifier,
            CatalogSchema.duplicatesMigrationIdentifier,
            CatalogSchema.renderSignatureMigrationIdentifier,
            CatalogSchema.productStampsMigrationIdentifier,
            CatalogSchema.awaitingPresenceMigrationIdentifier,
            CatalogSchema.remoteBaseURLMigrationIdentifier,
            CatalogSchema.hiddenBySourceMigrationIdentifier,
            CatalogSchema.sourceProductsMigrationIdentifier,
            CatalogSchema.facesMigrationIdentifier,
            CatalogSchema.peopleMigrationIdentifier,
            CatalogSchema.sourceItemIDMigrationIdentifier,
            CatalogSchema.searchEmbeddingsMigrationIdentifier,
            CatalogSchema.searchTextMigrationIdentifier,
            CatalogSchema.captureLocalTimeMigrationIdentifier,
            CatalogSchema.rawFacesMigrationIdentifier,
            CatalogSchema.decodeVerdictMigrationIdentifier,
            CatalogSchema.autoTaggedPeopleMigrationIdentifier,
            CatalogSchema.placeNamesMigrationIdentifier,
            CatalogSchema.keyPhotoMigrationIdentifier,
            CatalogSchema.personAdmissionMigrationIdentifier,
            CatalogSchema.facesFromPreviewMigrationIdentifier,
            CatalogSchema.inThisPhotoMigrationIdentifier,
            CatalogSchema.stackKeyMigrationIdentifier,
            CatalogSchema.stackCandidateIndexMigrationIdentifier,
            CatalogSchema.lastSyncedMigrationIdentifier,
            CatalogSchema.videoFacesMigrationIdentifier,
            CatalogSchema.pathKeysMigrationIdentifier,
            CatalogSchema.burstMigrationIdentifier,
            CatalogSchema.leftOutIndexMigrationIdentifier,
            CatalogSchema.sourceProductsAbsentMigrationIdentifier,
            CatalogSchema.accountVideoFacesMigrationIdentifier,
            CatalogSchema.resyncOwedMigrationIdentifier,
            CatalogSchema.continuousFrameMigrationIdentifier,
            CatalogSchema.placeCellMigrationIdentifier,
            CatalogSchema.undecodableIndexMigrationIdentifier,
            CatalogSchema.placeNameLanguageMigrationIdentifier,
            CatalogSchema.cameraBurstsRemovedMigrationIdentifier,
            CatalogSchema.facesReadSourceMigrationIdentifier,
            CatalogSchema.canonicalBirthdayMigrationIdentifier,
            CatalogSchema.keyPhotoIsUsersWordMigrationIdentifier,
            CatalogSchema.facesOwedIndexesMigrationIdentifier,
            CatalogSchema.unreadThumbnailsMigrationIdentifier,
            CatalogSchema.leftOutIndexDroppedMigrationIdentifier,
            CatalogSchema.unreadTextPreviewsMigrationIdentifier,
            CatalogSchema.facePersonPhotoIndexMigrationIdentifier,
            CatalogSchema.windowReadIndexesMigrationIdentifier,
            CatalogSchema.wholeSecondCaptureLocalMigrationIdentifier,
            CatalogSchema.assignedFacePhotoIndexMigrationIdentifier,
            CatalogSchema.photoDescriptionMigrationIdentifier,
            CatalogSchema.stackCandidatePathMigrationIdentifier,
            CatalogSchema.copiesMigrationIdentifier,
            CatalogSchema.mirrorsMigrationIdentifier,
            CatalogSchema.captureDayMigrationIdentifier,
            CatalogSchema.locationIndexMigrationIdentifier,
            CatalogSchema.photoCopiesMigrationIdentifier,
            CatalogSchema.owedWorkIndexesMigrationIdentifier,
            CatalogSchema.faceEmbeddingTableMigrationIdentifier,
            CatalogSchema.samePhotoIndexesMigrationIdentifier,
            CatalogSchema.settledPeopleAssignmentMigrationIdentifier,
            CatalogSchema.sortOrderTestedColumnsMigrationIdentifier,
            CatalogSchema.searchVectorFileMigrationIdentifier,
            CatalogSchema.hotAssetTableMigrationIdentifier,
            CatalogSchema.derivedFolderMigrationIdentifier,
            CatalogSchema.peopleGalleryMigrationIdentifier,
            CatalogSchema.searchTextWordsMigrationIdentifier,
            CatalogSchema.rootChangeJournalMigrationIdentifier,
            CatalogSchema.orderFilterColumnsMigrationIdentifier,
            CatalogSchema.noThumbnailComingMigrationIdentifier,
            CatalogSchema.personPhotoMigrationIdentifier,
            CatalogSchema.photoCopyKeyMigrationIdentifier,
            CatalogSchema.mirrorPrefixesMigrationIdentifier,
            CatalogSchema.triggerConflictPolicyMigrationIdentifier,
            CatalogSchema.personDeletionOpensFacesMigrationIdentifier,
            CatalogSchema.pairTimeWhileSizeUnknownMigrationIdentifier,
            CatalogSchema.sourceUnreadHiddenMigrationIdentifier,
            CatalogSchema.mirrorPairOnePhotoMigrationIdentifier,
            CatalogSchema.videoSourceMigrationIdentifier,
            CatalogSchema.defaultLookMigrationIdentifier,
            CatalogSchema.defaultAutoMigrationIdentifier,
            CatalogSchema.cameraAutoMigrationIdentifier,
            CatalogSchema.exposureRangeMigrationIdentifier,
            CatalogSchema.captureRequestMigrationIdentifier,
            CatalogSchema.personTagsMigrationIdentifier,
            CatalogSchema.noEraseJournalMigrationIdentifier,
            CatalogSchema.noUnreadIndexMigrationIdentifier,
            CatalogSchema.previewHDRMigrationIdentifier,
            CatalogSchema.autoKindMigrationIdentifier,
            CatalogSchema.rawConversionMigrationIdentifier,
            CatalogSchema.defaultAutoByKindMigrationIdentifier,
            CatalogSchema.rawVersionWishMigrationIdentifier,
            CatalogSchema.rawPreviewHDRMigrationIdentifier,
            CatalogSchema.vividPreviewHDRMigrationIdentifier,
            CatalogSchema.rawIPhoneLookMigrationIdentifier,
            CatalogSchema.photoFramingMigrationIdentifier,
        ])
        #expect(columns.contains("file_identifier"))
        #expect(rows == 1)
    }

    // Frozen migrations' data tests run weekly (ADR 0078).
    #if !OTOS_SKIP_WEEKLY_TESTS
        // Validates: ENR-003
        /// v8 (ENR-003): the four `ts_*_unix` columns become the library's capture instant. A
        /// row with stored records takes the first role in `instantPrecedence` with an instant
        /// (digitized here, which the old order ranked behind QuickTime's creation date); a row
        /// whose records cannot be decoded, or that has none, keeps the old columns' value in
        /// the library's order. The absolute time the timeline falls back to still falls back
        /// from it to the file's dates (v23 keeps that chain under `best_capture_local`).
        @Test func theCaptureInstantMigrationOrdersByTheLibrarysInstant() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let records = try CatalogStore.encodeMetadataExtraJSON(AssetMetadata(timestamps: [
                .absolute(.digitized, instant: Date(timeIntervalSince1970: 200)),
                .absolute(.quickTimeCreation, instant: Date(timeIntervalSince1970: 300)),
            ]))
            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                for statement in CatalogSchema.baselineStatements {
                    try db.execute(sql: statement)
                }
                try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
                try db.execute(
                    sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)",
                    arguments: [CatalogSchema.baselineMigrationIdentifier]
                )
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                struct OldRow {
                    let path: String
                    var original: Double?
                    var quickTime: Double?
                    var digitized: Double?
                    var gps: Double?
                }
                let rows = [
                    OldRow(path: "recorded.mov", quickTime: 300, digitized: 200),
                    OldRow(path: "undecodable.jpg", original: 100),
                    OldRow(path: "unread.jpg", gps: 500),
                    OldRow(path: "undated.jpg"),
                ]
                for row in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (
                            library_root_id, relative_path, relative_path_key, sort_key, name_sort_key, created_at_unix,
                            ts_original_unix, ts_quicktime_creation_unix, ts_digitized_unix, ts_gps_unix
                        ) VALUES (1, ?, ?, ?, ?, 50, ?, ?, ?, ?)
                        """,
                        arguments: [row.path, row.path, row.path, row.path, row.original, row.quickTime, row.digitized, row.gps]
                    )
                }
                try db.execute(
                    sql: "INSERT INTO asset_metadata (library_root_id, relative_path, metadata_extra_json) VALUES (1, ?, ?)",
                    arguments: ["recorded.mov", records]
                )
                try db.execute(
                    sql: "INSERT INTO asset_metadata (library_root_id, relative_path, metadata_extra_json) VALUES (1, ?, ?)",
                    arguments: ["undecodable.jpg", "not json"]
                )
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let (best, columns, indexes) = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try (
                    Dictionary(uniqueKeysWithValues: Row.fetchAll(
                        db, sql: "SELECT relative_path, \(CatalogSchema.absoluteCaptureSQL) AS absolute FROM media_asset"
                    ).map { ($0["relative_path"] as String, $0["absolute"] as Double?) }),
                    Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_xinfo('media_asset')")),
                    Set(String.fetchAll(
                        db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'idx_media_asset_best_capture_%'"
                    ))
                )
            }
            #expect(best["recorded.mov"] == 200)
            #expect(best["undecodable.jpg"] == 100)
            #expect(best["unread.jpg"] == 500)
            #expect(best["undated.jpg"] == 50)
            #expect(columns.contains("capture_instant_unix"))
            #expect(columns.isDisjoint(with: ["ts_original_unix", "ts_quicktime_creation_unix", "ts_digitized_unix", "ts_gps_unix"]))
            #expect(indexes.count == 4)
        }

        // Validates: ENR-024
        /// ADR 0047: v26 auto-tags faces. A face the user confirmed is the user's; a face of a
        /// group they ignored is held, never given a person by Otos; every other face is open
        /// for assignment. The ignored flag is gone, and a person may be hidden or a favourite.
        @Test func theAutoTaggedPeopleMigrationKeepsTheUsersWord() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.decodeVerdictMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key)
                VALUES (1, 'a.jpg', 'a.jpg', 'a.jpg', 'a.jpg')
                """)
                try db.execute(sql: "INSERT INTO person (id, name) VALUES (1, 'Sam')")
                for (index, person, ignored) in [(0, Int64?(1), 0), (1, nil, 1), (2, nil, 0)] {
                    try db.execute(
                        sql: """
                        INSERT INTO face (
                            library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                            landmarks, quality, analysis_revision, embedding, person_id, is_ignored
                        ) VALUES (1, 'a.jpg', ?, 0, 0, 0.1, 0.1, x'', 0.5, 1, x'', ?, ?)
                        """,
                        arguments: [index, person, ignored]
                    )
                }
            }
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.autoTaggedPeopleMigrationIdentifier)
            let (assignments, faceColumns, personColumns) = try await queue.read { db in
                try (
                    Int.fetchAll(db, sql: "SELECT assignment FROM face ORDER BY face_index"),
                    Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_xinfo('face')")),
                    Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_xinfo('person')"))
                )
            }
            #expect(assignments == [FaceAssignmentColumn.user, .held, .open].map(\.rawValue))
            #expect(!faceColumns.contains("is_ignored"))
            #expect(faceColumns.isSuperset(of: ["assignment", "likeness", "is_feature"]))
            #expect(personColumns.isSuperset(of: ["is_hidden", "is_favorite"]))
        }

        // Validates: ENR-024
        /// v82: a face never names no one while its row says it is someone's. A face an earlier
        /// delete left with no person but a seed is opened; a held face stays held; and deleting a
        /// person now opens their faces in the same statement, the key photo with them.
        @Test func thePersonDeletionMigrationOpensFacesLeftWithNoPerson() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.triggerConflictPolicyMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, name_sort_key)
                VALUES (1, 'a.jpg', 'a.jpg', 'a.jpg')
                """)
                try db.execute(sql: "INSERT INTO person (id, name) VALUES (1, 'Sam')")
                // Each face: its index, person, assignment and key-photo mark.
                let faces: [[(any DatabaseValueConvertible)?]] = [[0, nil, 2, 0], [1, nil, 4, 0], [2, 1, 3, 1]]
                for face in faces {
                    try db.execute(
                        sql: """
                        INSERT INTO face (
                            library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                            landmarks, quality, analysis_revision, person_id, assignment, is_key_photo
                        ) VALUES (1, 'a.jpg', ?, 0, 0, 0.1, 0.1, x'', 0.5, 1, ?, ?, ?)
                        """,
                        arguments: StatementArguments(face)
                    )
                }
            }
            try CatalogStore.migrator.migrate(queue)
            let migrated = try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT person_id, assignment, is_key_photo FROM face ORDER BY face_index")
                    .map { [$0[0] as Int64?, $0[1] as Int64?, $0[2] as Int64?] }
            }
            #expect(migrated == [[nil, 0, 0], [nil, 4, 0], [1, 3, 1]])

            try await queue.write { db in try db.execute(sql: "DELETE FROM person WHERE id = 1") }
            let deleted = try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT person_id, assignment, is_key_photo FROM face ORDER BY face_index")
                    .map { [$0[0] as Int64?, $0[1] as Int64?, $0[2] as Int64?] }
            }
            #expect(deleted == [[nil, 0, 0], [nil, 4, 0], [nil, 0, 0]])
        }

        // Validates: ENR-024
        /// ADR 0047: v28 names v26's feature flag the key photo. A person's chosen face stays
        /// chosen, and the one-per-person rule holds under the new name.
        @Test func theKeyPhotoMigrationKeepsEachPersonsChosenFace() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.placeNamesMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key)
                VALUES (1, 'a.jpg', 'a.jpg', 'a.jpg', 'a.jpg')
                """)
                try db.execute(sql: "INSERT INTO person (id, name) VALUES (1, 'Sam')")
                for (index, chosen) in [(0, 0), (1, 1)] {
                    try db.execute(
                        sql: """
                        INSERT INTO face (
                            library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                            landmarks, quality, analysis_revision, embedding, person_id, is_feature
                        ) VALUES (1, 'a.jpg', ?, 0, 0, 0.1, 0.1, x'', 0.5, 1, x'', 1, ?)
                        """,
                        arguments: [index, chosen]
                    )
                }
            }
            try CatalogStore.migrator.migrate(queue)
            let (chosen, columns) = try await queue.read { db in
                try (
                    Int.fetchAll(db, sql: "SELECT is_key_photo FROM face ORDER BY face_index"),
                    Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_xinfo('face')"))
                )
            }
            #expect(chosen == [0, 1])
            #expect(!columns.contains("is_feature"))
            await #expect(throws: DatabaseError.self) {
                try await queue.write { db in try db.execute(sql: "UPDATE face SET is_key_photo = 1 WHERE face_index = 0") }
            }
        }

        // Validates: ENR-003
        /// ADR 0039: v23 puts the timeline on local capture time. A row with a wall clock —
        /// floating or offset-bearing — is its wall clock read as UTC, whatever its instant or
        /// file dates say; a row without one is its absolute time read in the zone the
        /// migration runs in, at that time; an undated row stays undated. Every index over the
        /// old column is rebuilt under its own name over the new one.
        @Test func theCaptureLocalTimeMigrationPutsEveryRowOnItsOwnDay() async throws {
            let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.searchTextMigrationIdentifier)
            let indexesBefore = try await queue.read { db in
                try Set(String.fetchAll(
                    db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND sql LIKE '%best_capture_unix%'"
                ))
            }
            // 2024-04-25 14:51 floating, created 101 days later; 2025-11-09 20:00 at −08:00
            // (04:00 UTC on the 10th); a screenshot with only a creation date in July (−07:00).
            struct OldRow {
                let path: String
                let wall: Int64?
                let instant: Double?
                let created: Double?
            }
            let rows = [
                OldRow(path: "floating.jpg", wall: 20_240_425_145_100, instant: nil, created: 1_722_800_000),
                OldRow(path: "california.heic", wall: 20_251_109_200_000, instant: 1_762_747_200, created: 1_762_747_300),
                OldRow(path: "screenshot.png", wall: nil, instant: nil, created: 1_751_400_000),
                OldRow(path: "undated.jpg", wall: nil, instant: nil, created: nil),
            ]
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                for row in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (
                            library_root_id, relative_path, relative_path_key, sort_key, name_sort_key,
                            capture_wall_compact, capture_instant_unix, created_at_unix
                        ) VALUES (1, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        arguments: [row.path, row.path, row.path, row.path, row.wall, row.instant, row.created]
                    )
                }
                try CatalogSchema.migrateToCaptureLocalTime(db, timeZone: pacific)
            }
            let (local, columns, indexesAfter, stale) = try await queue.read { db in
                try (
                    Dictionary(uniqueKeysWithValues: Row.fetchAll(
                        db, sql: "SELECT relative_path, best_capture_local FROM media_asset"
                    ).map { ($0["relative_path"] as String, $0["best_capture_local"] as Double?) }),
                    Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_xinfo('media_asset')")),
                    Set(String.fetchAll(
                        db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND sql LIKE '%best_capture_local%'"
                    )),
                    String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE sql LIKE '%best_capture_unix%'")
                )
            }
            #expect(local["floating.jpg"] == 1_714_056_660) // 2024-04-25 14:51 read as UTC
            #expect(local["california.heic"] == 1_762_718_400) // 2025-11-09 20:00 read as UTC
            #expect(local["screenshot.png"] == 1_751_400_000 - 7 * 3600)
            #expect(local["undated.jpg"] == .some(nil))
            #expect(!columns.contains("best_capture_unix"))
            #expect(columns.contains("assumed_utc_offset_seconds"))
            #expect(!indexesBefore.isEmpty)
            #expect(indexesAfter == indexesBefore)
            #expect(stale.isEmpty)
        }

        // Validates: ENR-003
        /// ADR 0039: v56 puts an item without a wall clock on the second its absolute time
        /// falls in, as a wall clock is: an unread Immich still placed by the server's date
        /// with milliseconds sits where the read's wall clock of that second will put it, so the
        /// read does not move it. A time before 1970 goes to its earlier second, a wall clock
        /// keeps its value, and every index over the column is rebuilt under its own name.
        @Test func theWholeSecondMigrationPutsAnUnreadItemOnTheSecondItsReadWillGiveIt() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.windowReadIndexesMigrationIdentifier)
            // 2026-09-12 20:16:27.353 UTC, as Immich reports a still's date, assumed at −07:00;
            // the same still read: its wall clock 2026-09-12 13:16:27.
            let reported = 1_789_244_187.353
            let rows: [(path: String, wall: Int64?, created: Double?)] = [
                ("unread.jpg", nil, reported),
                ("read.jpg", 20_260_912_131_627, reported),
                ("before1970.jpg", nil, -0.5),
            ]
            let indexesBefore = try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                for row in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (
                            library_root_id, relative_path, relative_path_key, sort_key, name_sort_key,
                            capture_wall_compact, created_at_unix, assumed_utc_offset_seconds
                        ) VALUES (1, ?, ?, ?, ?, ?, ?, -25200)
                        """,
                        arguments: [row.path, row.path, row.path, row.path, row.wall, row.created]
                    )
                }
                return try Set(String.fetchAll(
                    db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND sql LIKE '%best_capture_local%'"
                ))
            }
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.wholeSecondCaptureLocalMigrationIdentifier)
            let (local, indexesAfter) = try await queue.read { db in
                try (
                    Dictionary(uniqueKeysWithValues: Row.fetchAll(
                        db, sql: "SELECT relative_path, best_capture_local FROM media_asset"
                    ).map { ($0["relative_path"] as String, $0["best_capture_local"] as Double?) }),
                    Set(String.fetchAll(
                        db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND sql LIKE '%best_capture_local%'"
                    ))
                )
            }
            #expect(local["read.jpg"] == 1_789_218_987) // 2026-09-12 13:16:27 read as UTC
            #expect(local["unread.jpg"] == local["read.jpg"])
            #expect(local["before1970.jpg"] == -1 - 25200)
            #expect(!indexesBefore.isEmpty)
            #expect(indexesAfter == indexesBefore)
        }

        // Validates: APP-063
        /// ADR 0009: v13 turns the one enrichment stamp into the metadata stamp and gives every
        /// row the rendering stamp it already had in effect — except a card's or camera's still
        /// or RAW without a preview, whose thumbnail was QuickLook's or the camera's, not a
        /// rendering, and which is rendered again.
        /// v20 (ADR 0046 §2): an account's existing rows are stills, each named by its asset's
        /// folder, so each takes its folder as its source item ID; no other kind gets one.
        @Test func theSourceItemMigrationNamesAccountRowsByTheirFolder() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.sourceProductsMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/RemoteStaging/family', 'immichAccount')")
                for (root, path) in [(1, "2026/a.jpg"), (2, "a1/IMG_1.JPG"), (2, "b2/IMG_2.HEIC")] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind)
                        VALUES (?, ?, ?, ?, ?, 'image')
                        """,
                        arguments: [root, path, path, path, path]
                    )
                }
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let named = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Row.fetchAll(db, sql: "SELECT relative_path, source_item_id FROM media_asset ORDER BY relative_path")
                    .map { row -> String in
                        let path: String = row["relative_path"]
                        let item: String? = row["source_item_id"]
                        return "\(path)=\(item ?? "nil")"
                    }
            }
            #expect(named == ["2026/a.jpg=nil", "a1/IMG_1.JPG=a1", "b2/IMG_2.HEIC=b2"])
        }

        /// v61 (ADR 0054): every Immich account owes a full resync, so each external asset is
        /// listed with its path checksum, and a mirror goes with either of its roots.
        @Test func theMirrorsMigrationOwesEveryAccountAResyncAndAMirrorGoesWithItsRoots() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.copiesMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/RemoteStaging/family', 'immichAccount')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (3, '/Other', 'library')")
            }
            try CatalogStore.migrator.migrate(queue)

            let owed = try await queue.write { db -> Int? in
                try MirrorGateway.record(accountRootID: 2, libraryRootID: 1, serverPrefix: "/mnt/od/", db: db)
                try MirrorGateway.record(accountRootID: 2, libraryRootID: 3, serverPrefix: "/mnt/other/", db: db)
                try MirrorGateway.record(accountRootID: 2, libraryRootID: 1, serverPrefix: "/mnt/od/Pictures/", db: db)
                return try Int.fetchOne(db, sql: "SELECT resync_owed FROM library_root WHERE id = 2")
            }
            #expect(owed == 1)
            try await queue.write { db in
                // A library has a set of prefixes (v80).
                #expect(try MirrorGateway.serverPrefixes(accountRootID: 2, libraryRootID: 1, db: db) == ["/mnt/od/", "/mnt/od/Pictures/"])
                try db.execute(sql: "DELETE FROM library_root WHERE id = 3")
                #expect(try MirrorGateway.mirrors(ofAccount: 2, db: db).map(\.libraryRootID) == [1])
                try db.execute(sql: "DELETE FROM library_root WHERE id = 2")
                #expect(try MirrorGateway.mirrors(ofAccount: 2, db: db).isEmpty)
            }
        }

        // Validates: APP-081
        /// v80 (ADR 0054): a library's one prefix becomes the first of its set, and a pair whose
        /// rows have no digest takes its own key in place of the asset's path checksum, which two
        /// servers can share; a pair of a digested file keeps the digest.
        @Test func theMirrorPrefixesMigrationKeepsThePrefixAndGivesEachPairItsOwnKey() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.photoCopyKeyMigrationIdentifier)
            let checksum = ImmichPathChecksum(serverPath: "/srv/a/2024/IMG_1.JPG").data
            let digest = Data(repeating: 7, count: 20)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/RemoteStaging/family', 'immichAccount')")
                let rows: [(Int64, String, Data?)] = [
                    (1, "2024/IMG_1.JPG", nil), (2, "a/IMG_1.JPG", checksum),
                    (1, "2024/IMG_2.JPG", nil), (2, "b/IMG_2.JPG", Data(repeating: 9, count: 20)),
                ]
                for (root, path, sha1) in rows {
                    try db.execute(sql: """
                    INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, format, byte_size,
                                             created_at_unix, content_modified_at_unix, source_path_sha1)
                    VALUES (?, ?, ?, ?, 'image', 'JPEG', 100, 1600000000, 1600000060, ?)
                    """, arguments: [root, path, path.lowercased(), String(path.split(separator: "/").last ?? ""), sha1])
                }
                try db.execute(sql: """
                UPDATE media_asset SET content_sha1 = ?, content_hash_source_size = 100, content_hash_source_mtime = 1600000060
                WHERE library_root_id = 1 AND relative_path = '2024/IMG_2.JPG'
                """, arguments: [digest])
                try db.execute(sql: "INSERT INTO immich_mirror (account_root_id, library_root_id, server_prefix) VALUES (2, 1, '/srv/a/')")
                try db.execute(sql: """
                INSERT INTO immich_mirror_pair (library_root_id, file_path, account_root_id, asset_path)
                VALUES (1, '2024/IMG_1.JPG', 2, 'a/IMG_1.JPG'), (1, '2024/IMG_2.JPG', 2, 'b/IMG_2.JPG')
                """)
                #expect(try Data.fetchAll(db, sql: "SELECT copy_key FROM media_asset WHERE relative_path LIKE '%IMG_1.JPG'") == [checksum, checksum])
            }
            try CatalogStore.migrator.migrate(queue)

            try await queue.write { db in
                let pairKey = Data("pair:2:a/IMG_1.JPG".utf8)
                #expect(try Data.fetchAll(db, sql: "SELECT copy_key FROM media_asset WHERE relative_path LIKE '%IMG_1.JPG'") == [pairKey, pairKey])
                #expect(try Data.fetchAll(db, sql: "SELECT copy_key FROM media_asset WHERE relative_path LIKE '%IMG_2.JPG'") == [digest, digest])
                #expect(try Int.fetchAll(db, sql: "SELECT has_copies FROM media_asset ORDER BY rowid") == [1, 1, 1, 1])
                #expect(try MirrorGateway.serverPrefixes(accountRootID: 2, libraryRootID: 1, db: db) == ["/srv/a/"])
                try MirrorGateway.record(accountRootID: 2, libraryRootID: 1, serverPrefix: "/srv/b/", db: db)
                #expect(try MirrorGateway.mirrors(ofAccount: 2, db: db).map(\.serverPrefixes) == [["/srv/a/", "/srv/b/"]])
                // A pair inserted after the migration takes the same kind of key.
                try db.execute(sql: "DELETE FROM immich_mirror_pair WHERE file_path = '2024/IMG_1.JPG'")
                #expect(try Data.fetchAll(db, sql: "SELECT copy_key FROM media_asset WHERE copy_key IS NOT NULL AND relative_path LIKE '%IMG_1.JPG'").isEmpty)
                try db.execute(sql: "INSERT INTO immich_mirror_pair VALUES (1, '2024/IMG_1.JPG', 2, 'a/IMG_1.JPG')")
                #expect(try Data.fetchAll(db, sql: "SELECT copy_key FROM media_asset WHERE relative_path LIKE '%IMG_1.JPG'") == [pairKey, pairKey])
            }
        }

        // Validates: APP-081
        /// v85 (ADR 0054): a pair v83 split because its asset was listed with another modification
        /// time becomes one photo, shown from the library, with the file's digest as its key; a
        /// pair v83 made one photo keeps its key; a pair whose read digests differ stays two photos.
        @Test func theMirrorPairMigrationJoinsPairsSplitByTimeAlone() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.sourceUnreadHiddenMigrationIdentifier)
            let fileDigest = Data(repeating: 7, count: 20)
            let editedDigest = Data(repeating: 9, count: 20)
            let otherDigest = Data(repeating: 8, count: 20)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/RemoteStaging/family', 'immichAccount')")
                // `split` is the asset of another time, `joined` the asset of the file's time,
                // `edited` an asset whose own digest differs.
                let seeds = [
                    PairRowSeed(root: 1, path: "2024/split.JPG", mtime: 1_600_014_160, digest: fileDigest),
                    PairRowSeed(root: 2, path: "s/split.JPG", mtime: 1_600_000_060, digest: nil),
                    PairRowSeed(root: 1, path: "2024/joined.JPG", mtime: 1_600_000_060, digest: nil),
                    PairRowSeed(root: 2, path: "j/joined.JPG", mtime: 1_600_000_060, digest: nil),
                    PairRowSeed(root: 1, path: "2024/edited.JPG", mtime: 1_600_000_060, digest: editedDigest),
                    PairRowSeed(root: 2, path: "e/edited.JPG", mtime: 1_600_000_060, digest: otherDigest),
                ]
                for seed in seeds {
                    try db.execute(sql: """
                    INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, format, byte_size,
                                             created_at_unix, content_modified_at_unix)
                    VALUES (?, ?, ?, ?, 'image', 'JPEG', 100, 1600000000, ?)
                    """, arguments: [seed.root, seed.path, seed.path.lowercased(), String(seed.path.split(separator: "/").last ?? ""), seed.mtime])
                    if let digest = seed.digest {
                        try db.execute(sql: """
                        UPDATE media_asset SET content_sha1 = ?, content_hash_source_size = 100, content_hash_source_mtime = ?
                        WHERE library_root_id = ? AND relative_path = ?
                        """, arguments: [digest, seed.mtime, seed.root, seed.path])
                    }
                }
                try db.execute(sql: "INSERT INTO immich_mirror (account_root_id, library_root_id, server_prefix) VALUES (2, 1, '/srv/a/')")
                try db.execute(sql: """
                INSERT INTO immich_mirror_pair (library_root_id, file_path, account_root_id, asset_path)
                VALUES (1, '2024/split.JPG', 2, 's/split.JPG'), (1, '2024/joined.JPG', 2, 'j/joined.JPG'),
                       (1, '2024/edited.JPG', 2, 'e/edited.JPG')
                """)
                #expect(try Data.fetchOne(db, sql: "SELECT copy_key FROM media_asset WHERE relative_path = 's/split.JPG'") == nil)
            }
            try CatalogStore.migrator.migrate(queue)

            let rows = try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT relative_path, copy_key, shown_copy_root_id, has_copies FROM media_asset")
                    .reduce(into: [String: PairRowFacts]()) { facts, row in
                        facts[row[0]] = PairRowFacts(key: row[1], shownRoot: row[2], hasCopies: row[3])
                    }
            }
            let leftovers = try await queue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_temp_master WHERE name = 'v85_split_pair_row'")
            }
            let joinedKey = Data("pair:2:j/joined.JPG".utf8)
            #expect(rows["2024/split.JPG"] == PairRowFacts(key: fileDigest, shownRoot: nil, hasCopies: 1))
            #expect(rows["s/split.JPG"] == PairRowFacts(key: fileDigest, shownRoot: 1, hasCopies: 1), "shown from the library")
            #expect(rows["2024/joined.JPG"]?.key == joinedKey)
            #expect(rows["j/joined.JPG"]?.key == joinedKey)
            #expect(rows["2024/edited.JPG"] == PairRowFacts(key: editedDigest, shownRoot: nil, hasCopies: 0))
            #expect(rows["e/edited.JPG"] == PairRowFacts(key: otherDigest, shownRoot: nil, hasCopies: 0))
            #expect(leftovers == 0)
        }

        // Validates: APP-104
        /// v86 (ADR 0071): the Edit pane's Log choice becomes the Source override. None — the
        /// person's "not log" — is Neutral HLG, an encoding stays that encoding, and each recipe is
        /// left in the form the Store writes it, so saving the same edit again is no change. Rows
        /// without a Log choice are untouched.
        @Test func theSourceMigrationTurnsALogChoiceIntoASourceOverride() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.mirrorPairOnePhotoMigrationIdentifier)
            // As the Store wrote them before v86: sorted keys, every non-optional value present.
            let stored: [String: String?] = [
                "none.MOV": #"{"blackPoint":0,"brightness":0,"contrast":0,"crop":{"height":0.5,"left":0.25,"top":0.25,"width":0.5},"#
                    + #""exposure":1,"flipHorizontal":false,"flipVertical":false,"highlights":0,"logEncoding":"none","#
                    + #""quarterTurns":0,"saturation":0,"shadows":0,"straighten":0,"vibrance":0,"vignette":0,"#
                    + #""vignetteFeather":50,"vignetteMidpoint":50}"#,
                "slog.MOV": #"{"blackPoint":0,"brightness":0,"contrast":0,"exposure":0,"flipHorizontal":false,"#
                    + #""flipVertical":false,"highlights":0,"logEncoding":"sLog3\/sGamut3Cine","quarterTurns":0,"#
                    + #""saturation":0,"shadows":0,"straighten":0,"trimStart":1.5,"vibrance":0,"vignette":0,"#
                    + #""vignetteFeather":50,"vignetteMidpoint":50}"#,
                "plain.MOV": #"{"blackPoint":0,"brightness":0,"contrast":0,"exposure":0.5,"flipHorizontal":false,"#
                    + #""flipVertical":false,"highlights":0,"quarterTurns":0,"saturation":0,"shadows":0,"straighten":0,"#
                    + #""vibrance":0,"vignette":0,"vignetteFeather":50,"vignetteMidpoint":50}"#,
                "unedited.MOV": nil,
            ]
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Movies', 'library')")
                for (path, json) in stored {
                    try db.execute(sql: """
                    INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, format, byte_size,
                                             created_at_unix, content_modified_at_unix, edit_recipe_json)
                    VALUES (1, ?, ?, ?, 'video', 'MOV', 100, 1600000000, 1600000060, ?)
                    """, arguments: [path, path.lowercased(), path, json])
                }
            }
            try CatalogStore.migrator.migrate(queue)

            let migrated = try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT relative_path, edit_recipe_json FROM media_asset")
                    .reduce(into: [String: String?]()) { $0[$1["relative_path"]] = $1["edit_recipe_json"] as String? }
            }
            let framing = try await queue.read { db in
                try String.fetchOne(db, sql: "SELECT framing_json FROM media_asset WHERE relative_path = 'none.MOV'")
            }
            // v103 keeps the crop beside the recipe (ADR 0095).
            let crop = EditCrop(left: 0.25, top: 0.25, width: 0.5, height: 0.5)
            #expect(try migrated["none.MOV"] == CatalogStore.editRecipeJSON(EditRecipe(exposure: 1, source: .neutral)))
            #expect(try CatalogStore.framing(json: framing) == EditFraming(crop: crop))
            let sLog3 = LogEncoding(curve: .sLog3, gamut: .sGamut3Cine)
            #expect(try migrated["slog.MOV"] == CatalogStore.editRecipeJSON(EditRecipe(trimStart: 1.5, source: .log(sLog3))))
            #expect(migrated["plain.MOV"] == stored["plain.MOV"])
            #expect(migrated["unedited.MOV"] == .some(nil))
        }

        /// v87 (ADR 0073): the catalog holds Settings' default look, on, and every RAW Otos rendered
        /// is released once so enrichment draws it with the look. Other rows are untouched. v88
        /// replaces the look (ADR 0075).
        @Test func theDefaultLookMigrationTurnsTheLookOnAndReleasesRenderedRAWs() async throws {
            let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.videoSourceMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for (path, kind, rendered) in [("a.ARW", "raw", true), ("b.ARW", "raw", false), ("c.JPG", "image", true)] {
                    try db.execute(sql: """
                    INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, byte_size,
                                             rendered_source_size, rendered_source_mtime)
                    VALUES (1, ?, ?, ?, ?, 100, ?, ?)
                    """, arguments: [path, path.lowercased(), path, kind, rendered ? 100 : nil, rendered ? 1_600_000_000 : nil])
                }
            }
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.defaultLookMigrationIdentifier)

            let (applies, rendered) = try await queue.read { db in
                try (
                    Bool.fetchOne(db, sql: "SELECT applies FROM default_look"),
                    Row.fetchAll(db, sql: "SELECT relative_path, rendered_source_size FROM media_asset")
                        .reduce(into: [String: Bool]()) { $0[$1["relative_path"]] = ($1["rendered_source_size"] as Int64?) != nil }
                )
            }
            #expect(applies == true)
            #expect(rendered == ["a.ARW": false, "b.ARW": false, "c.JPG": true])
        }

    #endif
    // Validates: APP-109
    /// v88 (ADR 0075): the default look is gone. Settings' row becomes Apply Auto's, its value
    /// kept. Every RAW drawn with the look is released: one with no recipe gets Auto, one with
    /// its own edit is drawn without the look. A recipe that named a look loses the member:
    /// turned off, the photo stays reverted and its rendering stands; turned on alone, the photo
    /// has no recipe again under its next revision; turned on with other edits, they stay and the
    /// photo is drawn again. A still that is not a RAW is untouched.
    @Test(arguments: [true, false])
    func theDefaultAutoMigrationReplacesTheLook(lookWasOn: Bool) async throws {
        let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.defaultLookMigrationIdentifier)
        let (lookOff, lookOnly, lookAndExposure, edit) = (V88Recipes.lookOff, V88Recipes.lookOnly, V88Recipes.lookAndExposure, V88Recipes.edit)
        let seeds: [(path: String, kind: String, recipe: String?)] = [
            ("unedited.ARW", "raw", nil), ("edited.ARW", "raw", edit), ("off.ARW", "raw", lookOff),
            ("only.ARW", "raw", lookOnly), ("exposed.ARW", "raw", lookAndExposure), ("still.JPG", "image", nil),
        ]
        try await queue.write { db in
            try db.execute(sql: "UPDATE default_look SET applies = ?", arguments: [lookWasOn])
            try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
            for seed in seeds {
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, byte_size,
                                         rendered_source_size, rendered_source_mtime, edit_recipe_json, edit_revision, rendered_revision)
                VALUES (1, ?, ?, ?, ?, 100, 100, 1600000000, ?, ?, ?)
                """, arguments: [seed.path, seed.path.lowercased(), seed.path, seed.kind, seed.recipe,
                                 seed.recipe == nil ? 0 : 3, seed.recipe == nil ? 0 : 3])
            }
        }
        try CatalogStore.migrator.migrate(queue)

        let (applies, autoWritten, rows) = try await queue.read { db in
            try (
                Bool.fetchOne(db, sql: "SELECT videos FROM default_auto"),
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_asset WHERE default_auto_revision IS NOT NULL"),
                Row.fetchAll(db, sql: """
                SELECT relative_path, edit_recipe_json, edit_revision, rendered_source_size FROM media_asset
                """).reduce(into: [String: MigratedEdit]()) {
                    $0[$1["relative_path"]] = MigratedEdit(
                        recipe: $1["edit_recipe_json"], revision: $1["edit_revision"],
                        rendered: ($1["rendered_source_size"] as Int64?) != nil
                    )
                }
            )
        }
        #expect(applies == lookWasOn)
        #expect(autoWritten == 0)
        #expect(rows["unedited.ARW"] == MigratedEdit(recipe: nil, revision: 0, rendered: !lookWasOn))
        #expect(rows["edited.ARW"] == MigratedEdit(recipe: edit, revision: 3, rendered: !lookWasOn))
        #expect(rows["off.ARW"] == MigratedEdit(recipe: V88Recipes.lookOffWithoutLook, revision: 3, rendered: true))
        #expect(rows["only.ARW"] == MigratedEdit(recipe: nil, revision: 4, rendered: false))
        #expect(rows["exposed.ARW"] == MigratedEdit(recipe: edit, revision: 4, rendered: false))
        #expect(rows["still.JPG"] == MigratedEdit(recipe: nil, revision: 0, rendered: true))
        let decoded = try #require(try CatalogStore.editRecipe(json: rows["exposed.ARW"]?.recipe))
        #expect(decoded == EditRecipe(exposure: 0.5))
    }

    // Validates: APP-109
    /// v89 (ADR 0076): while Apply Auto is on, a recipe Auto wrote that nobody saved over is taken
    /// back under its next revision and its rendering released, so Auto is read again on the
    /// current chain, and every rendered video no phone maker recorded with no recipe is released,
    /// so it gets camera Auto. A recipe saved over Auto, an edited video, a phone's video and a
    /// still keep theirs; with the setting off, nothing changes.
    @Test(arguments: [true, false])
    func theCameraAutoMigrationRedrawsWhatAutoCovers(autoOn: Bool) async throws {
        let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.defaultAutoMigrationIdentifier)
        let recipe = V88Recipes.edit
        let seeds = [
            V89Seed(path: "auto.ARW", kind: "raw", recipe: recipe, revision: 1, auto: 1, make: nil),
            V89Seed(path: "changed.ARW", kind: "raw", recipe: recipe, revision: 2, auto: 1, make: nil),
            V89Seed(path: "camera.MP4", kind: "video", recipe: nil, revision: 0, auto: nil, make: "Sony"),
            V89Seed(path: "unknown.MOV", kind: "video", recipe: nil, revision: 0, auto: nil, make: nil),
            V89Seed(path: "phone.MOV", kind: "video", recipe: nil, revision: 0, auto: nil, make: " Apple "),
            V89Seed(path: "edited.MP4", kind: "video", recipe: recipe, revision: 3, auto: nil, make: "Sony"),
            V89Seed(path: "still.JPG", kind: "image", recipe: nil, revision: 0, auto: nil, make: nil),
        ]
        try await queue.write { db in
            try db.execute(sql: "UPDATE default_auto SET applies = ?", arguments: [autoOn])
            try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
            for seed in seeds {
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, byte_size,
                                         rendered_source_size, rendered_source_mtime, edit_recipe_json, edit_revision,
                                         rendered_revision, default_auto_revision)
                VALUES (1, ?, ?, ?, ?, 100, 100, 1600000000, ?, ?, ?, ?)
                """, arguments: [
                    seed.path, seed.path.lowercased(), seed.path, seed.kind, seed.recipe, seed.revision, seed.revision, seed.auto,
                ])
                if let make = seed.make {
                    try db.execute(
                        sql: "INSERT INTO asset_metadata (library_root_id, relative_path, camera_make) VALUES (1, ?, ?)",
                        arguments: [seed.path, make]
                    )
                }
            }
        }
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.cameraAutoMigrationIdentifier)

        let rows = try await queue.read { db in
            try Row.fetchAll(db, sql: """
            SELECT relative_path, edit_recipe_json, edit_revision, rendered_source_size FROM media_asset
            """).reduce(into: [String: MigratedEdit]()) {
                $0[$1["relative_path"]] = MigratedEdit(
                    recipe: $1["edit_recipe_json"], revision: $1["edit_revision"], rendered: ($1["rendered_source_size"] as Int64?) != nil
                )
            }
        }
        let untouched = autoOn ? MigratedEdit(recipe: nil, revision: 2, rendered: false) : MigratedEdit(recipe: recipe, revision: 1, rendered: true)
        #expect(rows["auto.ARW"] == untouched)
        #expect(rows["changed.ARW"] == MigratedEdit(recipe: recipe, revision: 2, rendered: true))
        #expect(rows["camera.MP4"] == MigratedEdit(recipe: nil, revision: 0, rendered: !autoOn))
        #expect(rows["unknown.MOV"] == MigratedEdit(recipe: nil, revision: 0, rendered: !autoOn))
        #expect(rows["phone.MOV"] == MigratedEdit(recipe: nil, revision: 0, rendered: true))
        #expect(rows["edited.MP4"] == MigratedEdit(recipe: recipe, revision: 3, rendered: true))
        #expect(rows["still.JPG"] == MigratedEdit(recipe: nil, revision: 0, rendered: true))
    }

    // Validates: ENR-041
    /// v100, v101 (ADR 0093) and v102 (ADR 0094): a RAW's preview is owed its HDR again, Vivid's from v101; a preview
    /// not yet made and any other still's are not.
    @Test func theRAWPreviewHDRMigrationOwesRAWsTheirHDRAgain() async throws {
        let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.rawVersionWishMigrationIdentifier)
        let vivid = try CatalogStore.editRecipeJSON(EditRecipe.neutral.vivid)
        let normal = try CatalogStore.editRecipeJSON(EditRecipe(exposure: 0.5, auto: .normal))
        let rows = [
            V99Preview(path: "normal.ARW", kind: "raw", recipe: normal, preview: "n"),
            V99Preview(path: "unedited.ARW", kind: "raw", recipe: nil, preview: "u"),
            V99Preview(path: "vivid.ARW", kind: "raw", recipe: vivid, preview: "v"),
            V99Preview(path: "unrendered.ARW", kind: "raw", recipe: nil, preview: nil),
            V99Preview(path: "photo.HEIC", kind: "image", recipe: nil, preview: "p"),
        ]
        try await queue.write { db in
            try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
            for row in rows {
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, byte_size,
                                         rendered_source_size, edit_recipe_json, preview_path, preview_hdr_owed)
                VALUES (1, ?, ?, ?, ?, 100, ?, ?, ?, 0)
                """, arguments: [
                    row.path, row.path.lowercased(), row.path, row.kind, row.preview == nil ? nil : 100, row.recipe, row.preview,
                ])
            }
        }
        for (migration, expected) in [
            (CatalogSchema.rawPreviewHDRMigrationIdentifier, ["normal.ARW", "unedited.ARW"]),
            (CatalogSchema.vividPreviewHDRMigrationIdentifier, ["normal.ARW", "unedited.ARW", "vivid.ARW"]),
        ] {
            try CatalogStore.migrator.migrate(queue, upTo: migration)
            let owed = try await queue.read { db in
                try String.fetchAll(db, sql: "SELECT relative_path FROM media_asset WHERE preview_hdr_owed = 1 ORDER BY relative_path")
            }
            #expect(owed == expected)
        }
        // v102: one rendered again since is owed it once more.
        try await queue.write { db in try db.execute(sql: "UPDATE media_asset SET preview_hdr_owed = 0") }
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.rawIPhoneLookMigrationIdentifier)
        let owed = try await queue.read { db in
            try String.fetchAll(db, sql: "SELECT relative_path FROM media_asset WHERE preview_hdr_owed = 1 ORDER BY relative_path")
        }
        #expect(owed == ["normal.ARW", "unedited.ARW", "vivid.ARW"])
    }

    // Validates: APP-116
    /// v96 (ADR 0088): RAWs keep Normal, and a RAW recipe Auto wrote that nobody saved over says it
    /// is Normal's, its revision and rendering kept; any other recipe is left as it is.
    @Test func theAutoKindMigrationNamesTheAutoRAWsHave() async throws {
        let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.previewHDRMigrationIdentifier)
        let recipe = EditRecipe(exposure: 0.5, shadows: 20)
        let json = try CatalogStore.editRecipeJSON(recipe)
        let seeds = [
            V89Seed(path: "auto.ARW", kind: "raw", recipe: json, revision: 1, auto: 1, make: nil),
            V89Seed(path: "changed.ARW", kind: "raw", recipe: json, revision: 2, auto: 1, make: nil),
            V89Seed(path: "camera.MP4", kind: "video", recipe: json, revision: 1, auto: 1, make: nil),
            V89Seed(path: "unedited.ARW", kind: "raw", recipe: nil, revision: 0, auto: nil, make: nil),
        ]
        try await queue.write { db in
            try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
            for seed in seeds {
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, byte_size,
                                         rendered_source_size, rendered_source_mtime, edit_recipe_json, edit_revision,
                                         rendered_revision, default_auto_revision)
                VALUES (1, ?, ?, ?, ?, 100, 100, 1600000000, ?, ?, ?, ?)
                """, arguments: [
                    seed.path, seed.path.lowercased(), seed.path, seed.kind, seed.recipe, seed.revision, seed.revision, seed.auto,
                ])
            }
        }
        try CatalogStore.migrator.migrate(queue)

        let named = try CatalogStore.editRecipeJSON(EditRecipe(exposure: 0.5, shadows: 20, auto: .normal))
        for seed in seeds {
            let row = try #require(try await queue.read { db in
                try Row.fetchOne(
                    db, sql: "SELECT edit_recipe_json, edit_revision, rendered_source_size FROM media_asset WHERE relative_path = ?",
                    arguments: [seed.path]
                ).map {
                    MigratedEdit(
                        recipe: $0["edit_recipe_json"], revision: $0["edit_revision"], rendered: ($0["rendered_source_size"] as Int64?) != nil
                    )
                }
            })
            let recipe = seed.path == "auto.ARW" ? named : seed.recipe
            #expect(row == MigratedEdit(recipe: recipe, revision: seed.revision, rendered: true), "\(seed.path)")
        }
        let kind = try await queue.read { try String.fetchOne($0, sql: "SELECT raw_auto FROM default_auto") }
        #expect(kind == "normal")
    }

    // Validates: APP-109
    /// v98 (ADR 0090): the one switch becomes a choice for RAWs, which keeps the Auto it named or
    /// is none, and one for videos; no item's recipe or rendering changes.
    @Test(arguments: [(true, "vivid", "vivid"), (true, "normal", "normal"), (false, "vivid", nil)] as [(Bool, String, String?)])
    func theAutoByKindMigrationKeepsWhatWasChosen(applied: Bool, kind: String, expected: String?) async throws {
        let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.rawConversionMigrationIdentifier)
        try await queue.write { db in
            try db.execute(sql: "UPDATE default_auto SET applies = ?, raw_auto = ?", arguments: [applied, kind])
        }
        try CatalogStore.migrator.migrate(queue)
        let rows = try await queue.read { db in
            try Row.fetchAll(db, sql: "SELECT raw_auto, videos FROM default_auto").map { ($0["raw_auto"] as String?, $0["videos"] as Bool) }
        }
        #expect(rows.count == 1 && rows[0].0 == expected && rows[0].1 == applied)
    }

    // Validates: APP-109
    /// v90 (issue #71): Exposure's range grew from ±4 to ±5 stops, so, while Apply Auto is on, a
    /// recipe Auto wrote that nobody saved over and whose Exposure sits at the old range's end is
    /// taken back under its next revision with its rendering released, and Auto is read again
    /// with the wider range. Auto's values inside the old range, and a recipe saved over Auto,
    /// keep theirs; with the setting off, nothing changes.
    @Test(arguments: [true, false])
    func theExposureRangeMigrationRereadsAutoAtTheOldEnd(autoOn: Bool) async throws {
        let databaseURL = try makeTestDirectory().appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.cameraAutoMigrationIdentifier)
        let recipe = V88Recipes.auto(exposure:)
        let seeds = [
            V89Seed(path: "clamped.MP4", kind: "video", recipe: recipe("4"), revision: 1, auto: 1, make: "Sony"),
            V89Seed(path: "dark.ARW", kind: "raw", recipe: recipe("-4"), revision: 2, auto: 2, make: nil),
            V89Seed(path: "inside.MP4", kind: "video", recipe: recipe("3.95"), revision: 1, auto: 1, make: "Sony"),
            V89Seed(path: "saved.MP4", kind: "video", recipe: recipe("4"), revision: 2, auto: 1, make: "Sony"),
            V89Seed(path: "edited.ARW", kind: "raw", recipe: recipe("4"), revision: 1, auto: nil, make: nil),
        ]
        try await queue.write { db in
            try db.execute(sql: "UPDATE default_auto SET applies = ?", arguments: [autoOn])
            try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
            for seed in seeds {
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, name_sort_key, name, kind, byte_size,
                                         rendered_source_size, rendered_source_mtime, edit_recipe_json, edit_revision,
                                         rendered_revision, default_auto_revision)
                VALUES (1, ?, ?, ?, ?, 100, 100, 1600000000, ?, ?, ?, ?)
                """, arguments: [
                    seed.path, seed.path.lowercased(), seed.path, seed.kind, seed.recipe, seed.revision, seed.revision, seed.auto,
                ])
            }
        }
        try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.exposureRangeMigrationIdentifier)

        let rows = try await queue.read { db in
            try Row.fetchAll(db, sql: """
            SELECT relative_path, edit_recipe_json, edit_revision, rendered_source_size, default_auto_revision FROM media_asset
            """).reduce(into: [String: (MigratedEdit, Int64?)]()) {
                $0[$1["relative_path"]] = (MigratedEdit(
                    recipe: $1["edit_recipe_json"], revision: $1["edit_revision"], rendered: ($1["rendered_source_size"] as Int64?) != nil
                ), $1["default_auto_revision"])
            }
        }
        func kept(_ seed: V89Seed) -> (MigratedEdit, Int64?) {
            (MigratedEdit(recipe: seed.recipe, revision: seed.revision, rendered: true), seed.auto)
        }
        for seed in seeds {
            let reread = autoOn && seed.auto == seed.revision && (seed.recipe == recipe("4") || seed.recipe == recipe("-4"))
            let expected = reread ? (MigratedEdit(recipe: nil, revision: seed.revision + 1, rendered: false), nil) : kept(seed)
            let row = try #require(rows[seed.path])
            #expect(row.0 == expected.0 && row.1 == expected.1, "\(seed.path): \(row)")
        }
    }

    /// Recipes as v87's Store wrote them (sorted keys, the encoder's own numbers), kept out of
    /// the test's body so their braces stay in strings of their own.
    private enum V88Recipes {
        static let neutral = [
            #""flipHorizontal":false,"flipVertical":false,"highlights":0,"quarterTurns":0,"saturation":0,"#,
            #""shadows":0,"straighten":0,"vibrance":0,"vignette":0,"vignetteFeather":50,"vignetteMidpoint":50}"#,
        ].joined()
        static let lookOff = #"{"blackPoint":0,"brightness":0,"contrast":20,"defaultLook":false,"exposure":0,"# + neutral
        static let lookOnly = #"{"blackPoint":0,"brightness":0,"contrast":0,"defaultLook":true,"exposure":0,"# + neutral
        static let lookAndExposure = #"{"blackPoint":0,"brightness":0,"contrast":0,"defaultLook":true,"exposure":0.5,"# + neutral
        static let edit = #"{"blackPoint":0,"brightness":0,"contrast":0,"exposure":0.5,"# + neutral
        /// A recipe Auto wrote, with `exposure` as the Store's encoder writes it.
        static func auto(exposure: String) -> String {
            #"{"blackPoint":0,"brightness":0,"contrast":92,"exposure":"# + exposure + "," + neutral
        }

        static let lookOffWithoutLook = lookOff.replacingOccurrences(of: #""defaultLook":false,"#, with: "")
    }

    /// A row v89's test writes before migrating.
    private struct V99Preview {
        let path: String
        let kind: String
        let recipe: String?
        let preview: String?
    }

    private struct V89Seed {
        let path: String
        let kind: String
        let recipe: String?
        let revision: Int64
        let auto: Int64?
        let make: String?
    }

    /// A row's edit and rendering after v88.
    private struct MigratedEdit: Equatable {
        let recipe: String?
        let revision: Int64
        let rendered: Bool
    }

    /// A row a pair migration test writes before migrating.
    private struct PairRowSeed {
        let root: Int64
        let path: String
        let mtime: Int
        let digest: Data?
    }

    /// A row's copy facts after a migration: its key, the root of the copy shown before it, and
    /// whether another row shares its key.
    private struct PairRowFacts: Equatable {
        let key: Data?
        let shownRoot: Int64?
        let hasCopies: Int
    }

    // Frozen migrations' data tests run weekly (ADR 0078).
    #if !OTOS_SKIP_WEEKLY_TESTS
        /// v60 (ADR 0054, ADR 0018): every XXH3 digest is cleared, so its row owes a SHA-1, and
        /// every Immich account owes a full resync, which lists each asset with its checksum. Once
        /// two rows hold the same SHA-1, the triggers name the library's copy as the one shown.
        @Test func theCopiesMigrationClearsXXH3AndOwesEveryAccountAResync() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.assignedFacePhotoIndexMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/RemoteStaging/family', 'immichAccount')")
                for (root, path) in [(1, "IMG_1.JPG"), (2, "a1/IMG_1.JPG")] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind, byte_size, content_modified_at_unix,
                            content_hash_xxh3_128, content_hash_source_size, content_hash_source_mtime)
                        VALUES (?, ?, ?, ?, ?, 'image', 4, 1700000000, zeroblob(16), 4, 1700000000)
                        """,
                        arguments: [root, path, path, path, path]
                    )
                }
            }
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.copiesMigrationIdentifier)

            let (digests, owed) = try await queue.read { db in
                try (
                    Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_asset WHERE content_sha1 IS NOT NULL OR content_hash_source_size IS NOT NULL"),
                    Int.fetchOne(db, sql: "SELECT resync_owed FROM library_root WHERE id = 2")
                )
            }
            #expect(digests == 0)
            #expect(owed == 1)

            try await queue.write { db in
                try db.execute(sql: """
                UPDATE media_asset SET content_sha1 = zeroblob(20), content_hash_source_size = 4,
                    content_hash_source_mtime = 1700000000
                """)
            }
            let shown = try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT relative_path, shown_copy_root_id FROM media_asset ORDER BY relative_path")
                    .map { row -> String in
                        let path: String = row["relative_path"]
                        let root: Int64? = row["shown_copy_root_id"]
                        return "\(path)=\(root.map(String.init) ?? "shown")"
                    }
            }
            #expect(shown == ["IMG_1.JPG=shown", "a1/IMG_1.JPG=1"])
        }

        // Validates: APP-089
        /// v64 (ADR 0054): every photo whose copies disagree takes one choice — the choices made
        /// before acts were ordered rank Liked, then Disliked, then Not Rated — and every copy
        /// learns whether it has a present copy. A later act on one copy is every copy's.
        @Test func thePhotoCopiesMigrationGivesEachPhotoOneChoice() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.captureDayMigrationIdentifier)
            // Three photos of two copies each — Liked and Disliked, Disliked and Not Rated, Not
            // Rated twice — and one file with no copy.
            struct Copy {
                let root: Int
                let path: String
                let digest: UInt8
                let choice: String
            }
            let rows = [
                Copy(root: 1, path: "liked.JPG", digest: 1, choice: "liked"),
                Copy(root: 2, path: "a1/liked.JPG", digest: 1, choice: "disliked"),
                Copy(root: 1, path: "disliked.JPG", digest: 2, choice: "notRated"),
                Copy(root: 2, path: "a2/disliked.JPG", digest: 2, choice: "disliked"),
                Copy(root: 1, path: "plain.JPG", digest: 3, choice: "notRated"),
                Copy(root: 2, path: "a3/plain.JPG", digest: 3, choice: "notRated"),
                Copy(root: 1, path: "alone.JPG", digest: 4, choice: "liked"),
            ]
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/RemoteStaging/family', 'immichAccount')")
                for row in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind, byte_size, content_modified_at_unix, media_choice,
                            content_sha1, content_hash_source_size, content_hash_source_mtime)
                        VALUES (?, ?, ?, ?, ?, 'image', 4, 1700000000, ?, ?, 4, 1700000000)
                        """,
                        arguments: [row.root, row.path, row.path, row.path, row.path, row.choice, Data(repeating: row.digest, count: 20)]
                    )
                }
            }
            try CatalogStore.migrator.migrate(queue)

            func state() async throws -> [String] {
                try await queue.read { db in
                    try Row.fetchAll(db, sql: "SELECT relative_path, media_choice, has_copies FROM media_asset ORDER BY relative_path")
                        .map { row in "\(row["relative_path"] as String)=\(row["media_choice"] as String),\(row["has_copies"] as Int)" }
                }
            }
            #expect(try await state() == [
                "a1/liked.JPG=liked,1", "a2/disliked.JPG=disliked,1", "a3/plain.JPG=notRated,1",
                "alone.JPG=liked,0", "disliked.JPG=disliked,1", "liked.JPG=liked,1", "plain.JPG=notRated,1",
            ])

            try await queue.write { db in
                try db.execute(sql: "UPDATE media_asset SET media_choice = 'disliked' WHERE relative_path = 'a3/plain.JPG'")
            }
            #expect(try await state().filter { $0.contains("plain") } == ["a3/plain.JPG=disliked,1", "plain.JPG=disliked,1"])
        }

        @Test func theProductStampsMigrationStampsRenderingsExceptProvisionalOnes() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.renderSignatureMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/Volumes/Card', 'removableVolume')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (3, '/DeviceStaging/Cam', 'deviceMTP')")
                struct Row13 {
                    let root: Int
                    let path: String
                    let kind: String
                    let preview: String?
                }
                let rows = [
                    Row13(root: 1, path: "lib.jpg", kind: "image", preview: nil),
                    Row13(root: 2, path: "card.arw", kind: "raw", preview: nil),
                    Row13(root: 2, path: "card.heif", kind: "image", preview: "card.heic"),
                    Row13(root: 2, path: "card.mov", kind: "video", preview: nil),
                    Row13(root: 3, path: "cam.jpg", kind: "image", preview: nil),
                ]
                for row in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind, enriched_kind, preview_path, enriched_source_size, enriched_source_mtime)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 10, 20)
                        """,
                        arguments: [row.root, row.path, row.path, row.path, row.path, row.kind, row.kind, row.preview]
                    )
                }
            }

            // Up to this migration only: a later one (v25) retries a library still stamped with
            // no preview, which `lib.jpg` here is, and that is not this migration's decision.
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.productStampsMigrationIdentifier)

            let (metadataStamped, rendered) = try await queue.read { db in
                try (
                    Set(String.fetchAll(db, sql: "SELECT relative_path FROM media_asset WHERE metadata_source_size = 10 AND metadata_source_mtime = 20")),
                    Set(String.fetchAll(db, sql: "SELECT relative_path FROM media_asset WHERE rendered_source_size = 10 AND rendered_source_mtime = 20"))
                )
            }
            #expect(metadataStamped == ["lib.jpg", "card.arw", "card.heif", "card.mov", "cam.jpg"])
            #expect(rendered == ["lib.jpg", "card.heif", "card.mov"])
        }

        // Validates: ENR-016
        /// ADR 0035 backfill: the preview migration clears the enrichment stamps of library
        /// stills — so they re-enrich and gain a rendered thumbnail and preview — and leaves
        /// videos and card rows stamped.
        @Test func thePreviewMigrationReEnrichesLibraryStillsOnly() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                for statement in CatalogSchema.baselineStatements + CatalogSchema.fileIdentifierStatements {
                    try db.execute(sql: statement)
                }
                try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
                for identifier in [CatalogSchema.baselineMigrationIdentifier, CatalogSchema.fileIdentifierMigrationIdentifier] {
                    try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [identifier])
                }
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/Volumes/Card', 'removableVolume')")
                for (root, path, kind) in [(1, "still.jpg", "image"), (1, "clip.mov", "video"), (2, "card.jpg", "image")] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind, enriched_source_size, enriched_source_mtime)
                        VALUES (?, ?, ?, ?, ?, ?, 10, 20)
                        """,
                        arguments: [root, path, path, path, path, kind]
                    )
                }
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let stamped = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Set(String.fetchAll(
                    db, sql: "SELECT relative_path FROM media_asset WHERE metadata_source_size IS NOT NULL"
                ))
            }
            #expect(stamped == ["clip.mov", "card.jpg"])
        }

        // Validates: ENR-022
        /// A RAW whose upright original could not be decoded was stamped as read with no faces.
        /// The migration clears the faces stamp of a RAW with no face row, so it is read again,
        /// and leaves a RAW with faces, a still that is no RAW and an unread RAW as they were.
        @Test func theRawFacesMigrationReReadsOnlyRAWsStampedWithoutFaces() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let fresh = makeTestStore(location: .databaseFile(databaseURL))
            try await fresh.start(scansSavedLibraries: false)
            await fresh.shutdown()

            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                let rows: [(String, String, Int?)] = [
                    ("faceless.arw", "raw", 10), ("withFace.arw", "raw", 10), ("still.jpg", "image", 10), ("unread.arw", "raw", nil),
                ]
                for (path, kind, stamp) in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key,
                            name_sort_key, kind, faces_source_size, faces_source_mtime)
                        VALUES (1, ?, ?, ?, ?, ?, ?)
                        """,
                        arguments: [path, path, path, kind, stamp, stamp]
                    )
                }
                try db.execute(sql: """
                INSERT INTO face (library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                    landmarks, quality, analysis_revision)
                VALUES (1, 'withFace.arw', 0, 0, 0, 0.5, 0.5, x'00', 0.9, 1)
                """)
                try db.execute(
                    sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                    arguments: [CatalogSchema.rawFacesMigrationIdentifier]
                )
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let stamped = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Set(String.fetchAll(
                    db, sql: "SELECT relative_path FROM media_asset WHERE faces_source_size IS NOT NULL"
                ))
            }
            #expect(stamped == ["withFace.arw", "still.jpg"])
        }

        // Validates: ENR-022
        /// Faces revision 2 only turns more detections away, so the migration clears the faces
        /// stamp of a photo with a face read under revision 1, and leaves a photo stamped with no
        /// face, a photo whose faces revision 2 read, and an unread photo as they were.
        @Test func thePersonAdmissionMigrationReReadsOnlyPhotosWithEarlierFaces() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let fresh = makeTestStore(location: .databaseFile(databaseURL))
            try await fresh.start(scansSavedLibraries: false)
            await fresh.shutdown()

            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                let rows: [(String, Int?)] = [("faceless.jpg", 10), ("earlier.jpg", 10), ("current.jpg", 10), ("unread.jpg", nil)]
                for (path, stamp) in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key,
                            name_sort_key, kind, faces_source_size, faces_source_mtime)
                        VALUES (1, ?, ?, ?, 'image', ?, ?)
                        """,
                        arguments: [path, path, path, stamp, stamp]
                    )
                }
                for (path, revision) in [("earlier.jpg", 1), ("current.jpg", 2)] {
                    try db.execute(
                        sql: """
                        INSERT INTO face (library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                            landmarks, quality, analysis_revision)
                        VALUES (1, ?, 0, 0, 0, 0.5, 0.5, x'00', 0.9, ?)
                        """,
                        arguments: [path, revision]
                    )
                }
                try db.execute(
                    sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                    arguments: [CatalogSchema.personAdmissionMigrationIdentifier]
                )
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let stamped = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Set(String.fetchAll(
                    db, sql: "SELECT relative_path FROM media_asset WHERE faces_source_size IS NOT NULL"
                ))
            }
            #expect(stamped == ["faceless.jpg", "current.jpg"])
        }

        // Validates: ENR-031
        /// Faces read from originals become faces read from stored previews (ADR 0047): the
        /// migration drops the library claim's index pair, which owed faces, and clears every
        /// faces stamp, with faces or without, so every still is read again from its preview; the
        /// faces themselves stay until each re-reading replaces them.
        /// v35 (ADR 0047): a catalog from before it gains a video's face frames and each face's
        /// frame, and the library claim's index pair, made from the text the claim queries with.
        @Test func theVideoFacesMigrationAddsFramesAndTheLibraryClaimsIndexes() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            // v35 as it ran: on a catalog migrated up to it, before v60 renamed the digest it names.
            let dbQueue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(dbQueue, upTo: CatalogSchema.videoFacesMigrationIdentifier)

            let (assetColumns, faceColumns, indexes) = try await dbQueue.read { db in
                try (
                    Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('media_asset')")),
                    Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('face')")),
                    Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
                )
            }
            #expect(assetColumns.contains("face_frames_path"))
            #expect(faceColumns.contains("frame_index"))
            #expect(indexes.isSuperset(of: [EnrichmentClaimGateway.libraryGlobalIndexName, EnrichmentClaimGateway.libraryRootIndexName]))
        }

        // Validates: ARC-056
        /// v36 (ARC-056): every stored name key is made again from its row's path under its
        /// root's case capability — an empty key and the key of a path a reorganization moved a
        /// row from alike, for media and companions.
        @Test func thePathKeysMigrationMakesEveryKeyFromItsPath() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.videoFacesMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: """
                INSERT INTO library_root (id, path, kind, case_sensitive_names) VALUES
                    (1, '/Pictures', 'library', 0), (2, '/Sensitive', 'library', 1)
                """)
                for (root, path, key) in [
                    (1, "2026/IMG_1.JPG", ""),
                    (1, "2023/03/a.jpg", "a.jpg"),
                    (1, "b.jpg", "b.jpg"),
                    (2, "C.JPG", ""),
                ] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind)
                        VALUES (?, ?, ?, ?, ?, 'image')
                        """,
                        arguments: [root, path, key, path, path]
                    )
                }
                try db.execute(sql: """
                INSERT INTO media_companion (library_root_id, relative_path, relative_path_key, primary_relative_path, kind)
                VALUES (1, '2026/IMG_1.XMP', '', '2026/IMG_1.JPG', 'xmp')
                """)
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let keys = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Row.fetchAll(db, sql: """
                SELECT relative_path, relative_path_key FROM media_asset
                UNION ALL SELECT relative_path, relative_path_key FROM media_companion
                ORDER BY relative_path
                """).map { row -> String in
                    let path: String = row[0]
                    let key: String = row[1]
                    return "\(path)=\(key)"
                }
            }
            #expect(keys == [
                "2023/03/a.jpg=2023/03/a.jpg",
                "2026/IMG_1.JPG=2026/img_1.jpg",
                "2026/IMG_1.XMP=2026/img_1.xmp",
                "C.JPG=C.JPG",
                "b.jpg=b.jpg",
            ])
        }

        // Validates: ARC-062
        /// v37 (ADR 0052): each row's burst identifier is filled from the metadata record Otos
        /// already stored for it, so a burst stacks without its file being read again.
        @Test func theBurstMigrationFillsEachIdentifierFromItsStoredMetadata() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.pathKeysMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for (path, extra) in [
                    ("IMG_1.HEIC", #"{"burstIdentifier":"B1","family":"heif"}"#),
                    ("IMG_2.HEIC", #"{"family":"heif"}"#),
                    ("IMG_3.HEIC", nil),
                ] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind)
                        VALUES (1, ?, ?, ?, ?, 'image')
                        """,
                        arguments: [path, path, path, path]
                    )
                    if let extra {
                        try db.execute(
                            sql: """
                            INSERT INTO asset_metadata (library_root_id, relative_path, family, metadata_extra_json)
                            VALUES (1, ?, 'heif', ?)
                            """,
                            arguments: [path, extra]
                        )
                    }
                }
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let identifiers = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Row.fetchAll(db, sql: "SELECT relative_path, burst_identifier FROM media_asset ORDER BY relative_path")
                    .map { row -> String in
                        let path: String = row[0]
                        let identifier: String? = row[1]
                        return "\(path)=\(identifier ?? "nil")"
                    }
            }
            #expect(identifiers == ["IMG_1.HEIC=B1", "IMG_2.HEIC=nil", "IMG_3.HEIC=nil"])
        }

        // Validates: ARC-062
        /// v46 (ADR 0052): camera bursts no longer stack, so the frame-number column and its
        /// index go; an iPhone burst's identifier stays, read through `idx_media_asset_burst` again.
        @Test func theCameraBurstMigrationDropsTheFrameNumberAndKeepsBurstIdentifiers() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let queue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.continuousFrameMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key,
                    kind, burst_identifier, continuous_shooting_frame)
                VALUES (1, 'IMG_1.HEIC', 'img_1.heic', 'IMG_1.HEIC', 'IMG_1.HEIC', 'image', 'B1', NULL),
                       (1, 'DSC1.JPG', 'dsc1.jpg', 'DSC1.JPG', 'DSC1.JPG', 'image', NULL, 2)
                """)
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let (columns, indexes, identifiers) = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
                .read { db in
                    try (
                        Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('media_asset')")),
                        Set(String.fetchAll(db, sql: "SELECT name FROM pragma_index_list('media_asset')")),
                        String.fetchAll(db, sql: "SELECT burst_identifier FROM media_asset WHERE burst_identifier IS NOT NULL")
                    )
                }
            #expect(!columns.contains("continuous_shooting_frame"))
            #expect(indexes.contains("idx_media_asset_burst"))
            #expect(!indexes.contains("idx_media_asset_burst_or_frame"))
            #expect(identifiers == ["B1"])
        }

        // Validates: ENR-022
        @Test func theFacesFromPreviewMigrationReReadsEveryStill() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let fresh = makeTestStore(location: .databaseFile(databaseURL))
            try await fresh.start(scansSavedLibraries: false)
            await fresh.shutdown()

            let libraryIndexes = ["idx_media_asset_needs_enrichment_global_library", "idx_media_asset_needs_enrichment_root_library"]
            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for path in ["faceless.jpg", "withFace.jpg"] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key,
                            name_sort_key, kind, faces_source_size, faces_source_mtime)
                        VALUES (1, ?, ?, ?, 'image', 10, 10)
                        """,
                        arguments: [path, path, path]
                    )
                }
                try db.execute(sql: """
                INSERT INTO face (library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                    landmarks, quality, analysis_revision)
                VALUES (1, 'withFace.jpg', 0, 0, 0, 0.5, 0.5, x'00', 0.9, 2)
                """)
                // The v18 pair, which v35 made again under the same names for the library claim.
                for name in libraryIndexes {
                    try db.execute(sql: "DROP INDEX IF EXISTS \(name)")
                    try db.execute(sql: "CREATE INDEX \(name) ON media_asset(relative_path)")
                }
                try db.execute(
                    sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                    arguments: [CatalogSchema.facesFromPreviewMigrationIdentifier]
                )
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let (stamped, faces, indexes) = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try (
                    Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_asset WHERE faces_source_size IS NOT NULL") ?? -1,
                    Int.fetchOne(db, sql: "SELECT COUNT(*) FROM face") ?? -1,
                    Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
                )
            }
            #expect(stamped == 0)
            #expect(faces == 1)
            #expect(indexes.isDisjoint(with: libraryIndexes))
        }

        // Validates: ENR-005
        /// A HEIF rotated by its `irot` property was cataloged with no orientation before
        /// MediaMetadata 0.6.1. The migration clears the enrichment stamps of library HEIF
        /// rows with no orientation, so they re-enrich and read it anew, and leaves HEIFs
        /// that have one, other formats and card rows stamped.
        @Test func theHeifOrientationMigrationReReadsLibraryHeifsWithoutOrientationOnly() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let earlier = [
                CatalogSchema.baselineMigrationIdentifier, CatalogSchema.fileIdentifierMigrationIdentifier,
                CatalogSchema.previewPathMigrationIdentifier, CatalogSchema.editRecipeMigrationIdentifier,
            ]
            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                let statements = CatalogSchema.baselineStatements + CatalogSchema.fileIdentifierStatements
                    + CatalogSchema.previewPathStatements + CatalogSchema.editRecipeStatements
                for statement in statements {
                    try db.execute(sql: statement)
                }
                try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
                for identifier in earlier {
                    try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [identifier])
                }
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (2, '/Volumes/Card', 'removableVolume')")
                struct Row {
                    let root: Int
                    let path: String
                    let family: String
                    let orientation: Int?
                }
                let rows = [
                    Row(root: 1, path: "turned.heif", family: "heif", orientation: nil),
                    Row(root: 1, path: "tagged.heic", family: "heif", orientation: 6),
                    Row(root: 1, path: "plain.jpg", family: "jpeg", orientation: nil),
                    Row(root: 2, path: "card.heif", family: "heif", orientation: nil),
                ]
                for row in rows {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind, enriched_source_size, enriched_source_mtime)
                        VALUES (?, ?, ?, ?, ?, 'image', 10, 20)
                        """,
                        arguments: [row.root, row.path, row.path, row.path, row.path]
                    )
                    try db.execute(
                        sql: """
                        INSERT INTO asset_metadata (library_root_id, relative_path, family, orientation)
                        VALUES (?, ?, ?, ?)
                        """,
                        arguments: [row.root, row.path, row.family, row.orientation]
                    )
                }
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let stamped = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Set(String.fetchAll(
                    db, sql: "SELECT relative_path FROM media_asset WHERE metadata_source_size IS NOT NULL"
                ))
            }
            #expect(stamped == ["tagged.heic", "plain.jpg", "card.heif"])
        }

        // Validates: ENR-005
        /// ADR 0039: v7 renames stored format tokens to MediaMetadata's file-type names and
        /// clears the single-number revisions v6 stored, which per-family revisions replace.
        @Test func v7RenamesFileTypesAndClearsSingleNumberRevisions() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let earlier = [
                CatalogSchema.baselineMigrationIdentifier, CatalogSchema.fileIdentifierMigrationIdentifier,
                CatalogSchema.previewPathMigrationIdentifier, CatalogSchema.editRecipeMigrationIdentifier,
                CatalogSchema.heifOrientationMigrationIdentifier, CatalogSchema.extractionRevisionMigrationIdentifier,
            ]
            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                let statements = CatalogSchema.baselineStatements + CatalogSchema.fileIdentifierStatements
                    + CatalogSchema.previewPathStatements + CatalogSchema.editRecipeStatements
                    + CatalogSchema.heifOrientationStatements + CatalogSchema.extractionRevisionStatements
                for statement in statements {
                    try db.execute(sql: statement)
                }
                try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
                for identifier in earlier {
                    try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [identifier])
                }
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for (path, format, enriched) in [("a.heic", "HEIC", "HEIC"), ("b.jpg", "JPG", "JPEG"), ("c.arw", "ARW", nil)] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind, format, enriched_format)
                        VALUES (1, ?, ?, ?, ?, 'image', ?, ?)
                        """,
                        arguments: [path, path, path, path, format, enriched]
                    )
                    try db.execute(
                        sql: "INSERT INTO asset_metadata (library_root_id, relative_path, family, extraction_revision) VALUES (1, ?, 'heif', 1)",
                        arguments: [path]
                    )
                }
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let rows = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Row.fetchAll(db, sql: """
                SELECT a.relative_path, a.format, a.best_format, m.extraction_revision
                FROM media_asset a JOIN asset_metadata m USING (library_root_id, relative_path)
                ORDER BY a.relative_path
                """).map { row -> String in
                    let format: String? = row["format"]
                    let best: String? = row["best_format"]
                    let revision: Int? = row["extraction_revision"]
                    return "\(format ?? "-") \(best ?? "-") \(revision.map(String.init) ?? "nil")"
                }
            }
            #expect(rows == ["HEIF HEIF nil", "JPEG JPEG nil", "ARW ARW nil"])
        }

        // Validates: ENR-019
        /// ADR 0041: v9 adds the content identifier a Live Photo pairs on, and makes the
        /// families that can carry it — HEIF, JPEG and ISO BMFF — stale, so `MetadataRefresher`
        /// re-reads them from local bytes. Other families keep their revision.
        @Test func v9ClearsTheRevisionsOfFamiliesThatCarryAContentIdentifier() async throws {
            let temp = try makeTestDirectory()
            let databaseURL = temp.appending(path: "db/catalog.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let earlier = [
                CatalogSchema.baselineMigrationIdentifier, CatalogSchema.fileIdentifierMigrationIdentifier,
                CatalogSchema.previewPathMigrationIdentifier, CatalogSchema.editRecipeMigrationIdentifier,
                CatalogSchema.heifOrientationMigrationIdentifier, CatalogSchema.extractionRevisionMigrationIdentifier,
                CatalogSchema.familyRevisionMigrationIdentifier, CatalogSchema.captureInstantMigrationIdentifier,
            ]
            try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
                let statements = CatalogSchema.baselineStatements + CatalogSchema.fileIdentifierStatements
                    + CatalogSchema.previewPathStatements + CatalogSchema.editRecipeStatements
                    + CatalogSchema.heifOrientationStatements + CatalogSchema.extractionRevisionStatements
                for statement in statements {
                    try db.execute(sql: statement)
                }
                try CatalogSchema.migrateToFamilyRevisionsAndFileTypeNames(db)
                try CatalogSchema.migrateToCaptureInstant(db)
                try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
                for identifier in earlier {
                    try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [identifier])
                }
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for (path, family) in [("a/b.heic", "heif"), ("c.jpg", "jpeg"), ("d.mov", "isoBMFF"), ("e.arw", "tiff")] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key,
                            name_sort_key, kind)
                        VALUES (1, ?, ?, ?, ?, 'image')
                        """,
                        arguments: [path, path, path, path]
                    )
                    try db.execute(
                        sql: "INSERT INTO asset_metadata (library_root_id, relative_path, family, extraction_revision) VALUES (1, ?, ?, 1)",
                        arguments: [path, family]
                    )
                }
            }

            let store = makeTestStore(location: .databaseFile(databaseURL))
            try await store.start(scansSavedLibraries: false)
            await store.shutdown()

            let rows = try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).read { db in
                try Row.fetchAll(db, sql: """
                SELECT a.relative_path, a.parent_path, a.content_identifier, m.extraction_revision
                FROM media_asset a JOIN asset_metadata m USING (library_root_id, relative_path)
                ORDER BY a.relative_path
                """).map { row -> String in
                    let parent: String = row["parent_path"]
                    let identifier: String? = row["content_identifier"]
                    let revision: Int? = row["extraction_revision"]
                    return "\(row["relative_path"] as String) '\(parent)' \(identifier ?? "-") \(revision.map(String.init) ?? "nil")"
                }
            }
            // v12 then clears the EXIF families too (MediaMetadata 0.9's sub-seconds), the TIFF
            // RAW among them, so every row here reads its local bytes again.
            #expect(rows == ["a/b.heic 'a/' - nil", "c.jpg '' - nil", "d.mov '' - nil", "e.arw '' - nil"])
        }

    #endif
    // Validates: ARC-003
    @Test func refusedCatalogDeniesNamespaceLeaseAsCatalogUnavailable() async throws {
        let fixture = try await Self.makeUnknownHistoryFixture(identifier: "v999_future_history")
        let persistedRoot = try await makeTestDatabaseQueue(path: fixture.databaseURL.path(percentEncoded: false)).read { db in
            try String.fetchOne(db, sql: "SELECT path FROM library_root")
        }
        let store = makeTestStore(location: .databaseFile(fixture.databaseURL))

        let acquisition = try await store.acquireNamespaceMutationLease(
            for: LibraryRootPath(rawValue: #require(persistedRoot)),
            owner: .importPublication
        )

        #expect(acquisition == .catalogUnavailable)
    }

    // Validates: ARC-043
    @Test func unrecognizedLegacySchemaIsRefusedWithoutErase() async throws {
        let temp = try makeTestDirectory()
        let databaseURL = temp.appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let thumbnailDirectory = databaseURL.deletingLastPathComponent()
            .appending(path: "Thumbnails", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        let staleThumbnail = thumbnailDirectory.appending(path: "keep-me.jpg", directoryHint: .notDirectory)
        try Data("keep".utf8).write(to: staleThumbnail)

        let dbQueue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try await dbQueue.write { db in
            try db.execute(sql: """
            CREATE TABLE library_root (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL UNIQUE
            )
            """)
            try db.execute(sql: """
            CREATE TABLE media_asset (
                library_root_id INTEGER NOT NULL,
                relative_path TEXT NOT NULL,
                PRIMARY KEY (library_root_id, relative_path)
            )
            """)
            try db.execute(sql: "INSERT INTO library_root (path) VALUES (?)", arguments: ["/tmp/legacy"])
        }

        let store = makeTestStore(location: .databaseFile(databaseURL))
        do {
            try await store.start(scansSavedLibraries: false)
            Issue.record("Expected unsupportedCatalogSchema")
        } catch let CatalogStoreError.unsupportedCatalogSchema(problem) {
            #expect(problem == .unrecognized)
        }
        #expect(FileManager.default.fileExists(atPath: staleThumbnail.path(percentEncoded: false)))
    }

    // Validates: ARC-044
    @Test func importBatchQueriesReturnNewestFirst() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeCatalogStoreFile(root.appending(path: "a.jpg"), contents: "a")
        try writeCatalogStoreFile(root.appending(path: "b.jpg"), contents: "b")
        try writeCatalogStoreFile(root.appending(path: "c.jpg"), contents: "c")

        let databaseURL = temp.appending(path: "db/catalog.sqlite")
        let store = makeTestStore(location: .databaseFile(databaseURL), scanCadence: .milliseconds(10))
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        _ = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 3 }

        let older = ImportBatchID(unixMilliseconds: 1_700_000_000_000)
        let newer = ImportBatchID(unixMilliseconds: 1_800_000_000_000)
        try await Self.stampImportBatches(
            databaseURL: databaseURL,
            stamps: [
                "a.jpg": older.unixMilliseconds,
                "b.jpg": newer.unixMilliseconds,
                "c.jpg": newer.unixMilliseconds,
            ]
        )

        let batches = try await store.windowReads.importBatches(counting: .every)
        #expect(batches.map(\.batchID) == [newer, older])
        #expect(batches.map(\.photoCount) == [2, 1])

        let newerIDs = try await store.windowReads.assetIDs(inImportBatch: newer)
        #expect(Set(newerIDs.map(\.relativePath.rawValue)) == ["b.jpg", "c.jpg"])
    }

    // Validates: ENR-012
    @Test func enrichmentWritesCaptureWallCompact() async throws {
        let temp = try makeTestDirectory()
        let root = temp.appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeCatalogStoreFile(root.appending(path: "shot.jpg"), contents: "jpeg")

        let store = makeTestStore(
            location: .databaseFile(temp.appending(path: "db/catalog.sqlite")),
            scanCadence: .milliseconds(10)
        )
        try await store.start(scansSavedLibraries: false)
        try await store.addLibrary(url: root)
        let scanned = try await waitForCatalogStoreState(store) { !$0.isScanning && $0.testAssets.count == 1 }
        let id = try #require(scanned.testAssets.first?.id)

        let metadata = AssetMetadata(
            timestamps: [
                CaptureTimestampRecord(
                    role: "original",
                    instant: nil,
                    utcOffsetSeconds: -25200,
                    precision: "localWithOffset",
                    year: 2026,
                    month: 7,
                    day: 10,
                    hour: 15,
                    minute: 30,
                    second: 0
                ),
            ]
        )
        let outcome = await store.applyEnrichmentBatch([
            EnrichmentResult(
                id: id,
                metadata: metadata,
                thumbnailPath: nil,
                sourceSize: 4,
                sourceMTimeSeconds: Int(scanned.testAssets[0].contentModifiedAt?.timeIntervalSince1970 ?? 0),
                contentHash: .empty
            ),
        ])
        #expect(outcome == .applied(count: 1))

        let wall = try await store.windowReads.captureWall(for: id)
        #expect(wall?.compact == 20_260_710_153_000)
        #expect(wall?.precision == "localWithOffset")
    }
}

private extension CatalogStoreSchemaMigrationTests {
    struct UnknownHistoryFixture {
        let databaseURL: URL
        let thumbnail: URL
    }

    /// A baseline catalog with one library and one asset whose migration record also
    /// names `identifier`, which this build does not register, beside a thumbnail.
    static func makeUnknownHistoryFixture(identifier: String) async throws -> UnknownHistoryFixture {
        let temp = try makeTestDirectory()
        let databaseURL = temp.appending(path: "db/catalog.sqlite")
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let thumbnailDirectory = databaseURL.deletingLastPathComponent()
            .appending(path: "Thumbnails", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        let thumbnail = thumbnailDirectory.appending(path: "kept.jpg", directoryHint: .notDirectory)
        try Data("kept".utf8).write(to: thumbnail)

        let dbQueue = try makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false))
        try CatalogStore.migrator.migrate(dbQueue)
        try await dbQueue.write { db in
            try db.execute(sql: "INSERT INTO library_root (path) VALUES (?)", arguments: ["/tmp/unknown-history"])
            try db.execute(
                sql: """
                INSERT INTO media_asset (
                    library_root_id, relative_path, name_sort_key, name
                ) VALUES (?, 'kept.jpg', 'kept.jpg', 'kept.jpg')
                """,
                arguments: [db.lastInsertedRowID]
            )
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [identifier])
        }
        return UnknownHistoryFixture(databaseURL: databaseURL, thumbnail: thumbnail)
    }

    static func stampImportBatches(databaseURL: URL, stamps: [String: Int64]) async throws {
        try await makeTestDatabaseQueue(path: databaseURL.path(percentEncoded: false)).write { db in
            for (relativePath, batch) in stamps {
                try db.execute(
                    sql: """
                    UPDATE media_asset
                    SET import_batch_unix_ms = ?
                    WHERE relative_path = ?
                    """,
                    arguments: [batch, relativePath]
                )
            }
        }
    }
}

// Frozen migrations' data tests run weekly (ADR 0078).
#if !OTOS_SKIP_WEEKLY_TESTS
    /// ADR 0047's catalog after the faces review: where faces were read from, birthdays in their
    /// one form, and key photos on the user's word.
    extension CatalogStoreSchemaMigrationTests {
        // Validates: ENR-023
        /// v47 records the source each photo's faces were read from: its stamp where it has one,
        /// else the source the stamp would name now. A photo with no face row records none.
        @Test func theFacesReadSourceMigrationKeepsWhereFacesCameFrom() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.continuousFrameMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                for (path, stamp, rendered, faces) in [
                    ("stamped.jpg", Int64?(5), Int64(7), true), ("cleared.jpg", nil, 7, true), ("none.jpg", nil, 7, false),
                ] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key,
                            kind, byte_size, faces_source_size, faces_source_mtime, rendered_source_size, rendered_source_mtime)
                        VALUES (1, ?, ?, ?, ?, 'image', 7, ?, ?, ?, 70)
                        """,
                        arguments: [path, path, path, path, stamp, stamp.map { $0 * 10 }, rendered]
                    )
                    if faces {
                        try db.execute(
                            sql: """
                            INSERT INTO face (library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                                landmarks, quality, analysis_revision, embedding)
                            VALUES (1, ?, 0, 0, 0, 0.1, 0.1, x'', 0.5, 3, x'')
                            """,
                            arguments: [path]
                        )
                    }
                }
            }
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.facesReadSourceMigrationIdentifier)
            let sources = try await queue.read { db in
                try Row.fetchAll(db, sql: "SELECT relative_path, faces_read_source_size, faces_read_source_mtime FROM media_asset ORDER BY relative_path")
                    .map { "\($0["relative_path"] as String) \(($0["faces_read_source_size"] as Int64?).map(String.init) ?? "nil") \(($0["faces_read_source_mtime"] as Int64?).map(String.init) ?? "nil")" }
            }
            #expect(sources == ["cleared.jpg 7 70", "none.jpg nil nil", "stamped.jpg 5 50"])
        }

        // Validates: ENR-024
        /// v48 writes each birthday in its one form: a spelling of a valid date the rule before
        /// it accepted is rewritten, and one naming no date is cleared, so no stored birthday
        /// fails the People read.
        @Test func theBirthdayMigrationWritesEachBirthdayInItsForm() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.facesReadSourceMigrationIdentifier)
            let stored = ["1985-6-7", "+985", "0000", "2020", "2021-02-30", "1990-01-02"]
            try await queue.write { db in
                for (id, birthday) in stored.enumerated() {
                    try db.execute(sql: "INSERT INTO person (id, birthday) VALUES (?, ?)", arguments: [id + 1, birthday])
                }
            }
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.canonicalBirthdayMigrationIdentifier)
            let birthdays = try await queue.read { db in
                try String?.fetchAll(db, sql: "SELECT birthday FROM person ORDER BY id")
            }
            #expect(birthdays == ["1985-06-07", "0985", nil, "2020", nil, "1990-01-02"])
            #expect(birthdays.compactMap(\.self).allSatisfy { PersonBirthday($0) != nil })
        }

        // Validates: ENR-024
        /// v49 makes a key photo chosen on a face Otos had guessed the user's word, as choosing
        /// one now is; every other face keeps whose word it was.
        @Test func aKeyPhotoOnAGuessBecomesTheUsersWord() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.canonicalBirthdayMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (path, kind) VALUES ('/Pictures', 'library')")
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key)
                VALUES (1, 'a.jpg', 'a.jpg', 'a.jpg', 'a.jpg')
                """)
                try db.execute(sql: "INSERT INTO person (id, name) VALUES (1, 'Sam'), (2, 'Ian')")
                for (index, person, assignment, key) in [(0, 1, FaceAssignmentColumn.model, 1), (1, 2, .model, 0)] {
                    try db.execute(
                        sql: """
                        INSERT INTO face (library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                            landmarks, quality, analysis_revision, embedding, person_id, assignment, is_key_photo)
                        VALUES (1, 'a.jpg', ?, 0, 0, 0.1, 0.1, x'', 0.5, 3, x'', ?, ?, ?)
                        """,
                        arguments: [index, person, assignment.rawValue, key]
                    )
                }
            }
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.keyPhotoIsUsersWordMigrationIdentifier)
            let assignments = try await queue.read { db in
                try Int.fetchAll(db, sql: "SELECT assignment FROM face ORDER BY face_index")
            }
            #expect(assignments == [FaceAssignmentColumn.user, .model].map(\.rawValue))
        }

        // Validates: ENR-028
        /// v53: an empty text reading of a photo with a stored preview may be a preview that did
        /// not decode, so it goes and the photo is owed a reading from its preview again; a reading
        /// with lines stays current, and a photo with no preview, which is never read, keeps its row.
        @Test func theUnreadTextPreviewsMigrationReReadsEmptyReadingsOfStoredPreviews() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.unreadThumbnailsMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for (path, preview, lines) in [
                    ("empty.jpg", String?("empty.heic"), "[]"),
                    ("sign.jpg", String?("sign.heic"), #"[{"text":"STOP","confidence":1}]"#),
                    ("previewless.jpg", String?.none, "[]"),
                ] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key,
                            kind, thumbnail_path, preview_path)
                        VALUES (1, ?, ?, ?, ?, 'image', 'thumb.jpg', ?)
                        """,
                        arguments: [path, path, path, path, preview]
                    )
                    try db.execute(
                        sql: """
                        INSERT INTO search_text (library_root_id, relative_path, source, lines)
                        SELECT a.library_root_id, a.relative_path, IFNULL(\(SearchTextStorage.currentSource("a")), 'none'), ?
                        FROM media_asset AS a WHERE a.relative_path = ?
                        """,
                        arguments: [lines, path]
                    )
                }
            }
            // Through every later migration too: the owed read names indexes v65 made.
            try CatalogStore.migrator.migrate(queue)
            let (readings, owed) = try await queue.read { db in
                try (
                    String.fetchAll(db, sql: "SELECT relative_path FROM search_text ORDER BY relative_path"),
                    String.fetchAll(
                        db, sql: "SELECT a.relative_path \(SearchTextStorage.owedFrom(rootCount: 1)) ORDER BY a.relative_path",
                        arguments: [1]
                    )
                )
            }
            #expect(readings == ["previewless.jpg", "sign.jpg"])
            #expect(owed == ["empty.jpg"])
        }

        // Validates: ENR-028
        /// v74: every stored reading that holds a word gets its folded row and its words in the
        /// text index, current or not; one with no lines, or none of two characters, gets none. The
        /// rows go with their reading's asset, by cascade and the trigger.
        @Test func theSearchTextWordsMigrationIndexesTheStoredReadings() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.peopleGalleryMigrationIdentifier)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for (path, lines) in [
                    ("sign.jpg", #"[{"text":"Proof of Insurance","confidence":1},{"text":"Café 24h","confidence":0.4}]"#),
                    ("empty.jpg", "[]"),
                    ("letters.jpg", #"[{"text":"a b c","confidence":1}]"#),
                ] {
                    try db.execute(
                        sql: """
                        INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, name_sort_key,
                            kind, thumbnail_path, preview_path)
                        VALUES (1, ?, ?, ?, 'image', 'thumb.jpg', 'preview.heic')
                        """,
                        arguments: [path, path, path]
                    )
                    try db.execute(
                        sql: "INSERT INTO search_text (library_root_id, relative_path, source, lines) VALUES (1, ?, 'stale', ?)",
                        arguments: [path, lines]
                    )
                }
            }
            try CatalogStore.migrator.migrate(queue)
            let (folded, matched) = try await queue.read { db in
                try (
                    Row.fetchAll(db, sql: "SELECT relative_path, folded FROM search_text_folded")
                        .map { [$0["relative_path"] as String, $0["folded"] as String] },
                    Int.fetchAll(db, sql: #"SELECT rowid FROM search_text_word WHERE search_text_word MATCH '"insura"* AND "24h"*'"#)
                )
            }
            #expect(folded == [["sign.jpg", SearchTextReading.folded("Proof of Insurance\nCafé 24h")]])
            #expect(matched.count == 1)
            try await queue.write { db in
                try db.execute(sql: "DELETE FROM media_asset WHERE relative_path = 'sign.jpg'")
            }
            let left = try await queue.read { db in
                try (Int.fetchOne(db, sql: "SELECT count(*) FROM search_text_folded"), Int.fetchOne(db, sql: "SELECT count(*) FROM search_text_word"))
            }
            #expect(left.0 == 0 && left.1 == 0)
        }

        // Validates: ENR-023
        /// v66: each face's embedding moves to its own row, numbered in face order, and the face
        /// row keeps everything else: its person and whose word it is, its likeness, its key
        /// photo, its rejections. The vector rows follow their face: a moved photo carries them and
        /// a deleted one takes them, and a new vector is numbered above every vector before it.
        @Test func theFaceEmbeddingMigrationMovesEachVectorToItsOwnRow() async throws {
            let queue = try DatabaseQueue()
            try CatalogStore.migrator.migrate(queue, upTo: CatalogSchema.owedWorkIndexesMigrationIdentifier)
            let vectors = (0 ..< 3).map { index in
                FaceStorage.embeddingData(FaceEmbedding(normalizing: (0 ..< FaceEmbeddingModel.dimensions).map { $0 == index ? 1 : 0 })!)
            }
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO library_root (id, path, kind) VALUES (1, '/Pictures', 'library')")
                for path in ["a.jpg", "b.jpg"] {
                    try db.execute(sql: """
                    INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, sort_key, name_sort_key)
                    VALUES (1, ?, ?, ?, ?)
                    """, arguments: [path, path, path, path])
                }
                try db.execute(sql: "INSERT INTO person (id, name) VALUES (1, 'Sam'), (2, 'Ian')")
                for (path, index, person, assignment, likeness, key) in [
                    ("b.jpg", 0, Int64?(1), FaceAssignmentColumn.user, Double?(0.8), 1),
                    ("a.jpg", 1, nil, .held, nil, 0),
                    ("a.jpg", 0, 2, .model, 0.6, 0),
                ] {
                    try db.execute(
                        sql: """
                        INSERT INTO face (library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                            landmarks, quality, analysis_revision, embedding, person_id, assignment, likeness, is_key_photo)
                        VALUES (1, ?, ?, 0.1, 0.2, 0.3, 0.4, x'01', 0.5, 7, ?, ?, ?, ?, ?)
                        """,
                        arguments: [path, index, vectors[path == "b.jpg" ? 2 : index], person, assignment.rawValue, likeness, key]
                    )
                }
                try db.execute(sql: "INSERT INTO face_rejection VALUES (1, 'a.jpg', 1, 2)")
            }
            try CatalogStore.migrator.migrate(queue)
            try await queue.write { db in
                let columns = try Set(String.fetchAll(db, sql: "SELECT name FROM pragma_table_xinfo('face')"))
                #expect(!columns.contains("embedding"))
                let faces = try Row.fetchAll(db, sql: """
                SELECT relative_path, face_index, person_id, assignment, likeness, is_key_photo, analysis_revision
                FROM face ORDER BY relative_path, face_index
                """).map { "\($0[0] as String)#\($0[1] as Int) \($0[2] as Int64? ?? 0) \($0[3] as Int) \($0[4] as Double? ?? 0) \($0[5] as Int) \($0[6] as Int)" }
                #expect(faces == ["a.jpg#0 2 1 0.6 0 7", "a.jpg#1 0 4 0.0 0 7", "b.jpg#0 1 3 0.8 1 7"])
                let moved = try Row.fetchAll(db, sql: "SELECT id, relative_path, face_index, embedding FROM face_embedding ORDER BY id")
                #expect(moved.map { "\($0[0] as Int64) \($0[1] as String)#\($0[2] as Int)" } == ["1 a.jpg#0", "2 a.jpg#1", "3 b.jpg#0"])
                #expect(moved.map { $0[3] as Data } == [vectors[0], vectors[1], vectors[2]])
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM face_rejection") == 1)
                // A move carries the vectors, a deletion takes them, and a new one is numbered on.
                try db.execute(sql: "UPDATE media_asset SET relative_path = 'c.jpg' WHERE relative_path = 'a.jpg'")
                try db.execute(sql: "DELETE FROM media_asset WHERE relative_path = 'b.jpg'")
                try db.execute(sql: """
                INSERT INTO media_asset (library_root_id, relative_path, relative_path_key, name_sort_key)
                VALUES (1, 'b.jpg', 'b.jpg', 'b.jpg')
                """)
                try db.execute(sql: """
                INSERT INTO face (library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                    landmarks, quality, analysis_revision)
                VALUES (1, 'b.jpg', 0, 0.1, 0.2, 0.3, 0.4, x'01', 0.5, 7)
                """)
                try db.execute(sql: FaceEmbeddingSQL.insertSQL, arguments: [1, "b.jpg", 0, vectors[0]])
                let after = try Row.fetchAll(db, sql: "SELECT id, relative_path, face_index FROM face_embedding ORDER BY id")
                #expect(after.map { "\($0[0] as Int64) \($0[1] as String)#\($0[2] as Int)" } == ["1 c.jpg#0", "2 c.jpg#1", "4 b.jpg#0"])
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM face_rejection WHERE relative_path = 'c.jpg'") == 1)
            }
        }
    }
#endif
