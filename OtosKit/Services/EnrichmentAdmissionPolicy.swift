import Foundation

/// Pure admission rules for byte-reading enrichment after media is local.
/// Materialization capacity and root fairness belong to `MaterializationAdmissionPolicy`.
nonisolated struct EnrichmentAdmissionPolicy: Equatable, Sendable {
    struct InFlightSnapshot: Equatable, Sendable {
        var enrichCount: Int
        var enrichBytes: Int64
        var videoEnrichCount: Int
        var rawDevelopCount = 0

        static let empty = InFlightSnapshot(enrichCount: 0, enrichBytes: 0, videoEnrichCount: 0)
    }

    struct Candidate: Equatable, Sendable {
        var isVideo: Bool
        var isOnScreen: Bool
        /// Whether the work develops a RAW, which takes its turn on the render lane.
        var developsRAW = false
    }

    enum Rejection: Error, Equatable, Hashable, CustomStringConvertible, Sendable {
        case enrichCountCap
        case enrichByteBudget
        case videoEnrichCap
        case rawDevelopCap

        var description: String {
            switch self {
            case .enrichCountCap: "enrichCountCap"
            case .enrichByteBudget: "enrichByteBudget"
            case .videoEnrichCap: "videoEnrichCap"
            case .rawDevelopCap: "rawDevelopCap"
            }
        }
    }

    var enrichConcurrency: Int
    var enrichByteBudget: Int64
    var videoEnrichCap: Int
    /// The render lane develops one RAW at a time, and every RAW being converted goes before
    /// enrichment's (`ImageRenderer`), so a worker given a RAW may hold it for as long as a whole
    /// import's conversions take. Three keep the lane fed, one developing while the next two
    /// read their bytes and their Auto; the other workers stay free for what needs no lane.
    var rawDevelopCap: Int

    static let production = EnrichmentAdmissionPolicy(
        enrichConcurrency: 8,
        enrichByteBudget: 1024 * 1024 * 1024,
        videoEnrichCap: 2,
        rawDevelopCap: 3
    )

    func canDispatchEnrichment(
        candidate: Candidate,
        inFlight: InFlightSnapshot
    ) -> Result<Void, Rejection> {
        guard inFlight.enrichCount < enrichConcurrency else {
            return .failure(.enrichCountCap)
        }
        // On screen or not: another RAW would only wait its turn in a worker that could make a
        // thumbnail now.
        if candidate.developsRAW, inFlight.rawDevelopCount >= rawDevelopCap {
            return .failure(.rawDevelopCap)
        }
        // The video cap and the byte budget keep background work from filling the workers and
        // the disk; a row on screen is not background work and never waits behind either.
        guard !candidate.isOnScreen else {
            return .success(())
        }
        if candidate.isVideo, inFlight.videoEnrichCount >= videoEnrichCap {
            return .failure(.videoEnrichCap)
        }
        // Asked of what is being read, never of what the candidate would add: a file larger than
        // the room left, or than the whole budget, takes its turn and holds back what follows
        // it. Asked to fit, it would wait while smaller files behind it kept a worker busy,
        // for as long as there were any. The budget is passed by one file at most.
        if inFlight.enrichBytes >= enrichByteBudget {
            return .failure(.enrichByteBudget)
        }
        return .success(())
    }

    /// What a read of `scope` is charged: the file for a rendering or a digest, which read all
    /// of it, and one small unit for metadata and frames, which are read in ranges whatever the
    /// file's size. An unknown size is that unit too.
    func estimatedBytes(_ sourceSize: Int64?, scope: EnrichmentScope) -> Int64 {
        guard let sourceSize else {
            return Self.rangedReadBytes
        }
        return scope.isReadableInRanges ? min(max(sourceSize, 0), Self.rangedReadBytes) : max(sourceSize, 0)
    }

    private static let rangedReadBytes: Int64 = 4 * 1024 * 1024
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
