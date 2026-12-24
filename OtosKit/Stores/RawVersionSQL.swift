import Foundation
import GRDB

/// RAW version SQL guide (ADR 0089, ADR 0091)
///
/// The catalog's part in converting RAWs and keeping only some versions of a photo:
/// - `raw_version_wish`, one row per RAW: what the person wished for its versions, kept until
///   its files match it, through a pause, a quit or a crash. `RawVersionCoordinator` reconciles
///   the files with it. An import writes a RAW's wish in the transaction that settles its copy;
///   Manage RAW Versions… writes the wishes of the photos it is given;
/// - `raw_version_import`, the imports still copying: what each wishes for the RAWs it brings,
///   and the Move to Trash command they share. While its row stands, a RAW it brought may be
///   converted, but nothing of its shot is let go: the shot's other files may still be coming;
/// - a shot's files, read from its folder by the rule the stacks use (`PhotoStackCandidate`);
/// - a conversion's row, written whole with the file's own metadata, so the photo is one photo
///   in the first publication that shows it;
/// - `import_version_let_go`, which keeps an import from bringing back what it let go.
nonisolated enum RawVersionSQL {
    // MARK: Imports

    static func beginImport(_ batch: ImportBatchID, _ choice: RawVersionChoice, trashBatch: MediaTrashBatchID, db: Database) throws {
        try db.execute(
            sql: """
            INSERT OR REPLACE INTO raw_version_import (import_batch_unix_ms, converts_to, keeps, trash_batch_unix_ms)
            VALUES (?, ?, ?, ?)
            """,
            arguments: [batch.unixMilliseconds, choice.converts?.rawValue, choice.keeps.rawValue, trashBatch.unixMilliseconds]
        )
    }

    /// Writes the wish of the RAW at `key`, which `batch` just copied, as the import wishes it.
    /// Nothing when the file is no RAW or the import wishes nothing for its RAWs.
    static func wishImported(_ key: AssetKey, batch: ImportBatchID, db: Database) throws {
        try db.execute(
            sql: """
            INSERT OR REPLACE INTO raw_version_wish (
                library_root_id, relative_path, converts_to, keeps, import_batch_unix_ms, trash_batch_unix_ms, paused
            )
            SELECT m.library_root_id, m.relative_path, i.converts_to, i.keeps, i.import_batch_unix_ms, i.trash_batch_unix_ms, 0
            FROM raw_version_import AS i
            JOIN media_asset AS m ON m.library_root_id = ? AND m.relative_path = ?
            WHERE i.import_batch_unix_ms = ? AND m.best_kind = 'raw' AND \(CatalogVisibilitySQL.isPresent("m"))
            """,
            arguments: key.arguments + [batch.unixMilliseconds]
        )
    }

    /// The import's copies are done, or it ended: its RAWs' versions may be let go.
    static func endImport(_ batch: ImportBatchID, db: Database) throws {
        try db.execute(sql: "DELETE FROM raw_version_import WHERE import_batch_unix_ms = ?", arguments: [batch.unixMilliseconds])
    }

    /// Ends every import: what recovery does once the imports an earlier run left are settled.
    static func endImports(db: Database) throws -> Int {
        try db.execute(sql: "DELETE FROM raw_version_import")
        return db.changesCount
    }

    // MARK: Wishes

    static func wish(_ key: AssetKey, _ choice: RawVersionChoice, trashBatch: MediaTrashBatchID, db: Database) throws {
        try db.execute(
            sql: """
            INSERT OR REPLACE INTO raw_version_wish (
                library_root_id, relative_path, converts_to, keeps, import_batch_unix_ms, trash_batch_unix_ms, paused
            )
            SELECT library_root_id, relative_path, ?, ?, NULL, ?, 0 FROM media_asset
            WHERE \(AssetKey.exactText()) AND best_kind = 'raw' AND \(CatalogVisibilitySQL.isPresent("media_asset"))
            """,
            arguments: [choice.converts?.rawValue, choice.keeps.rawValue, trashBatch.unixMilliseconds] + key.arguments
        )
    }

    /// Every wish, one command after another and in path order inside one.
    static func wishes(rootPaths: [Int64: LibraryRootPath], db: Database) throws -> [RawVersionWish] {
        try Row.fetchAll(
            db,
            sql: """
            SELECT w.library_root_id, w.relative_path, w.converts_to, w.keeps, w.import_batch_unix_ms,
                   w.trash_batch_unix_ms, w.paused, i.import_batch_unix_ms IS NOT NULL AS copying
            FROM raw_version_wish AS w
            LEFT JOIN raw_version_import AS i ON i.import_batch_unix_ms = w.import_batch_unix_ms
            ORDER BY w.trash_batch_unix_ms, w.library_root_id, w.relative_path
            """
        ).compactMap { row in
            // The columns' CHECKs admit only the cases there are.
            guard let root = rootPaths[row["library_root_id"]], let keeps = KeptVersions(rawValue: row["keeps"]) else { return nil }
            return RawVersionWish(
                raw: MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: row["relative_path"])),
                choice: RawVersionChoice(converts: (row["converts_to"] as String?).flatMap(RAWHandOffFormat.init), keeps: keeps),
                importBatch: (row["import_batch_unix_ms"] as Int64?).map(ImportBatchID.init(unixMilliseconds:)),
                trashBatch: MediaTrashBatchID(unixMilliseconds: row["trash_batch_unix_ms"]),
                paused: row["paused"],
                importCopying: row["copying"]
            )
        }
    }

    /// Ends the wish at `key` that `trashBatch` made; a wish another command made since stands.
    static func finishWish(_ key: AssetKey, trashBatch: MediaTrashBatchID, db: Database) throws {
        try db.execute(
            sql: "DELETE FROM raw_version_wish WHERE \(AssetKey.exactText()) AND trash_batch_unix_ms = ?",
            arguments: key.arguments + [trashBatch.unixMilliseconds]
        )
    }

    /// Whether `trashBatch`'s wish for the RAW at `key` still stands and is not paused: false once
    /// it is met, replaced or paused.
    static func isOpen(_ key: AssetKey, trashBatch: MediaTrashBatchID, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: """
            SELECT EXISTS (
                SELECT 1 FROM raw_version_wish WHERE \(AssetKey.exactText()) AND trash_batch_unix_ms = ? AND paused = 0
            )
            """,
            arguments: key.arguments + [trashBatch.unixMilliseconds]
        ) ?? false
    }

    /// Whether the RAW at `key` has a wish, paused or not.
    static func isWished(_ key: AssetKey, db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS (SELECT 1 FROM raw_version_wish WHERE \(AssetKey.exactText()))",
            arguments: key.arguments
        ) ?? false
    }

    /// Pauses every wish, or takes every pause off; returns how many changed.
    static func setPaused(_ paused: Bool, db: Database) throws -> Int {
        try db.execute(sql: "UPDATE raw_version_wish SET paused = ? WHERE paused <> ?", arguments: [paused, paused])
        return db.changesCount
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

    /// Whether the RAW holds an edit of its own the person made, and its size. Its framing is its
    /// photo's, which the files kept hold too (ADR 0095).
    static func rawFacts(_ key: AssetKey, db: Database) throws -> (hasEdit: Bool, byteSize: Int64?) {
        let row = try Row.fetchOne(
            db,
            sql: "SELECT \(EditSQL.isOwnAuthored()) AS edited, byte_size FROM media_asset WHERE \(AssetKey.exactText())",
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
