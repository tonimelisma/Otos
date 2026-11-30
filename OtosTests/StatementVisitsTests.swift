import Foundation
@testable import OtosKit
import Testing

/// The statement count the stall measurements read (`StatementVisits`) lives only inside its
/// scope: SQLite holds it by an unretained pointer, so a connection still counting after the
/// scope would write into freed memory, as a CI run's crash in `StatementVisits.record` did.
@Suite(.testScope)
struct StatementVisitsTests {
    @Test func noConnectionCountsAfterTheScope() async throws {
        let directory = try makeTestDirectory()
        let store = makeTestStore(location: .databaseFile(directory.appending(path: "catalog.sqlite")))
        try await store.start(scansSavedLibraries: false)
        var escaped: StatementVisits?
        let counted = try await StatementVisits.counting(on: store) { visits in
            escaped = visits
            _ = try await store.windowReads.searchTextMatches([SearchTextQuery("word")])
            return visits.take()
        }
        #expect(!counted.byLoop.isEmpty, "the read inside the scope was counted")
        _ = try await store.windowReads.searchTextMatches([SearchTextQuery("word")])
        let after = try #require(escaped).take()
        #expect(after.byLoop.isEmpty && after.sorts == 0, "counted after the scope: \(after.byLoop)")
        await store.shutdown()
    }
}
