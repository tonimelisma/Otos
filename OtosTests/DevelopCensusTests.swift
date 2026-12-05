import Foundation
@testable import OtosKit
import Testing

/// What a RAW develop's log line says about the develops beside it and the work it did
/// (`DevelopCensus`, `ImageRenderer.Rendered.develop`): a slow develop names whether it shared
/// the GPU, and how much GPU work it was, so its cause is read from one line.
@Suite(.testScope)
struct DevelopCensusTests {
    // Validates: ENR-016
    /// A RAW develop on a lane is counted under its lane's name while its lane runs it. The count
    /// is the whole process's, which other suites' develops share, so the test asserts only
    /// what its own held develop makes true: at least one.
    @Test func aDevelopIsCountedWhileItsLaneRunsIt() async throws {
        let directory = try makeTestDirectory()
        let raw = directory.appending(path: "held.dng")
        try RAWFixtures.writeDarkScene(to: raw)
        let release = DispatchSemaphore(value: 0)
        let (running, began) = AsyncStream.makeStream(of: Int.self)
        let user = Task {
            _ = try await ImageRenderer.interactive.render(raw, longEdge: nil) { _ in
                began.yield(DevelopCensus.snapshot[.interactive, default: 0])
                release.wait()
            }
        }
        var counted = 0
        for await count in running {
            counted = count
            break
        }
        release.signal()
        try await user.value
        #expect(counted >= 1)
        #expect(DevelopCensus.beside(.background, in: [.interactive: 1, .edit: 2]) == "edit:2,interactive:1")
        #expect(DevelopCensus.beside(.interactive, in: [.interactive: 1]) == "none")
    }

    // Validates: ENR-016
    /// A RAW's rendering carries the GPU work its develop took: how many passes Core Image ran
    /// and the time its kernels took. Any other still carries none.
    @Test func aRAWsRenderingCarriesItsDevelopsWork() async throws {
        let directory = try makeTestDirectory()
        let raw = directory.appending(path: "dark.dng")
        try RAWFixtures.writeDarkScene(to: raw)
        let developed = try await ImageRenderer.interactive.render(raw, longEdge: 128)
        let work = try #require(developed.develop)
        #expect(work.passes > 0)
        #expect(work.gpuMs >= 0)

        let still = directory.appending(path: "gradient.jpg")
        try writeGradientJPEG(to: still)
        #expect(try await ImageRenderer.interactive.render(still, longEdge: 128).develop == nil)
    }
}
