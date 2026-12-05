import Foundation
@testable import OtosKit
import Testing

struct KnownMaterializationSuppressionTests {
    // Validates: ARC-036
    /// An entry begun for a materialization stays active, and suppresses its file's events,
    /// through the materialization's timeout window; a success replaces that ceiling with a
    /// short grace that then lapses, and a failure clears the entry at once.
    @Test func anEntryLastsThroughTheMaterializationAndEndsWithItsOutcome() {
        let now = ContinuousClock.now
        let slow = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/library"),
            relativePath: MediaRelativePath(rawValue: "slow.mov")
        )
        var state = KnownMaterializationSuppressionState()
        state.begin(id: slow, now: now)
        let midOperation = now.advanced(by: .seconds(90))
        let active = state.activeExpiries(now: midOperation)
        #expect(active[slow] != nil)
        #expect(
            KnownMaterializationSuppressionPolicy.isSuppressible(
                flags: FilesystemEventFlags(rawValue: 0x1D400),
                id: slow,
                active: active,
                now: midOperation
            )
        )

        let done = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/library"),
            relativePath: MediaRelativePath(rawValue: "done.heic")
        )
        var succeeded = KnownMaterializationSuppressionState()
        succeeded.begin(id: done, now: now)
        let finished = now.advanced(by: .seconds(60))
        succeeded.endSuccess(id: done, now: finished)
        #expect(succeeded.activeExpiries(now: finished.advanced(by: .seconds(2)))[done] != nil)
        #expect(succeeded.activeExpiries(now: finished.advanced(by: .seconds(6)))[done] == nil)

        let fail = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/library"),
            relativePath: MediaRelativePath(rawValue: "fail.heic")
        )
        var failed = KnownMaterializationSuppressionState()
        failed.begin(id: fail, now: now)
        failed.endFailure(id: fail, now: now.advanced(by: .seconds(1)))
        #expect(failed.activeExpiries(now: now.advanced(by: .seconds(1))).isEmpty)
    }
}
