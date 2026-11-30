import CoreServices
import Foundation
@testable import OtosKit
import Testing

/// `OriginalPathWatch` against the real FSEvents: a watch armed on a path that does not
/// exist yet, under a folder that does not exist yet, reports the original put back there,
/// as a folder a sync client restores or a volume mounted again does.
@Suite(.testScope)
struct OriginalPathWatchTests {
    // Validates: APP-046
    @Test func aWatchOnAMissingPathReportsTheOriginalPutBack() async throws {
        // The path as the catalog spells it, symlinks resolved (`/var` is `/private/var`).
        let directory = try CatalogPath.normalizedDirectoryPath(for: makeTestDirectory())
        let original = URL(filePath: directory.rawValue, directoryHint: .isDirectory)
            .appending(path: "Restored/photo.jpg")
        let changes = OriginalPathWatch.changes(of: original)

        try FileManager.default.createDirectory(
            at: original.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data([0xFF, 0xD8, 0xFF]).write(to: original)

        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    // Validates: APP-046
    /// An original put back after the watch's starting event is heard even when it lands
    /// before the stream is live. Armed "since now", FSEvents missed about one such write in
    /// ten, and under file churn one in thirty written right after arming: the watch then
    /// waited forever (CI's hang, issue #6). Armed from an event id, it replays them.
    @Test func everyOriginalPutBackAfterTheStartingEventIsHeard() async throws {
        let directory = try CatalogPath.normalizedDirectoryPath(for: makeTestDirectory())
        let root = URL(filePath: directory.rawValue, directoryHint: .isDirectory)
        for round in 0 ..< 50 {
            let original = root.appending(path: "r\(round)/Restored/photo.jpg")
            let since = FSEventsGetCurrentEventId()
            try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0xFF, 0xD8, 0xFF]).write(to: original)
            var iterator = OriginalPathWatch.changes(of: original, since: since).makeAsyncIterator()
            #expect(await iterator.next() != nil, "round \(round)")
        }
    }
}
