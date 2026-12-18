import Foundation
import GRDB

/// RAW version SQL guide (ADR 0089)
///
/// The catalog's part in converting RAWs and keeping only some versions of a photo:
/// - `raw_version_import` and `raw_version_request`, the durable queue `RawVersionCoordinator`
///   drains. An import writes one row before it copies, which becomes a request per RAW once
///   its copies have settled, so no version is decided on before the others are there;
/// - a shot's files, read from its folder by the rule the stacks use (`PhotoStackCandidate`);
/// - a conversion's row, written whole with the file's own metadata, so the photo is one photo
///   in the first publication that shows it;
/// - `import_version_let_go`, which keeps an import from bringing back what it let go.
nonisolated enum RawVersionSQL {
    // MARK: Requests

    static func beginImport(_ batch: ImportBatchID, _ choice: RawVersionChoice, db: Database) throws {
        try db.execute(
            sql: "INSERT OR REPLACE INTO raw_version_import (import_batch_unix_ms, converts_to, keeps) VALUES (?, ?, ?)",
            arguments: [batch.unixMilliseconds, choice.converts?.rawValue, choice.keeps.rawValue]
        )
    }

    /// Turns what `batch` was to do into a request for each RAW it brought in, all under the
    /// Trash command `trashBatch`; returns how many.
    static func requestImported(_ batch: ImportBatchID, trashBatch: MediaTrashBatchID, db: Database) throws -> Int {
        try db.execute(
            sql: """
            INSERT OR REPLACE INTO raw_version_request (
                library_root_id, relative_path, converts_to, keeps, import_batch_unix_ms, trash_batch_unix_ms
            )
            SELECT m.library_root_id, m.relative_path, i.converts_to, i.keeps, i.import_batch_unix_ms, ?
            FROM raw_version_import AS i
            JOIN media_asset AS m ON m.import_batch_unix_ms = i.import_batch_unix_ms
            WHERE i.import_batch_unix_ms = ? AND m.best_kind = 'raw' AND \(CatalogVisibilitySQL.isPresent("m"))
            """,
            arguments: [trashBatch.unixMilliseconds, batch.unixMilliseconds]
        )
        let count = db.changesCount
        try endImport(batch, db: db)
        return count
    }

    static func endImport(_ batch: ImportBatchID, db: Database) throws {
        try db.execute(sql: "DELETE FROM raw_version_import WHERE import_batch_unix_ms = ?", arguments: [batch.unixMilliseconds])
    }

    /// The imports begun before `launch` whose copies never settled.
    static func openImports(before launch: ImportBatchID, db: Database) throws -> [ImportBatchID] {
        try Int64.fetchAll(
            db,
            sql: "SELECT import_batch_unix_ms FROM raw_version_import WHERE import_batch_unix_ms < ? ORDER BY 1",
            arguments: [launch.unixMilliseconds]
        ).map(ImportBatchID.init(unixMilliseconds:))
    }

    static func request(_ key: AssetKey, _ choice: RawVersionChoice, trashBatch: MediaTrashBatchID, db: Database) throws {
        try db.execute(
            sql: """
            INSERT OR REPLACE INTO raw_version_request (
                library_root_id, relative_path, converts_to, keeps, import_batch_unix_ms, trash_batch_unix_ms
            )
            SELECT library_root_id, relative_path, ?, ?, NULL, ? FROM media_asset
            WHERE \(AssetKey.exactText()) AND best_kind = 'raw' AND \(CatalogVisibilitySQL.isPresent("media_asset"))
            """,
            arguments: [choice.converts?.rawValue, choice.keeps.rawValue, trashBatch.unixMilliseconds] + key.arguments
        )
    }

    /// Every open request, one command after another and in path order inside one.
    static func requests(rootPaths: [Int64: LibraryRootPath], db: Database) throws -> [RawVersionRequest] {
        try Row.fetchAll(
            db,
            sql: """
            SELECT library_root_id, relative_path, converts_to, keeps, import_batch_unix_ms, trash_batch_unix_ms
            FROM raw_version_request ORDER BY trash_batch_unix_ms, library_root_id, relative_path
            """
        ).compactMap { row in
            // The columns' CHECKs admit only the cases there are.
            guard let root = rootPaths[row["library_root_id"]], let keeps = KeptVersions(rawValue: row["keeps"]) else { return nil }
            return RawVersionRequest(
                raw: MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: row["relative_path"])),
                choice: RawVersionChoice(converts: (row["converts_to"] as String?).flatMap(RAWHandOffFormat.init), keeps: keeps),
                importBatch: (row["import_batch_unix_ms"] as Int64?).map(ImportBatchID.init(unixMilliseconds:)),
                trashBatch: MediaTrashBatchID(unixMilliseconds: row["trash_batch_unix_ms"])
            )
        }
    }

    static func finishRequest(_ key: AssetKey, db: Database) throws {
        try db.execute(sql: "DELETE FROM raw_version_request WHERE \(AssetKey.exactText())", arguments: key.arguments)
    }

    /// Whether `trashBatch` still asks for the RAW at `key`: false once it is decided or withdrawn.
    static func isOpen(_ key: AssetKey, trashBatch: MediaTrashBatchID, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS (SELECT 1 FROM raw_version_request WHERE \(AssetKey.exactText()) AND trash_batch_unix_ms = ?)",
            arguments: key.arguments + [trashBatch.unixMilliseconds]
        ) ?? false
    }

    /// Drops every request of `importBatch`, or every request when nil; returns the commands
    /// whose requests it dropped, each with its import.
    static func withdraw(_ importBatch: ImportBatchID?, db: Database) throws -> [MediaTrashBatchID: ImportBatchID?] {
        try Row.fetchAll(
            db,
            sql: """
            DELETE FROM raw_version_request WHERE ?1 IS NULL OR import_batch_unix_ms = ?1
            RETURNING trash_batch_unix_ms, import_batch_unix_ms
            """,
            arguments: [importBatch?.unixMilliseconds]
        ).reduce(into: [:]) { withdrawn, row in
            withdrawn[MediaTrashBatchID(unixMilliseconds: row["trash_batch_unix_ms"])] =
                .some((row["import_batch_unix_ms"] as Int64?).map(ImportBatchID.init(unixMilliseconds:)))
        }
    }

    // MARK: Shots

    /// The shot of the RAW at `key`, or nil when it is gone or two RAWs of its folder share its
    /// name, which leaves nothing to say whose the other files are. With `importBatch`, only
    /// files that import brought in are the shot's.
    static func shot(
        of key: AssetKey, root: LibraryRootPath, importBatch: ImportBatchID?, db: Database
    ) throws -> RawShot? {
        try shots(inFolder: key.path.folder, rootID: key.rootID, root: root, importBatch: importBatch, db: db)[key.path]
    }

    /// The shots of one folder, by the RAW's path.
    static func shots(
        inFolder folder: String, rootID: Int64, root: LibraryRootPath, importBatch: ImportBatchID?, db: Database
    ) throws -> [MediaRelativePath: RawShot] {
        let stills = try PhotoStackSQL.folderCandidates(rootID: rootID, folder: folder, importBatch: importBatch, db: db)
        let id = { (still: PhotoStackCandidate) in MediaAssetID(libraryRootPath: root, relativePath: still.relativePath) }
        var shots: [MediaRelativePath: RawShot] = [:]
        for group in Dictionary(exactlyGrouping: stills, by: \.photoKey).values {
            let raws = group.filter { $0.kind == .raw }
            guard raws.count == 1 else { continue }
            let rest = group.filter { $0.kind != .raw }.sorted { $0.sortKey < $1.sortKey }
            shots[raws[0].relativePath] = RawShot(
                raw: id(raws[0]),
                camera: rest.filter { !$0.isRawConversion }.map(id),
                conversions: rest.filter(\.isRawConversion).map(id),
                editedSinceConversion: raws[0].editedSinceConversion
            )
        }
        return shots
    }

    /// Whether the RAW holds an edit the person made, and its size.
    static func rawFacts(_ key: AssetKey, db: Database) throws -> (hasEdit: Bool, byteSize: Int64?) {
        let row = try Row.fetchOne(
            db,
            sql: "SELECT \(EditSQL.isAuthored()) AS edited, byte_size FROM media_asset WHERE \(AssetKey.exactText())",
            arguments: key.arguments
        )
        return (row?["edited"] ?? false, row?["byte_size"])
    }

    // MARK: Conversions

    /// What the catalog holds for a conversion beyond its file's facts and metadata: the
    /// import it came with and the person's choice, both the RAW's (or the camera file's, when
    /// that is the one they marked), and the people they tagged; and on the RAW, the recipe the
    /// conversion was drawn with.
    static func adoptConversion(
        _ conversion: AssetKey, of raw: AssetKey, camera: [AssetKey], recipeJSON: String, db: Database
    ) throws {
        let marked = try ([raw] + camera).lazy.compactMap { key in
            try String.fetchOne(
                db,
                sql: "SELECT media_choice FROM media_asset WHERE \(AssetKey.exactText()) AND media_choice <> ?",
                arguments: key.arguments + [MediaChoice.notRated.rawValue]
            )
        }.first
        try db.execute(
            sql: """
            UPDATE media_asset
            SET import_batch_unix_ms = (SELECT import_batch_unix_ms FROM media_asset WHERE \(AssetKey.exactText())),
                media_choice = COALESCE(?, media_choice)
            WHERE \(AssetKey.exactText())
            """,
            arguments: raw.arguments + [marked] + conversion.arguments
        )
        try db.execute(
            sql: "UPDATE media_asset SET converted_recipe_json = ? WHERE \(AssetKey.exactText())",
            arguments: [recipeJSON] + raw.arguments
        )
        try copyPersonTags(from: raw, to: conversion, db: db)
    }

    /// Copies the people the person tagged in one version of a photo to another that has none
    /// of them. Faces Otos reads itself, in each file.
    static func copyPersonTags(from: AssetKey, to: AssetKey, db: Database) throws {
        try db.execute(
            sql: """
            INSERT OR IGNORE INTO face (
                library_root_id, relative_path, face_index, box_x, box_y, box_width, box_height,
                landmarks, quality, analysis_revision, frame_index, person_id, assignment, is_key_photo, is_not_face
            )
            SELECT ?, ?, face_index, box_x, box_y, box_width, box_height,
                   landmarks, quality, analysis_revision, frame_index, person_id, assignment, 0, is_not_face
            FROM face WHERE \(AssetKey.exactText()) AND face_index < 0
            """,
            arguments: to.arguments + from.arguments
        )
    }

    // MARK: Versions let go

    /// Remembers the card file `dropped` was imported from, so the next import from that card
    /// leaves it there while `kept` is in the library.
    static func rememberLetGo(_ dropped: AssetKey, keeping kept: AssetKey, db: Database) throws {
        try db.execute(
            sql: """
            INSERT OR IGNORE INTO import_version_let_go (
                library_root_id, kept_relative_path, source_relative_path, source_byte_size, source_modified_at_epoch
            )
            SELECT ?, ?, import_source_relative_path, import_source_byte_size, CAST(import_source_modified_at_epoch AS INTEGER)
            FROM media_asset
            WHERE \(AssetKey.exactText()) AND import_source_relative_path IS NOT NULL
              AND import_source_byte_size IS NOT NULL AND import_source_modified_at_epoch IS NOT NULL
            """,
            arguments: kept.arguments + dropped.arguments
        )
    }

    /// The card files whose copies in this library were let go for a version still in it, and
    /// have not come back from the Trash.
    static func letGo(libraryRootID: Int64, db: Database) throws -> Set<ImportedFileIdentity> {
        try Set(Row.fetchAll(
            db,
            sql: """
            SELECT g.source_relative_path, g.source_byte_size, g.source_modified_at_epoch
            FROM import_version_let_go AS g
            JOIN media_asset AS kept ON kept.library_root_id = g.library_root_id AND kept.relative_path = g.kept_relative_path
            WHERE g.library_root_id = ? AND \(CatalogVisibilitySQL.isPresent("kept"))
            EXCEPT
            SELECT import_source_relative_path, import_source_byte_size, CAST(import_source_modified_at_epoch AS INTEGER)
            FROM media_asset
            WHERE library_root_id = ? AND import_source_relative_path IS NOT NULL AND \(CatalogVisibilitySQL.isPresent("media_asset"))
            """,
            arguments: [libraryRootID, libraryRootID]
        ).map { row in
            ImportedFileIdentity(
                relativePath: MediaRelativePath(rawValue: row["source_relative_path"]),
                byteSize: row["source_byte_size"],
                modifiedAtSeconds: row["source_modified_at_epoch"]
            )
        })
    }
}
