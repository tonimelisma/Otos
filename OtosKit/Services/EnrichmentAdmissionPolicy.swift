import Foundation

/// Pure admission rules for byte-reading enrichment after media is local.
/// Materialization capacity and root fairness belong to `MaterializationAdmissionPolicy`.
nonisolated struct EnrichmentAdmissionPolicy: Equatable, Sendable {
    struct InFlightSnapshot: Equatable, Sendable {
        var enrichCount: Int
        var enrichBytes: Int64
        var videoEnrichCount: Int

        static let empty = InFlightSnapshot(enrichCount: 0, enrichBytes: 0, videoEnrichCount: 0)
    }

    struct Candidate: Equatable, Sendable {
        var sourceSize: Int64?
        var isVideo: Bool
        var isViewportOrDevice: Bool
    }

    enum Rejection: Error, Equatable, Hashable, CustomStringConvertible, Sendable {
        case enrichCountCap
        case enrichByteBudget
        case videoEnrichCap

        var description: String {
            switch self {
            case .enrichCountCap: "enrichCountCap"
            case .enrichByteBudget: "enrichByteBudget"
            case .videoEnrichCap: "videoEnrichCap"
            }
        }
    }

    var enrichConcurrency: Int
    var enrichByteBudget: Int64
    var videoEnrichCap: Int

    static let production = EnrichmentAdmissionPolicy(
        enrichConcurrency: 8,
        enrichByteBudget: 1024 * 1024 * 1024,
        videoEnrichCap: 2
    )

    func canDispatchEnrichment(
        candidate: Candidate,
        inFlight: InFlightSnapshot
    ) -> Result<Void, Rejection> {
        guard inFlight.enrichCount < enrichConcurrency else {
            return .failure(.enrichCountCap)
        }
        // The video cap keeps background videos from filling the workers; a video on screen is
        // not background work and never waits behind it.
        if candidate.isVideo, !candidate.isViewportOrDevice, inFlight.videoEnrichCount >= videoEnrichCap,
           inFlight.enrichCount > 0
        {
            return .failure(.videoEnrichCap)
        }
        let size = estimatedBytes(candidate.sourceSize)
        if inFlight.enrichCount > 0, inFlight.enrichBytes + size > enrichByteBudget {
            if candidate.isViewportOrDevice, inFlight.enrichBytes == 0 {
                return .success(())
            }
            return .failure(.enrichByteBudget)
        }
        return .success(())
    }

    /// Unknown size remains a small unit so it cannot deadlock behind an unknown budget.
    func estimatedBytes(_ sourceSize: Int64?) -> Int64 {
        max(sourceSize ?? (4 * 1024 * 1024), 0)
    }
}

/// Bounds how many of enrichment's downloads wait in the materializer, not which run:
/// `MaterializationCoordinator` alone owns transfer capacity and decides when each starts
/// (ADR 0009). A root may have as many waiting as the materializer has slots, so every slot it
/// could start has work whichever waiting requests its caps hold back; the whole hand-off twice
/// that. The rows on screen are handed off beyond both bounds (`EnrichmentSchedule.takeSubmissions`).
/// A hand-off that also counted capacity held the screen's photos behind videos waiting for
/// the large-video cap (research 2026-11-28).
nonisolated struct EnrichmentMaterializationHandoffPolicy: Equatable, Sendable {
    let globalOutstandingLimit: Int
    let backgroundOutstandingPerRoot: Int

    static func production(
        materialization: MaterializationAdmissionPolicy = .production
    ) -> EnrichmentMaterializationHandoffPolicy {
        EnrichmentMaterializationHandoffPolicy(
            globalOutstandingLimit: 2 * materialization.globalConcurrency,
            backgroundOutstandingPerRoot: materialization.globalConcurrency
        )
    }
}
