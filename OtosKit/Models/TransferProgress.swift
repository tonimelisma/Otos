import Foundation

/// How far one download of an original has come, for the pane that waits on it (DES-086).
///
/// `MaterializationCoordinator` publishes one per transfer a person is waiting on. A provider
/// that counts its bytes (an Immich account's HTTP transfer) fills `receivedBytes`; a cloud
/// folder's provider hydrates with no byte-level signal (`FileMaterialization`), so its
/// transfer carries only the size the catalog knows. Nothing here is estimated beyond the
/// time left, which is this transfer's own measured rate applied to its bytes still to come.
nonisolated struct TransferProgress: Equatable, Sendable {
    /// Bytes received so far; nil when the provider does not count them.
    var receivedBytes: Int64?
    /// The original's size: what the server said it is sending, else the catalog's size.
    var expectedBytes: Int64?
    /// The rate the bytes have arrived at since the first one was counted
    /// (`TransferMeter`); nil until two counts measure one.
    var bytesPerSecond: Double?

    /// The share of the original received, for a determinate bar; nil when either count is
    /// unknown.
    var fractionCompleted: Double? {
        guard let receivedBytes, let expectedBytes, expectedBytes > 0 else {
            return nil
        }
        return min(1, max(0, Double(receivedBytes) / Double(expectedBytes)))
    }

    /// Bytes still to come; nil unless both counts are known.
    var bytesLeft: Int64? {
        guard let receivedBytes, let expectedBytes else {
            return nil
        }
        return max(0, expectedBytes - receivedBytes)
    }

    /// The bytes still to come at the rate they have arrived at; nil until a rate is measured.
    var timeLeft: Duration? {
        guard let bytesLeft, let bytesPerSecond, bytesPerSecond > 0 else {
            return nil
        }
        return .seconds(Double(bytesLeft) / bytesPerSecond)
    }

    /// Whether `next` would change what the pane shows: the next whole percent of a known
    /// size, else the next whole megabyte. Every other report is skipped, so a fast transfer
    /// redraws the pane at most about a hundred times.
    func isVisiblyBehind(_ next: TransferProgress) -> Bool {
        guard let nextReceived = next.receivedBytes else {
            return next.expectedBytes != expectedBytes
        }
        guard let receivedBytes else {
            return true
        }
        if let expected = next.expectedBytes, expected > 0 {
            return expected != expectedBytes || nextReceived * 100 / expected != receivedBytes * 100 / expected
        }
        return nextReceived / 1_000_000 != receivedBytes / 1_000_000
    }
}

/// One transfer's progress as its provider counts it: turns each count into the
/// `TransferProgress` a pane shows. The coordinator keeps one per transfer in flight.
///
/// The rate is measured from the first counted byte, not from the dispatch: before it, the
/// transfer waits on the server (an Immich original's first byte took seconds), and counting
/// that wait as transfer time made a 43 s download read `About 19 minutes`.
nonisolated struct TransferMeter: Equatable, Sendable {
    private var first: Count?
    private(set) var progress: TransferProgress?

    private struct Count: Equatable, Sendable {
        let received: Int64
        let countedAt: ContinuousClock.Instant
    }

    /// Takes one count, stamped where it was counted, and answers the progress it makes.
    mutating func count(
        received: Int64,
        expected: Int64?,
        at countedAt: ContinuousClock.Instant
    ) -> TransferProgress {
        var rate: Double?
        if let first {
            let seconds = Self.seconds(countedAt - first.countedAt)
            if seconds > 0, received > first.received {
                rate = Double(received - first.received) / seconds
            }
        } else {
            first = Count(received: received, countedAt: countedAt)
        }
        let next = TransferProgress(receivedBytes: received, expectedBytes: expected, bytesPerSecond: rate)
        progress = next
        return next
    }

    private static func seconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
