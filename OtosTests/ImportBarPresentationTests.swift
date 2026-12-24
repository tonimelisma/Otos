import Foundation
@testable import OtosKit
import Testing

/// The mapper is the oracle for `docs/design/import-bar.md`'s state inventory
/// table: one test per row (plus its variants), asserting the exact drawn
/// state and strings — not the view's layout (`CLAUDE.md` forbids
/// source-as-text assertions; this asserts the pure function's output).
struct ImportBarPresentationTests {
    private static let source = LibraryRootPath(rawValue: "/Volumes/CAMERA")
    private static let destination = LibraryRootPath(rawValue: "/Users/example/Pictures/Summer Photos")

    private static func presentation(
        destinationPath: LibraryRootPath? = destination,
        destinationDisplayName: String? = "Summer Photos",
        state: MediaOperationSourceState,
        importRequested: Bool = false,
        batchID: ImportBatchID? = nil,
        copiedJustNow: Int? = nil,
        isFullyClean: Bool? = nil,
        incompleteItems: [ImportIncompleteItem] = [],
        eraseOutcome: EraseOutcome? = nil,
        sourceKind: LibraryRootKind = .removableVolume,
        sessionPreferences: ImportPreferences = .default,
        stopReason: ImportStopReason? = nil,
        plannedCount: Int? = nil,
        destinationAvailableBytes: Int64? = nil
    ) -> MediaOperationSourcePresentation {
        MediaOperationSourcePresentation(
            sourcePath: source,
            sourceKind: sourceKind,
            destinationPath: destinationPath,
            destinationDisplayName: destinationDisplayName,
            state: state,
            importRequested: importRequested,
            attachToReadyMs: nil,
            runBatchID: batchID,
            copiedJustNow: copiedJustNow,
            isFullyClean: isFullyClean,
            stopReason: stopReason,
            plannedCount: plannedCount,
            destinationAvailableBytes: destinationAvailableBytes,
            sessionPreferences: sessionPreferences,
            incompleteItems: incompleteItems,
            eraseOutcome: eraseOutcome
        )
    }

    private static func totals(
        copyCount: Int = 0,
        skipCount: Int = 0,
        blockedCount: Int = 0,
        companionCopyCount: Int = 0,
        copyBytes: Int64 = 0,
        unknownSizeCopyCount: Int = 0,
        skipElsewhereCount: Int = 0
    ) -> MediaOperationPlanTotals {
        MediaOperationPlanTotals(
            copyCount: copyCount,
            skipCount: skipCount,
            blockedCount: blockedCount,
            companionCopyCount: companionCopyCount,
            copyBytes: copyBytes,
            unknownSizeCopyCount: unknownSizeCopyCount,
            skipElsewhereCount: skipElsewhereCount
        )
    }

    private static let defaultPreferences = ImportPreferences.default

    private static func map(
        _ presentation: MediaOperationSourcePresentation,
        preferences: ImportPreferences = defaultPreferences,
        isCancelling: Bool = false
    ) -> ImportBarDrawnState {
        ImportBarPresentation.map(
            presentation: presentation,
            preferences: preferences,
            sourceDisplayName: "CAMERA",
            isCancelling: isCancelling
        )
    }

    // Validates: APP-117
    /// Before the click, the bar says what Settings has the import do with this card's RAWs, and
    /// nothing when that is nothing.
    @Test(arguments: [
        (nil, KeptVersions.all, "9 already in Summer Photos"),
        (nil, .raw, "Moves the JPEG or HEIF of 298 photos to the Trash"),
        (nil, .processed, "Moves the RAW of 298 photos to the Trash"),
        (RAWHandOffFormat.heif, .all, "Converts 312 RAW photos"),
        (.heif, .raw, "Converts 312 RAW photos, then moves the camera files to the Trash"),
        (.jpeg, .processed, "Converts 312 RAW photos, then moves the RAWs and camera files to the Trash"),
    ])
    func readySaysWhatHappensToRaws(converts: RAWHandOffFormat?, keeps: KeptVersions, expected: String) {
        var totals = Self.totals(copyCount: 610, skipCount: 9, copyBytes: 10)
        totals.rawCount = 312
        totals.pairedRawCount = 298
        var preferences = ImportPreferences.default
        preferences.rawVersions = RawVersionChoice(converts: converts, keeps: keeps)
        func line(_ totals: MediaOperationPlanTotals) -> ImportBarDrawnState.SecondaryLine {
            Self.map(
                Self.presentation(state: .ready(summary: totals, generation: 1, skippedPackageCount: 0)), preferences: preferences
            ).secondaryLine
        }
        #expect(line(totals) == .plain(expected))
        totals.rawCount = 0
        totals.pairedRawCount = 0
        #expect(line(totals) == .plain("9 already in Summer Photos"))
    }

    // MARK: - A · Preparing (row 1, 7)

    @Test func preparingWithMetadataTotalIsDeterminateWithHonestCount() {
        let drawn = Self.map(Self.presentation(state: .waitingForMetadata(done: 112, total: 181)))
        #expect(drawn.kind == .preparing)
        #expect(drawn.secondaryLine == .plain("112 of 181 items"))
        #expect(drawn.middleZone == .choices(
            track: .determinate(completed: 112, total: 181),
            eraseEnabled: true,
            eraseDisabledReason: nil
        ))
    }

    // Validates: APP-029
    /// `import-bar.md` state A: "the destination and checkboxes stay visible and
    /// usable; choosing while we check costs nothing." The choices are the same
    /// zone Ready draws, with the track above them, so no control appears or
    /// moves when the plan lands (DES-053). The act is the same `Import` button
    /// Ready enables, disabled — never static text.
    @Test func preparingOffersTheChoicesAndTheDisabledImportButton() {
        for state in [MediaOperationSourceState.inventory, .planning, .waitingForMetadata(done: 1, total: 2)] {
            let drawn = Self.map(Self.presentation(state: state))
            guard case let .choices(track, eraseEnabled, reason) = drawn.middleZone else {
                Issue.record("Expected the choices zone while preparing from \(state)")
                continue
            }
            #expect(track != nil)
            #expect(eraseEnabled)
            #expect(reason == nil)
            let rendered = ImportPlanFooter.renderedPrimary(for: drawn)
            #expect(rendered.title == "Import")
            #expect(!rendered.isEnabled)
        }
        let ready = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 1, copyBytes: 10), generation: 1, skippedPackageCount: 0)
        ))
        #expect(ImportPlanFooter.renderedPrimary(for: ready).title == "Import")
        #expect(ImportPlanFooter.renderedPrimary(for: ready).isEnabled)
    }

    // Validates: APP-029
    /// `import-bar.md` row 7: a click the coordinator is holding until the plan
    /// is ready is not a state of its own. The bar keeps every string and zone
    /// it would otherwise draw — the determinate count included — and only the
    /// Import button changes, to disabled. No `Import queued` title (DES-035).
    @Test func aHeldClickDisablesImportAndChangesNothingElse() {
        let checking = Self.presentation(state: .waitingForMetadata(done: 112, total: 181))
        let held = Self.presentation(state: .waitingForMetadata(done: 112, total: 181), importRequested: true)
        let drawnChecking = Self.map(checking)
        let drawnHeld = Self.map(held)
        #expect(drawnHeld.primaryLine == drawnChecking.primaryLine)
        #expect(drawnHeld.secondaryLine == .plain("112 of 181 items"))
        #expect(drawnHeld.middleZone == drawnChecking.middleZone)
        #expect(drawnHeld.primaryAction == .importNewItems)
        #expect(!drawnHeld.primaryEnabled)
        #expect(ImportPlanFooter.renderedPrimary(for: drawnHeld).title == "Import")

        let ready = Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 42, skipCount: 139, copyBytes: 68_000_000),
                generation: 1,
                skippedPackageCount: 0
            ),
            importRequested: true
        )
        let drawnReady = Self.map(ready)
        #expect(drawnReady.primaryLine == "42 new items · 68 MB")
        #expect(drawnReady.primaryAction == .importNewItems)
        #expect(!drawnReady.primaryEnabled)
    }

    // Validates: APP-032
    @Test func eraseOnlyCompletionReportsDeletedFilesAndDoesNotRevealBatchItems() {
        let drawn = Self.map(Self.presentation(
            state: .completed(summary: Self.totals(skipCount: 4)),
            eraseOutcome: EraseOutcome(
                deletedCount: 4,
                skippedCount: 0,
                failedCount: 0
            )
        ))
        #expect(drawn.primaryLine == "Card erased · 4 items deleted")
        #expect(drawn.primaryBadge == .checkmark)
        #expect(drawn.primaryAction == .ejectCard)
    }

    // Validates: ARC-047
    @Test func preparingWordingIsCameraForDeviceMTPAndCardForRemovableVolume() {
        let camera = Self.map(Self.presentation(state: .inventory, sourceKind: .deviceMTP))
        #expect(camera.primaryLine == "Checking the camera…")
        let card = Self.map(Self.presentation(state: .inventory, sourceKind: .removableVolume))
        #expect(card.primaryLine == "Checking the card…")
    }

    // MARK: - B · No destination (row 2, 14)

    /// With no destination the bar asks for a library whatever state the card is in, and
    /// states the card's total once it is known.
    @Test func noDestinationTakesPrecedenceOverStateAndStatesTheCardTotalWhenKnown() {
        let drawn = Self.map(Self.presentation(
            destinationPath: nil,
            destinationDisplayName: nil,
            state: .ready(summary: Self.totals(copyCount: 5), generation: 1, skippedPackageCount: 0)
        ))
        #expect(drawn.kind == .noDestination)
        #expect(drawn.primaryLine == "Otos needs a library to copy into")
        #expect(drawn.middleZone == .addLibraryButton)
        #expect(drawn.primaryAction == .importNewItems)
        #expect(drawn.primaryEnabled == false)

        let counted = Self.map(Self.presentation(
            destinationPath: nil,
            destinationDisplayName: nil,
            state: .waitingForMetadata(done: 181, total: 181)
        ))
        #expect(counted.secondaryLine == .plain("181 items on CAMERA"))
    }

    // MARK: - C · Ready (row 3, 4, 5)

    @Test func readyWithNewItemsNamesCountAndBytes() {
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 42, skipCount: 139, copyBytes: 68_000_000),
                generation: 1,
                skippedPackageCount: 0
            )
        ))
        #expect(drawn.kind == .ready)
        #expect(drawn.primaryLine == "42 new items · 68 MB")
        #expect(drawn.secondaryLine == .plain("139 already in Summer Photos"))
        #expect(drawn.primaryAction == .importNewItems)
        if case let .choices(track, eraseEnabled, reason) = drawn.middleZone {
            #expect(track == nil)
            #expect(eraseEnabled)
            #expect(reason == nil)
        } else {
            Issue.record("Expected .choices middle zone")
        }
    }

    // Validates: APP-029
    /// State C says before the click that not everything will fit: the plan's
    /// bytes plus the floor exceed what the volume reported available. The act
    /// stays the whole plan — the run copies what fits and stops (ADR 0027).
    @Test func readyAdvisesWhenNotEverythingWillFit() {
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 680, copyBytes: 54_757_512_996),
                generation: 1,
                skippedPackageCount: 0
            ),
            destinationAvailableBytes: 37_673_455_616
        ))
        #expect(drawn.kind == .ready)
        #expect(drawn.primaryLine == "680 new items · 54.8 GB")
        #expect(drawn.secondaryLine == .plain("Not everything will fit yet · 37.7 GB available"))
        #expect(drawn.primaryAction == .importNewItems)
        #expect(drawn.primaryEnabled)
    }

    // Validates: APP-029
    @Test func readyStaysQuietWhenEverythingFitsOrTheVolumeDidNotAnswer() {
        let fits = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 3, copyBytes: 3000), generation: 1, skippedPackageCount: 0),
            destinationAvailableBytes: FreeSpaceFloor.bytes + 4000
        ))
        #expect(fits.secondaryLine == .none)
        // Exactly the floor after the copy is still room enough.
        let exact = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 3, copyBytes: 3000), generation: 1, skippedPackageCount: 0),
            destinationAvailableBytes: FreeSpaceFloor.bytes + 3000
        ))
        #expect(exact.secondaryLine == .none)
        let unknown = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 3, copyBytes: 3000), generation: 1, skippedPackageCount: 0),
            destinationAvailableBytes: nil
        ))
        #expect(unknown.secondaryLine == .none)
    }

    // Validates: APP-029
    /// One clause on L3 (DES-034): room outranks "already in the library"
    /// because it changes what the click will do.
    @Test func theSpaceAdvisoryOutranksTheAlreadyInLibraryClause() {
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 10, skipCount: 5, copyBytes: 10_000_000_000),
                generation: 1,
                skippedPackageCount: 0
            ),
            destinationAvailableBytes: 2_000_000_000
        ))
        #expect(drawn.secondaryLine == .plain("Not everything will fit yet · 2.0 GB available"))
        let roomy = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 10, skipCount: 5, copyBytes: 10000),
                generation: 1,
                skippedPackageCount: 0
            ),
            destinationAvailableBytes: FreeSpaceFloor.bytes + 1_000_000
        ))
        #expect(roomy.secondaryLine == .plain("5 already in Summer Photos"))
    }

    /// Items another library holds by content are named where they are: the libraries,
    /// not the destination. The Erase alert's path-proven sentence is not borrowed.
    @Test func itemsHeldByAnotherLibraryAreNamedAsInYourLibraries() {
        let some = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 2, skipCount: 7, copyBytes: 1000, skipElsewhereCount: 3),
                generation: 1,
                skippedPackageCount: 0
            )
        ))
        #expect(some.secondaryLine == .plain("7 already in your libraries"))

        let all = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(skipCount: 5, skipElsewhereCount: 5), generation: 1, skippedPackageCount: 0)
        ))
        #expect(all.secondaryLine == .plain("All 5 items are already in your libraries"))
        #expect(!all.eraseConfirmationProvenClean)
    }

    // Validates: APP-029
    @Test func readyNothingNewVariant() {
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(skipCount: 181), generation: 1, skippedPackageCount: 0)
        ))
        #expect(drawn.primaryLine == "Nothing new on this card")
        #expect(drawn.secondaryLine == .plain("All 181 items are already in Summer Photos"))
        #expect(drawn.primaryAction == .ejectCard)
        // The plan alone proves every item is a skip here (state D would have
        // taken precedence over C had anything been blocked), so the erase-only
        // confirmation may state its second sentence (`import-bar.md` state F,
        // "Erase-only run").
        #expect(drawn.eraseConfirmationProvenClean)
    }

    // Validates: APP-029
    /// A destination path with no resolved display name yet (`destinationDisplayName == nil`
    /// while `destinationPath` is still set) takes a true generic term, never `""`, which would
    /// build a broken sentence ("already in "): in Ready's nothing-new line, Working's caption
    /// and Done's line alike.
    @Test func anUnresolvedDestinationNameFallsBackToTheLibraryInEveryState() {
        let ready = Self.map(Self.presentation(
            destinationDisplayName: nil,
            state: .ready(summary: Self.totals(skipCount: 181), generation: 1, skippedPackageCount: 0)
        ))
        #expect(ready.secondaryLine == .plain("All 181 items are already in the library"))

        let progress = MediaOperationProgress(
            completedCount: 1,
            totalCount: 2,
            completedBytes: 1,
            totalBytes: 2,
            elapsedMs: 0
        )
        let working = Self.map(Self.presentation(destinationDisplayName: nil, state: .executing(progress: progress)))
        #expect(working.middleZone == .progress(
            track: .determinate(completed: 1, total: 2),
            caption: "Into the library"
        ))

        let done = Self.map(Self.presentation(
            destinationDisplayName: nil,
            state: .completed(
                summary: Self.totals(copyCount: 42, skipCount: 139),
                skippedForeignCount: 0,
                failedCount: 0
            ),
            copiedJustNow: 42
        ))
        #expect(done.secondaryLine == .plain("42 copied just now · 181 items in the library"))
    }

    @Test func readyNothingNewWithEraseCheckedArmsErase() {
        var prefs = ImportPreferences.default
        prefs.deleteSourceAfterImport = true
        let drawn = Self.map(
            Self.presentation(state: .ready(
                summary: Self.totals(skipCount: 181),
                generation: 1,
                skippedPackageCount: 0
            )),
            preferences: prefs
        )
        #expect(drawn.primaryAction == .eraseItems(count: 181))
    }

    @Test func readyEmptyCardVariantOmitsChoicesZone() {
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(), generation: 1, skippedPackageCount: 0)
        ))
        #expect(drawn.primaryLine == "This card is empty")
        #expect(drawn.secondaryLine == .none)
        #expect(drawn.middleZone == .hidden)
        #expect(drawn.primaryAction == .ejectCard)
    }

    @Test func executionUnavailableWithoutAttentionReadsAsReadyNotAsD() {
        let drawn = Self.map(Self.presentation(
            state: .executionUnavailable(summary: Self.totals(copyCount: 3, copyBytes: 1000), generation: 1)
        ))
        #expect(drawn.kind == .ready)
    }

    // MARK: - D · Ready, needs attention (row 6)

    // Validates: APP-029
    @Test func needsAttentionNamesSingleCauseAndDisablesErase() {
        let itemID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "a.jpg"))
        let item = MediaAttentionItem(id: itemID, reason: .noUsableDate)
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 39, copyBytes: 61_000_000),
                generation: 1,
                skippedPackageCount: 0,
                attentionItems: [item, item, item]
            )
        ))
        #expect(drawn.kind == .needsAttention)
        #expect(drawn.primaryLine == "39 new items · 61 MB")
        #expect(drawn.secondaryLine == .attention(
            clause: "3 items have no date",
            revealLabel: "Show them",
            itemIDs: [itemID, itemID, itemID]
        ))
        #expect(drawn.primaryAction == .importNewItems)
        if case let .choices(track, eraseEnabled, reason) = drawn.middleZone {
            #expect(track == nil)
            #expect(!eraseEnabled)
            #expect(reason == "Some items still need attention.")
        } else {
            Issue.record("Expected .choices middle zone")
        }
    }

    // Validates: APP-029
    @Test func needsAttentionNamesTheNoFreeNameCause() {
        let itemID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "a.jpg"))
        let item = MediaAttentionItem(
            id: itemID,
            reason: .noFreeDestinationName(destination: MediaRelativePath(rawValue: "a.jpg"))
        )
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 1, copyBytes: 1000),
                generation: 1,
                skippedPackageCount: 0,
                attentionItems: [item, item]
            )
        ))
        #expect(drawn.secondaryLine == .attention(
            clause: "Otos couldn’t find a free name for 2 items in Summer Photos",
            revealLabel: "Show them",
            itemIDs: [itemID, itemID]
        ))
    }

    // Validates: APP-029
    /// 2026-09-13: every item blocked, and the bar offered `Import 0 Items`,
    /// enabled. A control whose subject does not exist is omitted (DES-053).
    @Test func needsAttentionWithNothingImportableOffersNoAct() {
        let itemID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "a.jpg"))
        let item = MediaAttentionItem(id: itemID, reason: .noUsableDate)
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 0),
                generation: 1,
                skippedPackageCount: 0,
                attentionItems: [item]
            )
        ))
        #expect(drawn.kind == .needsAttention)
        #expect(drawn.primaryAction == .none)
        let some = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 5, copyBytes: 5000),
                generation: 1,
                skippedPackageCount: 0,
                attentionItems: [item]
            )
        ))
        #expect(some.primaryAction == .importNewItems)
    }

    @Test func needsAttentionWithMixedCausesNamesNoSingleCause() {
        let aID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "a.jpg"))
        let bID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "b.jpg"))
        let itemA = MediaAttentionItem(id: aID, reason: .noUsableDate)
        let itemB = MediaAttentionItem(
            id: bID,
            reason: .filesystemObservationUnavailable(destination: MediaRelativePath(rawValue: "itemB.jpg"))
        )
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 1, copyBytes: 1000),
                generation: 1,
                skippedPackageCount: 0,
                attentionItems: [itemA, itemB]
            )
        ))
        #expect(drawn.secondaryLine == .attention(
            clause: "2 items need attention",
            revealLabel: "Show them",
            itemIDs: [aID, bID]
        ))
    }

    // MARK: - E · Working (row 8)

    @Test func workingNamesCompletedOfTotalAndBytes() {
        let progress = MediaOperationProgress(
            completedCount: 12,
            totalCount: 42,
            completedBytes: 19_000_000,
            totalBytes: 68_000_000,
            elapsedMs: 0
        )
        let drawn = Self.map(Self.presentation(state: .executing(progress: progress)))
        #expect(drawn.kind == .working)
        #expect(drawn.primaryLine == "Importing 12 of 42")
        #expect(drawn.secondaryLine == .plain("19 MB of 68 MB"))
        #expect(drawn.primaryAction == .cancel)
    }

    /// The remaining time is left out until the run has gone long enough to measure a rate,
    /// then stated as a hedged estimate after the bytes.
    @Test func workingShowsRemainingTimeOnlyOnceMeaningful() {
        let tooEarly = MediaOperationProgress(
            completedCount: 1,
            totalCount: 42,
            completedBytes: 1_000_000,
            totalBytes: 68_000_000,
            elapsedMs: 500
        )
        let early = Self.map(Self.presentation(state: .executing(progress: tooEarly)))
        #expect(early.secondaryLine == .plain("1 MB of 68 MB"))

        let progress = MediaOperationProgress(
            completedCount: 12,
            totalCount: 42,
            completedBytes: 19_000_000,
            totalBytes: 68_000_000,
            elapsedMs: 4000
        )
        let drawn = Self.map(Self.presentation(state: .executing(progress: progress)))
        guard case let .plain(text) = drawn.secondaryLine else {
            Issue.record("Expected plain secondary line")
            return
        }
        #expect(text.hasPrefix("19 MB of 68 MB · about "))
        #expect(text.hasSuffix("left"))
    }

    @Test func workingCaptionNamesDestinationAndEjectPolicy() {
        var prefs = ImportPreferences.default
        prefs.autoEjectAfterImport = true
        let progress = MediaOperationProgress(
            completedCount: 1,
            totalCount: 2,
            completedBytes: 1,
            totalBytes: 2,
            elapsedMs: 0
        )
        let drawn = Self.map(Self.presentation(state: .executing(progress: progress)), preferences: prefs)
        #expect(drawn.middleZone == .progress(
            track: .determinate(completed: 1, total: 2),
            caption: "Into Summer Photos · the card ejects when it’s done"
        ))
    }

    // MARK: - E · Cancelling (row 9)

    // Validates: APP-029
    /// While a run is cancelled the bar says it is stopping, with the button disabled and the
    /// indicator still moving; a cancelling flag outside a run changes nothing.
    @Test func cancellingShowsStoppingOnlyWhileARunExecutes() {
        let progress = MediaOperationProgress(
            completedCount: 12,
            totalCount: 42,
            completedBytes: 19_000_000,
            totalBytes: 68_000_000,
            elapsedMs: 4000
        )
        let drawn = Self.map(Self.presentation(state: .executing(progress: progress)), isCancelling: true)
        #expect(drawn.kind == .working)
        #expect(drawn.primaryLine == "Stopping…")
        #expect(drawn.secondaryLine == .plain("Finishing the current item"))
        #expect(drawn.middleZone == .progress(
            track: .determinate(completed: 19_000_000, total: 68_000_000),
            caption: nil
        ))
        #expect(drawn.primaryAction == .cancel)
        #expect(drawn.primaryEnabled == false)

        let stale = Self.map(Self.presentation(state: .inventory), isCancelling: true)
        #expect(stale.kind == .preparing)
        #expect(stale.primaryLine == "Checking the card…")
    }

    // MARK: - F · Done (row 10, 11)

    @Test func doneAttachedCleanFromFreshCompletion() {
        let drawn = Self.map(Self.presentation(
            state: .completed(
                summary: Self.totals(copyCount: 42, skipCount: 139),
                skippedForeignCount: 0,
                failedCount: 0
            ),
            copiedJustNow: 42
        ))
        #expect(drawn.kind == .done)
        #expect(drawn.primaryLine == "Everything on this card is imported")
        #expect(drawn.primaryBadge == .checkmark)
        #expect(drawn.secondaryLine == .plain("42 copied just now · 181 items in Summer Photos"))
        #expect(drawn.primaryAction == .ejectCard)
        #expect(drawn.eraseConfirmationProvenClean)
    }

    // MARK: - F · Incomplete (row 11, mockup "F incomplete")

    // Validates: APP-029
    @Test func doneAttachedIncompleteVariantNamesCouldNotBeCopiedWithReveal() {
        let failedID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "a.jpg"))
        let foreignID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "b.jpg"))
        let drawn = Self.map(Self.presentation(
            state: .completed(
                summary: Self.totals(copyCount: 42, skipCount: 0),
                skippedForeignCount: 1,
                failedCount: 1,
                incompleteItems: [
                    ImportIncompleteItem(id: failedID, reason: .notWritten),
                    ImportIncompleteItem(id: foreignID, reason: .nameTaken),
                ]
            ),
            copiedJustNow: 40
        ))
        #expect(drawn.kind == .done)
        #expect(drawn.primaryLine == "40 of 42 items copied")
        #expect(drawn.primaryBadge == .attention)
        #expect(drawn.secondaryLine == .attention(
            clause: "2 items couldn’t be copied",
            revealLabel: "Show them",
            itemIDs: [failedID, foreignID]
        ))
        #expect(drawn.middleZone == .hidden)
        #expect(ImportPlanFooter.renderedPrimary(for: drawn).title == "Try Again")
        #expect(!drawn.primaryEnabled, "until the re-plan says what is left")
        #expect(drawn.eraseConfirmationProvenClean == false)
    }

    // Validates: APP-029
    /// The re-plan that follows a run offers the photos that could not be copied, and must not
    /// turn the bar into an ordinary `1 new item`: the failure stays until the user acts on it,
    /// and its act is Try Again, held like Import once clicked. With nothing left to copy there
    /// is nothing to try.
    @Test func aFailedCopyStaysOnTheBarWithTryAgainAfterTheReplan() {
        let failedID = MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "a.jpg"))
        func drawn(left: Int, clicked: Bool = false) -> ImportBarDrawnState {
            Self.map(Self.presentation(
                state: .ready(summary: Self.totals(copyCount: left, skipCount: 41), generation: 2, skippedPackageCount: 0),
                importRequested: clicked,
                copiedJustNow: 41,
                isFullyClean: false,
                incompleteItems: [ImportIncompleteItem(id: failedID, reason: .unexplained)],
                plannedCount: 42
            ))
        }
        let offered = drawn(left: 1)
        #expect(offered.kind == .done)
        #expect(offered.primaryLine == "41 of 42 items copied")
        #expect(offered.primaryBadge == .attention)
        #expect(offered.secondaryLine == .attention(
            clause: "1 item couldn’t be copied", revealLabel: "Show them", itemIDs: [failedID]
        ))
        #expect(ImportPlanFooter.renderedPrimary(for: offered).title == "Try Again")
        #expect(offered.primaryEnabled)
        #expect(!drawn(left: 1, clicked: true).primaryEnabled)
        #expect(drawn(left: 0).primaryAction == .none)
    }

    // Validates: APP-029
    /// The bar says why the items did not copy when the run knows and they share the reason;
    /// different reasons, or one nobody knows, are never guessed at.
    @Test(arguments: [
        (.notRead, "1 item couldn’t be read from the card", "2 items couldn’t be read from the card"),
        (.notWritten, "1 item couldn’t be written to Summer Photos", "2 items couldn’t be written to Summer Photos"),
        (.changed, "1 item changed on the card during the import", "2 items changed on the card during the import"),
        (.missing, "1 item is no longer on the card", "2 items are no longer on the card"),
        (.companionNotCopied, "1 item is missing its sidecar file", "2 items are missing their sidecar files"),
        (.nameTaken, "1 item’s name is already taken in Summer Photos", "2 items’ names are already taken in Summer Photos"),
        (.unexplained, "1 item couldn’t be copied", "2 items couldn’t be copied"),
    ] as [(ImportIncompleteItem.Reason, String, String)])
    func anIncompleteImportSaysWhy(reason: ImportIncompleteItem.Reason, one: String, two: String) {
        func clause(_ reasons: [ImportIncompleteItem.Reason]) -> String? {
            let items = reasons.enumerated().map { index, reason in
                ImportIncompleteItem(
                    id: MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "\(index).jpg")),
                    reason: reason
                )
            }
            let drawn = Self.map(Self.presentation(
                state: .completed(summary: Self.totals(copyCount: 42), failedCount: items.count, incompleteItems: items),
                copiedJustNow: 42 - items.count
            ))
            guard case let .attention(clause, _, itemIDs) = drawn.secondaryLine else { return nil }
            #expect(itemIDs == items.map(\.id))
            return clause
        }
        #expect(clause([reason]) == one)
        #expect(clause([reason, reason]) == two)
    }

    @Test func doneNotFullyCleanWithNoIncompleteItemsFallsBackWithoutReveal() {
        // Blocked items alone can leave a completion not-fully-clean with
        // nothing that actually failed to copy — no per-item identity exists
        // for that population here, so no reveal is offered.
        let drawn = Self.map(Self.presentation(
            state: .completed(
                summary: Self.totals(copyCount: 10, skipCount: 0, blockedCount: 2),
                skippedForeignCount: 0,
                failedCount: 0
            ),
            copiedJustNow: 10
        ))
        #expect(drawn.primaryBadge == .none)
        if case .attention = drawn.secondaryLine {
            Issue.record("Expected no reveal without incomplete-item identities")
        }
        #expect(drawn.eraseConfirmationProvenClean == false)
    }

    @Test func doneKeepsShowingAfterRebuildViaCopiedJustNow() {
        // J2 step 8: re-plan lands, every item is now a skip, but the bar keeps
        // reporting what this attachment just copied instead of reverting to
        // C's "nothing new" wording.
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(skipCount: 181), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 42,
            isFullyClean: true
        ))
        #expect(drawn.kind == .done)
        #expect(drawn.primaryLine == "Everything on this card is imported")
        #expect(drawn.secondaryLine == .plain("42 copied just now · 181 items in Summer Photos"))
    }

    // Validates: APP-029, APP-032
    /// An import that erased the card says so, before and after the re-plan of the now empty
    /// card, and offers Eject: never `Erase 0 Items`, nor a library count read off that card.
    @Test func anImportThatErasedTheCardOffersEjectAndNeverErase() {
        var erase = ImportPreferences.default
        erase.deleteSourceAfterImport = true
        let outcome = EraseOutcome(deletedCount: 346, skippedCount: 0, failedCount: 0)
        let states: [MediaOperationSourceState] = [
            .completed(summary: Self.totals(copyCount: 346), skippedForeignCount: 0, failedCount: 0),
            .ready(summary: Self.totals(), generation: 2, skippedPackageCount: 0),
        ]
        for state in states {
            let presentation = Self.presentation(
                state: state, copiedJustNow: 346, isFullyClean: true, eraseOutcome: outcome
            )
            let drawn = Self.map(presentation, preferences: erase)
            #expect(drawn.kind == .done)
            #expect(drawn.primaryLine == "346 imported · Card erased")
            #expect(drawn.primaryBadge == .checkmark)
            #expect(drawn.secondaryLine == .plain("They’re in Summer Photos"))
            #expect(drawn.middleZone == .hidden)
            #expect(drawn.primaryAction == .ejectCard)
            #expect(drawn.primaryEnabled)

            // While the card is being ejected the act is under way, and says so.
            let ejecting = ImportBarPresentation.map(
                presentation: presentation, preferences: erase, sourceDisplayName: "CAMERA", isEjecting: true
            )
            #expect(ejecting.primaryLine == drawn.primaryLine)
            #expect(ejecting.secondaryLine == .plain("Ejecting the card…"))
            #expect(ejecting.primaryAction == .ejectCard)
            #expect(!ejecting.primaryEnabled)
        }
    }

    // Validates: APP-029, APP-032
    @Test func anImportWhoseEraseLeftFilesSaysHowMany() {
        var erase = ImportPreferences.default
        erase.deleteSourceAfterImport = true
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(skipCount: 3), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 42,
            isFullyClean: true,
            eraseOutcome: EraseOutcome(deletedCount: 39, skippedCount: 1, failedCount: 2)
        ), preferences: erase)
        #expect(drawn.primaryLine == "42 imported · Erase incomplete")
        #expect(drawn.primaryBadge == .attention)
        #expect(drawn.secondaryLine == .plain("3 items could not be deleted"))
        #expect(drawn.primaryAction == .eraseItems(count: 3))
        #expect(!drawn.eraseConfirmationProvenClean)
    }

    // Validates: APP-029, APP-032
    /// The re-plan after an erase-only run finds an empty card and keeps the run's outcome.
    @Test func anEraseOnlyRunStaysErasedAfterItsRePlan() {
        var erase = ImportPreferences.default
        erase.deleteSourceAfterImport = true
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 0,
            isFullyClean: true,
            eraseOutcome: EraseOutcome(deletedCount: 181, skippedCount: 0, failedCount: 0)
        ), preferences: erase)
        #expect(drawn.primaryLine == "Card erased · 181 items deleted")
        #expect(drawn.primaryAction == .ejectCard)
    }

    // Validates: APP-029
    /// A stop after the last item landed and was erased leaves nothing to erase.
    @Test func aStoppedRunWithNothingLeftOnTheCardOffersEject() {
        var erase = ImportPreferences.default
        erase.deleteSourceAfterImport = true
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 42,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ), preferences: erase)
        #expect(drawn.primaryAction == .ejectCard)
    }

    @Test func doneYieldsToReadyWhenCardGainsNewItems() {
        // J4: a card that gains files while attached returns to C, even though
        // `copiedJustNow` is still set from the earlier import.
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 1, skipCount: 181, copyBytes: 4_000_000),
                generation: 3,
                skippedPackageCount: 0
            ),
            copiedJustNow: 42,
            isFullyClean: true
        ))
        #expect(drawn.kind == .ready)
        #expect(drawn.primaryLine == "1 new item · 4 MB")
    }

    // MARK: - F · Stopped (APP-029, J8)

    // Validates: APP-029
    @Test func stoppedAfterCancelOffersTheRemainderWhileTheCardIsAttached() {
        // J8 step 3–4: the run's own facts at L1, the cause at L3, and the
        // re-plan's remainder as the act — on either row.
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 30, skipCount: 12), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 12,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ))
        #expect(drawn.kind == .done)
        #expect(drawn.primaryLine == "Stopped — 12 of 42 items copied")
        #expect(drawn.secondaryLine == .plain("They’re in Summer Photos"))
        #expect(drawn.middleZone == .choices(track: nil, eraseEnabled: true, eraseDisabledReason: nil))
        #expect(drawn.primaryAction == .importNewItems)
        #expect(drawn.primaryEnabled)
    }

    // Validates: APP-029
    @Test func stoppedBeforeTheRePlanLandsHoldsTheActAsPending() {
        // The coordinator drops the pre-run plan on a stop, so until the
        // rebuild lands there is no honest remainder to put in the title.
        let drawn = Self.map(Self.presentation(
            state: .waitingForMetadata(done: 42, total: 42),
            copiedJustNow: 12,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ))
        #expect(drawn.primaryLine == "Stopped — 12 of 42 items copied")
        #expect(drawn.primaryAction == .importNewItems)
        #expect(!drawn.primaryEnabled)
        let held = Self.map(Self.presentation(
            state: .waitingForMetadata(done: 42, total: 42),
            importRequested: true,
            copiedJustNow: 12,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ))
        #expect(held.primaryLine == "Stopped — 12 of 42 items copied")
        #expect(held.primaryAction == .importNewItems)
        #expect(!held.primaryEnabled)
    }

    // Validates: APP-029
    @Test func stoppedWithNothingCopiedStatesTheCountAndNoDestinationClause() {
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 42), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 0,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ))
        #expect(drawn.primaryLine == "Stopped — 0 of 42 items copied")
        #expect(drawn.secondaryLine == .none)
        #expect(drawn.primaryAction == .importNewItems)
    }

    // Validates: APP-029
    @Test func stoppedWithNothingLeftOffersEjectOrErase() {
        // Cancel landed after the last copy: the remainder is empty, so the act
        // is the card's, exactly as F-attached offers it.
        let base = Self.presentation(
            state: .ready(summary: Self.totals(skipCount: 42), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 42,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        )
        #expect(Self.map(base).primaryAction == .ejectCard)
        var erase = ImportPreferences.default
        erase.deleteSourceAfterImport = true
        #expect(Self.map(base, preferences: erase).primaryAction == .eraseItems(count: 42))
    }

    // Validates: APP-029
    @Test func stoppedKeepsEraseDisabledWhileAttentionRemains() {
        let item = MediaAttentionItem(
            id: MediaAssetID(libraryRootPath: Self.source, relativePath: MediaRelativePath(rawValue: "IMG_0001.JPG")),
            reason: .noUsableDate
        )
        let drawn = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 30),
                generation: 2,
                skippedPackageCount: 0,
                attentionItems: [item]
            ),
            copiedJustNow: 12,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ))
        #expect(drawn.primaryLine == "Stopped — 12 of 42 items copied")
        #expect(drawn.middleZone == .choices(
            track: nil,
            eraseEnabled: false,
            eraseDisabledReason: "Some items still need attention."
        ))
        #expect(drawn.primaryAction == .importNewItems)
    }

    // Validates: APP-029
    @Test func aNewRunOutranksTheStopItFollows() {
        // `lastCompletion` still carries the stop while the retry executes;
        // Working (and a retry's Failed) are the newer fact.
        let working = Self.map(Self.presentation(
            state: .executing(progress: MediaOperationProgress(
                completedCount: 1,
                totalCount: 30,
                completedBytes: 1,
                totalBytes: 30,
                elapsedMs: 10
            )),
            copiedJustNow: 12,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ))
        #expect(working.kind == .working)
        let failed = Self.map(Self.presentation(
            state: .failed(reason: .destinationUnavailable, publishedCount: 0),
            copiedJustNow: 12,
            isFullyClean: false,
            stopReason: .user,
            plannedCount: 42
        ))
        #expect(failed.kind == .failed)
    }

    // MARK: - G · Failed (row 12, 15)

    @Test func failedSourceRemovedNamesCauseAndPartialCount() {
        let drawn = Self.map(Self.presentation(state: .failed(reason: .sourceRemoved, publishedCount: 12)))
        #expect(drawn.kind == .failed)
        #expect(drawn.primaryLine == "Couldn’t finish the import")
        #expect(drawn.secondaryLine == .plain("The card was removed · 12 items were copied before it stopped"))
        #expect(drawn.primaryAction == .tryAgain)
    }

    // Validates: APP-029
    /// A failure before any run — the destination folder stayed unreadable, a
    /// root vanished, the builder threw — draws G with the stage named: nothing
    /// started, so the headline must not say "finish". Same zones, same act.
    @Test func planningFailureSaysPrepareNotFinish() {
        let drawn = Self.map(Self.presentation(state: .planningFailed(reason: .destinationUnavailable)))
        #expect(drawn.kind == .failed)
        #expect(drawn.primaryLine == "Couldn’t prepare the import")
        #expect(drawn.secondaryLine == .plain("Summer Photos isn’t available"))
        #expect(drawn.primaryAction == .tryAgain)
        #expect(drawn.middleZone == .choices(track: nil, eraseEnabled: true, eraseDisabledReason: nil))

        let unexpected = Self.map(
            Self.presentation(state: .planningFailed(reason: .unexpected(detail: "snapshotUnavailable")))
        )
        #expect(unexpected.primaryLine == "Couldn’t prepare the import")
        #expect(unexpected.secondaryLine == .none)
    }

    // Validates: APP-029
    /// A weight is stated only when every size is known; a partial sum would read as the
    /// whole, and the capacity at a floor stop is stated only when the volume reported it.
    @Test func aFigureThatIsNotKnownIsNotStated() {
        let ready = Self.map(Self.presentation(
            state: .ready(
                summary: Self.totals(copyCount: 42, copyBytes: 68_000_000, unknownSizeCopyCount: 1),
                generation: 1,
                skippedPackageCount: 0
            )
        ))
        #expect(ready.primaryLine == "42 new items")
        let stopped = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 268), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 412,
            isFullyClean: false,
            stopReason: .diskFloor(bytesFree: nil),
            plannedCount: 680
        ))
        #expect(stopped.secondaryLine == .plain("Not enough room on the disk"))
    }

    // Validates: APP-029
    /// ADR 0027: running out of room is a Stopped outcome, not a failure. The
    /// clause states the capacity read at the stop, in the spec's byte units.
    @Test func stoppedAtTheDiskFloorNamesTheRoomLeftAndOffersTheRemainder() {
        let drawn = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 268, skipCount: 412), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 412,
            isFullyClean: false,
            stopReason: .diskFloor(bytesFree: 5_400_000_000),
            plannedCount: 680
        ))
        #expect(drawn.kind == .done)
        #expect(drawn.primaryLine == "Stopped — 412 of 680 items copied")
        #expect(drawn.secondaryLine == .plain("Not enough room on the disk · 5.4 GB left"))
        #expect(drawn.primaryAction == .importNewItems)
        let nothing = Self.map(Self.presentation(
            state: .ready(summary: Self.totals(copyCount: 680), generation: 2, skippedPackageCount: 0),
            copiedJustNow: 0,
            isFullyClean: false,
            stopReason: .diskFloor(bytesFree: 4_200_000_000),
            plannedCount: 680
        ))
        #expect(nothing.primaryLine == "Stopped — 0 of 680 items copied")
        #expect(nothing.secondaryLine == .plain("Not enough room on the disk · 4.2 GB left"))
    }

    @Test func failedUnexpectedNamesNoCauseAndNeverLeaksDetail() {
        let drawn = Self.map(Self.presentation(state: .failed(
            reason: .unexpected(detail: "namespaceLeaseUnavailable"),
            publishedCount: 0
        )))
        #expect(drawn.secondaryLine == .none)
        if case let .plain(text) = drawn.secondaryLine {
            #expect(!text.contains("namespaceLeaseUnavailable"))
        }
    }

    // Validates: APP-029
    /// The systemic `.sourceNotReady` classification must still land on a true,
    /// wording-appropriate state G rather than "Done" — camera vs. card wording
    /// follows `sourceKind`, matching the other `[deviation]`-free A-state wording.
    @Test func failedSourceNotReadyReachesFailedWithCameraOrCardWording() {
        let camera = Self.map(Self.presentation(
            state: .failed(reason: .sourceNotReady, publishedCount: 0),
            sourceKind: .deviceMTP
        ))
        #expect(camera.kind == .failed)
        #expect(camera.secondaryLine == .plain("The camera is still reading its card"))
        #expect(camera.primaryAction == .tryAgain)

        let card = Self.map(Self.presentation(
            state: .failed(reason: .sourceNotReady, publishedCount: 0),
            sourceKind: .removableVolume
        ))
        #expect(card.secondaryLine == .plain("The card is still being read"))
    }

    // MARK: - Byte formatting (Number formatting table)

    // Validates: APP-029
    /// `0` renders as `0 KB` — a `max(1, …)` clamp would fabricate `1 KB`, a
    /// non-zero value for a genuinely-zero fact — and every threshold the formatter switches units at is
    /// pinned so a future edit can't reintroduce a silent off-by-one.
    @Test func byteFormattingAtEveryUnitBoundaryIsHonest() {
        #expect(ImportBarByteFormat.string(bytes: 0) == "0 KB")
        #expect(ImportBarByteFormat.string(bytes: 1) == "0 KB")
        #expect(ImportBarByteFormat.string(bytes: 999) == "1 KB")
        #expect(ImportBarByteFormat.string(bytes: 1000) == "1 KB")
        #expect(ImportBarByteFormat.string(bytes: 99_999_999) == "100 MB")
        #expect(ImportBarByteFormat.string(bytes: 100_000_000) == "0.1 GB")
        #expect(ImportBarByteFormat.string(bytes: 99_999_999_999) == "100.0 GB")
        #expect(ImportBarByteFormat.string(bytes: 100_000_000_000) == "100 GB")
    }

    // Validates: APP-034
    /// DES-032 permits exactly one estimate and requires it be hedged. Its precision degrades
    /// with magnitude so it never states more than a bytes-over-elapsed rate can support:
    /// seconds under a minute, whole minutes under an hour, and above an hour the hours with
    /// their minutes, since "1 hour" alone would round away most of the wait on a long card.
    @Test func theRemainingEstimateIsStatedInUnitsAPersonReads() {
        #expect(ImportBarPresentation.remainingClause(seconds: 45) == "45 seconds")
        #expect(ImportBarPresentation.remainingClause(seconds: 1) == "1 second")
        #expect(ImportBarPresentation.remainingClause(seconds: 221) == "4 minutes")
        #expect(ImportBarPresentation.remainingClause(seconds: 309) == "5 minutes")
        let clause = ImportBarPresentation.remainingClause(seconds: 4800)
        #expect(clause.contains("1 hour"))
        #expect(clause.contains("20 minutes"))
    }
}
