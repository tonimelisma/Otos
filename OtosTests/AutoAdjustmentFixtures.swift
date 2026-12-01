import AVFoundation
import CoreImage
import Foundation
@testable import OtosKit

/// Generated pictures and clips for Auto's tests: a smooth scene whose luminance has chosen
/// values at `LuminanceProfile.percentiles`, with gently varying color, so a test can say exactly how
/// dark or bright its subject is.
nonisolated enum AutoAdjustmentFixtures {
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// A scene in linear extended sRGB (1.0 at reference white) whose luminance, in stops, is
    /// `stops` at `LuminanceProfile.percentiles`; `seed` moves its pattern, as a clip's frames move.
    static func scene(stops: [Double], width: Int = 320, height: Int = 200, seed: Double = 0) -> CIImage {
        var field = [Double](repeating: 0, count: width * height)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let u = Double(x) / Double(width), v = Double(y) / Double(height)
                var value = 1.5 * v
                for k in 1 ... 6 {
                    let frequency = Double(k) * 1.7
                    value += sin(frequency * 6.28 * u + seed * Double(k) + cos(frequency * 3.1 * v + Double(k))) / Double(k)
                }
                field[y * width + x] = value
            }
        }
        let order = field.indices.sorted { field[$0] < field[$1] }
        let ranks = [0.0] + LuminanceProfile.percentiles + [1.0]
        let levels = [stops[0] - 1] + stops + [stops[stops.count - 1] + 0.1]
        var pixels = [Float](repeating: 1, count: width * height * 4)
        for (rank, index) in order.enumerated() {
            let quantile = (Double(rank) + 0.5) / Double(order.count)
            var slot = 0
            while slot < ranks.count - 2, quantile > ranks[slot + 1] {
                slot += 1
            }
            let along = (quantile - ranks[slot]) / (ranks[slot + 1] - ranks[slot])
            let luminance = pow(2, levels[slot] + along * (levels[slot + 1] - levels[slot]))
            let hue = field[index] * 2
            var red = 1 + 0.25 * cos(hue), green = 1 + 0.25 * cos(hue - 2.1), blue = 1 + 0.25 * cos(hue + 2.1)
            let own = 0.2126 * red + 0.7152 * green + 0.0722 * blue
            red *= luminance / own
            green *= luminance / own
            blue *= luminance / own
            pixels[index * 4] = Float(red)
            pixels[index * 4 + 1] = Float(green)
            pixels[index * 4 + 2] = Float(blue)
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }

    /// Writes `scene(stops:)` as an sRGB JPEG, a still Auto reads as the edit pane opens it.
    static func writeJPEG(to url: URL, stops: [Double]) throws {
        let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        let image = scene(stops: stops, width: 192, height: 128)
        try context.writeJPEGRepresentation(of: image, to: url, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    /// An SDR scene a stop and a half under: its midtones dark, its brightest well short of white.
    static let underexposedStops = [-9.5, -8.0, -5.0, -3.6, -2.8, -2.0, -1.6, -1.4]
    /// A daylight scene from a camera whose HLG puts it about 2.6 stops below iPhone video.
    static let cameraDaylightStops = [-10.5, -9.0, -6.0, -4.0, -2.6, -1.3, -0.7, -0.4]
    /// A night street: dark everywhere but its lamps, in the brightest half percent.
    static let nightStreetStops = [-13.0, -12.0, -10.0, -8.5, -7.5, -5.5, -1.0, 1.5]

    /// Writes a clip of `frames` frames of `scene(stops:)` at 12 frames a second: HEVC 10-bit
    /// HLG (BT.2020) without Dolby Vision, as a camera records it, when `hlg`, else H.264 SDR
    /// (BT.709).
    static func writeClip(to url: URL, stops: [Double], hlg: Bool, frames: Int = 12) async throws {
        let width = 160, height = 100
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let color: [String: String] = hlg
            ? [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
               AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
               AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
            : [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
               AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
               AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        var settings: [String: Any] = [
            AVVideoCodecKey: hlg ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: color,
        ]
        if hlg {
            // As a camera writes HLG: Apple's encoder would add Dolby Vision by default, which
            // marks a clip as graded for HDR display (ADR 0068).
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
                kVTCompressionPropertyKey_HDRMetadataInsertionMode as String: kVTHDRMetadataInsertionMode_None as String,
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let format = hlg ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        let space = CGColorSpace(name: hlg ? CGColorSpace.itur_2100_HLG : CGColorSpace.itur_709)!
        for frame in 0 ..< frames {
            await waitUntilReady(input)
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer
            else { throw CocoaError(.fileWriteUnknown) }
            context.render(
                scene(stops: stops, width: width, height: height, seed: Double(frame) * 0.15),
                to: buffer,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                colorSpace: space
            )
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 12))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
    }

    /// The writer takes frames as fast as it encodes them; it says when it can take the next
    /// by `isReadyForMoreMediaData`, which has no notification of its own, so the wait polls.
    private static func waitUntilReady(_ input: AVAssetWriterInput) async {
        while !input.isReadyForMoreMediaData {
            // time: poll — AVAssetWriterInput's readiness has no async signal to await.
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// A stand-in for a RAW's pipeline, which the tests cannot make (ImageIO writes no DNG):
    /// exposure as a gain whose highlights roll off, as a RAW developer's do, and white balance
    /// as channel gains whose strength differs from a still's, so the fit's emulated stage cannot
    /// be exact and its pipeline stage has to measure.
    static func develop(_ scene: CIImage, asShot: (temperature: Double, tint: Double)) -> (EditRecipe) -> CIImage {
        { recipe in
            let mireds = 1_000_000 / asShot.temperature - 1_000_000 / (recipe.temperature ?? asShot.temperature)
            let tint = (recipe.tint ?? asShot.tint) - asShot.tint
            let gain = pow(2, recipe.exposure)
            let matrix = CIFilter.colorMatrix()
            matrix.inputImage = scene
            matrix.rVector = CIVector(x: gain * exp(-0.012 * mireds - 0.004 * tint), y: 0, z: 0, w: 0)
            matrix.gVector = CIVector(x: 0, y: gain * exp(-0.006 * tint), z: 0, w: 0)
            matrix.bVector = CIVector(x: 0, y: 0, z: gain * exp(0.012 * mireds - 0.004 * tint), w: 0)
            // Highlights roll off toward 1.2 rather than running on: x / (1 + x / 1.2).
            let rolloff = CIFilter.colorCurves()
            let samples = 512
            var data = [Float]()
            for index in 0 ..< samples {
                let x = 4 * Float(index) / Float(samples - 1)
                let y = x / (1 + x / 1.2)
                data += [y, y, y]
            }
            rolloff.inputImage = matrix.outputImage
            rolloff.curvesData = data.withUnsafeBytes { Data($0) }
            rolloff.curvesDomain = CIVector(x: 0, y: 4)
            rolloff.colorSpace = linear
            return (rolloff.outputImage ?? scene).cropped(to: scene.extent)
        }
    }
}
