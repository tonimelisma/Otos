import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// The Curve, Color Mixer and Calibration sliders, and Vivid, which sets them (ADR 0088), through
/// the recipe chain (`ImageRenderer.applying`). Generated pictures only.
@Suite(.testScope)
struct ColorGradeTests {
    private static let space = CGColorSpace(name: CGColorSpace.extendedSRGB)!
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// `colors`, sRGB as the eye spaces them, developed as a RAW with `recipe`.
    private static func rendered(_ recipe: EditRecipe, _ colors: [SIMD3<Float>]) -> [SIMD3<Float>] {
        let pixels: [Float] = colors.flatMap { [$0.x, $0.y, $0.z, 1] as [Float] }
        let image = CIImage(
            bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: colors.count * 16,
            size: CGSize(width: colors.count, height: 1), format: .RGBAf, colorSpace: space
        )
        var out = [Float](repeating: 0, count: pixels.count)
        context.render(
            ImageRenderer.applying(recipe, toDevelopedRAW: true, image), toBitmap: &out, rowBytes: colors.count * 16,
            bounds: image.extent, format: .RGBAf, colorSpace: space
        )
        return colors.indices.map { SIMD3(out[$0 * 4], out[$0 * 4 + 1], out[$0 * 4 + 2]) }
    }

    /// How far `out` is from `expected`, channel by channel, at most.
    private static func error(_ out: [SIMD3<Float>], from expected: [SIMD3<Float>]) -> Float {
        zip(out, expected).map { out, expected in
            let apart = out - expected
            return max(apart.max(), -apart.min())
        }.max() ?? .infinity
    }

    private static let colors: [SIMD3<Float>] = [
        SIMD3(0.2, 0.2, 0.2), SIMD3(0.5, 0.5, 0.5), SIMD3(1, 1, 1),
        SIMD3(0.6, 0.3, 0.2), SIMD3(0.1, 0.4, 0.7), SIMD3(0.9, 0.2, 0.6), SIMD3(0.2, 0.6, 0.3), SIMD3(-0.1, 0.5, 0.5),
    ]

    // Validates: APP-115
    /// Vivid draws what the search that learned it from the camera's own pictures computed
    /// (`docs/research/2026-12-17-vivid-from-raw-pairs.md`): grays stay gray, a strong color lands
    /// on the camera's, and white lands at 1.22 times white, unclipped.
    @Test func vividDrawsTheLookItWasLearnedAs() {
        let out = Self.rendered(EditRecipe.neutral.vivid, Self.colors)
        #expect(Self.error(out, from: [
            SIMD3(0.2100, 0.2100, 0.2100), SIMD3(0.6575, 0.6575, 0.6575), SIMD3(1.0925, 1.0925, 1.0925),
            SIMD3(0.7394, 0.3335, 0.2014), SIMD3(-0.0854, 0.6132, 0.9702), SIMD3(0.9520, 0.4376, 0.9231),
            SIMD3(0.3578, 0.7889, 0.3575), SIMD3(-0.2776, 0.7483, 0.7455),
        ]) < 0.003, "\(out)")
        #expect(abs(ColorGradeFilters.linear(EditRecipe.neutral.vivid.curve.output(.white)) - 1.2235) < 0.0005)
    }

    // Validates: APP-115
    /// At 0 every slider changes nothing, light above white and colors outside sRGB included.
    @Test func neutralSlidersChangeNothing() {
        let colors = Self.colors + [SIMD3(1.4, 1.2, 1.1)]
        #expect(Self.error(Self.rendered(.neutral, colors), from: colors) < 1e-4)
    }

    // Validates: APP-115
    /// A curve slider moves its own tone by a quarter of the range at 100, red, green and blue
    /// alike, and holds the other nine.
    @Test func aCurveSliderMovesItsToneAndHoldsTheOthers() {
        let tones = ToneCurve.Point.allCases.map { SIMD3<Float>(repeating: Float($0.tone)) }
        var recipe = EditRecipe.neutral
        recipe.curve[.p50] = 40
        var expected = tones
        expected[ToneCurve.Point.p50.rawValue] += 0.1
        let out = Self.rendered(recipe, tones)
        #expect(Self.error(out, from: expected) < 5e-4, "\(out)")
    }

    // Validates: APP-115
    /// A color's sliders move that color and leave grays and the opposite color alone.
    @Test func aMixerSliderMovesItsColorAlone() {
        let (blue, yellow, gray) = (SIMD3<Float>(0.2, 0.35, 0.8), SIMD3<Float>(0.8, 0.75, 0.2), SIMD3<Float>(0.5, 0.5, 0.5))
        for property in ColorMixer.Property.allCases {
            var recipe = EditRecipe.neutral
            recipe.colorMixer[.blue, property] = -60
            let out = Self.rendered(recipe, [blue, yellow, gray])
            #expect(Self.error(Array(out[1...]), from: [yellow, gray]) < 0.003, "\(property): \(out)")
            switch property {
            case .hue: #expect(out[0].x < blue.x && out[0].y > blue.y, "toward aqua: \(out[0])")
            case .saturation: #expect(out[0].max() - out[0].min() < 0.4, "grayer: \(out[0])")
            case .luminance: #expect(out[0].max() < blue.max() && out[0].y < blue.y, "darker: \(out[0])")
            }
        }
        // Every color at once: −100 leaves no color, and Vibrance moves a weak color more.
        let none = Self.rendered(EditRecipe(colorMixer: ColorMixer(saturation: -100)), [blue])[0]
        #expect(none.max() - none.min() < 0.002, "\(none)")
        let (weak, strong) = (SIMD3<Float>(0.5, 0.5, 0.6), SIMD3<Float>(0.1, 0.1, 1))
        let out = Self.rendered(EditRecipe(colorMixer: ColorMixer(vibrance: 50)), [weak, strong])
        #expect((out[0].z - out[0].x) / 0.1 > (out[1].z - out[1].x) / 0.9 + 0.2, "\(out)")
    }

    // Validates: APP-115
    /// Calibration moves each primary the way its slider says, and never a gray.
    @Test func calibrationMovesThePrimariesAndHoldsGrays() {
        let (gray, primaries) = (SIMD3<Float>(0.5, 0.5, 0.5), [SIMD3<Float>(0.8, 0, 0), SIMD3(0, 0.8, 0), SIMD3(0, 0, 0.8)])
        func out(_ calibration: ColorCalibration, _ index: Int) -> SIMD3<Float> {
            let out = Self.rendered(EditRecipe(calibration: calibration), [gray, primaries[index]])
            #expect(Self.error([out[0]], from: [gray]) < 0.003, "\(out)")
            return out[1]
        }
        let red = out(ColorCalibration(red: (50, 0)), 0)
        #expect(red.y > 0.1 && red.z < 0, "red toward orange: \(red)")
        let green = out(ColorCalibration(green: (50, 0)), 1)
        #expect(green.z > 0.1 && green.x < 0, "green toward aqua: \(green)")
        let blue = out(ColorCalibration(blue: (50, 0)), 2)
        #expect(blue.x > 0.1 && blue.y < 0, "blue toward purple: \(blue)")
        let weaker = out(ColorCalibration(blue: (0, -50)), 2)
        #expect(weaker.x > 0.1 && weaker.y > 0.1 && weaker.z < 0.8, "a weaker blue: \(weaker)")
    }

    // Validates: APP-115
    /// A recipe's text names the new values only when they are set, so a recipe saved before them
    /// reads and writes as it did; one with them comes back as it was, and one this Otos cannot
    /// hold is refused, never read as other values.
    @Test func aRecipeHoldsTheSlidersOnlyWhenTheyAreSet() throws {
        let plain = try CatalogStore.editRecipeJSON(EditRecipe(exposure: 1))
        for name in ["curve", "colorMixer", "calibration", "auto"] {
            #expect(!plain.contains("\"\(name)\""), "\(plain)")
        }
        #expect(try CatalogStore.editRecipe(json: plain) == EditRecipe(exposure: 1))
        let vivid = EditRecipe(exposure: 1, quarterTurns: 1).vivid
        #expect(vivid.quarterTurns == 1 && vivid.exposure == 0 && vivid.auto == .vivid)
        #expect(try CatalogStore.editRecipe(json: CatalogStore.editRecipeJSON(vivid)) == vivid)
        #expect(throws: DecodingError.self) { try CatalogStore.editRecipe(json: #"{"curve":[1,2]}"#) }
        // The Auto a recipe came from is not an edit by itself.
        #expect(EditRecipe(auto: .vivid).isNeutral && !vivid.isNeutral)
    }

    // Validates: APP-115
    /// Every slider sets and resets its own value alone, and its section's Reset clears it.
    @Test func everySliderSetsAndResetsItsOwnValue() {
        let controls = EditControl.allCases.filter { [.curve, .colorMixer, .calibration].contains($0.section) }
        #expect(controls.count == 10 + 2 + 24 + 6)
        #expect(Set(EditControl.allCases).count == EditControl.allCases.count)
        for control in controls {
            let set = control.applying(37.4, to: .neutral, facts: .still)
            for other in EditControl.allCases where other != control {
                #expect(other.sliderValue(in: set, facts: .still) == other.sliderValue(in: .neutral, facts: .still), "\(control) moved \(other)")
            }
            #expect(control.sliderValue(in: set, facts: .still) == 37)
            #expect(control.applying(400, to: .neutral, facts: .still) == control.applying(100, to: .neutral, facts: .still))
            #expect(control.reset(set) == .neutral && control.section.reset(set) == .neutral && !control.section.isNeutral(in: set))
        }
    }

    // Validates: APP-114, APP-116
    /// A RAW with Vivid keeps the light its own curve puts above white and nothing more — the
    /// camera's picture, at 1.22 times white — where Normal's gets the iPhone's lift to twice
    /// white; stored and live alike.
    @Test func aVividRAWShowsItsOwnLightAboveWhite() async throws {
        let url = try makeTestDirectory().appending(path: "white.dng")
        try RAWFixtures.linearDNG(width: 300, height: 200) { x, _ in SIMD3(repeating: x < 150 ? 1 : 0.1) }.write(to: url)
        func light(_ gain: GainMap?) throws -> (left: Float, right: Float) {
            let gain = try #require(gain)
            let size = (gain.width, gain.height)
            func at(_ x: Int) -> Float {
                exp2(Float(gain.pixels[gain.pixels.startIndex + size.1 / 2 * size.0 + x]) / 255 * log2(gain.headroom))
            }
            return (at(size.0 / 4), at(size.0 * 3 / 4))
        }
        let vivid = EditRecipe.neutral.vivid
        let stored = try await ImageRenderer.background.render(url, longEdge: nil, recipe: vivid)
        let live = LiveEditRenderer()
        _ = try await live.open(url)
        for gain in try await [stored.gain, live.render(url, recipe: vivid).gain] {
            let light = try light(gain)
            #expect(abs(light.left - 1.2235) < 0.02 && abs(light.right - 1) < 0.01, "\(light)")
        }
        let normal = try await ImageRenderer.background.render(url, longEdge: nil, recipe: EditRecipe(auto: .normal))
        let lifted = try light(normal.gain)
        #expect(lifted.left > 1.8 && lifted.right > 1.1, "\(lifted)")

        var flat = vivid
        flat.curve = .neutral
        let none = try await ImageRenderer.background.render(url, longEdge: nil, recipe: flat).gain
        #expect(none == nil, "nothing above white, no HDR")
    }
}
