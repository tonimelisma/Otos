import Foundation
@testable import OtosKit
import Testing

/// ARC-047 / ADR 0024: whether a source's live inventory is trustworthy enough to
/// offer Import is a pure function of its catalog availability/activity —
/// covers every combination `CatalogLibraryActivity`/`LibraryAvailability` can
/// report.
struct ImportSourceReadinessTests {
    private func state(
        availability: LibraryAvailability,
        activity: CatalogLibraryActivity
    ) -> CatalogLibraryState {
        CatalogLibraryState(
            root: LibraryRoot(path: LibraryRootPath(rawValue: "/Volumes/CARD"), kind: .removableVolume),
            availability: availability,
            activity: activity
        )
    }

    // Validates: ARC-047
    /// Available and idle is ready, available and scanning is preparing, and an unknown
    /// availability is unreachable whatever the activity.
    @Test func readinessFollowsAvailabilityAndActivity() {
        #expect(ImportSourceReadiness.evaluate(state(availability: .available, activity: .idle)) == .ready)
        #expect(ImportSourceReadiness.evaluate(state(availability: .available, activity: .scanning)) == .preparing)
        #expect(ImportSourceReadiness.evaluate(state(availability: .unknown, activity: .idle)) == .unreachable)
        #expect(ImportSourceReadiness.evaluate(state(availability: .unknown, activity: .scanning)) == .unreachable)
        #expect(ImportSourceReadiness.evaluate(state(availability: .unknown, activity: .enumerating)) == .unreachable)
    }
}
