import SwiftUI

/// The one wait a loupe, Compare or story pane shows at its center (DES-086), on a material
/// plate so it reads over any picture, a dark frame included.
///
/// With no transfer running for the pane's asset — a local decode, a player being built — the
/// plate holds a spinner alone. While its original downloads, the plate says so: L1
/// `Downloading`, a bar of the bytes received (indeterminate when the provider counts none),
/// and L3 the bytes and time left, or the size to download, so the wait is never a bare
/// spinner the user has to guess about (HIG Progress indicators).
struct PaneWaitView: View {
    let transfer: TransferProgress?

    var body: some View {
        Group {
            if let transfer {
                VStack(spacing: 8) {
                    Text("Downloading")
                        .font(.headline)
                    if let fraction = transfer.fractionCompleted {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                    // One line held in every state, so the plate keeps its height as the
                    // counts arrive (DES-053).
                    Text(Self.detail(transfer) ?? " ")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(width: 240)
                .padding(20)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Downloading")
                .accessibilityValue(Self.detail(transfer) ?? "")
            } else {
                ProgressView()
                    .controlSize(.large)
                    .padding(16)
                    .accessibilityLabel("Loading")
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .allowsHitTesting(false)
    }

    /// L3: what is left, as the transfer counts it. `89.2 MB left · About 15 seconds` once a
    /// rate has been measured, `89.2 MB left` before it, `134.4 MB to download` when only the
    /// size is known, and nil when nothing is.
    nonisolated static func detail(_ transfer: TransferProgress) -> String? {
        if let bytesLeft = transfer.bytesLeft {
            let left = "\(bytes(bytesLeft)) left"
            guard let timeLeft = transfer.timeLeft else {
                return left
            }
            return "\(left) \u{00B7} About \(duration(timeLeft))"
        }
        if let expected = transfer.expectedBytes {
            return "\(bytes(expected)) to download"
        }
        return nil
    }

    private nonisolated static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// Whole seconds, minutes or hours, rounded, and never under one second: a wait still
    /// running has time left.
    private nonisolated static func duration(_ duration: Duration) -> String {
        max(duration, .seconds(1)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 1)
        )
    }
}
