import SwiftUI

/// The edit panel's histogram (DES-100): the red, green and blue channels of the photo as
/// last rendered, drawn over one another in the system's channel colors, so where they
/// overlap the mix reads as the neutral tones it is. It keeps one height in every state
/// (DES-053): with nothing counted yet it is the empty well, and while the photo's original is
/// being downloaded, or can't be read, the well says so where the picture would be.
struct EditHistogramView: View {
    static let height: CGFloat = 64
    let histogram: EditHistogram?
    let original: EditOriginalState

    /// What the well, and the panel's disabled controls, say of the original while the photo
    /// can't be edited yet; nil when there is nothing to say.
    nonisolated static func title(_ original: EditOriginalState) -> String? {
        switch original {
        case .settled, .opening: nil
        case .downloading: "Downloading the original"
        case .unreadable: "Can’t read the original right now"
        }
    }

    var body: some View {
        Canvas { context, size in
            guard let histogram else { return }
            for (bins, color) in [(histogram.red, Color.red), (histogram.green, .green), (histogram.blue, .blue)] {
                context.fill(Self.area(bins, in: size), with: .color(color.opacity(0.5)))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
        .overlay {
            if let title = Self.title(original) {
                VStack(spacing: 4) {
                    Text(title)
                        .multilineTextAlignment(.center)
                    // The panes' own wait (DES-086), in the well's size: a bar of the bytes
                    // received, indeterminate when the provider counts none, and what is left.
                    if case let .downloading(transfer) = original {
                        ProgressView(value: transfer.fractionCompleted)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                        Text(PaneWaitView.detail(transfer) ?? " ")
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityElement()
        .accessibilityLabel("Histogram")
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: String {
        if let title = Self.title(original) {
            guard case let .downloading(transfer) = original, let left = PaneWaitView.detail(transfer) else {
                return title
            }
            return "\(title), \(left)"
        }
        return histogram?.accessibilityDescription ?? "Not available"
    }

    /// One channel as the area under its bins, black at the leading edge.
    private static func area(_ bins: [Double], in size: CGSize) -> Path {
        Path { path in
            guard bins.count > 1 else { return }
            let step = size.width / CGFloat(bins.count - 1)
            path.move(to: CGPoint(x: 0, y: size.height))
            for (index, value) in bins.enumerated() {
                path.addLine(to: CGPoint(x: CGFloat(index) * step, y: size.height * (1 - CGFloat(value))))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
        }
    }
}
