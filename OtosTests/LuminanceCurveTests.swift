import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// Contrast, and Exposure on an HDR picture, through the recipe chain (`ImageRenderer.applying`):
/// one curve on luminance about mid grey that keeps black at black and the white on the peak
/// (`LuminanceCurve`, ADR 0076, issue #15). Generated pictures only.
@Suite(.testScope)
struct LuminanceCurveTests {
    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
    /// HLG's peak over reference white: 1000 over 203 cd/m².
    private static let hlgPeak: Float = 1000 / 203

    /// One row of pixels, each `(r, g, b)`, linear; `headroom` above 1 marks it HDR.
    private static func row(_ colors: [SIMD3<Float>], headroom: Float = 0) -> CIImage {
        var pixels = [Float]()
        for color in colors {
            pixels += [color.x, color.y, color.z, 1]
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        let image = CIImage(
            bitmapData: data, bytesPerRow: colors.count * 16, size: CGSize(width: colors.count, height: 1), format: .RGBAf, colorSpace: linear
        )
        return headroom > 1 ? image.settingContentHeadroom(headroom) : image
    }

    private static func rendered(_ recipe: EditRecipe, _ image: CIImage) -> [SIMD3<Float>] {
        let output = ImageRenderer.applying(recipe, toDevelopedRAW: false, image)
        let width = Int(image.extent.width)
        var pixels = [Float](repeating: 0, count: width * 4)
        context.render(output, toBitmap: &pixels, rowBytes: width * 16, bounds: image.extent, format: .RGBAf, colorSpace: linear)
        return (0 ..< width).map { SIMD3(pixels[$0 * 4], pixels[$0 * 4 + 1], pixels[$0 * 4 + 2]) }
    }

    /// A grey ramp from black to reference white, 18 % grey among its steps.
    private static let ramp: [Float] = [0, 0.005, 0.02, 0.05, 0.1, 0.18, 0.3, 0.5, 0.75, 0.9, 1]

    // Validates: APP-111
    /// Issue #15: Contrast keeps black at black and white at white, keeps every tone of 0…1 inside
    /// 0…1 and in order, holds 18 % grey, and at +100 darkens the tones under grey and lifts those
    /// over it; −100 does the opposite.
    @Test func contrastKeepsBlackAndWhiteAndPivotsAtGrey() {
        let picture = Self.row(Self.ramp.map { SIMD3(repeating: $0) })
        for contrast in [-100.0, -40, 40, 100] {
            let out = Self.rendered(EditRecipe(contrast: contrast), picture).map(\.x)
            #expect(abs(out[0]) < 1e-6, "\(contrast): black → \(out[0])")
            #expect(abs(out[out.count - 1] - 1) < 1e-3, "\(contrast): white → \(out[out.count - 1])")
            #expect(abs(out[5] - 0.18) < 1e-3, "\(contrast): grey → \(out[5])")
            for (index, value) in out.enumerated() {
                #expect(value >= 0 && value <= 1.0005, "\(contrast): \(Self.ramp[index]) → \(value)")
            }
            #expect(zip(out, out.dropFirst()).allSatisfy { $0 <= $1 }, "\(contrast): out of order \(out)")
            let darker = contrast > 0
            #expect((out[3] < Self.ramp[3]) == darker && (out[7] > Self.ramp[7]) == darker, "\(contrast): \(out)")
        }
    }

    // Validates: APP-111
    /// Contrast is a slope in stops at grey: +60 is 1.3, so a tone one stop under grey lands 1.3
    /// stops under it, as the camera look's curve puts it (ADR 0076).
    @Test func contrastIsASlopeInStopsAtGrey() {
        let picture = Self.row([SIMD3(repeating: 0.09), SIMD3(repeating: 0.045)])
        let out = Self.rendered(EditRecipe(contrast: 60), picture).map(\.x)
        #expect(abs(log2(Double(out[0]) / 0.18) + 1.3) < 0.01, "\(out)")
        #expect(abs(log2(Double(out[1]) / 0.18) + 2.6) < 0.01, "\(out)")
        #expect(LuminanceCurve.slope(contrast: 60) == 1.3)
    }

    // Validates: APP-111
    /// Exposure on an HDR frame keeps its white on its peak: +2 stops lifts every tone, the frame's
    /// white stays exactly at the peak, nothing passes it, and the order of tones holds; a darkening
    /// is the plain gain. An SDR picture's Exposure is the plain gain.
    @Test func hdrExposureKeepsTheWhiteOnThePeak() {
        let levels: [Float] = [0.01, 0.128, 0.5, 1, 2, 3.5, Self.hlgPeak]
        let frame = Self.row(levels.map { SIMD3(repeating: $0) }, headroom: Self.hlgPeak)
        let lifted = Self.rendered(EditRecipe(exposure: 2), frame).map(\.x)
        #expect(abs(lifted[lifted.count - 1] - Self.hlgPeak) < 2e-3, "\(lifted)")
        #expect(abs(lifted[0] / levels[0] - 4) < 0.01, "a tone under grey moves by the gain: \(lifted)")
        for (before, after) in zip(levels, lifted).dropLast() {
            #expect(after > before && after < Self.hlgPeak, "\(before) → \(after)")
        }
        #expect(zip(lifted, lifted.dropFirst()).allSatisfy { $0 < $1 })
        let darkened = Self.rendered(EditRecipe(exposure: -1), frame).map(\.x)
        for (before, after) in zip(levels, darkened) {
            #expect(abs(after - before / 2) < 1e-3 * max(1, before), "\(before) → \(after)")
        }
        let sdr = Self.rendered(EditRecipe(exposure: 1), Self.row([SIMD3(repeating: 0.6)])).map(\.x)
        #expect(abs(sdr[0] - 1.2) < 1e-3, "SDR exposure is the gain: \(sdr)")
    }

    // Validates: APP-111
    /// A saturated colour lifted past the peak keeps its hue and luminance and moves toward grey
    /// until its brightest channel fits, instead of clipping per channel.
    @Test func aColourPastThePeakIsCompressedTowardItsLuminance() {
        let red = SIMD3<Float>(3.6, 0.6, 0.5)
        let out = Self.rendered(EditRecipe(exposure: 1.5), Self.row([red], headroom: Self.hlgPeak))[0]
        #expect(max(out.x, max(out.y, out.z)) <= Self.hlgPeak + 1e-3, "\(out)")
        #expect(out.x > out.y && out.y > out.z, "hue order kept: \(out)")
    }
}
