import AVFoundation
import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// Highlights and Shadows (ADR 0072) through the recipe chain every photo and video frame runs
/// through (`ImageRenderer.applying`): every step changes the picture (issue #16), an HDR frame's
/// highlights keep their range and never pass its peak (issue #17), and a flat region gets one
/// even gain. Generated pictures and clips only.
@Suite(.testScope)
struct HighlightsAndShadowsTests {
    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
    /// HLG's peak over reference white: 1000 over 203 cd/m².
    private static let hlgPeak: Float = 1000 / 203

    /// Every pixel's RGBA, linear and unclipped, rows top first.
    private static func pixels(_ image: CIImage) -> [Float] {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var pixels = [Float](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &pixels, rowBytes: width * 16, bounds: extent, format: .RGBAf, colorSpace: linear)
        return pixels
    }

    /// A gray picture whose every pixel is `value(x, y)`, `y` counted from the top.
    private static func gray(width: Int, height: Int, _ value: (Int, Int) -> Float) -> CIImage {
        var pixels = [Float](repeating: 1, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let level = value(x, y)
                pixels[(y * width + x) * 4] = level
                pixels[(y * width + x) * 4 + 1] = level
                pixels[(y * width + x) * 4 + 2] = level
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }

    private static func rendered(_ recipe: EditRecipe, _ image: CIImage) -> CIImage {
        ImageRenderer.applying(recipe, toDevelopedRAW: false, image)
    }

    /// Mean CIELAB ΔE between two renderings of one picture.
    private static func change(_ a: CIImage, _ b: CIImage) -> Double {
        let colors = AutoAdjustmentFit(context: context).colors([a, b])
        return meanDeltaE(colors[0], colors[1])
    }

    // Validates: APP-107, APP-046
    /// Every step of Shadows and Highlights changes the picture, more with each step, through
    /// the recipe chain; and on a rendered still, Highlights down darkens the bright end and up
    /// lifts it, while neither moves the dark end much.
    @Test("Every step of Shadows and Highlights changes the picture, more with each step (#16)")
    func everyStepChangesThePicture() async throws {
        do {
            let scene = AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops, width: 192, height: 128)
            let bright = AutoAdjustmentFixtures.scene(stops: AutoAdjustmentFixtures.underexposedStops.map { $0 + 1.2 }, width: 192, height: 128)
            let cases: [(name: String, picture: CIImage, recipe: (Double) -> EditRecipe)] = [
                ("Shadows up", scene, { EditRecipe(shadows: $0) }),
                ("Shadows down", scene, { EditRecipe(shadows: -$0) }),
                ("Highlights down", bright, { EditRecipe(highlights: -$0) }),
                ("Highlights up", bright, { EditRecipe(highlights: $0) }),
            ]
            for (name, picture, recipe) in cases {
                let neutral = Self.rendered(.neutral, picture)
                var previous = 0.0
                for step in 1 ... 10 {
                    let change = Self.change(neutral, Self.rendered(recipe(Double(step)), picture))
                    #expect(change > previous, "\(name) \(step): ΔE \(change) after \(previous)")
                    if step == 1 {
                        #expect(change > 0.01, "\(name) 1 changes nothing visible: ΔE \(change)")
                    }
                    previous = change
                }
            }
        }

        do {
            let url = try makeTestDirectory().appending(path: "gradient.jpg")
            try writeGradientJPEG(to: url)

            let neutral = try await ImageRenderer.interactive.render(url, longEdge: nil).image
            let lifted = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(highlights: 100)).image
            let lowered = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(highlights: -100)).image

            let bright = CGRect(x: 66, y: 0, width: 14, height: 64)
            let dark = CGRect(x: 0, y: 0, width: 14, height: 64)
            let base = try meanColor(neutral, in: bright).green
            #expect(try meanColor(lifted, in: bright).green > base + 0.03)
            #expect(try meanColor(lowered, in: bright).green < base - 0.03)
            let darkBase = try meanColor(neutral, in: dark).green
            #expect(try abs(meanColor(lifted, in: dark).green - darkBase) < 0.02)
        }
    }

    // Validates: APP-107
    @Test("Highlights up keeps an HDR frame's highlights above reference white and below its peak (#17)")
    func highlightsUpKeepsHDRHighlights() {
        let stops = [-8.0, -6.5, -3.5, -1.5, 0.0, 1.2, 1.9, 2.1]
        let frame = AutoAdjustmentFixtures.scene(stops: stops, width: 256, height: 160)
            .settingContentHeadroom(Self.hlgPeak)
        let before = LuminanceProfile.of(frame, context: Self.context)
        for recipe in [EditRecipe(highlights: 1), EditRecipe(highlights: 50), EditRecipe(highlights: 100), EditRecipe(highlights: 100, shadows: 100)] {
            let edited = Self.rendered(recipe, frame)
            let after = LuminanceProfile.of(edited, context: Self.context)
            // p99 and p99.9 stay where they were or rise, never flattened to reference white.
            #expect(after[6] > before[6] - 0.05, "\(recipe): p99 \(before[6]) → \(after[6]) stops")
            #expect(after[7] > before[7] - 0.05, "\(recipe): p99.9 \(before[7]) → \(after[7]) stops")
            let brightest = Self.pixels(edited).enumerated().filter { $0.offset % 4 != 3 }.map(\.element).max() ?? 0
            #expect(brightest <= Self.hlgPeak * 1.001, "\(recipe): a value at \(brightest), above the peak \(Self.hlgPeak)")
        }
    }

    // Validates: APP-107
    @Test("Highlights up on an HLG video keeps its brightest values above reference white (#17)")
    func highlightsUpOnAnHLGVideo() async throws {
        let url = try makeTestDirectory().appending(path: "hlg.mov")
        try await AutoAdjustmentFixtures.writeClip(to: url, stops: [-8.0, -6.5, -3.5, -1.5, 0.0, 1.2, 1.9, 2.1], hlg: true, frames: 6)
        func profile(_ recipe: EditRecipe) async throws -> [Double] {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.videoComposition = try await VideoEditComposition.make(for: asset, recipe: recipe)
            generator.dynamicRangePolicy = .matchSource
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let frame = try await generator.image(at: CMTime(value: 2, timescale: 12)).image
            return LuminanceProfile.of(CIImage(cgImage: frame, options: [.expandToHDR: true]), context: Self.context)
        }
        let before = try await profile(.neutral)
        let after = try await profile(EditRecipe(highlights: 50))
        #expect(before[7] > 1, "the clip's brightest 0.1% sit \(before[7]) stops over reference white")
        #expect(after[7] > before[7] - 0.2, "p99.9 \(before[7]) → \(after[7]) stops")
    }

    // Validates: APP-107
    @Test("A flat region gets one even gain, and the gain does not cross an edge")
    func aFlatRegionGetsAnEvenGain() throws {
        let width = 512, height = 256
        let dark = Float(pow(2.0, -9.0)), bright = Float(pow(2.0, -2.0))
        let splits: [(name: String, picture: CIImage, isDark: (Int, Int) -> Bool)] = [
            ("left dark", Self.gray(width: width, height: height) { x, _ in x < width / 2 ? dark : bright }, { x, _ in x < width / 2 }),
            ("top dark", Self.gray(width: width, height: height) { _, y in y < height / 2 ? dark : bright }, { _, y in y < height / 2 }),
        ]
        for (name, picture, isDark) in splits {
            let before = Self.pixels(picture)
            let after = Self.pixels(Self.rendered(EditRecipe(highlights: -100, shadows: 100), picture))
            func gain(_ x: Int, _ y: Int) -> Double {
                Double(log2(after[(y * width + x) * 4 + 1] / before[(y * width + x) * 4 + 1]))
            }
            var darkGains: [Double] = [], brightGains: [Double] = []
            let vertical = name == "left dark"
            for y in 0 ..< height {
                for x in 0 ..< width {
                    // An eighth of the split's axis on either side of the edge is left out: a
                    // region's gain is strongest next to the region it differs from.
                    let distance = vertical ? abs(x - width / 2) : abs(y - height / 2)
                    guard distance >= (vertical ? width : height) / 8 else { continue }
                    if isDark(x, y) {
                        darkGains.append(gain(x, y))
                    } else {
                        brightGains.append(gain(x, y))
                    }
                }
            }
            let darkSpread = try #require(darkGains.max()) - darkGains.min()!, brightSpread = try #require(brightGains.max()) - brightGains.min()!
            #expect(try #require(darkGains.min()) > 0.5, "\(name): the dark half lifted by \(darkGains.min()!) stops at least")
            #expect(try #require(brightGains.max()) < -0.5, "\(name): the bright half held by \(brightGains.max()!) stops at most")
            #expect(darkSpread < 0.3, "\(name): the dark half's gain spreads \(darkSpread) stops")
            #expect(brightSpread < 0.3, "\(name): the bright half's gain spreads \(brightSpread) stops")
            // Across the edge the gain changes sign between neighbouring pixels: no halo.
            let (lastDark, firstBright) = vertical
                ? (gain(width / 2 - 1, height / 2), gain(width / 2, height / 2))
                : (gain(width / 2, height / 2 - 1), gain(width / 2, height / 2))
            #expect(lastDark > 0.5 && firstBright < -0.5, "\(name): \(lastDark) then \(firstBright) stops at the edge")
        }
    }
}
