import Foundation
import GRDB
import MediaMetadata

/// One framing for one photo (ADR 0095): a crop, a level, a turn and a flip are said of the
/// photo, so every file of it (`PhotoFilesSQL`) that shows the same frame holds the same one,
/// while light and color stay each file's own (`media_asset.edit_recipe_json`).
///
/// A crop is fractions of the frame, so it means the same only on files of one shape. A file of
/// another shape — a copy Photos cropped, a JPEG the camera made 16:9 beside a 3:2 RAW — is framed
/// apart, as is a conversion developed already framed (`converted_recipe_json` says so), and a
/// file whose size is not read yet waits: reading it asks for its photo to be settled.
///
/// `media_asset.framing_sequence` orders the acts, taking a framing off included: the latest
/// one is the photo's. A row nobody framed holds none, and decides nothing.
nonisolated enum PhotoFramingSQL {
    /// The framed rows, and those whose framing was taken off (v103).
    static let indexName = "idx_media_asset_framed"
    static let predicate = "framing_sequence IS NOT NULL"

    static let framedSQL = "SELECT \(PhotoFilesSQL.columns) FROM media_asset INDEXED BY \(indexName) WHERE \(predicate)"

    static let nextActSQL = """
    SELECT COALESCE(MAX(framing_sequence), 0) + 1 FROM media_asset INDEXED BY \(indexName) WHERE \(predicate)
    """

    static let frameSQL = """
    SELECT m.is_raw_conversion, m.converted_recipe_json, a.pixel_width, a.pixel_height, a.orientation
    FROM media_asset AS m
    LEFT JOIN asset_metadata AS a ON a.library_root_id = m.library_root_id AND a.relative_path = m.relative_path
    WHERE \(AssetKey.exactText("m"))
    """

    /// A new framing is a new edit, so its rendering is owed: enrichment draws it, unless the
    /// save that wrote it does first. The file's own edit stays, and stays Auto's when it was.
    static let writeSQL = """
    UPDATE media_asset SET framing_json = ?, framing_sequence = ?, edit_revision = edit_revision + 1,
        default_auto_revision = CASE WHEN default_auto_revision = edit_revision THEN edit_revision + 1
            ELSE default_auto_revision END,
        rendered_source_size = NULL, rendered_source_mtime = NULL
    WHERE \(AssetKey.exactText())
    """

    /// How far two shapes may differ and still be one frame: a RAW's and its JPEG's edges differ
    /// by a few pixels in thousands, the nearest two aspect ratios cameras offer by 6%.
    static let shapeTolerance = 0.005

    static func framedFiles(db: Database) throws -> [PhotoFilesSQL.File] {
        try Row.fetchAll(db, sql: framedSQL).map(PhotoFilesSQL.File.init)
    }

    static func nextAct(db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: nextActSQL) ?? 1
    }

    /// Frames the photo of the file at `key` as `act`, that file included unless its save already
    /// wrote it. Returns the files whose framing changed.
    static func frame(
        _ framing: EditFraming, act: Int64, on key: AssetKey, in photos: PhotoFilesSQL.Photos, db: Database
    ) throws -> [AssetKey] {
        guard let named = try PhotoFilesSQL.files([key], db: db).first else { return [] }
        let photo = try PhotoFilesSQL.photos(of: [named], in: photos, db: db).first ?? [named]
        let shapes = photo.count > 1 ? try shapes(of: photo, db: db) : [:]
        let differing = photo.filter { file in
            file.framing != framing && (file.key == key || isOneFrame(shapes[file.key], shapes[key]))
        }
        guard !differing.isEmpty else { return [] }
        try write(framing, act: act, to: differing, db: db)
        return differing.map(\.key)
    }

    /// Whether files of `photo` that show one frame are framed differently.
    static func disagrees(_ photo: [PhotoFilesSQL.File], db: Database) throws -> Bool {
        try !changes(in: photo, joining: [], db: db).isEmpty
    }

    /// Gives the files of each of `photos` the latest framing said of any that shows the same
    /// frame. A file in `joining` brings the framing another file of the same picture had, so it
    /// decides only where nobody else's act is. Returns the files that changed.
    static func settle(
        _ photos: [[PhotoFilesSQL.File]], joining: Set<AssetKey> = [], db: Database
    ) throws -> [AssetKey] {
        var changed: [AssetKey] = []
        for photo in photos {
            for change in try changes(in: photo, joining: joining, db: db) {
                try write(change.latest.framing, act: change.latest.framingAct, to: change.differing, db: db)
                changed += change.differing.map(\.key)
                for file in change.differing where file.framingAct != nil {
                    OtosLog.catalog.noticeOperation("photoFraming.settle", phase: "overruled", fields: [
                        "relativePath": file.key.path.rawValue, "act": file.framingAct.map(String.init) ?? "none",
                        "decidedBy": change.latest.key.path.rawValue,
                        "decidingAct": change.latest.framingAct.map(String.init) ?? "none",
                    ])
                }
            }
        }
        return changed
    }

    /// For each frame the files of `photo` show, the file framed last and those framed otherwise.
    private static func changes(
        in photo: [PhotoFilesSQL.File], joining: Set<AssetKey>, db: Database
    ) throws -> [(latest: PhotoFilesSQL.File, differing: [PhotoFilesSQL.File])] {
        // Nearly every photo is one file, or was never framed: no shape is read for it.
        guard photo.contains(where: { $0.framing != photo[0].framing }) else { return [] }
        let shapes = try shapes(of: photo, db: db)
        var changes: [(PhotoFilesSQL.File, [PhotoFilesSQL.File])] = []
        var rest = photo.filter { shapes[$0.key] != nil }
        while !rest.isEmpty {
            let framed = rest.filter { $0.framingAct != nil }
            let settled = framed.filter { !joining.contains($0.key) }
            guard let latest = (settled.isEmpty ? framed : settled).max(by: { ($0.framingAct ?? 0) < ($1.framingAct ?? 0) })
            else { break }
            let same = rest.filter { isOneFrame(shapes[$0.key], shapes[latest.key]) }
            let differing = same.filter { $0.framing != latest.framing }
            if !differing.isEmpty {
                changes.append((latest, differing))
            }
            let settledKeys = Set(same.map(\.key))
            rest.removeAll { settledKeys.contains($0.key) }
        }
        return changes
    }

    /// Whether two files show one frame, whatever photos they are of.
    static func showOneFrame(_ one: AssetKey, _ other: AssetKey, db: Database) throws -> Bool {
        let shapes = try shapes(of: PhotoFilesSQL.files([one, other], db: db), db: db)
        return isOneFrame(shapes[one], shapes[other])
    }

    private static func isOneFrame(_ one: Double?, _ other: Double?) -> Bool {
        guard let one, let other else { return false }
        return max(one, other) / min(one, other) - 1 <= shapeTolerance
    }

    /// Width over height of each file of `photo` as it is shown; none for a file whose size is not
    /// known, and for a conversion that was developed framed.
    private static func shapes(of photo: [PhotoFilesSQL.File], db: Database) throws -> [AssetKey: Double] {
        let statement = try db.cachedStatement(sql: frameSQL)
        var shapes: [AssetKey: Double] = [:]
        var conversions: [AssetKey] = []
        var areConversionsFramed = false
        for file in photo {
            guard let row = try Row.fetchOne(statement, arguments: file.key.arguments) else { continue }
            if row["is_raw_conversion"] == true {
                conversions.append(file.key)
            }
            if try CatalogStore.editRecipe(json: row["converted_recipe_json"])?.hasGeometry == true {
                areConversionsFramed = true
            }
            let geometry = PixelGeometry(
                pixelWidth: row["pixel_width"],
                pixelHeight: row["pixel_height"],
                orientation: (row["orientation"] as Int?).flatMap(MediaMetadata.Orientation.init(rawValue:))
            )
            if let width = geometry.displayPixelWidth, let height = geometry.displayPixelHeight, width > 0, height > 0 {
                shapes[file.key] = Double(width) / Double(height)
            }
        }
        if areConversionsFramed {
            for conversion in conversions {
                shapes[conversion] = nil
            }
        }
        return shapes
    }

    private static func write(_ framing: EditFraming, act: Int64?, to files: [PhotoFilesSQL.File], db: Database) throws {
        let json = try CatalogStore.framingJSON(framing)
        let statement = try db.cachedStatement(sql: writeSQL)
        for file in files {
            try statement.execute(arguments: [json, act] + file.key.arguments)
        }
    }
}
