import Foundation
import GRDB

/// A still whose stored preview was rendered before previews kept HDR (v95, ENR-041), with the
/// edit the preview shows and the file it was rendered from.
nonisolated struct PreviewHDRCandidate: Equatable, Sendable {
    let id: MediaAssetID
    let isRAW: Bool
    let recipe: EditRecipe
    let revision: Int64
    let sourceSize: Int64?
    let sourceMTimeSeconds: Int?
}

/// The preview HDR walk: one root's stills owed an answer, in path order after a path
/// (`CandidateWalk.keyPage`; binds the root, the path, the limit), from the partial index that
/// holds exactly those rows, so a settled library reads none.
nonisolated enum PreviewHDRSQL {
    static let owedIndexName = "idx_media_asset_preview_hdr_owed"

    /// `owedIndexName` (v95), as SQL over `media_asset`'s own columns. A preview a source gave
    /// (ADR 0046 §7) is not Otos's rendering and is owed nothing here.
    static let owedPredicate = """
    preview_hdr_owed = 1
      AND preview_path IS NOT NULL
      AND rendered_source_size IS NOT NULL
      AND kind IN ('image', 'raw')
      AND pending_trash_batch_unix_ms IS NULL
      AND trash_path IS NULL
    """

    /// Only a row whose rendering is current: enrichment renders any other again, and answers.
    static let candidatesSQL = """
    \(columns)
    FROM media_asset INDEXED BY \(owedIndexName)
    WHERE library_root_id = ? AND relative_path > ?
      AND \(currentPredicate)
    ORDER BY relative_path
    LIMIT ?
    """

    /// The same answer for one photo, by its key.
    static let candidateSQL = """
    \(columns)
    FROM media_asset
    WHERE \(AssetKey.exactText()) AND \(currentPredicate)
    """

    private static let columns = """
    SELECT library_root_id, relative_path, kind, \(EditSQL.recipeColumns()), edit_revision, rendered_source_size, rendered_source_mtime
    """

    private static let currentPredicate = """
    \(owedPredicate)
      AND rendered_revision = edit_revision
      AND rendered_source_size IS byte_size
      AND rendered_source_mtime IS CAST(content_modified_at_unix AS INTEGER)
    """

    static let settleSQL = """
    UPDATE media_asset SET preview_hdr_owed = 0
    WHERE \(AssetKey.exactText()) AND rendered_revision = ?
      AND rendered_source_size IS ? AND rendered_source_mtime IS ?
    """
}
