import Foundation
@testable import OtosKit
import Testing

struct TransferProgressTests {
    // Validates: APP-020
    /// DES-086: the time left is this transfer's own measured rate applied to the bytes
    /// still to come, and is unknown until there is a rate.
    @Test func timeLeftIsTheMeasuredRateOverTheBytesLeft() {
        let quarter = TransferProgress(receivedBytes: 25, expectedBytes: 100, bytesPerSecond: 5)
        #expect(quarter.fractionCompleted == 0.25)
        #expect(quarter.bytesLeft == 75)
        #expect(quarter.timeLeft == .seconds(15))

        let started = TransferProgress(receivedBytes: 0, expectedBytes: 100)
        #expect(started.timeLeft == nil)
        #expect(started.bytesLeft == 100)

        // A provider that counts no bytes: only the size is known.
        let uncounted = TransferProgress(receivedBytes: nil, expectedBytes: 100)
        #expect(uncounted.fractionCompleted == nil)
        #expect(uncounted.bytesLeft == nil)
        #expect(uncounted.timeLeft == nil)
    }

    // Validates: APP-020
    /// DES-086's L3: bytes and time left once a rate is measured, bytes left before it, the
    /// size to download when the provider counts nothing, and nothing when nothing is known.
    @Test func thePlateSaysWhatIsLeft() {
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: 45_169_465, expectedBytes: 134_369_465, bytesPerSecond: 5_600_000
        )) == "89.2 MB left \u{00B7} About 16 seconds")
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: 0, expectedBytes: 134_369_465
        )) == "134.4 MB left")
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: 99, expectedBytes: 100, bytesPerSecond: 10
        )) == "1 byte left \u{00B7} About 1 second")
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: nil, expectedBytes: 134_369_465
        )) == "134.4 MB to download")
        #expect(PaneWaitView.detail(TransferProgress(receivedBytes: nil, expectedBytes: nil)) == nil)
    }

    /// A report that would not change the plate is skipped: the next whole percent of a
    /// known size, else the next whole megabyte.
    @Test func onlyAVisibleChangeIsReported() {
        let at = TransferProgress(receivedBytes: 1000, expectedBytes: 100_000)
        #expect(!at.isVisiblyBehind(TransferProgress(receivedBytes: 1999, expectedBytes: 100_000)))
        #expect(at.isVisiblyBehind(TransferProgress(receivedBytes: 2000, expectedBytes: 100_000)))

        let unsized = TransferProgress(receivedBytes: 1_500_000, expectedBytes: nil)
        #expect(!unsized.isVisiblyBehind(TransferProgress(receivedBytes: 1_900_000, expectedBytes: nil)))
        #expect(unsized.isVisiblyBehind(TransferProgress(receivedBytes: 2_000_000, expectedBytes: nil)))

        let uncounted = TransferProgress(receivedBytes: nil, expectedBytes: 100)
        #expect(uncounted.isVisiblyBehind(TransferProgress(receivedBytes: 0, expectedBytes: 100)))
    }

    // Validates: APP-020
    /// DES-086: the time left is the rate the bytes arrive at, measured from the first counted
    /// byte, so a server that takes seconds to start sending does not count as a slow link.
    /// Installed 1.0.18 showed `About 19 minutes` for a 43 s download.
    @Test func aSlowFirstByteDoesNotSlowTheEstimate() throws {
        let dispatched = ContinuousClock.now
        var meter = TransferMeter()
        _ = meter.count(received: 100_000, expected: 100_000_000, at: dispatched + .seconds(5))
        let second = meter.count(received: 5_100_000, expected: 100_000_000, at: dispatched + .seconds(6))
        // 5 MB in the second since the first byte: 94.9 MB left at 5 MB/s.
        let timeLeft = try #require(second.timeLeft)
        #expect(timeLeft > .seconds(18) && timeLeft < .seconds(20), "\(timeLeft)")
        #expect(PaneWaitView.detail(second) == "94.9 MB left \u{00B7} About 19 seconds")
    }

    /// With one count there is no rate yet, only the bytes left.
    @Test func oneCountHasNoRate() {
        let dispatched = ContinuousClock.now
        var meter = TransferMeter()
        let first = meter.count(received: 100_000, expected: 100_000_000, at: dispatched + .seconds(5))
        #expect(first.timeLeft == nil)
        #expect(PaneWaitView.detail(first) == "99.9 MB left")
    }
}
