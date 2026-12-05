import Foundation
@testable import OtosKit
import Testing

/// `RenderedPrimary` is the render-intent seam that puts the renderer under test,
/// not only the mapper: covering `ImportBarPresentation` alone cannot catch a
/// `primaryAction` case in `ImportPlanFooter` that forgets `.disabled` and renders a
/// live button. These tests assert what the renderer actually derives —
/// title, enabled state, default-shortcut eligibility, destructive tint — as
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
    /// Only Erase is tinted destructive, and every action but Cancel is the default one.
    @Test func onlyEraseIsDestructiveAndOnlyCancelIsNotDefault() {
        for action in Self.allActions {
            let rendered = ImportPlanFooter.renderedPrimary(for: Self.drawn(
                primaryAction: action,
                primaryEnabled: true
            ))
            #expect(rendered.isDestructive == (action == .eraseItems(count: 3)), "\(action) destructive")
            #expect(rendered.isDefault == (action != .cancel), "\(action) default")
        }
    }
}
