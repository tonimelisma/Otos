import Foundation
@testable import OtosKit
import Testing

/// ENR-009: the video cap holds back background videos only; a video on screen is admitted
/// while two background videos read.
struct EnrichmentAdmissionPolicyTests {
    private let busyWithTwoVideos = EnrichmentAdmissionPolicy.InFlightSnapshot(
        enrichCount: 2, enrichBytes: 2 * 1024 * 1024, videoEnrichCount: 2
    )

    // Validates: ENR-009
    /// With two background videos reading, the video cap holds back another background video
    /// and admits one on screen.
    @Test(arguments: [false, true])
    func theVideoCapHoldsOnlyABackgroundVideo(onScreen: Bool) {
        let candidate = EnrichmentAdmissionPolicy.Candidate(isVideo: true, isOnScreen: onScreen)
        let admission = EnrichmentAdmissionPolicy.production.canDispatchEnrichment(candidate: candidate, inFlight: busyWithTwoVideos)
        switch (onScreen, admission) {
        case (false, .failure(.videoEnrichCap)), (true, .success):
            break
        default:
            Issue.record("on screen \(onScreen): got \(admission)")
        }
    }

    // Validates: ENR-009
    /// A row on screen is admitted while a file being read fills the whole byte budget; a
    /// background row waits for it.
    @Test(arguments: [false, true])
    func theByteBudgetHoldsOnlyABackgroundRow(onScreen: Bool) {
        let policy = EnrichmentAdmissionPolicy.production
        let full = EnrichmentAdmissionPolicy.InFlightSnapshot(
            enrichCount: 1, enrichBytes: policy.enrichByteBudget, videoEnrichCount: 1
        )
        let admission = policy.canDispatchEnrichment(candidate: .init(isVideo: false, isOnScreen: onScreen), inFlight: full)
        switch (onScreen, admission) {
        case (false, .failure(.enrichByteBudget)), (true, .success):
            break
        default:
            Issue.record("on screen \(onScreen): got \(admission)")
        }
    }
}
