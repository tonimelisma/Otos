import Foundation
@testable import OtosKit
import Testing

/// The scheduler's waits, driven by the instants they cover. Each transition takes `now`
/// as an argument, so a 900-second pacing window is crossed by passing an instant past it.
struct EnrichmentScheduleTests {
    private let start = ContinuousClock.now
    private let root = LibraryRootPath(rawValue: "/library")

    private func id(_ name: String, root: LibraryRootPath? = nil) -> MediaAssetID {
        MediaAssetID(libraryRootPath: root ?? self.root, relativePath: MediaRelativePath(rawValue: name))
    }

    // Validates: ENR-009
    /// ENR-009: a claim that found nothing asked every root with room, and none had a row, so
    /// it is asked again only once a root it could not ask, one whose window was full, has
    /// room; more room for a root that had some reaches no row.
    @Test func anEmptyClaimIsAskedAgainOnlyOnceAFullRootHasRoom() {
        let card = LibraryRootPath(rawValue: "/Volumes/CARD")
        let asked = EnrichmentClaimRoom(perRoot: 32, claimed: [root: 32, card: 4])

        #expect(!EnrichmentClaimRoom(perRoot: 32, claimed: [root: 32, card: 4]).opensARootFull(in: asked))
        #expect(!EnrichmentClaimRoom(perRoot: 32, claimed: [root: 32]).opensARootFull(in: asked))
        #expect(!EnrichmentClaimRoom(perRoot: 32, claimed: [root: 32, card: 9]).opensARootFull(in: asked))
        #expect(EnrichmentClaimRoom(perRoot: 32, claimed: [root: 31, card: 4]).opensARootFull(in: asked))
        let askedForNoRAW = EnrichmentClaimRoom(perRoot: 32, claimed: [:], claimedRAWs: [root: 32])
        #expect(!EnrichmentClaimRoom(perRoot: 32, claimed: [root: 1], claimedRAWs: [root: 32]).opensARootFull(in: askedForNoRAW))
        #expect(EnrichmentClaimRoom(perRoot: 32, claimed: [:], claimedRAWs: [root: 31]).opensARootFull(in: askedForNoRAW))
    }

    private func work(
        _ id: MediaAssetID,
        sourceSize: Int64? = 100,
        isVideo: Bool = false,
        isDeviceStaging: Bool = false,
        captureLocalTime: CaptureLocalTime? = nil,
        attemptCount: Int = 0
    ) -> EnrichmentCoordinator.DownloadWork {
        EnrichmentCoordinator.DownloadWork(
            id: id, url: id.fileURL, sourceSize: sourceSize, captureLocalTime: captureLocalTime,
            isVideo: isVideo, isDeviceStaging: isDeviceStaging, attemptCount: attemptCount
        )
    }

    private func submitAll(_ schedule: inout EnrichmentSchedule, at now: ContinuousClock.Instant) -> [MediaAssetID] {
        _ = schedule.unparkDue(now: now, room: .unlimited)
        return schedule.takeSubmissions(globalLimit: 16, backgroundPerRoot: 16, viewport: [], now: now).map(\.id)
    }

    // Validates: ENR-008
    /// ENR-008: a cloud download held by the free-space floor spends no attempt and keeps its
    /// claim, held until the space recheck offers it again, without limit. Held, it is not
    /// outstanding, so it holds back no other row's hand-off.
    @Test func cloudDownloadHeldByTheFloorKeepsItsClaimAndRechecks() throws {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let row = id("a.jpg")
        schedule.demand(work(row), ownsStoreClaim: true, outstandingLimit: 16)
        #expect(submitAll(&schedule, at: start) == [row])
        let pending = try #require(schedule.materializations[row]?.work)
        let finished = schedule.finish(pending, outcome: .insufficientLocalSpace, now: start)
        let settlement = try #require(finished)
        let recheck = start.advanced(by: EnrichmentRetrySchedule.production.spaceRecheck)
        let entry = EnrichmentCoordinator.RetryLedgerEntry(notBefore: recheck, attemptCount: 0, sourceSize: 100, cause: .diskFull)
        #expect(settlement == EnrichmentSchedule.Settlement(disposition: .paced(entry), releasesStoreClaim: false))
        #expect(schedule.parked[row]?.hold == .freeSpace, "parked: no pass reads it until its recheck")
        #expect(schedule.materializations[row] == nil)
        #expect(schedule.outstandingCount == 0)
        #expect(schedule.heldCount == 1)
        #expect(schedule.retryLedger[row] == nil, "the hold is the demand's, not the ledger's")
        #expect(schedule.nextWake(after: start) == recheck)
        #expect(submitAll(&schedule, at: recheck.advanced(by: .milliseconds(-1))).isEmpty)
        #expect(submitAll(&schedule, at: recheck) == [row])
        #expect(schedule.materializations[row]?.work.attemptCount == 0)
    }

    // Validates: ENR-008
    /// A claimed row the hand-off has no slot for is held with its claim and handed off when a
    /// slot frees, never given back to be claimed again.
    @Test func aRowWithNoSlotIsHeldAndHandedOffWhenOneFrees() throws {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let first = id("a.jpg")
        let second = id("b.jpg")
        schedule.demand(work(first), ownsStoreClaim: true, outstandingLimit: 16)
        schedule.demand(work(second), ownsStoreClaim: true, outstandingLimit: 1)
        #expect(schedule.outstandingCount == 1)
        #expect(schedule.heldCount == 1)
        let taken = schedule.takeSubmissions(globalLimit: 1, backgroundPerRoot: 1, viewport: [], now: start)
        #expect(taken.count == 1)
        let inFlight = try #require(taken.first)
        _ = schedule.finish(inFlight, outcome: .materialized, now: start)
        let next = schedule.takeSubmissions(globalLimit: 1, backgroundPerRoot: 1, viewport: [], now: start)
        #expect(next.count == 1)
        #expect(Set([inFlight.id] + next.map(\.id)) == [first, second])
        #expect(schedule.heldCount == 0)
    }

    // Validates: ENR-009
    /// ENR-009: background materialization retries in-window on the shipped schedule, and
    /// the failure after the last delay holds the row, with its claim, for the pacing.
    @Test func backgroundRetriesFollowTheScheduleThenPaceThroughTheLedger() throws {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let row = id("a.jpg")
        schedule.demand(work(row), ownsStoreClaim: true, outstandingLimit: 16)
        var now = start
        for delay in EnrichmentRetrySchedule.production.backgroundDownloadDelays {
            let submissions = schedule.takeSubmissions(globalLimit: 16, backgroundPerRoot: 2, viewport: [], now: now)
            let submitted = try #require(submissions.first)
            let finished = schedule.finish(submitted, outcome: .requestFailed, now: now)
            let settlement = try #require(finished)
            guard case let .retrying(retry) = settlement.disposition else {
                Issue.record("Expected an in-window retry, got \(settlement.disposition)")
                return
            }
            #expect(!settlement.releasesStoreClaim)
            #expect(retry.retryNotBefore == now.advanced(by: delay))
            // Not due a moment before its delay; due at it.
            let early = submitAll(&schedule, at: now.advanced(by: delay - .milliseconds(1)))
            #expect(early.isEmpty)
            #expect(schedule.nextWake(after: now) == now.advanced(by: delay))
            now = now.advanced(by: delay)
        }
        let lastSubmissions = schedule.takeSubmissions(globalLimit: 16, backgroundPerRoot: 2, viewport: [], now: now)
        let last = try #require(lastSubmissions.first)
        #expect(last.attemptCount == 4)
        let finished = schedule.finish(last, outcome: .requestFailed, now: now)
        let settlement = try #require(finished)
        #expect(settlement == EnrichmentSchedule.Settlement(
            disposition: .paced(EnrichmentCoordinator.RetryLedgerEntry(
                notBefore: now.advanced(by: .seconds(900)), attemptCount: 4, sourceSize: 100, cause: .downloadsFailed
            )),
            releasesStoreClaim: false
        ))
        // Held, with its claim, for the pacing; then a fresh set of in-window retries.
        #expect(schedule.outstandingCount == 0)
        #expect(schedule.heldCount == 1)
        #expect(schedule.nextWake(after: now) == now.advanced(by: .seconds(900)))
        #expect(schedule.unparkDue(now: now.advanced(by: .seconds(899)), room: .unlimited).isEmpty)
        #expect(schedule.unparkDue(now: now.advanced(by: .seconds(900)), room: .unlimited) == [row])
        let afterPacing = schedule.takeSubmissions(
            globalLimit: 16, backgroundPerRoot: 2, viewport: [], now: now.advanced(by: .seconds(900))
        )
        #expect(afterPacing.map(\.attemptCount) == [0])
    }

    // Validates: ENR-009
    /// ENR-009: the ledger defers a row it paces — one whose source sends the original only
    /// for the user's work — whose source signature matches until its pacing comes due, and a changed signature lets it through at once and drops the entry.
    @Test func ledgerDefersAMatchingSignatureUntilDueAndResetsOnChange() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let row = id("a.jpg")
        schedule.pace(row, sourceSize: 100, cause: .serverDidNotAnswer, now: start)

        let beforeDue = schedule.ledgerAdmits(row, sourceSize: 100, now: start.advanced(by: .seconds(899)))
        let atDue = schedule.ledgerAdmits(row, sourceSize: 100, now: start.advanced(by: .seconds(900)))
        #expect(!beforeDue)
        #expect(atDue)
        #expect(schedule.retryLedger[row] != nil, "a due entry still counts the row's paced attempts")

        let changedSource = schedule.ledgerAdmits(row, sourceSize: 999, now: start)
        #expect(changedSource)
        #expect(schedule.retryLedger[row] == nil)
        let afterReset = schedule.ledgerAdmits(row, sourceSize: 100, now: start)
        #expect(afterReset)
    }

    // Validates: APP-096
    /// What stops rows, by cause (ADR 0058): rows the ledger paces count under the cause they
    /// were paced for, a transfer the floor turned away under a full disk and one that failed
    /// under failed downloads; each stops counting once its wait has passed, and a transfer
    /// queued only for a slot is not stopped.
    @Test func troublesCountTheRowsEachCauseStopsUntilTheirWaitPasses() throws {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        schedule.pace(id("a.jpg"), sourceSize: 100, cause: .serverDidNotAnswer, now: start)
        schedule.pace(id("b.jpg"), sourceSize: 100, cause: .serverDidNotAnswer, now: start)
        schedule.pace(id("c.mov"), sourceSize: 100, cause: .facesUnread, now: start)
        let full = id("d.jpg")
        schedule.demand(work(full), ownsStoreClaim: true, outstandingLimit: 16)
        _ = submitAll(&schedule, at: start)
        _ = try schedule.finish(#require(schedule.materializations[full]?.work), outcome: .insufficientLocalSpace, now: start)
        let failed = id("e.jpg")
        schedule.demand(work(failed), ownsStoreClaim: true, outstandingLimit: 16)
        _ = submitAll(&schedule, at: start)
        _ = try schedule.finish(#require(schedule.materializations[failed]?.work), outcome: .requestFailed, now: start)

        #expect(schedule.troubles(at: start) == [
            OwnerTrouble(.downloadsFailed, count: 1), OwnerTrouble(.diskFull, count: 1),
            OwnerTrouble(.serverDidNotAnswer, count: 2), OwnerTrouble(.facesUnread, count: 1),
        ])
        #expect(schedule.troubles(at: start.advanced(by: .seconds(3600))).isEmpty, "every wait has passed")
    }

    // Validates: APP-096
    /// The rows held back, by the outcome each was claimed for: a paced row counts while its
    /// wait runs, or once passed while a claim holds it, until its read lands; a row only the
    /// user's work can read is no work left, counted apart. What stops rows is told by outcome
    /// too, so one kind's failures never stop another's.
    @Test func parkedRowsCountEveryHeldRowUntilItsReadLands() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        schedule.pace(id("a.jpg"), sourceSize: 100, cause: .serverDidNotAnswer, now: start, purpose: .thumbnail)
        schedule.pace(id("b.jpg"), sourceSize: 100, cause: .serverDidNotAnswer, now: start, purpose: .info)
        schedule.pace(id("c.jpg"), sourceSize: 100, cause: .sentOnlyWhenOpened, now: start, purpose: .info)
        let expected = ParkedRows(byPurpose: [
            .thumbnail: ParkedRows.Counts(parked: 1, userWorkOnly: 0), .info: ParkedRows.Counts(parked: 1, userWorkOnly: 1),
        ])
        let none: (MediaAssetID) -> Bool = { _ in false }
        #expect(schedule.parkedRows(at: start, isClaimed: none) == expected)
        #expect(schedule.troubles(at: start, purpose: .thumbnail) == [OwnerTrouble(.serverDidNotAnswer, count: 1)])
        #expect(schedule.troubles(at: start, purpose: .copies).isEmpty)
        let later = start.advanced(by: .seconds(3600))
        #expect(schedule.troubles(at: later).isEmpty)
        #expect(
            schedule.parkedRows(at: later) { _ in true } == expected,
            "a row claimed again and being read is still held back"
        )
        #expect(
            schedule.parkedRows(at: later, isClaimed: none) == ParkedRows(),
            "a due row no claim holds may be owed no longer, and is not counted"
        )

        schedule.endPacing(id("a.jpg"))
        #expect(
            schedule.parkedRows(at: start, isClaimed: none)[.thumbnail] == ParkedRows.Counts(),
            "a row whose read landed is held back no longer"
        )
    }

    // Validates: ENR-009
    /// ENR-009: success clears the row's ledger entry.
    @Test func materializationSuccessClearsTheLedgerEntry() throws {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let row = id("a.jpg")
        schedule.pace(row, sourceSize: 100, cause: .serverDidNotAnswer, now: start)
        #expect(schedule.retryLedger[row]?.attemptCount == 1)

        schedule.demand(work(row), ownsStoreClaim: true, outstandingLimit: 16)
        _ = submitAll(&schedule, at: start)
        let finished = schedule.finish(work(row), outcome: .materialized, now: start)
        let settlement = try #require(finished)
        #expect(settlement == EnrichmentSchedule.Settlement(disposition: .materialized, releasesStoreClaim: true))
        #expect(schedule.retryLedger[row] == nil)
    }

    // Validates: ENR-009
    /// ENR-009: cancellation releases the claim without consuming an attempt or pacing.
    @Test func cancelledMaterializationReleasesItsClaimWithoutRetry() throws {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let row = id("a.jpg")
        schedule.demand(work(row), ownsStoreClaim: true, outstandingLimit: 16)
        _ = submitAll(&schedule, at: start)
        let finished = schedule.finish(work(row), outcome: .cancelled, now: start)
        let settlement = try #require(finished)
        #expect(settlement == EnrichmentSchedule.Settlement(disposition: .cancelled, releasesStoreClaim: true))
        #expect(schedule.outstandingCount == 0)
        #expect(schedule.retryLedger.isEmpty)
        #expect(schedule.nextWake(after: start) == nil)
    }

    /// Device staging backs off per attempt and gives up as unobtainable; waiting for disk
    /// space retries without limit. A device seed holds no Store claim to release.
    @Test func deviceStagingGivesUpAfterItsAttemptsButWaitsOutDiskSpace() throws {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let row = id("IMG_1.ARW", root: LibraryRootPath(rawValue: "/DeviceStaging/Camera"))
        schedule.demand(work(row, isDeviceStaging: true), ownsStoreClaim: false, outstandingLimit: 16)
        var now = start
        for attempt in 1 ..< EnrichmentRetrySchedule.production.deviceAttemptLimit {
            let pending = try #require(schedule.materializations[row]?.work)
            let submitted = submitAll(&schedule, at: now)
            #expect(submitted == [row])
            let finished = schedule.finish(pending, outcome: .requestFailed, now: now)
            let settlement = try #require(finished)
            #expect(settlement.disposition == .retrying(EnrichmentCoordinator.DownloadWork(
                id: row, url: row.fileURL, sourceSize: 100, captureLocalTime: nil, isVideo: false,
                isDeviceStaging: true, attemptCount: attempt,
                retryNotBefore: now.advanced(by: .seconds(5) * attempt)
            )))
            now = now.advanced(by: .seconds(5) * attempt)
        }
        let finalWork = try #require(schedule.materializations[row]?.work)
        _ = submitAll(&schedule, at: now)
        let givenUp = schedule.finish(finalWork, outcome: .requestFailed, now: now)
        #expect(givenUp == EnrichmentSchedule.Settlement(disposition: .unobtainable, releasesStoreClaim: false))

        schedule.demand(work(row, isDeviceStaging: true, attemptCount: 40), ownsStoreClaim: false, outstandingLimit: 16)
        _ = submitAll(&schedule, at: now)
        let spaceFinished = schedule.finish(
            work(row, isDeviceStaging: true, attemptCount: 40), outcome: .insufficientLocalSpace, now: now
        )
        let spaceWait = try #require(spaceFinished)
        guard case let .retrying(retry) = spaceWait.disposition else {
            Issue.record("Waiting for disk space must retry, got \(spaceWait.disposition)")
            return
        }
        #expect(retry.retryNotBefore == now.advanced(by: .seconds(60)))
    }

    // Validates: ENR-011
    /// ENR-011: visible rows go first, then device staging, then background work; within
    /// each, stills before videos and newest capture first. Background transfers stay
    /// within their per-root bound.
    @Test func submissionsOrderVisibleThenDeviceThenBackgroundWithinBounds() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let device = LibraryRootPath(rawValue: "/DeviceStaging/Camera")
        let video = id("clip.mov", root: device)
        let older = id("older.jpg", root: device)
        let newer = id("newer.jpg", root: device)
        let background = (0 ..< 3).map { id("bg-\($0).jpg") }
        let visible = id("visible.jpg")
        schedule.demand(work(video, isVideo: true, isDeviceStaging: true), ownsStoreClaim: false, outstandingLimit: 16)
        schedule.demand(
            work(older, isDeviceStaging: true, captureLocalTime: CaptureLocalTime(seconds: 100)),
            ownsStoreClaim: false,
            outstandingLimit: 16
        )
        schedule.demand(
            work(newer, isDeviceStaging: true, captureLocalTime: CaptureLocalTime(seconds: 200)),
            ownsStoreClaim: false,
            outstandingLimit: 16
        )
        for row in background {
            schedule.demand(work(row), ownsStoreClaim: true, outstandingLimit: 16)
        }
        schedule.demand(work(visible), ownsStoreClaim: true, outstandingLimit: 16)

        // The viewport may list a row twice; it is still one transfer.
        let submitted = schedule.takeSubmissions(
            globalLimit: 16, backgroundPerRoot: 2, viewport: [visible, visible], now: start
        ).map(\.id)

        // The visible row takes none of /library's two hand-off places: the materializer
        // decides when it runs.
        #expect(submitted == [visible, newer, older, video, background[0], background[1]])
        #expect(schedule.inFlightCount == 6)
        #expect(schedule.waitingCount == 1)
    }

    // Validates: ENR-018
    /// ENR-018 (2026-11-28, installed 1.0.12): four background videos held four of a root's
    /// five hand-off places, two of them only waiting in the materializer for its large-video
    /// cap, and the photos on screen were handed off one at a time behind them. Every visible
    /// row is handed off at once, whatever the background holds; the materializer, which owns
    /// transfer capacity, decides when each runs.
    @Test func visibleRowsAreHandedOffWhateverTheBackgroundHolds() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let videos = (0 ..< 4).map { id("backlog-\($0).mov") }
        for video in videos {
            schedule.demand(work(video, sourceSize: 300_000_000, isVideo: true), ownsStoreClaim: true, outstandingLimit: 16)
        }
        let handedOff = schedule.takeSubmissions(globalLimit: 16, backgroundPerRoot: 5, viewport: [], now: start)
        #expect(handedOff.count == 4)

        let visible = (0 ..< 6).map { id("visible-\($0).heic") }
        for row in visible {
            schedule.demand(work(row), ownsStoreClaim: true, outstandingLimit: 16)
        }
        let submitted = schedule.takeSubmissions(globalLimit: 16, backgroundPerRoot: 5, viewport: visible, now: start)

        #expect(submitted.map(\.id) == visible)
    }

    // Validates: ENR-011
    /// A readiness deferral set when a row reads `.unknown` is spent when the row is probed
    /// again. A pass's end drops only the deferrals behind it: one that has not come due is
    /// live and is what the next wake is for, and one the pass never reached is dropped, since
    /// left behind it would be a deadline in the past and the wake delay zero forever.
    @Test func aPassEndDropsOnlyTheReadinessDeferralsBehindIt() {
        var parked = EnrichmentSchedule(retrySchedule: .production)
        let parkedRow = id("parked.arw")
        parked.deferReadinessProbe(parkedRow, now: start)
        let early = parked.readinessProbeIsDue(parkedRow, now: start.advanced(by: .milliseconds(999)))
        #expect(!early)

        parked.endPass(at: start.advanced(by: .milliseconds(500)))

        #expect(parked.nextWake(after: start.advanced(by: .milliseconds(500))) == start.advanced(by: .seconds(1)))
        let due = parked.readinessProbeIsDue(parkedRow, now: start.advanced(by: .seconds(1)))
        #expect(due)
        #expect(parked.readinessRechecks.isEmpty)

        var stale = EnrichmentSchedule(retrySchedule: .production)
        stale.deferReadinessProbe(id("stale.arw"), now: start)
        #expect(stale.nextWake(after: start) == start.advanced(by: .seconds(1)))

        let passStart = start.advanced(by: .seconds(30))
        stale.endPass(at: passStart)

        #expect(stale.readinessRechecks.isEmpty)
        #expect(stale.nextWake(after: passStart) == nil)
    }

    // Validates: ENR-011
    /// B2 at the trigger that produced the spin: demand saturated at the outstanding limit
    /// with every transfer in flight. Nothing waiting on those can wake the loop — their
    /// completions do — so a past deferral leaves no wake at all, never one in the past.
    @Test func saturatedDemandWithAPastDeferralNeverWakesInThePast() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let camera = LibraryRootPath(rawValue: "/DeviceStaging/BigCamera")
        for index in 0 ..< 16 {
            schedule.demand(work(id("saturate_\(index).arw", root: camera), isDeviceStaging: true), ownsStoreClaim: false, outstandingLimit: 16)
        }
        let saturated = submitAll(&schedule, at: start)
        #expect(saturated.count == 16)
        schedule.deferReadinessProbe(id("never_reached.arw", root: camera), now: start.advanced(by: .seconds(-5)))

        schedule.endPass(at: start)

        #expect(schedule.nextWake(after: start) == nil)
    }

    /// A failed catalog write schedules one retry wake; a second failure before it fires
    /// keeps the first, and the pass it wakes spends it.
    @Test func aFailedCatalogWriteSchedulesOneRetryWake() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        schedule.catalogWriteFailed(now: start)
        schedule.catalogWriteFailed(now: start.advanced(by: .seconds(2)))
        #expect(schedule.nextWake(after: start) == start.advanced(by: .seconds(5)))

        schedule.endPass(at: start.advanced(by: .seconds(5)))

        #expect(schedule.writeRetryAt == nil)
        #expect(schedule.nextWake(after: start.advanced(by: .seconds(5))) == nil)
    }

    /// B1: identical scheduler passes collapse into a count reported with the next
    /// transition, so a spinning scheduler cannot flood the unified log.
    @Test func identicalSchedulerPassesCollapseIntoASuppressedCount() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        let idle = SchedulerRouteFacts(
            claimed: 0, readyQueued: 0, enriching: 0, materializationPending: 0,
            materializationInFlight: 0, pendingApply: 0, dispatched: 0, limit: 32, deferred: 0
        )
        let busy = SchedulerRouteFacts(
            claimed: 4, readyQueued: 0, enriching: 4, materializationPending: 0,
            materializationInFlight: 0, pendingApply: 0, dispatched: 4, limit: 32, deferred: 0
        )

        let lines = [idle, idle, idle, busy, idle].map { schedule.routeLine(for: $0) }

        // The first pass is a transition and is reported; the repeats are only counted,
        // and the next transition carries them.
        #expect(lines == [0, nil, nil, 2, 0])
    }
}

extension EnrichmentScheduleTests {
    // Validates: ENR-031
    /// ADR 0047: while the face model cannot be loaded, no claim hands out a video's faces,
    /// and the hold is a wait the scheduler wakes for, spent once it passes. A held claim
    /// covers everything else it covers: a library's other products, an account's metadata.
    @Test func aMissingFaceModelHoldsEveryVideosFacesUntilItsBackoffPasses() {
        var schedule = EnrichmentSchedule(retrySchedule: .production)
        #expect(schedule.videoFaces(at: start) == .admitted)

        schedule.holdVideoFaces(now: start)
        let backoff = EnrichmentRetrySchedule.production.faceModelBackoff
        #expect(schedule.videoFaces(at: start) == .held)
        #expect(schedule.nextWake(after: start) == start.advanced(by: backoff))

        let after = start.advanced(by: backoff)
        #expect(schedule.videoFaces(at: after) == .admitted)
        schedule.endPass(at: after)
        #expect(schedule.videoFacesHeldUntil == nil)

        #expect(EnrichmentClaim.library.admitting(.held) == .products)
        #expect(EnrichmentClaim.account.admitting(.held) == .metadata)
        for claim in EnrichmentClaim.allCases {
            #expect(claim.admitting(.admitted) == claim)
        }
        #expect(EnrichmentClaim.metadata.admitting(.held) == .metadata)
        #expect(EnrichmentClaim.products.admitting(.held) == .products)
    }
}
