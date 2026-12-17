import CoreImage
@testable import OtosKit
import Testing

/// Every kernel is compiled from a source of its own (`MetalKernel`).
@Suite(.testScope)
struct MetalKernelTests {
    // Validates: APP-115
    /// A source of one kernel compiles; one of two is refused, since Core Image could draw one
    /// for the other.
    @Test func aSourceHoldsOneKernel() throws {
        let one = "[[stitchable]] float4 testOne(coreimage::sample_t s) { return s; }\n"
        let two = "[[stitchable]] float4 testTwo(coreimage::sample_t s) { return s.bgra; }\n"
        #expect(try MetalKernel.compiled(CIColorKernel.self, from: MetalKernel.header + one).name == "testOne")
        #expect {
            try MetalKernel.compiled(CIColorKernel.self, from: MetalKernel.header + one + two)
        } throws: { error in
            guard case let .notOneKernel(names) = error as? MetalKernelError else { return false }
            return Set(names) == ["testOne", "testTwo"]
        }
    }
}
