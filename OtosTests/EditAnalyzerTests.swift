import CoreGraphics
import Dispatch
@testable import OtosKit
import Testing

/// The analyzer runs one reading at a time on its own queue (ADR 0045). These pin what a
/// reading whose caller gave up does while it waits its turn.
struct EditAnalyzerTests {
    // Validates: APP-048
    /// Crop and level readings wait behind a held queue; the first crop's caller and the
    /// level's are cancelled before the queue runs. When the queue goes on, each cancelled
    /// reading throws without running its model, and the crop still wanted is read.
    @Test func aReadingCancelledWhileItWaitsItsTurnNeverRuns() async throws {
        let queue = DispatchSerialQueue(label: "test.edit.analysis", qos: .userInitiated)
        let analyzer = EditAnalyzer(queue: queue)
        let image = try #require(gradientImage(width: 96, height: 64))
        // Held, the queue runs nothing, so the cancellations below land before any turn.
        queue.suspend()
        let abandoned = Task { try await analyzer.crop(of: image) }
        let wanted = Task { try await analyzer.crop(of: image) }
        let abandonedLevel = Task { try await analyzer.roll(of: image) }
        abandoned.cancel()
        abandonedLevel.cancel()
        queue.resume()
        await #expect(throws: CancellationError.self) { try await abandoned.value }
        await #expect(throws: CancellationError.self) { try await abandonedLevel.value }
        // A 96×64 gradient has nothing to crop away; what matters is that it was read.
        _ = try await wanted.value
    }
}
