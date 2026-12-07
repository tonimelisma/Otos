import Dispatch
import OSLog

/// Cooperative pool guide
///
/// Swift's cooperative pool has about one thread per core at each priority. A call that blocks
/// its thread until work elsewhere comes back — an Image I/O encode, Apple's Auto (Vision's face
/// detection), Core Image's RAW support wait, a LaunchServices query — runs on a queue of its
/// own, never on the pool (ADR 0032 rule 6, `docs/lessons.md`): on GitHub's 3-core runner such
/// calls held every thread while the work they waited for got none, and the test shard hung.
/// Each such call says where it ran through `reportIfOnPool`, so the next one found on the pool
/// is named in the log rather than found by a hang.
nonisolated enum CooperativePool {
    /// The label of the queue the caller runs on; when it is the cooperative pool's, a fault
    /// (`op=<operation> phase=onCooperativePool queue=`) with `fields`.
    @discardableResult
    static func reportIfOnPool(_ log: Logger, _ operation: String, fields: [String: String] = [:]) -> String {
        let queue = String(cString: __dispatch_queue_get_label(nil))
        if queue.hasSuffix(".cooperative") {
            log.faultOperation(operation, phase: "onCooperativePool", fields: fields.merging(["queue": queue]) { $1 })
        }
        return queue
    }
}
