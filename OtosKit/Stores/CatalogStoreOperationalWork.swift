import Foundation
import GRDB
import OSLog

/// Journaled work guide
///
/// The catalog's journals hold what a crash would leave half done: a file operation that is
/// not `abandoned` (an abandoned one is cleanup owed to the next launch, not work), or a
/// reorganization component (ADR 0020's busy predicate, which
/// `script/lib/operational-busy.sh` reads from outside the app).
///
/// The Store reports it to `operationalWork` as `.journal`. Every journal write commits
/// through `writeJournal`, which reads the journals inside the same transaction, so no write
/// can change them without the report; the open reads them once first. The journals are empty
/// between two files of one import, so whether the import has ended is its run's to say
/// (`OperationalWork.Kind.importRun`).
extension CatalogStore {
    /// Whether the journals in `db` hold work.
    nonisolated static func operationalWorkInFlight(_ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: """
            SELECT EXISTS (SELECT 1 FROM active_file_operation WHERE phase != ?)
                OR EXISTS (SELECT 1 FROM active_reorganization_component)
            """,
            arguments: [ActiveFileOperationPhase.abandoned.rawValue]
        ) ?? false
    }

    /// Commits one journal write with full durability (`writeWithJournalDurability`) and
    /// reports what that write's transaction left in the journals.
    func writeJournal<T>(
        _ dbWriter: CatalogWriter,
        operation: String = #function,
        _ body: (Database) throws -> T
    ) throws -> T {
        let (result, inFlight) = try Self.writeWithJournalDurability(dbWriter, operation: operation) { db in
            let result = try body(db)
            return try (result, Self.operationalWorkInFlight(db))
        }
        operationalWork.report(.journal, inFlight: inFlight, cause: operation)
        return result
    }

    /// The open's own read of the journals. A failed read reports nothing: the answer stays
    /// unknown until the next journal write reads them, and a subscriber waits.
    func readOperationalWorkAtOpen(_ dbWriter: CatalogWriter) {
        do {
            // The open's own reads, before any lane exists.
            // swiftlint:disable:next read_outside_lane
            let inFlight = try dbWriter.reader.read { db in try Self.operationalWorkInFlight(db) }
            operationalWork.report(.journal, inFlight: inFlight, cause: "open")
        } catch {
            OtosLog.catalog.errorOperation("catalog.operationalWork", phase: "readFailed", fields: [
                "error": String(describing: error),
            ])
        }
    }
}
