import Foundation
@testable import OtosKit
import Testing

struct TransferProgressTests {
    // Validates: APP-020
    /// DES-086: the time left is this transfer's own measured rate applied to the bytes
    /// still to come, and is unknown until there is a rate.
    @Test func timeLeftIsTheMeasuredRateOverTheBytesLeft() {
        let quarter = TransferProgress(receivedBytes: 25, expectedBytes: 100, elapsed: .seconds(5))
        #expect(quarter.fractionCompleted == 0.25)
        #expect(quarter.bytesLeft == 75)
        #expect(quarter.timeLeft == .seconds(15))

        let started = TransferProgress(receivedBytes: 0, expectedBytes: 100, elapsed: .seconds(1))
        #expect(started.timeLeft == nil)
        #expect(started.bytesLeft == 100)

        // A provider that counts no bytes: only the size is known.
        let uncounted = TransferProgress(receivedBytes: nil, expectedBytes: 100, elapsed: .seconds(3))
        #expect(uncounted.fractionCompleted == nil)
        #expect(uncounted.bytesLeft == nil)
        #expect(uncounted.timeLeft == nil)
    }

    // Validates: APP-020
    /// DES-086's L3: bytes and time left once a rate is measured, bytes left before it, the
    /// size to download when the provider counts nothing, and nothing when nothing is known.
    @Test func thePlateSaysWhatIsLeft() {
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: 45_169_465, expectedBytes: 134_369_465, elapsed: .seconds(8)
        )) == "89.2 MB left \u{00B7} About 16 seconds")
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: 0, expectedBytes: 134_369_465, elapsed: .milliseconds(200)
        )) == "134.4 MB left")
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: 99, expectedBytes: 100, elapsed: .seconds(10)
        )) == "1 byte left \u{00B7} About 1 second")
        #expect(PaneWaitView.detail(TransferProgress(
            receivedBytes: nil, expectedBytes: 134_369_465, elapsed: .seconds(2)
        )) == "134.4 MB to download")
        #expect(PaneWaitView.detail(TransferProgress(receivedBytes: nil, expectedBytes: nil, elapsed: .zero)) == nil)
    }

    /// A report that would not change the plate is skipped: the next whole percent of a
    /// known size, else the next whole megabyte.
    @Test func onlyAVisibleChangeIsReported() {
        let at = TransferProgress(receivedBytes: 1000, expectedBytes: 100_000, elapsed: .seconds(1))
        #expect(!at.isVisiblyBehind(TransferProgress(receivedBytes: 1999, expectedBytes: 100_000, elapsed: .seconds(2))))
        #expect(at.isVisiblyBehind(TransferProgress(receivedBytes: 2000, expectedBytes: 100_000, elapsed: .seconds(2))))

        let unsized = TransferProgress(receivedBytes: 1_500_000, expectedBytes: nil, elapsed: .seconds(1))
        #expect(!unsized.isVisiblyBehind(TransferProgress(receivedBytes: 1_900_000, expectedBytes: nil, elapsed: .seconds(2))))
        #expect(unsized.isVisiblyBehind(TransferProgress(receivedBytes: 2_000_000, expectedBytes: nil, elapsed: .seconds(2))))

        let uncounted = TransferProgress(receivedBytes: nil, expectedBytes: 100, elapsed: .zero)
        #expect(uncounted.isVisiblyBehind(TransferProgress(receivedBytes: 0, expectedBytes: 100, elapsed: .seconds(1))))
    }
}
