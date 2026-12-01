import CoreGraphics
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

        let neutral = try await ImageRenderer.interactive.render(url, longEdge: nil, defaultLook: false)
        let brighter = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(exposure: 1), defaultLook: false)
        let darker = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(exposure: -1), defaultLook: false)

        let base = meanLuminance(neutral.image)
        #expect(meanLuminance(brighter.image) > base + 0.05)
        #expect(meanLuminance(darker.image) < base - 0.05)
        #expect(brighter.image.width == neutral.image.width)
        #expect(brighter.image.height == neutral.image.height)
    }

    // Validates: APP-101
    /// Brightness lifts or lowers the midtones and leaves black and white where they are;
    /// Black Point darkens the dark end and leaves the bright end.
    @Test func brightnessBendsTheMidtonesAndBlackPointDeepensTheBlacks() async throws {
        let directory = try makeTestDirectory()
        let gradient = directory.appending(path: "gradient.jpg")
        try writeGradientJPEG(to: gradient)
        let neutral = try await ImageRenderer.interactive.render(gradient, longEdge: nil, defaultLook: false).image
        let brighter = try await ImageRenderer.interactive.render(gradient, longEdge: nil, recipe: EditRecipe(brightness: 80), defaultLook: false).image
        let dimmer = try await ImageRenderer.interactive.render(gradient, longEdge: nil, recipe: EditRecipe(brightness: -80), defaultLook: false).image
        let middle = CGRect(x: 41, y: 0, width: 14, height: 64)
        let base = try meanColor(neutral, in: middle).green
        #expect(try meanColor(brighter, in: middle).green > base + 0.05)
        #expect(try meanColor(dimmer, in: middle).green < base - 0.05)

        // Black and white themselves stay where they are.
        for level in [0.0, 1.0] {
            let solid = directory.appending(path: "solid-\(Int(level)).jpg")
            try writeSolidJPEG(to: solid, red: level, green: level, blue: level)
            let bent = try await meanColor(ImageRenderer.interactive.render(
                solid, longEdge: nil, recipe: EditRecipe(brightness: 80),
                defaultLook: false
            ).image)
            #expect(abs(bent.green - level) < 0.02, "brightness moved \(level) to \(bent.green)")
        }

        // Black Point darkens a near-black and leaves white.
        let nearBlack = directory.appending(path: "near-black.jpg")
        try writeSolidJPEG(to: nearBlack, red: 0.12, green: 0.12, blue: 0.12)
        let plain = try await meanColor(ImageRenderer.interactive.render(nearBlack, longEdge: nil, defaultLook: false).image)
        let deeper = try await meanColor(ImageRenderer.interactive.render(
            nearBlack, longEdge: nil, recipe: EditRecipe(blackPoint: 100),
            defaultLook: false
        ).image)
        #expect(deeper.green < plain.green - 0.03)
        let white = directory.appending(path: "solid-1.jpg")
        let whiteDeeper = try await meanColor(ImageRenderer.interactive.render(
            white, longEdge: nil, recipe: EditRecipe(blackPoint: 100),
            defaultLook: false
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

        let neutral = try await ImageRenderer.interactive.render(url, longEdge: nil, defaultLook: false)
        let contrasty = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(contrast: 80), defaultLook: false)

        #expect(toneSpread(contrasty.image) > toneSpread(neutral.image))
    }

    // Validates: APP-046
    /// Highlights runs −100…+100 like Lightroom's: down darkens the bright end, up lifts
    /// it, and neither moves the dark end much.
    @Test func highlightsLowerOrLiftTheBrightTonesOnly() async throws {
        let url = try makeTestDirectory().appending(path: "gradient.jpg")
        try writeGradientJPEG(to: url)

        let neutral = try await ImageRenderer.interactive.render(url, longEdge: nil, defaultLook: false).image
        let lifted = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(highlights: 100), defaultLook: false).image
        let lowered = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(highlights: -100), defaultLook: false).image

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

        let warmer = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(temperature: 50), defaultLook: false)
        let magenta = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(tint: 50), defaultLook: false)
        let warm = meanColor(warmer.image)
        let tinted = meanColor(magenta.image)
        #expect(warm.red > warm.blue + 0.05)
        #expect(tinted.green < tinted.red - 0.03 && tinted.green < tinted.blue - 0.03)

        let colorURL = try makeTestDirectory().appending(path: "color.jpg")
        try writeSolidJPEG(to: colorURL, red: 0.7, green: 0.45, blue: 0.3)
        let neutral = try await meanColor(ImageRenderer.interactive.render(colorURL, longEdge: nil, defaultLook: false).image)
        let desaturated = try await meanColor(ImageRenderer.interactive.render(
            colorURL, longEdge: nil, recipe: EditRecipe(saturation: -100),
            defaultLook: false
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
            url, recipe: EditRecipe(temperature: picked.temperature, tint: picked.tint),
            defaultLook: false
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

        let darker = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(vignette: -80), defaultLook: false)
        let lighter = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(vignette: 80), defaultLook: false)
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

        let plain = try await ImageRenderer.interactive.render(url, longEdge: nil, defaultLook: false)
        let sharpened = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: EditRecipe(sharpening: 100), defaultLook: false)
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

        let live = try await renderer.render(url, recipe: recipe, defaultLook: false)
        let again = try await renderer.render(url, recipe: recipe, defaultLook: false)
        let stored = try await ImageRenderer.interactive.render(
            url, longEdge: ThumbnailStore.previewMaxPixelSize, recipe: recipe,
            defaultLook: false
        )
        let id = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: directory.path),
            relativePath: MediaRelativePath(rawValue: "gradient.jpg")
        )
        let staged = Date()
        let products = try await RenderedEditImages.staging(
            renderer.render(url, recipe: recipe, defaultLook: false), id: id, directory: directory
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
