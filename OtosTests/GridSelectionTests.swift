import AppKit
import Foundation
@testable import OtosKit
import Testing

/// Pure-model tests for `GridSelection` — selection/anchor/base transitions plus the
/// `orderedSelection` / `selectionDelta` helpers — and `MediaGridClipboard`. Items
/// `A B C D E F G H` are in display order throughout.
@MainActor
struct GridSelectionTests {
    /// A selection of `selection` with `anchor` and `base`, its range ending at `end`, else
    /// at the anchor.
    private func sel(
        _ selection: Set<MediaAssetID>, _ anchor: MediaAssetID?, _ base: Set<MediaAssetID>, end: MediaAssetID? = nil
    ) -> GridSelection {
        GridSelection(selection: selection, anchor: anchor, base: base, movedEnd: end)
    }

    // MARK: - Clicks

    // Validates: APP-010, APP-011
    /// Each click moves selection, anchor and base its way. A plain click selects only the
    /// clicked item. A ⌘-click toggles the item and makes it the pivot, so toggling the only
    /// item out empties the selection and keeps the anchor, and ⌘-clicking inside a range
    /// removes only that item. A ⇧-click selects the range from the anchor either way, a
    /// contracting one keeps the clicked tile, the base outside the range stays as islands,
    /// and with no anchor in the order it falls back to a plain click. A ⌘⇧-click extends the
    /// range keeping the islands. A range ends at the clicked tile, whichever way it went.
    @Test func eachClickMovesTheSelectionAnchorAndBase() {
        let goneAnchor = id("/Pictures", "gone.jpg")
        let clicks: [(name: String, after: GridSelection, expected: GridSelection)] = [
            ("plain click", GridSelection.empty.plainClick(itemC), sel([itemC], itemC, [itemC])),
            ("⌘-click adds", sel([itemB], itemB, [itemB]).commandClick(itemE), sel([itemB, itemE], itemE, [itemB, itemE])),
            ("⌘-click toggles out", sel([itemB], itemB, [itemB]).commandClick(itemB), sel([], itemB, [])),
            (
                "⌘-click inside a range",
                sel([itemC, itemD, itemE, itemF], itemC, [itemC]).commandClick(itemD),
                sel([itemC, itemE, itemF], itemD, [itemC, itemE, itemF])
            ),
            (
                "⇧-click forward",
                sel([itemC], itemC, [itemC]).shiftClick(itemF, orderedIDs: ordered),
                sel([itemC, itemD, itemE, itemF], itemC, [itemC], end: itemF)
            ),
            (
                "⇧-click backward",
                sel([itemF], itemF, [itemF]).shiftClick(itemC, orderedIDs: ordered),
                sel([itemC, itemD, itemE, itemF], itemF, [itemF], end: itemC)
            ),
            (
                "⇧-click contracting",
                sel([itemC, itemD, itemE, itemF], itemC, [itemC]).shiftClick(itemD, orderedIDs: ordered),
                sel([itemC, itemD], itemC, [itemC], end: itemD)
            ),
            (
                "⇧-click keeps islands",
                sel([itemB, itemE], itemE, [itemB, itemE]).shiftClick(itemG, orderedIDs: ordered),
                sel([itemB, itemE, itemF, itemG], itemE, [itemB, itemE], end: itemG)
            ),
            ("⇧-click with no anchor", GridSelection.empty.shiftClick(itemD, orderedIDs: ordered), sel([itemD], itemD, [itemD])),
            (
                "⇧-click with an anchor gone from the order",
                sel([itemC], goneAnchor, [itemC]).shiftClick(itemD, orderedIDs: ordered),
                sel([itemD], itemD, [itemD])
            ),
            (
                "⌘⇧-click",
                sel([itemB, itemE], itemE, [itemB, itemE]).commandShiftClick(itemH, orderedIDs: ordered),
                sel([itemB, itemE, itemF, itemG, itemH], itemE, [itemB, itemE], end: itemH)
            ),
        ]
        for click in clicks {
            #expect(click.after == click.expected, "\(click.name)")
        }
    }

    // MARK: - Changes from outside the clicks

    // Validates: APP-011
    /// The selection follows changes made outside the clicks. A prune keeps the surviving
    /// selection and base while the anchor survives, and clears anchor and base when it does
    /// not; a range whose end is gone ends at its anchor again. A live selection that differs
    /// (after ⌘A) becomes the base, so a later ⇧-click unions against it
    /// rather than a stale base; a live selection of one item (an arrow key) moves the anchor
    /// too, since the anchor is the item loupe entry focuses.
    @Test func pruningAndLiveSelectionsCarryTheAnchorAndBase() {
        let live = Set(ordered)
        let changes: [(name: String, after: GridSelection, expected: GridSelection)] = [
            (
                "prune keeping the anchor",
                sel([itemC, itemD], itemC, [itemC, itemD]).pruned(to: [itemA, itemB, itemC, itemE, itemF, itemG, itemH]),
                sel([itemC], itemC, [itemC])
            ),
            (
                "prune removing the anchor",
                sel([itemC, itemD], itemC, [itemC, itemD]).pruned(to: [itemA, itemB, itemD, itemE, itemF, itemG, itemH]),
                sel([itemD], nil, [])
            ),
            (
                "prune keeping the range's end",
                sel([itemC, itemD], itemC, [itemC], end: itemD).pruned(to: [itemA, itemC, itemD]),
                sel([itemC, itemD], itemC, [itemC], end: itemD)
            ),
            (
                "prune removing the range's end",
                sel([itemC, itemD], itemC, [itemC], end: itemD).pruned(to: [itemA, itemB, itemC, itemE]),
                sel([itemC], itemC, [itemC])
            ),
            ("live selection of all", sel([itemC], itemC, [itemC]).reconcilingSelection(live), sel(live, itemC, live)),
            ("live selection of one", sel([itemC], itemC, [itemC]).reconcilingSelection([itemD]), sel([itemD], itemD, [itemD])),
        ]
        for change in changes {
            #expect(change.after == change.expected, "\(change.name)")
        }
    }

    // MARK: - orderedSelection

    @Test func orderedSelectionFollowsDisplayOrderAndFiltersUnselected() {
        let idA = id("/Pictures", "a.jpg")
        let idB = id("/Pictures", "b.jpg")
        let idC = id("/Pictures", "c.jpg")
        let ordered = GridSelection.orderedSelection([idA, idC], in: [idC, idB, idA])
        #expect(ordered == [idC, idA])
    }

    // MARK: - selectionDelta

    @Test func selectionDeltaExcludesSurvivorsFromBothSides() {
        let idA = id("/Pictures", "a.jpg")
        let idB = id("/Pictures", "b.jpg")
        let idC = id("/Pictures", "c.jpg")
        let delta = GridSelection.selectionDelta(current: [idA, idB], target: [idB, idC])
        #expect(delta.toDeselect == [idA])
        #expect(delta.toSelect == [idC])
    }

    // MARK: - clipboard

    // Validates: APP-012
    /// One item per file, in order, each carrying only `public.file-url`: no string a
    /// receiver could paste instead of the file (ADR 0012).
    @Test func writePutsOneFileURLItemPerFileInOrder() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let urls = [id("/Pictures", "a.jpg"), id("/Pictures", "Nested/b.mov")].map(\.fileURL)

        let claim = MediaGridClipboard.claim(pasteboard)
        let count = MediaGridClipboard.write(files: urls, to: pasteboard, claimed: claim)

        #expect(count == 2)
        let read = (pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
        #expect(read.map(\.path) == ["/Pictures/a.jpg", "/Pictures/Nested/b.mov"])
        let types = pasteboard.pasteboardItems?.map(\.types) ?? []
        #expect(types.count == 2)
        #expect(types.allSatisfy { $0.contains(.fileURL) && !$0.contains(.string) })
        #expect(pasteboard.string(forType: .string) == nil)
    }

    // Validates: APP-012
    /// A Copy writes only while the pasteboard is still its claim's: whatever wrote it
    /// since — another app, or a newer Copy — is left alone.
    @Test func aWriteAfterSomeoneElseWroteThePasteboardLeavesItAlone() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let claim = MediaGridClipboard.claim(pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("copied later", forType: .string)

        let count = MediaGridClipboard.write(files: [id("/Pictures", "a.jpg").fileURL], to: pasteboard, claimed: claim)

        #expect(count == 0)
        #expect(pasteboard.string(forType: .string) == "copied later")
    }
}

// MARK: - Fixtures

@MainActor
private let ordered: [MediaAssetID] = ["itemA", "itemB", "itemC", "itemD",
                                       "itemE", "itemF", "itemG", "itemH"]
    .map { id("/Pictures", "\($0).jpg") }
@MainActor
private let itemA = ordered[0]
@MainActor
private let itemB = ordered[1]
@MainActor
private let itemC = ordered[2]
@MainActor
private let itemD = ordered[3]
@MainActor
private let itemE = ordered[4]
@MainActor
private let itemF = ordered[5]
@MainActor
private let itemG = ordered[6]
@MainActor
private let itemH = ordered[7]

@MainActor
private func id(_ root: String, _ relative: String) -> MediaAssetID {
    MediaAssetID(
        libraryRootPath: LibraryRootPath(rawValue: root),
        relativePath: MediaRelativePath(rawValue: relative)
    )
}
