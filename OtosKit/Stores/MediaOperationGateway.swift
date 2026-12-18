import Foundation
import GRDB

/// Media operation gateway guide
///
/// Pure SQL/mapping helpers for import planning snapshots. `CatalogStore` owns
/// orchestration and revision state; this type groups planning reads
/// synchronously inside Store isolation — not a second actor.
nonisolated enum MediaOperationGateway {
    static func fetchPlanningSourceMedia(
        libraryRootID: Int64,
        sourceRoot: LibraryRootPath,
        companionsByPrimary: [String: [MediaCompanion]],
        unreadableSourceIDs: Set<MediaAssetID> = [],
        db: Database
    ) throws -> [PlanningFileFacts] {
        let settledPredicate = EnrichmentClaimGateway.metadataStalenessSQLPredicate()
        return try Row.fetchAll(
            db,
            sql: """
            SELECT relative_path, kind, content_type_identifier, byte_size,
                   content_modified_at_unix, capture_wall_compact, capture_wall_precision,
                   metadata_source_size, metadata_source_mtime, is_raw_conversion,
                   NOT (\(settledPredicate)) AS naming_settled,
                   \(LivePhotoSQL.stillPath(ofMotion: "media_asset")) AS live_photo_still_path,
                   (metadata_source_size IS NOT NULL
                    AND metadata_source_mtime IS NOT NULL) AS enrichment_has_looked,
                   \(ContentDigestSQL.current("media_asset")) AS current_content_sha1
            FROM media_asset
            WHERE library_root_id = ?
              AND awaiting_presence = 0
            ORDER BY relative_path COLLATE NOCASE, relative_path
            """,
            arguments: [libraryRootID]
        ).map { row in
            let relative = MediaRelativePath(rawValue: row["relative_path"])
            let modified: Double? = row["content_modified_at_unix"]
            let kindRaw: String? = row["kind"]
            let ext = relative.fileExtension
            // `naming_settled` is `NOT metadataStalenessSQLPredicate()`, which answers
            // "should enrichment run again for these file facts?". The naming question
            // is a different one — "do we know enough to name this file?" — and must not
            // borrow that answer wholesale. They diverge on a state the domain admits:
            // an asset with no `content_modified_at_unix` can never satisfy the staleness
            // predicate's `metadata_source_mtime` comparison, so it stays "stale" forever
            // even after enrichment has supplied its capture wall. Deriving `.pending`
            // from that held such a source in `.waitingForMetadata` permanently.
            let captureWall: Int64? = row["capture_wall_compact"]
            let enrichmentHasLooked = ((row["enrichment_has_looked"] as Int?) ?? 0) != 0
            let namingFactState: NamingFactState = if ((row["naming_settled"] as Int?) ?? 0) != 0 {
                .settled
            } else if captureWall != nil {
                // The naming fact itself. Terminal whatever else is outstanding — this is
                // the state ADR 0026 protects, where a row enrichment can never mark
                // current would otherwise wait forever.
                .terminal
            } else if enrichmentHasLooked {
                // Enrichment ran and found no embedded capture wall, so the filesystem
                // mtime is the honest fallback — a *proven* absence, not an assumed one.
                .terminal
            } else {
                // Not yet looked at. "No capture wall" here means "we have not read the
                // file", not "the file has none", so naming from mtime would fabricate a
                // fact. For video that fabrication is provably wrong by the clip's own
                // duration (mtime is when recording stopped), and because the destination
                // name is also the dedupe key, the next plan computes a different name,
                // finds nothing there, and copies again. Field evidence: 23 videos
                // imported twice, five minutes apart, each pair named apart by its own
                // duration.
                .pending
            }
            let assetID = MediaAssetID(libraryRootPath: sourceRoot, relativePath: relative)
            return PlanningFileFacts(
                id: assetID,
                sourceURL: sourceRoot.url.appending(path: relative.rawValue, directoryHint: .notDirectory),
                relativePath: relative,
                byteSize: row["byte_size"],
                contentModifiedAt: modified.map(Date.init(timeIntervalSince1970:)),
                captureWallCompact: captureWall,
                captureWallPrecision: row["capture_wall_precision"],
                namingFactState: namingFactState,
                isSourceUnreadable: unreadableSourceIDs.contains(assetID),
                mediaKind: kindRaw.flatMap(MediaKind.init(rawValue:)),
                fileExtension: ext,
                companions: companionsByPrimary[relative.rawValue] ?? [],
                contentTypeIdentifier: row["content_type_identifier"],
                livePhotoStillPath: (row["live_photo_still_path"] as String?).map(MediaRelativePath.init(rawValue:)),
                contentHash: (row["current_content_sha1"] as Data?).flatMap(ContentDigest.init(data:)),
                isRawConversion: (row["is_raw_conversion"] as Bool?) ?? false
            )
        }
    }

    /// Every current digest in these libraries, mapped to one library row id holding it.
    /// Current means the digest was read at the row's present size and mtime; a row waiting
    /// for, or already in, the Trash holds nothing.
    static func fetchLibraryContent(libraryRootIDs: [Int64], db: Database) throws -> [ContentDigest: Int64] {
        guard !libraryRootIDs.isEmpty else {
            return [:]
        }
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT content_sha1, library_root_id
            FROM media_asset
            WHERE library_root_id IN (\(Array(repeating: "?", count: libraryRootIDs.count).joined(separator: ", ")))
              AND pending_trash_batch_unix_ms IS NULL
              AND trash_path IS NULL
              AND \(ContentDigestSQL.isCurrent("media_asset"))
            """,
            arguments: StatementArguments(libraryRootIDs)
        )
        var content: [ContentDigest: Int64] = [:]
        for row in rows {
            guard let digest = (row["content_sha1"] as Data?).flatMap(ContentDigest.init(data:)) else {
                continue
            }
            content[digest] = content[digest] ?? row["library_root_id"]
        }
        return content
    }

    static func fetchDestinationOccupants(
        libraryRootID: Int64,
        db: Database
    ) throws -> [MediaRelativePath: DestinationOccupantFacts] {
        var occupants: [MediaRelativePath: DestinationOccupantFacts] = [:]
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT relative_path, byte_size, content_modified_at_unix, import_source_relative_path
            FROM media_asset
            WHERE library_root_id = ?
            """,
            arguments: [libraryRootID]
        )
        for row in rows {
            let relative = MediaRelativePath(rawValue: row["relative_path"])
            let modified: Double? = row["content_modified_at_unix"]
            let importedFrom: String? = row["import_source_relative_path"]
            occupants[relative] = DestinationOccupantFacts(
                relativePath: relative,
                byteSize: row["byte_size"],
                contentModifiedAt: modified.map(Date.init(timeIntervalSince1970:)),
                importedFrom: importedFrom.map(MediaRelativePath.init(rawValue:))
            )
        }
        return occupants
    }
}
