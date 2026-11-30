import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// The local contrast stage itself (ADR 0072): what it costs, and that a picture gets one look
/// whatever size it is rendered at. Generated pictures only.
@Suite(.testScope)
struct LocalContrastTests {
    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])

    private static func pixels(_ image: CIImage) -> [Float] {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var pixels = [Float](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &pixels, rowBytes: width * 16, bounds: extent, format: .RGBAf, colorSpace: linear)
        return pixels
    }

    // Validates: APP-107
    /// The deterministic twin of the stage's cost (ADR 0043): the analysis runs on a grid at most
    /// 960 pixels long, so a 4K frame's analysis is a quarter-resolution pass and an 8K or 24 MP
    /// picture's costs no more; only the apply pass scales with the picture.
    @Test("The analysis grid is bounded whatever the picture's size")
    func analysisGridIsBounded() {
        #expect(LocalContrast.grid(for: CGSize(width: 3840, height: 2160))
            == LocalContrast.Grid(width: 960, height: 540, levels: 8, regionLevel: 3))
        #expect(LocalContrast.grid(for: CGSize(width: 7680, height: 4320))
            == LocalContrast.Grid(width: 960, height: 540, levels: 8, regionLevel: 3))
        #expect(LocalContrast.grid(for: CGSize(width: 6000, height: 4000))
            == LocalContrast.Grid(width: 960, height: 640, levels: 8, regionLevel: 3))
        #expect(LocalContrast.grid(for: CGSize(width: 2160, height: 3840))
            == LocalContrast.Grid(width: 540, height: 960, levels: 8, regionLevel: 3))
        // A picture smaller than the grid is analysed at its own size, its coarsest level still
        // about eight pixels long.
        #expect(LocalContrast.grid(for: CGSize(width: 128, height: 85))
            == LocalContrast.Grid(width: 128, height: 85, levels: 5, regionLevel: 0))
        #expect(LocalContrast.grid(for: CGSize(width: 3, height: 2))
            == LocalContrast.Grid(width: 3, height: 2, levels: 1, regionLevel: 0))
    }

    // Validates: APP-107
    @Test("A picture gets the same gain rendered small, as a preview, or large, as an export")
    func oneLookAtEverySize() {
        func picture(width: Int, height: Int) -> CIImage {
            AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops, width: width, height: height)
        }
        // The large rendering, scaled down to the small one's size, against the small rendering.
        let large = picture(width: 1920, height: 1280)
        let small = picture(width: 480, height: 320)
        let edited = LocalContrast.applied(shadows: 100, highlights: -50, peak: 1, to: large)
        let scaled = edited.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        let scaledSource = large.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        let largeGain = zip(Self.pixels(scaled), Self.pixels(scaledSource)).enumerated()
            .filter { $0.offset % 4 == 1 }.map { Double(log2($0.element.0 / $0.element.1)) }
        let smallGain = zip(Self.pixels(LocalContrast.applied(shadows: 100, highlights: -50, peak: 1, to: small)), Self.pixels(small))
            .enumerated().filter { $0.offset % 4 == 1 }.map { Double(log2($0.element.0 / $0.element.1)) }
        #expect(largeGain.count == smallGain.count)
        let difference = zip(largeGain, smallGain).map { abs($0 - $1) }.reduce(0, +) / Double(smallGain.count)
        let strength = smallGain.map(abs).reduce(0, +) / Double(smallGain.count)
        #expect(strength > 0.3, "the stage moves the picture by \(strength) stops on average")
        #expect(difference < 0.1, "the two sizes' gains differ by \(difference) stops on average")
    }

    // Validates: APP-107
    /// A picture wider than the largest Metal texture (16384 pixels), as a stitched panorama
    /// exported at full size is, still gets its gain: the analysis never asks for the picture as
    /// one texture at full size.
    @Test("A picture wider than a Metal texture still gets its gain")
    func aPictureWiderThanATexture() {
        let width = 20000, height = 64
        var pixels = [Float](repeating: 1, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let level: Float = x < width / 2 ? 0.002 : 0.25
                pixels[(y * width + x) * 4] = level
                pixels[(y * width + x) * 4 + 1] = level
                pixels[(y * width + x) * 4 + 2] = level
            }
        }
        let picture = CIImage(
            bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
            size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: Self.linear
        )
        let edited = Self.pixels(LocalContrast.applied(shadows: 100, highlights: -100, peak: 1, to: picture))
        let dark = (height / 2 * width + width / 8) * 4 + 1, bright = (height / 2 * width + width * 7 / 8) * 4 + 1
        let darkGain = log2(edited[dark] / pixels[dark]), brightGain = log2(edited[bright] / pixels[bright])
        #expect(darkGain > 0.5, "the dark half's gain is \(darkGain) stops")
        #expect(brightGain < -0.5, "the bright half's gain is \(brightGain) stops")
    }

    // Validates: APP-107
    @Test("Neutral Highlights and Shadows leave the picture as it is, and the peak is the source's headroom")
    func neutralIsTheIdentity() {
        let picture = AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops, width: 64, height: 48)
        #expect(LocalContrast.applied(shadows: 0, highlights: 0, peak: 1, to: picture) === picture)
        #expect(LocalContrast.peak(of: picture) == 1, "a bitmap with no headroom is SDR")
        #expect(abs(LocalContrast.peak(of: picture.settingContentHeadroom(4.926)) - 4.926) < 1e-6)
    }
}
