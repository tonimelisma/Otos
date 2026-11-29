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
    /// How long the transfer had run when `receivedBytes` was counted.
    var elapsed: Duration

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

    /// The bytes still to come at the rate this transfer has run so far; nil until it has
    /// received something to measure a rate from.
    var timeLeft: Duration? {
        guard let receivedBytes, receivedBytes > 0, let bytesLeft, elapsed > .zero else {
            return nil
        }
        return elapsed * (Double(bytesLeft) / Double(receivedBytes))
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
