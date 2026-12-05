@testable import OtosKit
import Testing

struct GridColumnCountTests {
    /// A column count asked for outside 3…9 is clamped to the nearer end, while a stored one
    /// outside it (an unset key reads 0) falls back to the default of 6.
    @Test func aCountOutsideTheRangeIsClampedAndAStoredOneFallsBackToTheDefault() {
        #expect(GridColumnCount.clamped(2) == 3)
        #expect(GridColumnCount.clamped(-5) == 3)
        #expect(GridColumnCount.clamped(10) == 9)
        #expect(GridColumnCount.clamped(1000) == 9)

        #expect(GridColumnCount.validated(0) == 6) // UserDefaults.integer default for an unset key
        #expect(GridColumnCount.validated(2) == 6)
        #expect(GridColumnCount.validated(10) == 6)
        #expect(GridColumnCount.validated(-1) == 6)
    }
}
