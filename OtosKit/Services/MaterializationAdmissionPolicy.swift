import Foundation

/// Pure admission rules for deliberate provider materialization.
///
/// `MaterializationCoordinator` owns queueing and lifecycle. This value answers only
/// whether one already-selected request fits beside the current physical transfers.
nonisolated struct MaterializationAdmissionPolicy: Equatable, Sendable {
    enum Rejection: String, Equatable, Hashable, Sendable {
        case globalConcurrency
        case deviceConcurrency
        case backgroundReserve
        case byteBudget
        case largeVideoCap
        case rootBackgroundCap
        case providerBreakerOpen
        case interactivePriority
        /// The background room holds background downloads now (ADR 0057).
        case machineHeld
        /// A row on screen waits for or runs its download, and the backlog already has one
        /// running: no more starts until the screen's downloads end (ENR-018).
        case screenFirst
    }

    /// The transfers in flight, as the next admission sees them. A transfer of a row on
    /// screen counts in `count`, `bytes` and `onScreenLargeVideoCount`, never in the backlog's
    /// counts, and moves to them when its row leaves the screen.
    struct Snapshot: Equatable, Sendable {
        var count: Int
        var bytes: Int64
        /// Large videos in flight that are not on screen.
        var largeVideoCount: Int
        var deviceCount: Int
        /// Background transfers of rows not on screen, by root.
        var backgroundByRoot: [LibraryRootPath: Int]
        /// Large videos in flight for rows on screen.
        var onScreenLargeVideoCount = 0

        static let empty = Snapshot(
            count: 0, bytes: 0, largeVideoCount: 0, deviceCount: 0, backgroundByRoot: [:]
        )
        var isEmpty: Bool {
            count < 1
        }
    }

    var globalConcurrency: Int
    /// How many `.device` transfers may run at once, across every attached device.
    ///
    /// One, and it is not a tuning choice. ImageCaptureCore funnels every request through
    /// a single serial `ICDeviceCommandQueue`: a process sample during the 2026-08-30
    /// session found the app parked inside `requestDownloadWithOptions` for 1,465 of 1,481
    /// samples. Concurrent device requests are therefore not parallelism — they queue
    /// inside a framework where Otos cannot observe, time, or cancel them, and they
    /// measurably cost throughput. Single-stream measured 37.2 MB/s (32 MB ARW) and
    /// 39.9 MB/s (320 MB MP4) against 0.9-8.5 MB/s under the previous 16-way window.
    ///
    /// This is separate from `globalConcurrency` because the finding is about one
    /// transport. Lowering the global cap would throttle cloud and local materialization,
    /// which are genuinely concurrent and were never the problem.
    var deviceConcurrency: Int
    var byteBudget: Int64
    var largeVideoThresholdBytes: Int64
    /// How many large videos not on screen may download at once. One: a large video holds its
    /// transfer for half a minute or more (research 2026-11-28), and nobody waits on it.
    var largeVideoCap: Int
    /// How many large videos of rows on screen may download at once, beside the backlog's.
    /// One: the provider has no image of a video this large to show instead
    /// (research 2026-11-28), so the screen's video is downloaded, one at a time.
    var onScreenLargeVideoCap: Int
    /// How many background transfers one root may hold at once. Four is chosen
    /// for draining a cloud library's backlog faster; interactive
    /// work is exempt and keeps its reserved global slot.
    var backgroundPerRootCap: Int

    static let production = MaterializationAdmissionPolicy(
        globalConcurrency: 16,
        deviceConcurrency: 1,
        byteBudget: 2 * 1024 * 1024 * 1024,
        largeVideoThresholdBytes: 256 * 1024 * 1024,
        largeVideoCap: 1,
        onScreenLargeVideoCap: 1,
        backgroundPerRootCap: 4
    )

    /// Whether `request` may start beside `inFlight`. `onScreen` says the request is the
    /// download of a row on screen (ENR-018): background work a person is looking at, which no
    /// background cap holds. It keeps the slot reserved for interactive work, the byte budget
    /// and its own large-video cap.
    func rejection(
        for request: MaterializationCoordinator.Request,
        inFlight: Snapshot,
        onScreen: Bool
    ) -> Rejection? {
        guard inFlight.count < globalConcurrency else {
            return .globalConcurrency
        }
        // Checked before the priority-specific rules below because it is a transport
        // limit, not a scheduling preference: a second device request cannot proceed
        // regardless of how it is prioritised or how much budget is free.
        if request.priority == .device, inFlight.deviceCount >= deviceConcurrency {
            return .deviceConcurrency
        }
        if request.priority == .background,
           inFlight.count >= max(globalConcurrency - 1, 0)
        {
            return .backgroundReserve
        }
        if request.priority == .background, !onScreen,
           inFlight.backgroundByRoot[request.id.libraryRootPath, default: 0] >= backgroundPerRootCap
        {
            return .rootBackgroundCap
        }
        if isLargeVideo(request) {
            if onScreen {
                if inFlight.onScreenLargeVideoCount >= onScreenLargeVideoCap {
                    return .largeVideoCap
                }
            } else if inFlight.largeVideoCount >= largeVideoCap, !allowsOversizedSolo(request, inFlight: inFlight) {
                return .largeVideoCap
            }
        }
        let bytes = estimatedBytes(request.sourceSize)
        if !inFlight.isEmpty, inFlight.bytes + bytes > byteBudget,
           !allowsOversizedSolo(request, inFlight: inFlight)
        {
            return .byteBudget
        }
        return nil
    }

    func estimatedBytes(_ sourceSize: Int64?) -> Int64 {
        max(sourceSize ?? (4 * 1024 * 1024), 0)
    }

    func isLargeVideo(_ request: MaterializationCoordinator.Request) -> Bool {
        request.isVideo && estimatedBytes(request.sourceSize) >= largeVideoThresholdBytes
    }

    private func allowsOversizedSolo(
        _ request: MaterializationCoordinator.Request,
        inFlight: Snapshot
    ) -> Bool {
        inFlight.isEmpty && estimatedBytes(request.sourceSize) > byteBudget / 2
    }
}
