import CoreImage
import Foundation
import ImageIO
import Metal
@testable import OtosKit
import Testing
import UniformTypeIdentifiers

/// HDR photos as an iPhone makes them (ADR 0087): the SDR picture unchanged, and a gray gain map
/// beside it, through the renderer, a stored preview, an export and the image a layer shows.
/// Generated pictures only.
@Suite(.testScope)
struct HDRLookTests {
    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private static let context = CIContext(options: [.cacheIntermediates: false])

    private static func row(_ values: [Float]) -> CIImage {
        let pixels: [Float] = values.flatMap { [$0, $0, $0, 1] as [Float] }
        return CIImage(
            bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: values.count * 16,
            size: CGSize(width: values.count, height: 1), format: .RGBAf, colorSpace: linear
        )
    }

    private static func pixels(_ image: CIImage, colorSpace: CGColorSpace? = linear) -> [SIMD3<Float>] {
        let bounds = image.extent.integral
        let (width, height) = (Int(bounds.width), Int(bounds.height))
        var out = [Float](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &out, rowBytes: width * 16, bounds: bounds, format: .RGBAf, colorSpace: colorSpace)
        return (0 ..< width * height).map { SIMD3(out[$0 * 4], out[$0 * 4 + 1], out[$0 * 4 + 2]) }
    }

    /// A gain map picture: `base` gray everywhere, `gain` 0…1 on the left half and none on the right.
    private static func map(width: Int, height: Int, gain: UInt8, headroom: Float) throws -> GainMap {
        let size = GainMap.size(forWidth: width, height: height)
        var pixels = Data()
        for _ in 0 ..< size.height {
            pixels += Data((0 ..< size.width).map { $0 < size.width / 2 ? gain : 0 })
        }
        return try #require(GainMap(pixels: pixels, width: size.width, height: size.height, headroom: headroom))
    }

    private static func gray(_ level: CGFloat, width: Int, height: Int) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(colorSpace: space, components: [level, level, level, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    /// The luminance of `image` in HDR, at the middle of its left and right halves.
    private static func halves(_ image: CIImage) -> (left: Float, right: Float) {
        let all = pixels(image)
        let (width, height) = (Int(image.extent.width), Int(image.extent.height))
        return (all[height / 2 * width + width / 4].y, all[height / 2 * width + width * 3 / 4].y)
    }

    private static func hdr(_ url: URL) throws -> CIImage {
        try #require(CIImage(contentsOf: url, options: [.expandToHDR: true, .applyOrientationProperty: true]))
    }

    /// The HDR a RAW's gain makes of its SDR picture at the middle of its left and right halves,
    /// in stops; no gain is none.
    private static func stops(_ gain: GainMap?) -> (left: Float, right: Float) {
        guard let gain else { return (0, 0) }
        func at(_ x: Int) -> Float {
            Float(gain.pixels[gain.pixels.startIndex + gain.height / 2 * gain.width + x]) / 255 * gain.stops
        }
        return (at(gain.width / 4), at(gain.width * 3 / 4))
    }

    /// What a RAW's tone of `sdr` shows in HDR when the decoder holds `extended` there.
    private static func developed(_ sdr: [Float], extended: [Float]) throws -> [Float] {
        let gain = try #require(HDRLook.developed(sdr: row(sdr), extended: row(extended), stops: 16))
        return zip(sdr, pixels(gain, colorSpace: nil)).map { $0 * exp2($1.x * 16) }
    }

    // Validates: APP-114
    /// A RAW has the iPhone's look: its curve lifts each tone, black stays black, a highlight the
    /// decoder holds above white is shown where it is brighter than the lift, and nothing passes
    /// 4.6 times white.
    @Test func aRAWsTonesAreLiftedAsAnIPhonesAre() throws {
        // Encoded tones 0.45, 0.95 sit on the curve's own points.
        let middle: Float = 0.1701, white: Float = 0.8880
        let out = try Self.developed([0, middle, white, 1, 1, 1], extended: [0, middle, white, 1, 2.4, 40])
        #expect(out[0] == 0)
        #expect(abs(log2(out[1] / middle) - 0.475) < 0.01, "\(out)")
        #expect(abs(log2(out[2] / white) - 0.978) < 0.01, "\(out)")
        #expect(abs(out[3] - 1.970) < 0.02, "white is lifted a stop: \(out)")
        #expect(abs(out[4] - 2.4) < 0.02, "the decoder's highlight, brighter than the lift: \(out)")
        #expect(out[5] > 4.5 && out[5] <= 4.6001, "the most it reaches: \(out)")
    }

    // Validates: APP-114
    /// A RAW's white is a stop brighter and its darker half less, in the renderer and the Edit pane
    /// alike. The map is the picture's own size, and its 255 is the photo's brightest.
    @Test func aRAWIsLitByTheLook() async throws {
        let url = try makeTestDirectory().appending(path: "white.dng")
        try RAWFixtures.linearDNG(width: 300, height: 200) { x, _ in SIMD3(repeating: x < 150 ? 1 : 0.1) }.write(to: url)
        let recipe = EditRecipe(exposure: 1)
        let rendered = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: recipe)
        let live = LiveEditRenderer()
        _ = try await live.open(url)
        for (gain, width) in try await [
            (rendered.hdr.shown, rendered.image.width), { ($0.gain, $0.width) }(live.render(url, recipe: recipe)),
        ] {
            let gain = try #require(gain)
            #expect(gain.width == width, "the map is the picture's own size")
            let stops = Self.stops(gain)
            #expect(stops.left > 0.9 && stops.left < 1.2, "\(stops)")
            #expect(stops.right > 0.2 && stops.right < 0.7, "a midtone is lifted less than white: \(stops)")
            #expect(gain.pixels.max() == 255 && abs(gain.stops - stops.left) < 0.1, "255 is the photo's brightest: \(gain.stops)")
        }
    }

    // Validates: APP-114
    /// A measured map is the one Core Image writes for the same two pictures: decoded to HDR, both are as
    /// bright, and each names the headroom the picture reaches.
    @Test func aMeasuredMapIsTheOneCoreImageWrites() throws {
        let sdr = try Self.gray(1, width: 128, height: 96)
        let hdr = try CIImage(color: #require(CIColor(red: 2.5, green: 2.5, blue: 2.5, colorSpace: Self.linear)))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 96))
            .composited(over: CIImage(color: #require(CIColor(red: 1.5, green: 1.5, blue: 1.5, colorSpace: Self.linear)))
                .cropped(to: CGRect(x: 0, y: 0, width: 128, height: 96)))
        let recorded = try #require(HDRLook.recorded(sdr: CIImage(cgImage: sdr), hdr: hdr, headroom: exp2(GainMap.measuredStops)))
        let gain = try #require(try GainMap.measured(recorded, context: Self.context))
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let written = try #require(try Self.context.heifRepresentation(
            of: CIImage(cgImage: sdr), format: .RGBA8, colorSpace: displayP3,
            options: [.hdrImage: hdr]
        ))
        let source = try #require(CGImageSourceCreateWithData(written as CFData, nil))
        let apple = try #require(GainMap.stored(in: source))
        #expect((gain.width, gain.height) == (128, 96) && (apple.width, apple.height) == (128, 96))
        #expect(abs(gain.headroom - 2.5) < 0.03 && abs(gain.headroom - apple.headroom) < 0.03, "\(gain.headroom), \(apple.headroom)")
        let shown = try #require(CIImage(data: written, options: [.expandToHDR: true]))
        let ours = try #require(HDRLook.applied(gain.image(overWidth: 128, height: 96), stops: gain.stops, to: CIImage(cgImage: sdr)))
        let (a, b) = (Self.halves(ours), Self.halves(shown))
        #expect(abs(a.left - b.left) < 0.05 && abs(a.right - b.right) < 0.05, "\(a) against Core Image's \(b)")
    }

    // Validates: APP-114
    /// A RAW's two develops may sit a pixel apart, since the decoder corrects the lens in each by
    /// itself: a dark leaf in one is then the bright rock beside it in the other. A dark tone has
    /// no light above white, so it gets the curve's lift alone and never sets how bright the photo
    /// gets.
    @Test func aDarkToneOfARAWIsNeverLitByWhatLiesBesideIt() throws {
        func halves(_ left: CGFloat, _ right: CGFloat) -> CIImage {
            func fill(_ value: CGFloat, width: CGFloat) -> CIImage {
                CIImage(color: CIColor(red: value, green: value, blue: value, colorSpace: Self.linear)!)
                    .cropped(to: CGRect(x: 0, y: 0, width: width, height: 96))
            }
            return fill(left, width: 64).composited(over: fill(right, width: 128))
        }
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let bounds = CGRect(x: 0, y: 0, width: 128, height: 96)
        let sdr = try #require(Self.context.createCGImage(halves(1, 0.002), from: bounds, format: .RGBA8, colorSpace: displayP3))
        let gain = try #require(try ImageRenderer.rawGain(sdr: sdr, hdr: halves(2.5, 0.8), context: Self.context))
        let stops = Self.stops(gain)
        #expect(stops.right < 0.05, "the dark half is lit: \(stops)")
        #expect(abs(gain.headroom - 2.5) < 0.03, "\(gain.headroom)")
    }

    // Validates: APP-114
    /// The curve hardly lifts a tone near black, so a RAW with nothing brighter is SDR, whatever the
    /// rounding of its shadows to 8 bits.
    @Test func aRAWNearBlackStaysSDR() async throws {
        let url = try makeTestDirectory().appending(path: "dark.dng")
        try RAWFixtures.linearDNG(width: 300, height: 200) { x, _ in SIMD3(repeating: 0.004 * pow(Double(x) / 299, 3)) }.write(to: url)
        let rendered = try await ImageRenderer.interactive.render(url, longEdge: nil)
        #expect(rendered.hdr.shown == nil, "\(Self.stops(rendered.hdr.shown))")
    }

    // Validates: APP-114
    /// A map written into a HEIC or a JPEG is read back by the system's HDR decode as it was
    /// made, in the ISO form and, alone, in Apple's older one, and leaves the SDR picture as it is.
    @Test(arguments: [UTType.heic, .jpeg]) func theSystemReadsTheMapAsItWasWritten(type: UTType) throws {
        let directory = try makeTestDirectory()
        let base = try Self.gray(0.5, width: 128, height: 96)
        let map = try Self.map(width: 128, height: 96, gain: 128, headroom: 4)
        let sdr = Self.halves(CIImage(cgImage: base))
        for forms in [GainMap.FileForm.allCases, [.iso], [.apple]] {
            let url = directory.appending(path: "\(UUID().uuidString).\(type.preferredFilenameExtension!)")
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, base, [
                kCGImageDestinationLossyCompressionQuality: 0.95, kCGImagePropertyMakerAppleDictionary: map.makerNotes,
            ] as CFDictionary)
            map.add(to: destination, as: forms)
            #expect(CGImageDestinationFinalize(destination))

            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR] as CFDictionary
            ))
            #expect(abs(decoded.contentHeadroom - 4) < 0.01, "\(forms)")
            let shown = Self.halves(CIImage(cgImage: decoded))
            // 128 of 255 of two stops.
            #expect(abs(log2(shown.left / sdr.left) - 1.004) < 0.05, "\(forms): \(shown) over \(sdr)")
            #expect(abs(log2(shown.right / sdr.right)) < 0.05, "\(forms): \(shown) over \(sdr)")
            let plain = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(abs(Self.halves(CIImage(cgImage: plain)).left - sdr.left) < 0.01, "\(forms): the SDR picture changed")
            #expect(forms == [.apple] || GainMap.stored(in: source)?.pixels == map.pixels)
        }
    }

    /// An HDR original of each kind there is: a HEIC and a JPEG with a map in both forms, a HEIC
    /// with each alone, an HLG and a PQ HEIC with none. Its left half is `brightness` times white in HDR.
    static func original(_ kind: HDRKind, in directory: URL, width: Int = 320, height: Int = 240) throws -> URL {
        switch kind {
        case .heicMap, .jpegMap, .isoMap, .appleMap:
            let type = kind == .jpegMap ? UTType.jpeg : .heic
            let forms: [GainMap.FileForm] = kind == .isoMap ? [.iso] : kind == .appleMap ? [.apple] : GainMap.FileForm.allCases
            let gain = try map(width: width, height: height, gain: 255, headroom: 3)
            let url = directory.appending(path: "\(kind).\(type.preferredFilenameExtension!)")
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
            try CGImageDestinationAddImage(
                destination, gray(1, width: width, height: height), [kCGImagePropertyMakerAppleDictionary: gain.makerNotes] as CFDictionary
            )
            gain.add(to: destination, as: forms)
            #expect(CGImageDestinationFinalize(destination))
            return url
        case .hlg, .pq:
            let url = directory.appending(path: "\(kind).heic")
            let light = CIImage(color: CIColor(red: 3, green: 3, blue: 3, colorSpace: linear)!)
                .cropped(to: CGRect(x: 0, y: 0, width: width / 2, height: height))
                .composited(over: CIImage(color: CIColor(red: 0.18, green: 0.18, blue: 0.18, colorSpace: linear)!)
                    .cropped(to: CGRect(x: 0, y: 0, width: width, height: height)))
                .settingContentHeadroom(4)
            let space = try #require(CGColorSpace(name: kind == .hlg ? CGColorSpace.displayP3_HLG : CGColorSpace.displayP3_PQ))
            try context.writeHEIF10Representation(of: light, to: url, colorSpace: space)
            return url
        }
    }

    enum HDRKind: CaseIterable {
        case heicMap, jpegMap, isoMap, appleMap, hlg, pq
    }

    // Validates: APP-114
    /// A file that is HDR itself keeps its own HDR: the renderer's SDR picture is the one it gave
    /// before, and that picture times its map is as bright as the file says, at preview and at
    /// full size, whether the file has a map or stores HDR light itself.
    @Test(arguments: HDRKind.allCases) func anHDRFileKeepsItsOwnHDR(kind: HDRKind) async throws {
        let url = try Self.original(kind, in: makeTestDirectory())
        for longEdge in [160, nil] {
            let rendered = try await ImageRenderer.interactive.render(url, longEdge: longEdge)
            let gain = try #require(rendered.hdr.shown, "\(kind) at \(String(describing: longEdge))" as Comment)
            #expect(gain.width == (rendered.image.width + 1) / 2 && gain.height == (rendered.image.height + 1) / 2)
            let shown = try #require(DisplayImage.shown(rendered.image)?.lit(by: gain))
            let hdr = try Self.halves(CIImage(cgImage: #require(shown.hdr), options: [.expandToHDR: true]))
            let file = try Self.halves(Self.hdr(url))
            #expect(abs(hdr.left - file.left) < 0.12, "\(kind): \(hdr) against the file's \(file)")
            #expect(hdr.left > 2.7, "\(kind): \(hdr)")
            #expect(abs(hdr.right - file.right) < 0.05, "\(kind): \(hdr) against the file's \(file)")
        }
    }

    // Validates: APP-114
    /// A photo taken upright is stored on its side with the turn to make: its map is turned with
    /// it, though it is read on its own.
    @Test(arguments: [UTType.heic, .jpeg]) func aMapIsTurnedWithItsPhoto(type: UTType) async throws {
        let url = try makeTestDirectory().appending(path: "upright").appendingPathExtension(for: type)
        let gain = try Self.map(width: 320, height: 240, gain: 255, headroom: 3)
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        try CGImageDestinationAddImage(destination, Self.gray(0.7, width: 320, height: 240), [
            kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue,
            kCGImagePropertyMakerAppleDictionary: gain.makerNotes,
        ] as CFDictionary)
        gain.add(to: destination, as: GainMap.FileForm.allCases)
        #expect(CGImageDestinationFinalize(destination))

        let read = try #require(try await ImageRenderer.interactive.render(url, longEdge: nil).hdr.shown)
        #expect(read.width == 120 && read.height == 160)
        // The stored left half, which has the gain, is the top once turned.
        #expect(read.pixels[10 * 120 + 60] > 240 && read.pixels[150 * 120 + 60] < 15)
    }

    // Validates: APP-114
    /// A gain and the picture lit by one are drawn by one context, one after another, and each is
    /// itself whatever was drawn before it.
    @Test func eachDrawingIsItselfWhateverWasDrawnBefore() throws {
        let sdr = Self.row([0.25, 0.5]), hdr = Self.row([0.5, 2])
        let gain = Self.row([0.5, 1])
        let drawings = try [
            #require(HDRLook.developed(sdr: sdr, extended: hdr, stops: 2)),
            #require(HDRLook.recorded(sdr: sdr, hdr: hdr, headroom: 4)),
            #require(HDRLook.applied(gain, stops: 2, to: sdr)),
        ]
        func drawn(_ image: CIImage, by context: CIContext) -> [Float] {
            var out = [Float](repeating: 0, count: 8)
            context.render(image, toBitmap: &out, rowBytes: 32, bounds: image.extent, format: .RGBAf, colorSpace: Self.linear)
            return out
        }
        let alone = drawings.map { drawn($0, by: CIContext(options: [.cacheIntermediates: false])) }
        for order in [[0, 1, 2], [2, 1, 0], [1, 2, 0]] {
            let shared = CIContext(options: [.cacheIntermediates: false])
            let inTurn = order.map { drawn(drawings[$0], by: shared) }
            #expect(inTurn == order.map { alone[$0] }, "drawn in the order \(order)")
        }
    }

    /// The error Core Image gives when the graphics processor times out.
    static let graphicsTimeout = NSError(domain: "CIRenderTaskWaitUntilCompleted", code: 1, userInfo: [
        NSUnderlyingErrorKey: NSError(domain: MTLCommandBufferErrorDomain, code: 2),
    ])

    // Validates: APP-114
    /// The graphics processor giving up says nothing of the photo: it is asked once more, and then
    /// the HDR is owed, which no file is written without. A photo whose own HDR cannot be read is SDR.
    @Test func aGainTheGraphicsProcessorGaveUpIsNotAnSDRPhoto() throws {
        let gain = try #require(GainMap(pixels: Data([255]), width: 1, height: 1, headroom: 2))
        var asks = 0
        let retried = ImageRenderer.gain("test") {
            asks += 1
            if asks == 1 {
                throw Self.graphicsTimeout
            }
            return gain
        }
        #expect(asks == 2)
        #expect(retried.shown == gain && !retried.isOwed)

        let owed = ImageRenderer.gain("test") { throw Self.graphicsTimeout }
        #expect(owed.isOwed && owed.shown == nil)
        #expect(throws: RenderedHDR.NotRendered.self) { try owed.kept() }

        asks = 0
        let unreadable = ImageRenderer.gain("test") {
            asks += 1
            throw ImageRenderer.RenderError.unreadable
        }
        #expect(asks == 1 && !unreadable.isOwed)
        #expect(try unreadable.kept() == nil)
    }

    // Validates: APP-114
    /// An SDR photo has no map and shows no HDR.
    @Test func anSDRPhotoStaysSDR() async throws {
        let url = try makeTestDirectory().appending(path: "gray.jpg")
        try writeSolidJPEG(to: url, red: 1, green: 1, blue: 1)
        let rendered = try await ImageRenderer.interactive.render(url, longEdge: nil)
        #expect(rendered.hdr.shown == nil)
        #expect(try #require(DisplayImage.shown(rendered.image)).lit(by: rendered.hdr.shown).hdr == nil)
    }

    // Validates: APP-114
    /// An edit moves the map with the photo and changes only the SDR picture under it: flipped,
    /// the bright half is the other one, in the stored renderer and the Edit pane alike.
    @Test func anEditCarriesTheMapWithThePhoto() async throws {
        let url = try Self.original(.heicMap, in: makeTestDirectory())
        let recipe = EditRecipe(exposure: -1, flipHorizontal: true)
        let rendered = try await ImageRenderer.interactive.render(url, longEdge: nil, recipe: recipe)
        let stored = try #require(try DisplayImage.shown(rendered.image)?.lit(by: #require(rendered.hdr.shown)))
        let live = LiveEditRenderer()
        _ = try await live.open(url)
        let edited = try await live.render(url, recipe: recipe)
        for image in [stored, edited] {
            let hdr = try Self.halves(CIImage(cgImage: #require(image.hdr), options: [.expandToHDR: true]))
            #expect(abs(hdr.right - 1.5) < 0.1 && abs(hdr.left - 0.5) < 0.05, "\(hdr)")
        }
    }

    // Validates: APP-114, ENR-016
    /// A stored preview keeps its map, and is read back with it; its SDR picture is what an SDR
    /// preview holds.
    @Test func aStoredPreviewKeepsItsMap() throws {
        let directory = try makeTestDirectory()
        let base = try Self.gray(0.5, width: 128, height: 96)
        let map = try Self.map(width: 128, height: 96, gain: 200, headroom: 4.6)
        let staged = try ThumbnailStore.stagePreview(base, gain: map, finalRelativeName: "lit.preview.heic", in: directory)
        let plain = try ThumbnailStore.stagePreview(base, gain: nil, finalRelativeName: "plain.preview.heic", in: directory)
        let lit = try #require(DisplayImage.decodePreview(directory.appending(path: staged.stagedRelativePath), maxPixelEdge: 128))
        let dull = try #require(DisplayImage.decodePreview(directory.appending(path: plain.stagedRelativePath), maxPixelEdge: 128))
        let gain = try #require(lit.gain)
        #expect(gain.pixels == map.pixels && abs(gain.headroom - map.headroom) < 0.001)
        #expect(dull.gain == nil && dull.hdr == nil)
        #expect(Self.halves(CIImage(cgImage: lit.cgImage)) == Self.halves(CIImage(cgImage: dull.cgImage)))
        // Asked for smaller than it is stored, it is lit all the same.
        let small = try #require(DisplayImage.decodePreview(directory.appending(path: staged.stagedRelativePath), maxPixelEdge: 64))
        #expect(small.width == 64 && small.hdr?.width == 64)
    }

    // Validates: APP-114
    /// A layer shows HDR only for an HDR photo, with View full HDR on, on a screen that reaches
    /// past white.
    @Test func aLayerShowsHDRWhereItCan() throws {
        let base = try Self.gray(0.5, width: 64, height: 48)
        let plain = try #require(DisplayImage.shown(base))
        let lit = try plain.lit(by: Self.map(width: 64, height: 48, gain: 255, headroom: 4))
        #expect(lit.hdr != nil)
        #expect(PictureLayer.contents(of: lit, showsHDR: true, screenHeadroom: 2) == (lit.hdr, true))
        #expect(PictureLayer.contents(of: lit, showsHDR: false, screenHeadroom: 2) == (lit.cgImage, false))
        #expect(PictureLayer.contents(of: lit, showsHDR: true, screenHeadroom: 1) == (lit.cgImage, false))
        #expect(PictureLayer.contents(of: plain, showsHDR: true, screenHeadroom: 2) == (plain.cgImage, false))
    }

    // Validates: APP-114, APP-052
    /// An export and a hand-off write an HDR photo as an iPhone does: the SDR picture with the
    /// map in both forms, and the original's metadata.
    @Test(arguments: [UTType.heic, .jpeg]) func anExportCarriesBothMaps(type: UTType) async throws {
        let directory = try makeTestDirectory()
        let url = try Self.original(.heicMap, in: directory)
        let rendered = try await ImageRenderer.background.render(url, longEdge: nil)
        let out = directory.appending(path: "out.\(type.preferredFilenameExtension!)")
        try await MediaFileWriter.writeImage(
            rendered.image, gain: rendered.hdr.shown, as: type, quality: 0.9, metadataOf: url, removingLocation: false, to: out
        )
        let source = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
        for form in GainMap.FileForm.allCases {
            #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, form.auxiliaryType) != nil, "\(form)")
        }
        let hdr = try Self.halves(Self.hdr(out))
        #expect(abs(hdr.left - 3) < 0.1 && abs(hdr.right - 1) < 0.05, "\(hdr)")
    }

    /// `image` as a RAW renders: beside a map of its own size, `gain` on its left half.
    private static func rendered(_ image: CGImage, gain: UInt8) throws -> ImageRenderer.Rendered {
        let row = Data((0 ..< image.width).map { $0 < image.width / 2 ? gain : 0 })
        let pixels = Data((0 ..< image.height).flatMap { _ in row })
        let map = try #require(GainMap(pixels: pixels, width: image.width, height: image.height, headroom: 4))
        return ImageRenderer.Rendered(
            image: image, decoder: .raw9, nativePixelSize: CGSize(width: image.width, height: image.height), shown: nil,
            hdr: RenderedHDR(map)
        )
    }

    // Validates: APP-114
    /// A RAW's HEIC holds its map at half its width and height, as an iPhone's does, and shows the
    /// same HDR; its JPEG holds the map whole. A map that is half the picture already stays as it is.
    @Test func aRAWsHEICHoldsAMapOfHalfItsSize() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "original.jpg")
        try writeSolidJPEG(to: original, red: 1, green: 1, blue: 1)
        let raw = try Self.rendered(Self.gray(0.5, width: 128, height: 97), gain: 255)
        for (format, size) in [(RAWHandOffFormat.heif, (width: 64, height: 49)), (.jpeg, (width: 128, height: 97))] {
            let out = directory.appending(path: "raw.\(format.fileExtension)")
            try await MediaFileWriter.writeStill(raw, as: format, metadataOf: original, isRawConversion: true, to: out)
            let source = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
            let map = try #require(GainMap.stored(in: source))
            #expect(map.width == size.width && map.height == size.height, "\(format) \(map.width)x\(map.height)")
            #expect(abs(map.headroom - 4) < 0.001)
            let hdr = try Self.halves(Self.hdr(out))
            #expect(abs(hdr.left / hdr.right - 4) < 0.1, "\(format) \(hdr)")
        }
        let half = try Self.map(width: 128, height: 97, gain: 200, headroom: 4)
        var file = raw
        file.hdr = RenderedHDR(half)
        let out = directory.appending(path: "file.heic")
        try await MediaFileWriter.writeStill(file, as: .heif, metadataOf: original, to: out)
        let source = try #require(CGImageSourceCreateWithURL(out as CFURL, nil))
        let map = try #require(GainMap.stored(in: source))
        #expect(map.width == half.width && map.height == half.height)
        let expected = try Self.halves(Self.hdr(out))
        #expect(abs(log2(expected.left / expected.right) - 200.0 / 255 * 2) < 0.05, "\(expected)")
    }

    // Validates: APP-114
    /// A HEIC for another app or a library is written at the quality that keeps it under the
    /// 16 MB messaging apps take, a JPEG at the one it has always had.
    @Test(arguments: [(RAWHandOffFormat.heif, 0.88), (.jpeg, 0.92)])
    func aStillIsWrittenAtItsFormatsQuality(format: RAWHandOffFormat, quality: Double) async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "original.jpg")
        try writeSolidJPEG(to: original, red: 1, green: 1, blue: 1)
        // Noise, whose size follows the quality.
        var seed: UInt32 = 1
        var noise = Data((0 ..< 256 * 256 * 4).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return UInt8(seed >> 24)
        })
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let drawn = noise.withUnsafeMutableBytes { bytes in
            CGContext(
                data: bytes.baseAddress, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )?.makeImage()
        }
        let image = try #require(drawn)
        let rendered = ImageRenderer.Rendered(
            image: image, decoder: .raw9, nativePixelSize: CGSize(width: 256, height: 256), shown: nil
        )
        func size(_ url: URL) throws -> Int {
            try Data(contentsOf: url).count
        }
        let out = directory.appending(path: "still"), expected = directory.appending(path: "expected")
        let other = directory.appending(path: "other")
        try await MediaFileWriter.writeStill(rendered, as: format, metadataOf: original, to: out)
        for (url, quality) in [(expected, quality), (other, quality == 0.88 ? 0.92 : 0.88)] {
            try await MediaFileWriter.writeImage(
                image, gain: nil, as: format.type, quality: quality, metadataOf: original, removingLocation: false, to: url
            )
        }
        #expect(try size(out) == size(expected))
        #expect(try size(out) != size(other))
    }
}

private func == (lhs: (left: Float, right: Float), rhs: (left: Float, right: Float)) -> Bool {
    lhs.left == rhs.left && lhs.right == rhs.right
}
