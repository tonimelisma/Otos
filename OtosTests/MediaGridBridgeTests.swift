import Foundation
@testable import OtosKit
import Testing

@MainActor
struct MediaGridBridgeTests {
    // MARK: - Structural apply arbitration (migrated to MediaGridMutationGate)

    // Validates: ARC-023
    @Test func mutationGateKeepsOnlyNewestPendingGrid() {
        let gate = MediaGridMutationGate()
        let first = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        let intermediate = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg"])
        let newest = makeGrid(scope: .allMedia, paths: ["c.jpg"])

        #expect(gate.receive(first) == [.apply(first, change: .unchanged)])
        #expect(gate.receive(intermediate) == [.pending(replacedExisting: false)])
        #expect(gate.receive(newest) == [.pending(replacedExisting: true)])
        #expect(
            gate.completeStructuralApply(applied: first)
                == [.apply(newest, change: .unchanged)]
        )
    }

    // Validates: ARC-023
    @Test func identicalIDsRefreshVisibleWithoutStructuralApply() {
        let gate = MediaGridMutationGate()
        let first = makeGrid(scope: .allMedia, paths: ["a.jpg"])

        #expect(gate.receive(first) == [.apply(first, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: first) == [])
        #expect(
            gate.receive(first)
                == [.refreshVisible(first, change: .unchanged)]
        )
    }

    // Validates: ARC-023
    /// The same order over the same days builds the same structure, so a republished grid
    /// (the enrichment trickle re-sending an order) is a detail refresh with no apply; a
    /// photo moving to another day without moving in the order is a structural change.
    @Test func onlyAChangedOrderOrDayStartsAStructuralApply() {
        let gate = MediaGridMutationGate()
        let ids = ["a.jpg", "b.jpg"].map(makeAssetID)
        let dayOne = Date(timeIntervalSince1970: 86400)
        let dayTwo = Date(timeIntervalSince1970: 86400 * 2)
        let first = CatalogMediaGridState(scope: .allMedia, orderedAssetIDs: ids, dayBuckets: [dayTwo, dayOne])
        #expect(gate.receive(first) == [.apply(first, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: first) == [])

        var republished = first
        republished.detailRefreshGeneration = 7
        #expect(gate.receive(republished) == [.refreshVisible(republished, change: .unchanged)])
        #expect(gate.inFlight == .none)

        let movedDay = CatalogMediaGridState(scope: .allMedia, orderedAssetIDs: ids, dayBuckets: [dayOne, dayOne])
        #expect(gate.receive(movedDay) == [.apply(movedDay, change: .unchanged)])
        #expect(gate.inFlight == .structuralApply)
    }

    // Validates: APP-006
    @Test func descriptorChangeResetsScrollAndSelectionAndSameDescriptorStructurePreservesThem() {
        let gate = MediaGridMutationGate()
        let allMedia = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        #expect(gate.receive(allMedia) == [.apply(allMedia, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: allMedia) == [])

        let sameDescriptor = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg"])
        #expect(gate.receive(sameDescriptor) == [.apply(sameDescriptor, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: sameDescriptor) == [])

        let differentScope = makeGrid(scope: .library(LibraryRootPath(rawValue: "/Pictures")), paths: ["a.jpg"])
        #expect(gate.receive(differentScope) == [.apply(differentScope, change: .scope)])
    }

    // MARK: - Scroll hold

    // Validates: ARC-023
    @Test func scrollHoldParksSameDescriptorAndDrainsNewestOnRelease() {
        let gate = MediaGridMutationGate()
        let first = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        #expect(gate.receive(first) == [.apply(first, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: first) == [])

        gate.beginScrollHold()
        let intermediate = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg"])
        let newest = makeGrid(scope: .allMedia, paths: ["c.jpg"])
        #expect(gate.receive(intermediate) == [.pending(replacedExisting: false)])
        #expect(gate.receive(newest) == [.pending(replacedExisting: true)])
        #expect(gate.scrollHold)
        #expect(gate.endScrollHold() == [.apply(newest, change: .unchanged)])
        #expect(!gate.scrollHold)
        #expect(gate.lastDrainedHeldDuringScroll)
    }

    @Test func scrollHoldBypassesDescriptorChangedAndClearsParkedPending() {
        let gate = MediaGridMutationGate()
        let allMedia = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        #expect(gate.receive(allMedia) == [.apply(allMedia, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: allMedia) == [])

        gate.beginScrollHold()
        let parked = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg"])
        #expect(gate.receive(parked) == [.pending(replacedExisting: false)])

        // The same order republished for a new scope is refreshVisible (not apply); still
        // bypasses hold.
        let library = republished(allMedia, scope: .library(LibraryRootPath(rawValue: "/Pictures")))
        #expect(
            gate.receive(library)
                == [.refreshVisible(library, change: .scope)]
        )
        #expect(gate.endScrollHold() == [])
        #expect(!gate.lastDrainedHeldDuringScroll)

        // Different IDs + new scope still bypasses as an immediate apply.
        gate.beginScrollHold()
        let parkedAgain = makeGrid(
            scope: .library(LibraryRootPath(rawValue: "/Pictures")),
            paths: ["a.jpg", "extra.jpg"]
        )
        #expect(gate.receive(parkedAgain) == [.pending(replacedExisting: false)])
        let otherLibrary = makeGrid(
            scope: .library(LibraryRootPath(rawValue: "/Other")),
            paths: ["z.jpg"]
        )
        #expect(gate.receive(otherLibrary) == [.apply(otherLibrary, change: .scope)])
        #expect(gate.endScrollHold() == [])
    }

    @Test func scrollHoldDuringInFlightKeepsNewestWinsUntilBothClear() {
        let gate = MediaGridMutationGate()
        let first = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        #expect(gate.receive(first) == [.apply(first, change: .unchanged)])

        gate.beginScrollHold()
        let intermediate = makeGrid(scope: .allMedia, paths: ["b.jpg"])
        let newest = makeGrid(scope: .allMedia, paths: ["c.jpg"])
        #expect(gate.receive(intermediate) == [.pending(replacedExisting: false)])
        #expect(gate.receive(newest) == [.pending(replacedExisting: true)])

        #expect(gate.completeStructuralApply(applied: first) == [])
        #expect(gate.scrollHold)
        #expect(gate.endScrollHold() == [.apply(newest, change: .unchanged)])
        #expect(gate.lastDrainedHeldDuringScroll)
    }

    @Test func descriptorChangeParkedDuringApplyBypassesScrollHoldOnCompletion() {
        let gate = MediaGridMutationGate()
        let initial = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        #expect(gate.receive(initial) == [.apply(initial, change: .unchanged)])

        gate.beginScrollHold()
        let library = makeGrid(
            scope: .library(LibraryRootPath(rawValue: "/Pictures")),
            paths: ["b.jpg"]
        )
        #expect(gate.receive(library) == [.pending(replacedExisting: false)])
        #expect(
            gate.completeStructuralApply(applied: initial)
                == [.apply(library, change: .scope)]
        )
        #expect(gate.scrollHold)
    }

    @Test func descriptorChangeParkedDuringZoomBypassesScrollHoldOnCompletion() {
        let gate = MediaGridMutationGate(columnCount: 6)
        let initial = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        _ = gate.receive(initial)
        _ = gate.completeStructuralApply(applied: initial)

        gate.beginScrollHold()
        #expect(gate.receiveColumnCount(5) == [.zoomSwap(columnCount: 5)])
        let library = makeGrid(
            scope: .library(LibraryRootPath(rawValue: "/Pictures")),
            paths: ["b.jpg"]
        )
        #expect(gate.receive(library) == [.pending(replacedExisting: false)])
        #expect(
            gate.completeZoomSwap(installed: 5)
                == [.apply(library, change: .scope)]
        )
        #expect(gate.scrollHold)
    }

    @Test func zoomSwapIgnoresScrollHold() {
        let gate = MediaGridMutationGate(columnCount: 6)
        let base = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        #expect(gate.receive(base) == [.apply(base, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: base) == [])

        gate.beginScrollHold()
        #expect(gate.receiveColumnCount(4) == [.zoomSwap(columnCount: 4)])
        #expect(gate.completeZoomSwap(installed: 4) == [])
        #expect(gate.installedColumnCount == 4)
        #expect(gate.endScrollHold() == [])
    }

    // MARK: - Zoom / apply cross-arbitration (F1 and F2 regressions)

    /// F1: a zoom that is superseded back to the currently installed count while an apply
    /// is in flight must produce no swap — the grid must not silently change columns.
    @Test func zoomSupersededToInstalledCountDuringApplyProducesNoSwap() {
        let gate = MediaGridMutationGate(columnCount: 6)
        let grid = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        _ = gate.receive(grid) // apply in flight

        #expect(gate.receiveColumnCount(5) == []) // parked while in flight
        #expect(gate.receiveColumnCount(6) == []) // superseded back to the installed count

        #expect(gate.completeStructuralApply(applied: grid) == [])
        #expect(gate.installedColumnCount == 6)
        #expect(gate.requestedColumnCount == 6)
    }

    // Validates: APP-006
    @Test func zoomRequestedDuringApplyConvergesExactlyOnce() {
        let gate = MediaGridMutationGate(columnCount: 6)
        let grid = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        _ = gate.receive(grid) // apply in flight

        #expect(gate.receiveColumnCount(4) == [])
        #expect(gate.completeStructuralApply(applied: grid) == [.zoomSwap(columnCount: 4)])
        #expect(gate.completeZoomSwap(installed: 4) == [])
        #expect(gate.installedColumnCount == 4)
    }

    /// F2: a grid state arriving while a zoom swap animates must park as pending — it must
    /// never start a diffable apply concurrently with the swap — and drain as `.apply`
    /// only when the swap completes.
    @Test func gridArrivingDuringZoomSwapParksThenAppliesOnCompletion() {
        let gate = MediaGridMutationGate(columnCount: 6)
        let base = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        _ = gate.receive(base)
        _ = gate.completeStructuralApply(applied: base)

        #expect(gate.receiveColumnCount(4) == [.zoomSwap(columnCount: 4)]) // swap starts

        let gridPrime = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg"])
        #expect(gate.receive(gridPrime) == [.pending(replacedExisting: false)])

        #expect(
            gate.completeZoomSwap(installed: 4)
                == [.apply(gridPrime, change: .unchanged)]
        )
    }

    /// A completion drain can legitimately emit a non-exclusive `.refreshVisible` (a
    /// same-identity, new-descriptor grid parked mid-swap) followed by a trailing
    /// `.zoomSwap` for a column count that changed again mid-swap.
    @Test func completionDrainsRefreshVisibleThenTrailingZoomSwap() {
        let gate = MediaGridMutationGate(columnCount: 6)
        let base = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        _ = gate.receive(base)
        _ = gate.completeStructuralApply(applied: base)

        #expect(gate.receiveColumnCount(4) == [.zoomSwap(columnCount: 4)]) // installed still 6

        let sameIDsNewScope = republished(base, scope: .library(LibraryRootPath(rawValue: "/Pictures")))
        #expect(gate.receive(sameIDsNewScope) == [.pending(replacedExisting: false)])
        #expect(gate.receiveColumnCount(5) == []) // requested changes again mid-swap

        #expect(
            gate.completeZoomSwap(installed: 4) == [
                .refreshVisible(sameIDsNewScope, change: .scope),
                .zoomSwap(columnCount: 5),
            ]
        )
    }

    /// Chained: an apply that starts from a parked grid runs before the parked zoom; only
    /// after that apply completes does the zoom finally drain.
    @Test func chainedApplyDrainsBeforeParkedZoom() {
        let gate = MediaGridMutationGate(columnCount: 6)
        let base = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        _ = gate.receive(base)
        _ = gate.completeStructuralApply(applied: base)

        let second = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg"])
        #expect(gate.receive(second) == [.apply(second, change: .unchanged)])

        #expect(gate.receiveColumnCount(4) == []) // parked
        let third = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg", "c.jpg"])
        #expect(gate.receive(third) == [.pending(replacedExisting: false)])

        // The parked grid applies first (content correctness); the zoom stays deferred.
        #expect(
            gate.completeStructuralApply(applied: second)
                == [.apply(third, change: .unchanged)]
        )
        // Only once that apply completes does the parked zoom drain.
        #expect(gate.completeStructuralApply(applied: third) == [.zoomSwap(columnCount: 4)])
        #expect(gate.completeZoomSwap(installed: 4) == [])
    }

    // MARK: - Structural apply policy truth table (ARC-023)

    // Validates: ARC-023
    /// A small insert animates without the reload fallback, and a same-descriptor reorder animates
    /// as reorder-only at any scale, even at the reload threshold, where it is not a large apply.
    @Test func structuralApplyPolicyAnimatesSmallInsertsAndSameDescriptorReorders() {
        do {
            let previous = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg", "c.jpg"]).orderedAssetIDs
            let smallInsert = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg", "c.jpg", "d.jpg"]).orderedAssetIDs
            let policy = MediaGridStructuralApplyPolicy.summarize(
                previous: MediaGridStructure(orderedIDs: previous),
                next: MediaGridStructure(orderedIDs: smallInsert),
                descriptorChanged: false
            )
            #expect(policy.animatingDifferences)
            #expect(!policy.usesReloadDataFallback)
            #expect(!policy.reorderOnly)
        }

        do {
            let previous = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg", "c.jpg"]).orderedAssetIDs
            let reordered = [previous[2], previous[1], previous[0]]
            let small = MediaGridStructuralApplyPolicy.summarize(
                previous: MediaGridStructure(orderedIDs: previous),
                next: MediaGridStructure(orderedIDs: reordered),
                descriptorChanged: false
            )
            #expect(small.reorderOnly)
            #expect(small.animatingDifferences)
            #expect(!small.usesReloadDataFallback)

            let largePaths = (0 ..< MediaGridStructuralApplyPolicy.reloadDataFallbackChangedItemThreshold)
                .map { "asset-\($0).jpg" }
            let largePrevious = makeGrid(scope: .allMedia, paths: largePaths).orderedAssetIDs
            let largeReordered = Array(largePrevious.reversed())
            let large = MediaGridStructuralApplyPolicy.summarize(
                previous: MediaGridStructure(orderedIDs: largePrevious),
                next: MediaGridStructure(orderedIDs: largeReordered),
                descriptorChanged: false
            )
            #expect(large.reorderOnly)
            #expect(!large.largeApply)
            #expect(large.animatingDifferences)
            #expect(!large.usesReloadDataFallback)
        }
    }

    // Validates: ARC-023
    /// The reload fallback replaces the animated diff for a reorder under a changed descriptor, for
    /// a large membership change, and for a large grid shrinking to a small one: leaving a large grid
    /// is as large an apply as the reverse, since the animated diff would remove every item on screen.
    @Test func structuralApplyPolicyFallsBackForDescriptorChangesAndLargeApplies() {
        do {
            let previous = makeGrid(scope: .allMedia, paths: ["a.jpg", "b.jpg", "c.jpg"]).orderedAssetIDs
            let reordered = [previous[2], previous[1], previous[0]]
            let policy = MediaGridStructuralApplyPolicy.summarize(
                previous: MediaGridStructure(orderedIDs: previous),
                next: MediaGridStructure(orderedIDs: reordered),
                descriptorChanged: true
            )
            #expect(policy.reorderOnly)
            #expect(!policy.animatingDifferences)
            #expect(policy.usesReloadDataFallback)
        }

        do {
            let largeApply = makeGrid(
                scope: .allMedia,
                paths: (0 ..< MediaGridStructuralApplyPolicy.reloadDataFallbackChangedItemThreshold).map { "asset-\($0).jpg" }
            ).orderedAssetIDs
            let policy = MediaGridStructuralApplyPolicy.summarize(
                previous: .empty,
                next: MediaGridStructure(orderedIDs: largeApply),
                descriptorChanged: false
            )
            #expect(policy.largeApply)
            #expect(!policy.animatingDifferences)
            #expect(policy.usesReloadDataFallback)
        }

        do {
            let largePrevious = makeGrid(
                scope: .allMedia,
                paths: (0 ..< MediaGridStructuralApplyPolicy.reloadDataFallbackChangedItemThreshold).map { "asset-\($0).jpg" }
            ).orderedAssetIDs
            let small = makeGrid(scope: .allMedia, paths: ["other-a.jpg", "other-b.jpg"]).orderedAssetIDs
            let policy = MediaGridStructuralApplyPolicy.summarize(
                previous: MediaGridStructure(orderedIDs: largePrevious),
                next: MediaGridStructure(orderedIDs: small),
                descriptorChanged: true
            )
            #expect(policy.removedCount == largePrevious.count)
            #expect(policy.largeApply)
            #expect(!policy.animatingDifferences)
            #expect(policy.usesReloadDataFallback)
        }
    }

    // Validates: APP-042
    @Test func gateApplyCarriesQueryChangeFact() {
        let gate = MediaGridMutationGate()
        let allMedia = makeGrid(scope: .allMedia, paths: ["a.jpg"])
        #expect(gate.receive(allMedia) == [.apply(allMedia, change: .unchanged)])
        #expect(gate.completeStructuralApply(applied: allMedia) == [])

        let sameDescriptorReorder = makeGrid(scope: .allMedia, paths: ["b.jpg", "a.jpg"])
        #expect(
            gate.receive(sameDescriptorReorder)
                == [.apply(sameDescriptorReorder, change: .unchanged)]
        )
        #expect(gate.completeStructuralApply(applied: sameDescriptorReorder) == [])

        let sortFlip = CatalogMediaGridState(
            descriptor: CatalogQueryDescriptor(
                scope: .allMedia,
                sort: MediaSortOrder(field: .bestDate, direction: .ascending)
            ),
            orderedAssetIDs: ["a.jpg", "b.jpg"].map { makeAssetID(path: $0) }
        )
        #expect(gate.receive(sortFlip) == [.apply(sortFlip, change: .filterOrSort)])
    }
}

/// `grid`'s content republished for another scope, as Projection hands an equal order on.
@MainActor
private func republished(_ grid: CatalogMediaGridState, scope: SidebarSelection) -> CatalogMediaGridState {
    var next = grid
    next.descriptor = CatalogQueryDescriptor(scope: scope)
    return next
}

@MainActor
private func makeGrid(scope: SidebarSelection, paths: [String]) -> CatalogMediaGridState {
    let assets = paths.map { makeAssetID(path: $0) }
    return CatalogMediaGridState(
        scope: scope,
        orderedAssetIDs: assets
    )
}

@MainActor
private func makeAssetID(path: String) -> MediaAssetID {
    MediaAssetID(
        libraryRootPath: LibraryRootPath(rawValue: "/Pictures"),
        relativePath: MediaRelativePath(rawValue: path)
    )
}
