import AppKit
@testable import OtosKit
import SwiftUI
import Testing

/// `RenderedPrimary` is the render-intent seam that puts the renderer under test,
/// not only the mapper: covering `ImportBarPresentation` alone cannot catch a
/// `primaryAction` case in `ImportPlanFooter` that forgets `.disabled` and renders a
/// live button. These tests assert what the renderer actually derives —
/// title, enabled state, destructive tint — as
/// a pure value, not a rendered SwiftUI view.
struct ImportPlanFooterRenderedPrimaryTests {
    private static func drawn(
        primaryAction: ImportBarDrawnState.PrimaryAction,
        primaryEnabled: Bool
    ) -> ImportBarDrawnState {
        ImportBarDrawnState(
            kind: .ready,
            primaryLine: "test",
            primaryBadge: .none,
            secondaryLine: .none,
            middleZone: .hidden,
            primaryAction: primaryAction,
            primaryEnabled: primaryEnabled,
            eraseConfirmationProvenClean: false
        )
    }

    private static let allActions: [ImportBarDrawnState.PrimaryAction] = [
        .importNewItems,
        .ejectCard,
        .eraseItems(count: 3),
        .cancel,
        .tryAgain,
        .copyAgain,
    ]

    // Validates: APP-029
    /// APP-029: every action honors `drawn.primaryEnabled`, so the cancelling state
    /// (`primaryEnabled: false`) can never render a live button — one owner forces
    /// every case through the same derivation.
    @Test func everyActionHonorsPrimaryEnabledRegardlessOfCase() {
        for action in Self.allActions {
            let enabled = ImportPlanFooter.renderedPrimary(for: Self.drawn(primaryAction: action, primaryEnabled: true))
            #expect(enabled.isEnabled, "\(action) should be enabled when primaryEnabled is true")
            let disabled = ImportPlanFooter.renderedPrimary(for: Self.drawn(
                primaryAction: action,
                primaryEnabled: false
            ))
            #expect(!disabled.isEnabled, "\(action) should be disabled when primaryEnabled is false")
        }
    }

    // Validates: APP-029
    /// Only Erase is tinted destructive.
    @Test func onlyEraseIsDestructive() {
        for action in Self.allActions {
            let rendered = ImportPlanFooter.renderedPrimary(for: Self.drawn(
                primaryAction: action,
                primaryEnabled: true
            ))
            #expect(rendered.isDestructive == (action == .eraseItems(count: 3)), "\(action) destructive")
        }
    }
}

extension AppKitWindowTests {
    @MainActor
    struct ImportBarKeyTests {
        private static let summary = MediaOperationPlanTotals(
            copyCount: 2, skipCount: 0, blockedCount: 0, companionCopyCount: 0, copyBytes: 10
        )

        /// The acts of a bar drawing `state` that Return and Escape fire in its window.
        private static func acts(pressingKeysOver state: MediaOperationSourceState) -> [String] {
            var acts: [String] = []
            let footer = ImportPlanFooter(
                presentation: MediaOperationSourcePresentation(
                    sourcePath: LibraryRootPath(rawValue: "/Volumes/CAMERA"),
                    sourceKind: .removableVolume,
                    destinationPath: LibraryRootPath(rawValue: "/tmp/library"),
                    destinationDisplayName: "Pictures",
                    state: state,
                    importRequested: false,
                    attachToReadyMs: nil,
                    runBatchID: nil,
                    copiedJustNow: nil,
                    isFullyClean: nil,
                    stopReason: nil,
                    plannedCount: nil,
                    destinationAvailableBytes: nil,
                    sessionPreferences: .default,
                    incompleteItems: [],
                    eraseOutcome: nil
                ),
                fixedLibraries: [],
                sourceDisplayName: "CAMERA",
                isCancelling: false,
                importPreferences: .default,
                setDestination: { _ in },
                queueImport: { acts.append("import") },
                cancelImport: { acts.append("cancel") },
                ejectCard: { acts.append("eject") },
                retryPlanning: { acts.append("retry") },
                revealAttentionItems: nil,
                sessionPreferences: nil,
                setSessionPreferences: nil
            )
            let host = NSHostingView(rootView: footer)
            let window = orderedInTestWindow(width: 900, height: 100, contentView: host)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            for (characters, keyCode) in [("\r", UInt16(36)), ("\u{1b}", UInt16(53))] {
                guard let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
                ) else {
                    Issue.record("no key event")
                    continue
                }
                _ = window.performKeyEquivalent(with: event)
            }
            return acts
        }

        // Validates: APP-029
        /// The bar stays under the photos while the user works in them, so a Return meant for
        /// the grid, a crop or a field never starts, retries or erases, and an Escape never
        /// cancels: its act is pressed on purpose, by a click or with the button focused.
        @Test func returnAndEscapeNeverActOnTheImportBar() {
            #expect(Self.acts(pressingKeysOver: .ready(summary: Self.summary, generation: 1, skippedPackageCount: 0)).isEmpty)
            #expect(Self.acts(pressingKeysOver: .planningFailed(reason: .destinationUnavailable)).isEmpty)
            #expect(Self.acts(pressingKeysOver: .executing(progress: MediaOperationProgress(
                completedCount: 1, totalCount: 2, completedBytes: 5, totalBytes: 10, elapsedMs: 0
            ))).isEmpty)
        }
    }
}
