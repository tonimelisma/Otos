import Accelerate
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal

/// Gain map guide (ADR 0087)
///
/// An HDR still in Otos is what an iPhone's is: the SDR picture every screen can show, and a
/// gray map of how much brighter each part of it is in HDR. The SDR picture is never changed by
/// having a map, so a screen, an app or a setting without HDR shows exactly what it would show
/// of an SDR photo; HDR is that picture times the map.
///
/// `GainMap` is the map in memory: 8-bit gray, the picture's own size for a RAW, as Core Image
/// writes one, and half its width and height for a file that is HDR itself, as an iPhone's is, and
/// in every HEIC copied, shared or converted from a RAW (ADR 0098); 0 for no gain and 255 for
/// `headroom`, evenly spaced in stops between. It is the
/// one form every owner passes on: `ImageRenderer` makes it, `ThumbnailStore` keeps it in a
/// preview, `MediaFileWriter` writes it into an export, and `DisplayImage` multiplies it out
/// for a layer.
///
/// In a file it is an auxiliary image of the picture's, in up to two encodings (`FileForm`):
/// ISO 21496-1's, which current systems read, and Apple's own from before it, which is all
/// that iOS 17 and macOS 14 read. An iPhone writes both, and so does an export.
nonisolated struct GainMap: Equatable, Sendable {
    /// `width` bytes a row, `height` rows, from the top.
    let pixels: Data
    let width: Int
    let height: Int
    /// How many times reference white the map's 255 lifts white to: above 1.
    let headroom: Float

    /// The stops 255 stands for.
    var stops: Float {
        log2(headroom)
    }

    /// Nil when the sizes and the bytes disagree, or the headroom says there is no HDR.
    init?(pixels: Data, width: Int, height: Int, headroom: Float) {
        guard width > 0, height > 0, pixels.count == width * height, headroom > 1, headroom.isFinite else { return nil }
        self.pixels = pixels
        self.width = width
        self.height = height
        self.headroom = headroom
    }

    /// The size of the map of a `width` × `height` picture that is HDR itself: half of it each
    /// way, as an iPhone's.
    static func size(forWidth width: Int, height: Int) -> (width: Int, height: Int) {
        (max(1, (width + 1) / 2), max(1, (height + 1) / 2))
    }

    // MARK: - Core Image

    /// Renders `gain` — a gray image of stops over the map's 255, 0…1 — as the map of a
    /// `width` × `height` picture, whatever size `gain` is. Nil when nothing in it is brighter
    /// in HDR than in SDR: a map that does nothing is not kept.
    static func rendered(_ gain: CIImage, forWidth width: Int, height: Int, headroom: Float, context: CIContext) throws -> GainMap? {
        let size = size(forWidth: width, height: height)
        let placed = gain.resampled(toWidth: size.width, height: size.height)
        var pixels = Data(count: size.width * size.height)
        try pixels.withUnsafeMutableBytes { buffer in
            let destination = CIRenderDestination(
                bitmapData: buffer.baseAddress!, width: size.width, height: size.height, bytesPerRow: size.width, format: .R8
            )
            // The map's values are stops, not light: nothing converts them.
            destination.colorSpace = nil
            let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            _ = try context.startTask(toRender: placed, from: bounds, to: destination, at: .zero).waitUntilCompleted()
        }
        guard pixels.contains(where: { $0 > 1 }) else { return nil }
        return GainMap(pixels: pixels, width: size.width, height: size.height, headroom: headroom)
    }

    /// The stops `measured` is handed its gain over: past any light a develop holds, and at 16
    /// bits a step of it is 1/4096 of a stop.
    static let measuredStops: Float = 16
    /// A gain that never reaches this is no light: the SDR picture's rounding to 8 bits alone
    /// reads as up to 0.07 stops just above black (`HDRLook.recorded`'s floor bounds it).
    private static let leastStops: Float = 1.0 / 8

    /// Renders `gain` — a gray image of stops over `measuredStops`, 0…1 — as a map of its own
    /// size whose 255 is the brightest it gets, as Core Image makes one: a screen shows a photo
    /// by its headroom, so a headroom the photo never reaches would dim it. It is measured from
    /// the one render, since drawing a RAW's gain twice develops the RAW twice. Nil when there
    /// is no light in it.
    static func measured(_ gain: CIImage, context: CIContext) throws -> GainMap? {
        let bounds = gain.extent.integral
        let width = Int(bounds.width), height = Int(bounds.height)
        guard width > 0, height > 0 else { return nil }
        var stops = [UInt16](repeating: 0, count: width * height)
        try stops.withUnsafeMutableBytes { buffer in
            let destination = CIRenderDestination(
                bitmapData: buffer.baseAddress!, width: width, height: height, bytesPerRow: width * 2, format: .R16
            )
            // The map's values are stops, not light: nothing converts them.
            destination.colorSpace = nil
            _ = try context.startTask(toRender: gain, from: bounds, to: destination, at: .zero).waitUntilCompleted()
        }
        var pixels = Data(count: width * height)
        var row = [Float](repeating: 0, count: width)
        let count = vDSP_Length(width)
        let peak = stops.withUnsafeBufferPointer { stops in
            (0 ..< height).reduce(Float(0)) { peak, y in
                var highest: Float = 0
                vDSP_vfltu16(stops.baseAddress! + y * width, 1, &row, 1, count)
                vDSP_maxv(row, 1, &highest, count)
                return max(peak, highest)
            }
        }
        let peakStops = peak / 65535 * measuredStops
        guard peakStops > leastStops else { return nil }
        var scale = 255 / peak
        stops.withUnsafeBufferPointer { stops in
            pixels.withUnsafeMutableBytes { pixels in
                let pixels = pixels.assumingMemoryBound(to: UInt8.self).baseAddress!
                for y in 0 ..< height {
                    vDSP_vfltu16(stops.baseAddress! + y * width, 1, &row, 1, count)
                    vDSP_vsmul(row, 1, &scale, &row, 1, count)
                    vDSP_vfixru8(row, 1, pixels + y * width, 1, count)
                }
            }
        }
        return GainMap(pixels: pixels, width: width, height: height, headroom: exp2(peakStops))
    }

    /// The map as Core Image reads it, 0…1 in red, scaled over a `width` × `height` picture.
    func image(overWidth width: Int, height: Int) -> CIImage {
        CIImage(
            bitmapData: pixels, bytesPerRow: self.width, size: CGSize(width: self.width, height: self.height), format: .R8, colorSpace: nil
        ).resampled(toWidth: width, height: height)
    }

    // MARK: - In a file

    /// The two encodings of one map in a HEIC or JPEG.
    enum FileForm: CaseIterable, Sendable {
        /// ISO 21496-1: the map's own values, stops evenly spaced.
        case iso
        /// Apple's before it: the share of the way from 1 to the headroom, sRGB encoded.
        case apple

        var auxiliaryType: CFString {
            switch self {
            case .iso: kCGImageAuxiliaryDataTypeISOGainMap
            case .apple: kCGImageAuxiliaryDataTypeHDRGainMap
            }
        }
    }

    /// What the picture's own properties say for the `apple` form: a reader of it takes the
    /// headroom from an iPhone's maker notes 33 and 48, by Apple's published formula, and leaves
    /// the map alone without them.
    var makerNotes: [String: Double] {
        let stops = Double(stops)
        return ["33": 1, "48": stops < 2.3 ? (2.303 - stops) / 0.303 : max((3 - stops) / 70, 0)]
    }

    /// Adds the map to the picture last added to `destination`, in each of `forms`.
    func add(to destination: CGImageDestination, as forms: [FileForm]) {
        for form in forms {
            guard let metadata = metadata(form) else { continue }
            var info: [CFString: Any] = [
                kCGImageAuxiliaryDataInfoData: encoded(form) as CFData,
                kCGImageAuxiliaryDataInfoDataDescription: [
                    "PixelFormat": kCVPixelFormatType_OneComponent8, "Width": width, "Height": height, "BytesPerRow": width,
                ] as CFDictionary,
                kCGImageAuxiliaryDataInfoMetadata: metadata,
            ]
            if form == .iso, let space = CGColorSpace(name: CGColorSpace.displayP3_PQ) {
                info[kCGImageAuxiliaryDataInfoColorSpace] = space
            }
            CGImageDestinationAddAuxiliaryDataInfo(destination, form.auxiliaryType, info as CFDictionary)
        }
    }

    /// The map of a picture Otos stored (`ThumbnailStore`), as it was written; nil for a picture
    /// stored without one. Any other file's map is read by Core Image's HDR decode, which knows
    /// every maker's encoding.
    static func stored(in source: CGImageSource) -> GainMap? {
        guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any],
              let data = info[kCGImageAuxiliaryDataInfoData] as? Data,
              let description = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any],
              let width = description["Width"] as? Int, let height = description["Height"] as? Int,
              let rowBytes = description["BytesPerRow"] as? Int, width > 0, rowBytes >= width, data.count >= rowBytes * height,
              let held = info[kCGImageAuxiliaryDataInfoMetadata], CFGetTypeID(held as CFTypeRef) == CGImageMetadataGetTypeID()
        else {
            return nil
        }
        let metadata = held as! CGImageMetadata // swiftlint:disable:this force_cast
        guard let value = CGImageMetadataCopyStringValueWithPath(metadata, nil, "HDRToneMap:AlternateHeadroom" as CFString) as String?,
              let stops = Float(value)
        else {
            return nil
        }
        var pixels = Data(capacity: width * height)
        for row in 0 ..< height {
            let start = data.startIndex + row * rowBytes
            pixels.append(data[start ..< start + width])
        }
        return GainMap(pixels: pixels, width: width, height: height, headroom: exp2(stops))
    }

    private func encoded(_ form: FileForm) -> Data {
        switch form {
        case .iso:
            return pixels
        case .apple:
            let table = (0 ... 255).map { step -> UInt8 in
                let gain = exp2(Float(step) / 255 * stops)
                let share = (gain - 1) / (headroom - 1)
                let encoded = share <= 0.0031308 ? share * 12.92 : 1.055 * pow(share, 1 / 2.4) - 0.055
                return UInt8((min(max(encoded, 0), 1) * 255).rounded())
            }
            return Data(pixels.map { table[Int($0)] })
        }
    }

    private func metadata(_ form: FileForm) -> CGImageMetadata? {
        let properties = switch form {
        case .iso:
            """
            <rdf:Description rdf:about="" xmlns:HDRToneMap="http://ns.apple.com/HDRToneMap/1.0/">
            <HDRToneMap:Version>1</HDRToneMap:Version>
            <HDRToneMap:BaseHeadroom>0.000000</HDRToneMap:BaseHeadroom>
            <HDRToneMap:AlternateHeadroom>\(stops)</HDRToneMap:AlternateHeadroom>
            <HDRToneMap:ChannelMetadata><rdf:Seq><rdf:li rdf:parseType="Resource">
            <HDRToneMap:GainMapMin>0.000000</HDRToneMap:GainMapMin>
            <HDRToneMap:GainMapMax>\(stops)</HDRToneMap:GainMapMax>
            <HDRToneMap:Gamma>1.000000</HDRToneMap:Gamma>
            <HDRToneMap:BaseOffset>0.000000</HDRToneMap:BaseOffset>
            <HDRToneMap:AlternateOffset>0.000000</HDRToneMap:AlternateOffset>
            </rdf:li></rdf:Seq></HDRToneMap:ChannelMetadata>
            <HDRToneMap:BaseColorIsWorkingColor>True</HDRToneMap:BaseColorIsWorkingColor>
            </rdf:Description>
            """
        case .apple:
            """
            <rdf:Description rdf:about="" xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/">
            <HDRGainMap:HDRGainMapVersion>131072</HDRGainMap:HDRGainMapVersion>
            <HDRGainMap:HDRGainMapHeadroom>\(headroom)</HDRGainMap:HDRGainMapHeadroom>
            </rdf:Description>
            """
        }
        let packet = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        \(properties)
        </rdf:RDF></x:xmpmeta>
        """
        return CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData)
    }
}

extension CIImage {
    /// The image at `width` × `height` with its corner at the origin, its own edge held where
    /// the scale reaches past it.
    nonisolated func resampled(toWidth width: Int, height: Int) -> CIImage {
        let origin = transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        guard origin.extent.size != target.size, extent.width > 0, extent.height > 0 else { return origin }
        let scale = CGAffineTransform(scaleX: CGFloat(width) / extent.width, y: CGFloat(height) / extent.height)
        return origin.clampedToExtent().transformed(by: scale, highQualityDownsample: true).cropped(to: target)
    }
}

/// The HDR one render made of a photo: its gain, that it is SDR, or that the graphics processor
/// gave the work up, which says nothing of the photo.
nonisolated struct RenderedHDR: Sendable {
    /// The graphics processor timed out, ran out of memory or was reset. The same photo renders
    /// once it is free, so nothing may keep this as the photo being SDR.
    struct NotRendered: Error, Equatable, CustomStringConvertible {
        let code: Int

        /// Nil for an error that is about the photo itself.
        init?(_ error: any Error) {
            var next: NSError? = error as NSError
            while let error = next {
                if error.domain == MTLCommandBufferErrorDomain {
                    code = error.code
                    return
                }
                next = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            return nil
        }

        var description: String {
            "hdrNotRendered(\(MTLCommandBufferErrorDomain) \(code))"
        }
    }

    private let result: Result<GainMap?, NotRendered>

    static let sdr = RenderedHDR(nil)

    init(_ gain: GainMap?) {
        result = .success(gain)
    }

    init(_ failure: NotRendered) {
        result = .failure(failure)
    }

    /// What a screen shows now: nothing when the gain was not rendered.
    var shown: GainMap? {
        if case let .success(gain) = result {
            gain
        } else {
            nil
        }
    }

    /// Whether the photo's HDR is still to be rendered.
    var isOwed: Bool {
        if case .failure = result {
            true
        } else {
            false
        }
    }

    /// What a file written for good carries; throws when the gain was not rendered, so no
    /// file is written without the HDR its photo has.
    func kept() throws -> GainMap? {
        try result.get()
    }
}
