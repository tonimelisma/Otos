import Foundation

/// How many more background claims each root may take (ENR-009): the claim window's limit
/// less that root's claimed work, queued, reading or waiting on a transfer.
///
/// Each root has a window of its own. A claim that cannot start holds its place until
/// something outside the coordinator moves — a download the machine's memory holds, a
/// transfer slot another root fills — so one window shared by every root is filled by the
/// root that waits longest: a cloud library's held downloads left a card attached after
/// them, and an account read in ranges, with no room at all, read only while on screen
/// (ENR-011). Per root, the root that waits holds only its own room.
///
/// The RAWs a root has to develop have a window of their own beside it. They wait for the one
/// render lane, behind every RAW being converted, so in the root's window an import's RAWs
/// would keep its other photos and videos from being claimed until the last conversion.
nonisolated struct EnrichmentClaimRoom: Equatable, Sendable {
    /// The claimed work a root may hold, and as many RAWs to develop again.
    let perRoot: Int
    /// Each root's claimed work the window counts: all but the RAWs to develop.
    let claimed: [LibraryRootPath: Int]
    /// Each root's claimed RAWs to develop.
    var claimedRAWs: [LibraryRootPath: Int] = [:]
    /// The only roots a claim may take from, or nil for every root.
    var reach: Set<LibraryRootPath>?

    func room(for root: LibraryRootPath) -> Int {
        guard reach?.contains(root) != false else {
            return 0
        }
        return max(perRoot - claimed[root, default: 0], 0)
    }

    /// The RAWs to develop `root` may still claim; with none, a claim leaves its RAWs out.
    func roomForRAWs(of root: LibraryRootPath) -> Int {
        max(perRoot - claimedRAWs[root, default: 0], 0)
    }

    /// The same room, for a claim that takes from `roots` alone.
    func reaching(only roots: Set<LibraryRootPath>) -> EnrichmentClaimRoom {
        EnrichmentClaimRoom(perRoot: perRoot, claimed: claimed, claimedRAWs: claimedRAWs, reach: roots)
    }

    /// The room across `roots`.
    func total(over roots: Set<LibraryRootPath>) -> Int {
        roots.reduce(0) { $0 + room(for: $1) }
    }

    /// Whether a root that had no room in `earlier`, for its RAWs or the rest, has room now. A
    /// claim that found nothing at `earlier` asked every root with room, and each had no row to
    /// give, so only a root it could not ask may have rows it did not reach; more room for a
    /// root that had some reaches none.
    func opensARootFull(in earlier: EnrichmentClaimRoom) -> Bool {
        earlier.claimed.keys.contains { earlier.room(for: $0) == 0 && room(for: $0) > 0 }
            || earlier.claimedRAWs.keys.contains { earlier.roomForRAWs(of: $0) == 0 && roomForRAWs(of: $0) > 0 }
    }
}
