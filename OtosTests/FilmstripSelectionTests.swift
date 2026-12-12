import AppKit
import Foundation
@testable import OtosKit
import Testing

/// Choosing several photos in the loupe's filmstrip with the keyboard, and what each command
/// then acts on (ADR 0085): the real strip controller, its keys sent to the collection view,
/// over the real window model.
@Suite(.testScope)
@MainActor
struct FilmstripSelectionTests {
    // Validates: APP-113
    /// ⇧→ adds the next photo and shows it, ⇧← past it gives it back, and a plain arrow is
    /// one photo again. The strip draws each step as it is made.
    @Test func shiftArrowsGrowAndShrinkTheSelectionFromTheShownPhoto() {
        let strip = LoupeStrip(count: 6, openAt: 2)

        strip.press(.right, [.shift])
        strip.press(.right, [.shift])
        #expect(strip.chosen == [2, 3, 4])
        #expect(strip.drawn == [2, 3, 4])
        #expect(strip.shown == 4)

        strip.press(.left, [.shift])
        #expect(strip.chosen == [2, 3])
        #expect(strip.shown == 3)

        // Back past the photo it started from, the range grows the other way.
        strip.press(.left, [.shift])
        strip.press(.left, [.shift])
        #expect(strip.chosen == [1, 2])

        strip.press(.right)
        #expect(strip.chosen == [2])
        #expect(strip.drawn == [2])
        #expect(strip.shown == 2)
    }

    // Validates: APP-113
    /// A ⇧-click leaves the photo shown where it was; the next ⇧-arrow goes on from the
    /// clicked end, not from the photo shown. At the last photo a step changes nothing.
    @Test func aShiftArrowGoesOnFromWhereAShiftClickEnded() {
        let strip = LoupeStrip(count: 6, openAt: 1)
        _ = strip.model.applyGridClick(hit: strip.ids[4], modifiers: [.shift], orderedIDs: strip.ids)
        #expect(strip.shown == 1)

        strip.press(.right, [.shift])
        #expect(strip.chosen == [1, 2, 3, 4, 5])
        #expect(strip.shown == 5)

        strip.press(.right, [.shift])
        #expect(strip.chosen == [1, 2, 3, 4, 5])
        #expect(strip.shown == 5)
    }

    // Validates: APP-113
    /// Deselect All leaves the photo shown; a ⇧-arrow then starts a range at it.
    @Test func aShiftArrowWithNothingChosenStartsAtTheShownPhoto() {
        let strip = LoupeStrip(count: 4, openAt: 1)
        strip.model.deselectAll()

        strip.press(.right, [.shift])

        #expect(strip.chosen == [1, 2])
    }

    // Validates: APP-012, APP-113
    /// Copy writes every photo chosen in the filmstrip, in display order, not the shown one
    /// alone; with none chosen, the one shown.
    @Test func copyInTheLoupeWritesEveryPhotoChosen() async throws {
        let ids = try makeLocalMediaIDs(["a.jpg", "b.jpg", "c.jpg", "d.jpg"])
        let strip = LoupeStrip(ids: ids, openAt: 2)
        strip.model.startHandOff(store: strip.model.catalogStore)
        defer { strip.model.handOffTask?.cancel() }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("filmstrip-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        _ = strip.model.applyGridClick(hit: ids[0], modifiers: [.command], orderedIDs: ids)
        _ = strip.model.applyGridClick(hit: ids[3], modifiers: [.command], orderedIDs: ids)

        strip.model.copyCurrentTargets(to: pasteboard)
        try await waitUntil { strip.model.hasSettledHandOffs }
        #expect(pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] == [0, 2, 3].map { ids[$0].fileURL })

        strip.model.deselectAll()
        strip.model.copyCurrentTargets(to: pasteboard)
        try await waitUntil { strip.model.hasSettledHandOffs }
        #expect(pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] == [ids[2].fileURL])
    }

    // Validates: APP-027, APP-113
    /// Judging and Move to Trash act on the photo shown, however many are chosen, and follow it
    /// when a step back over the range moves it.
    @Test func judgingActsOnTheShownPhotoAlone() {
        let strip = LoupeStrip(count: 5, openAt: 0)
        strip.press(.right, [.shift])
        #expect(strip.model.targetIDs(.current) == [strip.ids[1]])
        #expect(strip.model.trashCommand().ids == [strip.ids[1]])
        #expect(strip.model.targetIDs(.handOff) == Array(strip.ids[0 ... 1]))

        strip.press(.left, [.shift])
        #expect(strip.model.targetIDs(.current) == [strip.ids[0]])
        #expect(strip.model.currentTargetChoiceIDs == [strip.ids[0]])
        #expect(strip.model.currentTargetFileURLs == [strip.ids[0].fileURL])
    }

    // Validates: APP-113
    /// The shown photo's tile is marked once the selection is not that photo alone, and says
    /// so to VoiceOver; alone, its ring says it.
    @Test func theShownTileIsMarkedAmongOthers() {
        let strip = LoupeStrip(count: 4, openAt: 0)
        #expect(strip.marked == [])

        strip.press(.right, [.shift])
        #expect(strip.marked == [1])

        // A ⌘-click elsewhere leaves the photo shown, whose tile is still marked.
        _ = strip.controller.collectionView.onMouseSelection?(IndexPath(item: 3, section: 0), [.command])
        #expect(strip.chosen == [0, 1, 3])
        #expect(strip.marked == [1])

        strip.press(.right)
        #expect(strip.marked == [])
    }
}

// MARK: - Harness

/// The loupe's strip over a window model, wired as `ContentView` and `LoupeView` wire it.
@MainActor
private final class LoupeStrip {
    enum Key: UInt16 {
        case left = 123
        case right = 124
    }

    let model: CatalogWindowViewModel
    let controller: MediaGridViewController
    let ids: [MediaAssetID]

    convenience init(count: Int, openAt index: Int) {
        let root = LibraryRootPath(rawValue: "/Pictures")
        self.init(
            ids: (0 ..< count).map {
                MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: "strip-\($0).jpg"))
            },
            openAt: index
        )
    }

    init(ids: [MediaAssetID], openAt index: Int) {
        self.ids = ids
        model = CatalogWindowViewModel(
            catalogStore: makeTestStore(location: .inMemory),
            startsStallMonitor: false,
            startsEnrichment: false,
            startsSourceMonitoring: false,
            preferencesDomain: .suite(UUID().uuidString),
            volumeCapacity: ampleVolumeCapacity,
            trashFiles: .refusing
        )
        let grid = CatalogMediaGridState(scope: .allMedia, orderedAssetIDs: ids)
        model.applyState(CatalogWindowState(
            title: "Filmstrip",
            libraries: [],
            removableSources: [],
            mediaGrid: grid,
            filterOptions: .empty,
            resolvedSidebarSelection: .allMedia,
            mediaEmptyState: nil,
            deviceConnectionBanner: nil
        ))
        model.openLoupe(id: ids[index])
        controller = MediaGridViewController(presentation: .strip(tileEdge: MediaGridPresentation.defaultStripTileEdge))
        _ = controller.view
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 120)
        controller.selectionHandlers = .from(model)
        controller.onArrowKey = model.stepInFilmstrip
        controller.show(MediaGridStructure(orderedIDs: ids))
        _ = controller.mutationGate.receive(grid)
        _ = controller.mutationGate.completeStructuralApply(applied: grid)
        controller.view.layoutSubtreeIfNeeded()
        controller.collectionView.layoutSubtreeIfNeeded()
        update()
    }

    /// What SwiftUI's update hands the strip after the model changed.
    private func update() {
        controller.shownItemID = model.focusedAssetID
        controller.renderSelectionFromModel(reason: "test")
    }

    func press(_ key: Key, _ modifiers: NSEvent.ModifierFlags = []) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: key.rawValue
        ) else {
            Issue.record("Failed to synthesize key \(key)")
            return
        }
        controller.collectionView.keyDown(with: event)
        controller.shownItemID = model.focusedAssetID
    }

    private func indexes(_ chosen: Set<MediaAssetID>) -> [Int] {
        ids.indices.filter { chosen.contains(ids[$0]) }
    }

    var chosen: [Int] {
        indexes(model.gridSelection.selection)
    }

    /// The tiles the collection view holds selected, which draw the ring.
    var drawn: [Int] {
        indexes(controller.selectedIdentities())
    }

    var shown: Int? {
        model.focusedAssetID.flatMap(ids.firstIndex(of:))
    }

    var marked: [Int] {
        controller.collectionView.visibleItems()
            .filter { ($0.view as? MediaAssetTileView)?.isShown == true }
            .compactMap { controller.collectionView.indexPath(for: $0)?.item }
            .sorted()
    }
}
