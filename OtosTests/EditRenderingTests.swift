import CoreGraphics
import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// ADR 0036: a recipe changes the rendered pixels, a neutral one changes nothing, and the
/// live renderer and the stored-image renderer agree.
@Suite(.testScope)
struct EditRenderingTests {
    // Validates: APP-046
    @Test func exposureBrightensAndANeutralRecipeLeavesThePhotoAsItIs() async throws {
        let url = try makeTestDirectory().appending(path: "gradient.jpg")
        try writeGradientJPEG(to: url)

        let neutral = try await ImageRenderer.interactive.render(url, longEdge: nil)
        let brighter = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(exposure: 1))
        let darker = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(exposure: -1))

        let base = meanLuminance(neutral.image)
        #expect(meanLuminance(brighter.image) > base + 0.05)
        #expect(meanLuminance(darker.image) < base - 0.05)
        #expect(brighter.image.width == neutral.image.width)
        #expect(brighter.image.height == neutral.image.height)
    }

    // Validates: APP-046
    /// Exposure keeps its meaning in stops to the ends of its −5…+5 range (issue #71): +5 draws a
    /// dark tone a stop brighter than +4, and −5 a light tone a stop darker than −4, on an SDR
    /// still, an HDR frame and a RAW developed in its own pipeline.
    @Test func exposureIsInStopsToFiveEitherWay() throws {
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        func mean(_ image: CIImage) -> Double {
            let bounds = CGRect(x: image.extent.midX.rounded() - 8, y: image.extent.midY.rounded() - 8, width: 16, height: 16)
            var pixels = [Float](repeating: 0, count: 16 * 16 * 4)
            context.render(image, toBitmap: &pixels, rowBytes: 16 * 16, bounds: bounds, format: .RGBAf, colorSpace: linear)
            return Double(stride(from: 1, to: pixels.count, by: 4).map { pixels[$0] }.reduce(0, +)) / 256
        }
        func flat(_ value: CGFloat, headroom: Float) -> CIImage {
            let image = CIImage(color: CIColor(red: value, green: value, blue: value, colorSpace: linear)!)
                .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
            return headroom > 1 ? image.settingContentHeadroom(headroom) : image
        }
        func stops(_ brighter: Double, over darker: Double) -> Double {
            log2(brighter / darker)
        }
        for headroom: Float in [1, 1000 / 203] {
            let dark = flat(0.002, headroom: headroom), light = flat(0.5, headroom: headroom)
            func drawn(_ exposure: Double, _ image: CIImage) -> Double {
                mean(ImageRenderer.applying(EditRecipe(exposure: exposure), toDevelopedRAW: false, image))
            }
            #expect(abs(stops(drawn(5, dark), over: drawn(4, dark)) - 1) < 0.02, "headroom \(headroom): +5 over +4")
            #expect(abs(stops(drawn(-4, light), over: drawn(-5, light)) - 1) < 0.02, "headroom \(headroom): −4 over −5")
        }

        // A RAW's exposure acts in its pipeline, which shapes the tones around it (a toe and a
        // highlight roll-off: on a flat 0.01 scene +3, +4 and +5 draw 0.057, 0.161 and 0.409), so
        // past ±4 it is held to how it acts inside: the step from 4 to 5 stops is the step from 3
        // to 4 within a quarter stop, on a dark scene brightened and a light one darkened.
        let directory = try makeTestDirectory()
        func steps(_ value: Double, _ exposures: [Double]) throws -> (outer: Double, inner: Double, drawn: [Double]) {
            let url = directory.appending(path: "flat-\(value).dng")
            try RAWFixtures.linearDNG(width: 300, height: 200) { _, _ in SIMD3(repeating: value) }.write(to: url)
            let filter = try ImageRenderer.openRAW(.read(url), outputLongEdge: nil, recipe: .neutral).filter
            let drawn = try exposures.map { try mean(ImageRenderer.developed(filter, recipe: EditRecipe(exposure: $0))) }
            return (abs(stops(drawn[2], over: drawn[1])), abs(stops(drawn[1], over: drawn[0])), drawn)
        }
        let plus = try steps(0.01, [3, 4, 5]), minus = try steps(0.4, [-3, -4, -5])
        #expect(plus.outer > 0.5 && abs(plus.outer - plus.inner) < 0.25, "RAW on 0.01 at +3, +4, +5: \(plus)")
        #expect(minus.outer > 0.5 && abs(minus.outer - minus.inner) < 0.25, "RAW on 0.4 at −3, −4, −5: \(minus)")
    }

    // Validates: APP-101
    /// Brightness lifts or lowers the midtones and leaves black and white where they are;
    /// Black Point darkens the dark end and leaves the bright end.
    @Test func brightnessBendsTheMidtonesAndBlackPointDeepensTheBlacks() async throws {
        let directory = try makeTestDirectory()
        let gradient = directory.appending(path: "gradient.jpg")
        try writeGradientJPEG(to: gradient)
        let neutral = try await ImageRenderer.interactive.render(gradient, longEdge: nil).image
        let brighter = try await ImageRenderer.interactive.render(gradient, longEdge: nil, recipe: EditRecipe(brightness: 80)).image
        let dimmer = try await ImageRenderer.interactive.render(gradient, longEdge: nil, recipe: EditRecipe(brightness: -80)).image
        let middle = CGRect(x: 41, y: 0, width: 14, height: 64)
        let base = try meanColor(neutral, in: middle).green
        #expect(try meanColor(brighter, in: middle).green > base + 0.05)
        #expect(try meanColor(dimmer, in: middle).green < base - 0.05)

        // Black and white themselves stay where they are.
        for level in [0.0, 1.0] {
            let solid = directory.appending(path: "solid-\(Int(level)).jpg")
            try writeSolidJPEG(to: solid, red: level, green: level, blue: level)
            let bent = try await meanColor(ImageRenderer.interactive.render(
                solid, longEdge: nil, recipe: EditRecipe(brightness: 80)
            ).image)
            #expect(abs(bent.green - level) < 0.02, "brightness moved \(level) to \(bent.green)")
        }

        // Black Point darkens a near-black and leaves white.
        let nearBlack = directory.appending(path: "near-black.jpg")
        try writeSolidJPEG(to: nearBlack, red: 0.12, green: 0.12, blue: 0.12)
        let plain = try await meanColor(ImageRenderer.interactive.render(nearBlack, longEdge: nil).image)
        let deeper = try await meanColor(ImageRenderer.interactive.render(
            nearBlack, longEdge: nil, recipe: EditRecipe(blackPoint: 100)
        ).image)
        #expect(deeper.green < plain.green - 0.03)
        let white = directory.appending(path: "solid-1.jpg")
        let whiteDeeper = try await meanColor(ImageRenderer.interactive.render(
            white, longEdge: nil, recipe: EditRecipe(blackPoint: 100)
        ).image)
        #expect(whiteDeeper.green > 0.98)
    }

    // Validates: APP-101
    @Test func brightnessAndBlackPointAreLightControlsThatResetWithTheSection() {
        #expect(EditSection.light.controls == [.exposure, .contrast, .highlights, .shadows, .brightness, .blackPoint])
        #expect(EditControl.brightness.sliderRange(.still) == -100 ... 100)
        #expect(EditControl.blackPoint.sliderRange(.still) == 0 ... 100)
        #expect(EditControl.blackPoint.formatted(EditRecipe(blackPoint: 12), facts: .still) == "12")
        #expect(EditControl.brightness.formatted(EditRecipe(brightness: 12), facts: .still) == "+12")
        #expect(EditSection.light.reset(EditRecipe(brightness: 30, blackPoint: 10)).isNeutral)
        let decoded = try? JSONDecoder().decode(EditRecipe.self, from: Data(#"{"exposure":1}"#.utf8))
        #expect(decoded == EditRecipe(exposure: 1), "a recipe saved before these controls decodes them as neutral")
    }

    @Test func contrastSpreadsTheTonesApart() async throws {
        let url = try makeTestDirectory().appending(path: "gradient.jpg")
        try writeGradientJPEG(to: url)

        let neutral = try await ImageRenderer.interactive.render(url, longEdge: nil)
        let contrasty = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(contrast: 80))

        #expect(toneSpread(contrasty.image) > toneSpread(neutral.image))
    }

    // Validates: APP-046
    /// Highlights runs −100…+100 like Lightroom's: down darkens the bright end, up lifts
    /// it, and neither moves the dark end much.
    @Test func highlightsLowerOrLiftTheBrightTonesOnly() async throws {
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

    // Validates: APP-047
    @Test func aStillsWhiteBalanceVibranceAndSaturationMoveItsColor() async throws {
        let url = try makeTestDirectory().appending(path: "gray.jpg")
        try writeSolidJPEG(to: url, red: 0.5, green: 0.5, blue: 0.5)

        let warmer = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(temperature: 50))
        let magenta = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(tint: 50))
        let warm = meanColor(warmer.image)
        let tinted = meanColor(magenta.image)
        #expect(warm.red > warm.blue + 0.05)
        #expect(tinted.green < tinted.red - 0.03 && tinted.green < tinted.blue - 0.03)

        let colorURL = try makeTestDirectory().appending(path: "color.jpg")
        try writeSolidJPEG(to: colorURL, red: 0.7, green: 0.45, blue: 0.3)
        let neutral = try await meanColor(ImageRenderer.interactive.render(colorURL, longEdge: nil).image)
        let desaturated = try await meanColor(ImageRenderer.interactive.render(
            colorURL, longEdge: nil, recipe: EditRecipe(saturation: -100)
        ).image)
        #expect(abs(desaturated.red - desaturated.blue) < abs(neutral.red - neutral.blue) / 4)
    }

    // Validates: APP-047
    /// The picker on a warm-cast still finds the relative white balance that renders the
    /// clicked point gray.
    @Test func pickingANeutralPointOnAStillGraysIt() async throws {
        let url = try makeTestDirectory().appending(path: "cast.jpg")
        try writeSolidJPEG(to: url)
        let renderer = LiveEditRenderer()

        let opened = try await renderer.open(url)
        let picked = try await renderer.neutralWhiteBalance(url, at: CGPoint(x: 0.5, y: 0.5), shown: .neutral)
        let corrected = try await renderer.render(
            url, recipe: EditRecipe(temperature: picked.temperature, tint: picked.tint)
        )
        await renderer.close()

        #expect(opened.facts == .still)
        #expect(picked.temperature < 0)
        let color = meanColor(corrected.cgImage)
        #expect(abs(color.red - color.green) < 0.02)
        #expect(abs(color.blue - color.green) < 0.02)
    }

    // Validates: APP-048
    /// Auto crop and Auto straighten read only the photo being edited: a read for one the user
    /// has left develops nothing, and the open photo still reads.
    @Test func anAnalysisReadForAPhotoNoLongerOpenDevelopsNothing() async throws {
        let directory = try makeTestDirectory()
        let left = directory.appending(path: "left.jpg"), shown = directory.appending(path: "shown.jpg")
        try writeSolidJPEG(to: left)
        try writeGradientJPEG(to: shown)
        let renderer = LiveEditRenderer()

        _ = try await renderer.open(left)
        _ = try await renderer.open(shown)
        let stale = try await renderer.analysisImage(left, recipe: .neutral)
        let current = try await renderer.analysisImage(shown, recipe: .neutral)
        await renderer.close()
        let closed = try await renderer.analysisImage(shown, recipe: .neutral)

        #expect(stale == nil)
        #expect(current != nil)
        #expect(closed == nil)
    }

    // Validates: APP-049
    /// Effects: a negative vignette darkens the corners and a positive one lightens them,
    /// leaving the center alone.
    @Test func theVignetteDarkensOrLightensTheCornersOnly() async throws {
        let url = try makeTestDirectory().appending(path: "gray.jpg")
        try writeSolidJPEG(to: url, red: 0.5, green: 0.5, blue: 0.5)

        let darker = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(vignette: -80))
        let lighter = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(vignette: 80))
        let center = CGRect(x: 30, y: 22, width: 4, height: 4)
        let corner = CGRect(x: 0, y: 0, width: 3, height: 3)

        #expect(try meanColor(darker.image, in: corner).green < 0.35)
        #expect(try meanColor(lighter.image, in: corner).green > 0.6)
        #expect(try abs(meanColor(darker.image, in: center).green - 0.5) < 0.04)
    }

    // Validates: APP-049
    /// Detail on a still: sharpening raises the contrast across an edge.
    @Test func sharpeningRaisesContrastAcrossAnEdge() async throws {
        let url = try makeTestDirectory().appending(path: "split.jpg")
        try writeSplitJPEG(
            to: url,
            left: CGColor(srgbRed: 0.35, green: 0.35, blue: 0.35, alpha: 1),
            right: CGColor(srgbRed: 0.65, green: 0.65, blue: 0.65, alpha: 1)
        )

        let plain = try await ImageRenderer.interactive.render(url, longEdge: nil)
        let sharpened = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(sharpening: 100))
        func edgeContrast(_ image: CGImage) throws -> Double {
            let leftOfEdge = try meanColor(image, in: CGRect(x: 46, y: 20, width: 1, height: 24)).green
            let rightOfEdge = try meanColor(image, in: CGRect(x: 49, y: 20, width: 1, height: 24)).green
            return rightOfEdge - leftOfEdge
        }

        #expect(try edgeContrast(sharpened.image) > edgeContrast(plain.image) + 0.02)
    }

    @Test func theLiveRendererMatchesTheStoredRenderAndStagesBothProducts() async throws {
        let directory = try makeTestDirectory()
        let url = directory.appending(path: "gradient.jpg")
        try writeGradientJPEG(to: url)
        let recipe = EditRecipe(exposure: 0.5, shadows: 30)
        let renderer = LiveEditRenderer()

        let live = try await renderer.render(url, recipe: recipe)
        let again = try await renderer.render(url, recipe: recipe)
        let stored = try await ImageRenderer.interactive.render(
            url, longEdge: ThumbnailStore.previewMaxPixelSize, recipe: recipe
        )
        let id = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: directory.path),
            relativePath: MediaRelativePath(rawValue: "gradient.jpg")
        )
        let staged = Date()
        let products = try await RenderedEditImages.staging(
            renderer.render(url, recipe: recipe), id: id, directory: directory
        )
        await renderer.close()
        // The encode blocks its thread, so it runs on a queue of its own, never on the
        // cooperative pool (issue #47).
        let line = try #require(try LoggedLines.read(
            .rendering, since: staged, prefix: "op=render.editProducts phase=staging", naming: directory.path(percentEncoded: false)
        ).first)
        #expect(LoggedLines.fields(of: line)["queue"] == RenderedEditImages.stagingQueueLabel, "\(line)")

        #expect(live.width == 96 && live.height == 64)
        #expect(again.width == live.width && again.height == live.height)
        #expect(abs(meanLuminance(live.cgImage) - meanLuminance(stored.image)) < 0.02)
        for staged in [products.preview, products.thumbnail] {
            #expect(FileManager.default.fileExists(atPath: directory.appending(path: staged.stagedRelativePath).path))
        }
        #expect(products.preview.finalRelativePath == ThumbnailStore.previewRelativeName(for: id))
        #expect(products.thumbnail.finalRelativePath == ThumbnailStore.relativeName(for: id))
    }
}

/// Mean luminance of the right quarter minus that of the left quarter.
private func toneSpread(_ image: CGImage) -> Double {
    let quarter = image.width / 4
    guard let left = image.cropping(to: CGRect(x: 0, y: 0, width: quarter, height: image.height)),
          let right = image.cropping(to: CGRect(x: image.width - quarter, y: 0, width: quarter, height: image.height))
    else {
        return 0
    }
    return meanLuminance(right) - meanLuminance(left)
}
