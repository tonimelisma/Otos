import SwiftUI

/// Bottom status surface for a job that runs over several photos with progress and Cancel:
/// a hand-off being prepared (ADR 0037) or an export (ADR 0038). DES-040's pattern, the
/// same layout as the trash bar (DES-089), DES-094. Two zones at one fixed height: *what*
/// (L1, `title`, e.g. "Preparing 3 photos to copy" or "Exporting 3 photos", over L3
/// `detail` while one item takes long work, `Adding Dolby Vision: 0:12 of 0:45`) and
/// *progress* (M of N, determinate, DES-031; the bar also fills through the long item by
/// its seconds), then *the act*, Cancel (DES-032). Passive: it renders what it is given
/// and calls `cancel`.
struct ProgressStatusBar: View {
    let title: String
    var detail: String?
    let completed: Int
    let total: Int
    /// The bar's fill, in items: `completed` plus the share of a long item done.
    var value: Double?
    /// The button's title: `Cancel` but for a job that pauses (DES-094).
    var actionTitle = "Cancel"
    let cancel: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let contentHeight: CGFloat = 40

    var body: some View {
        HStack(alignment: .center, spacing: 28) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(DesignPalette.label(for: colorScheme))
                    .monospacedDigit()
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(DesignPalette.l3(for: colorScheme))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                ProgressView(value: min(value ?? Double(completed), Double(max(total, 1))), total: Double(max(total, 1)))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(width: 160)
                    .animation(
                        reduceMotion ? .linear(duration: 0.1) : .linear(duration: 0.2),
                        value: value ?? Double(completed)
                    )
                Text("\(completed) of \(total)")
                    .font(.subheadline)
                    .foregroundStyle(DesignPalette.l3(for: colorScheme))
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            Button(actionTitle, action: cancel)
        }
        .frame(minHeight: Self.contentHeight, maxHeight: Self.contentHeight)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(DesignPalette.bar(for: colorScheme))
        .accessibilityElement(children: .contain)
    }
}
