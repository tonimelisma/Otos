import AVFoundation
import CoreImage
import Foundation
import MediaMetadata
import Testing

/// Generated log clips: known scene reflectances encoded with each maker's published curve,
/// written as a ProRes 422 HQ movie and tagged the way the camera tags it.
///
/// The encoders here are the makers' forward formulas (scene-linear reflectance → curve
/// value), written independently of `LogConversion`'s inverse kernel, so a round trip
/// through both checks one against the other; the makers' own check values pin both.
nonisolated enum LogClipFixtures {
    /// How the generated movie names its log encoding.
    enum Tagging {
        /// Nothing names it, as a Panasonic, Fujifilm, Nikon, Canon or DJI clip.
        case untagged
        /// Apple's `LogTransferFunction` in the sample entry's `logs` box, written by
        /// AVFoundation itself: Apple Log (BT.2020) or Apple Log 2 (Apple Wide Gamut).
        case appleLog(wideGamut: Bool)
        /// Sony's non-real-time XML in a `meta` box (handler `nrtm`).
        case sony(gammaEquation: String, colorPrimaries: String)
    }

    static let patchWidth = 16
    static let height = 16

    /// Writes one patch per entry of `signals` (the decoded R′G′B′ each patch should read
    /// back as), left to right, and tags the movie.
    static func write(to url: URL, signals: [SIMD3<Float>], tagging: Tagging) async throws {
        let width = patchWidth * signals.count
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var color: [String: Any] = [AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        switch tagging {
        case let .appleLog(wideGamut):
            color[AVVideoLogTransferFunctionKey] = wideGamut ? AVVideoLogTransferFunction_AppleLog2 : AVVideoLogTransferFunction_AppleLog
            if !wideGamut {
                color[AVVideoColorPrimariesKey] = AVVideoColorPrimaries_ITU_R_2020
            }
        case .untagged, .sony:
            // A camera that has no log tag writes BT.709 or BT.2020 with a 709 transfer.
            color[AVVideoColorPrimariesKey] = AVVideoColorPrimaries_ITU_R_2020
            color[AVVideoTransferFunctionKey] = AVVideoTransferFunction_ITU_R_709_2
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422HQ, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: color,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let buffer = try frame(width: width, signals: signals, color: color, adaptor: adaptor)
        for index in 0 ..< 2 {
            while !input.isReadyForMoreMediaData {
                // time: poll — the writer reports readiness only through this flag here.
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
        if case let .sony(gammaEquation, colorPrimaries) = tagging {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: sonyNRTMMetaBox(gammaEquation: gammaEquation, colorPrimaries: colorPrimaries))
            try handle.close()
        }
    }

    private static func frame(
        width: Int,
        signals: [SIMD3<Float>],
        color: [String: Any],
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws -> CVPixelBuffer {
        let pool = try #require(adaptor.pixelBufferPool)
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        let buffer = try #require(made)
        let attachments: [(String, CFString?)] = [
            (AVVideoYCbCrMatrixKey, kCVImageBufferYCbCrMatrixKey),
            (AVVideoColorPrimariesKey, kCVImageBufferColorPrimariesKey),
            (AVVideoTransferFunctionKey, kCVImageBufferTransferFunctionKey),
            (AVVideoLogTransferFunctionKey, kCVImageBufferLogTransferFunctionKey),
        ]
        for (setting, key) in attachments {
            if let key, let value = color[setting] {
                CVBufferSetAttachment(buffer, key, value as CFTypeRef, .shouldPropagate)
            }
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: Float16.self)
        let row = CVPixelBufferGetBytesPerRow(buffer) / MemoryLayout<Float16>.size
        for y in 0 ..< height {
            for x in 0 ..< width {
                let signal = signals[x / patchWidth]
                let pixel = base + y * row + x * 4
                pixel[0] = Float16(signal.x)
                pixel[1] = Float16(signal.y)
                pixel[2] = Float16(signal.z)
                pixel[3] = 1
            }
        }
        return buffer
    }

    /// A top-level `meta` box as Sony writes its XAVC non-real-time metadata, holding only
    /// the two picture-profile items.
    static func sonyNRTMMetaBox(gammaEquation: String, colorPrimaries: String) -> Data {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20">
        <AcquisitionRecord><Group name="CameraUnitMetadataSet">
        <Item name="CaptureGammaEquation" value="\(gammaEquation)"/>
        <Item name="CaptureColorPrimaries" value="\(colorPrimaries)"/>
        </Group></AcquisitionRecord>
        </NonRealTimeMeta>
        """
        let handler = box("hdlr", Data(count: 8) + Data("nrtm".utf8) + Data(count: 13))
        return box("meta", Data(count: 4) + handler + box("xml ", Data(count: 4) + Data(xml.utf8)))
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        var size = UInt32(8 + payload.count).bigEndian
        return Data(bytes: &size, count: 4) + Data(type.utf8) + payload
    }

    /// The first frame of `url` as Core Image hands a decoded frame to a video composition,
    /// and the file's `FullRangeVideo`.
    ///
    /// The read runs on a queue of its own. `AVAssetReader` blocks the thread that reads —
    /// its output provider's `next()` too, which reads on its caller's executor — and on a
    /// 3-core runner a blocked cooperative thread starves the pool other tests need
    /// (`docs/research/2026-11-25-ci-runner-cooperative-pool-deadlock.md`): two of these
    /// reads beside one Vision request hung CI's shard. The reader is not `Sendable`, so it is
    /// made under the queue's executor preference, where the read then runs.
    @concurrent
    static func firstFrame(of url: URL) async throws -> (frame: CIImage, fullRange: Bool) {
        try await withTaskExecutorPreference(DispatchSerialQueue(label: "net.melisma.Otos.tests.logClipReader")) {
            let asset = AVURLAsset(url: url)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let description = try #require(try await track.load(.formatDescriptions).first)
            let fullRange = (CMFormatDescriptionGetExtension(
                description, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo
            ) as? Bool) ?? false
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
            ])
            let provider = reader.outputProvider(for: output)
            try reader.start()
            let sample = try #require(try await provider.next())
            let image = sample.withUnsafeSampleBuffer { buffer -> CIImage? in
                CMSampleBufferGetImageBuffer(buffer).map { CIImage(cvPixelBuffer: $0) }
            }
            return try (#require(image), fullRange)
        }
    }

    /// The HLG signal of the centre pixel of each patch of `image`, as the composition's HLG
    /// output would encode it.
    static func hlgPatches(_ image: CIImage, count: Int) -> [SIMD3<Float>] {
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAf])
        let width = patchWidth * count
        var line = [Float](repeating: 0, count: width * 4)
        let space = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        context.render(
            image, toBitmap: &line, rowBytes: width * 16,
            bounds: CGRect(x: 0, y: height / 2, width: width, height: 1),
            format: .RGBAf, colorSpace: space
        )
        return (0 ..< count).map { patch in
            let x = (patch * patchWidth + patchWidth / 2) * 4
            return SIMD3(line[x], line[x + 1], line[x + 2])
        }
    }
}

/// The makers' forward curves, scene-linear reflectance (0.18 = an 18% grey card) to the
/// value each maker writes the curve in (its stored 10-bit code over 1023; Apple's
/// normalised signal). Constants as each maker's document prints them (research
/// 2026-11-29).
nonisolated enum MakerLogCurves {
    static func encode(_ curve: LogCurve, _ reflectance: Double) -> Double {
        let x = reflectance
        switch curve {
        case .sLog2:
            let s = x / 0.9 * 155 / 219
            let full = s >= 0 ? 0.432699 * log10(s + 0.037584) + 0.616596 + 0.03 : s * 5 + 0.030001222851889303
            return (876 * full + 64) / 1023
        case .sLog3:
            return x >= 0.01125
                ? (420 + log10((x + 0.01) / (0.18 + 0.01)) * 261.5) / 1023
                : (x * (171.2102946929 - 95) / 0.01125 + 95) / 1023
        case .canonLog:
            let s = x / 0.9
            let full = s < 0 ? -(0.529136 * log10(-s * 10.1596 + 1)) + 0.0730597 : 0.529136 * log10(10.1596 * s + 1) + 0.0730597
            return (876 * full + 64) / 1023
        case .canonLog2:
            let s = x / 0.9
            let full = s < 0 ? -(0.281863093 * log10(-s * 87.09937546 + 1)) + 0.035388128 : 0.281863093 * log10(s * 87.09937546 + 1) + 0.035388128
            return (876 * full + 64) / 1023
        case .canonLog3:
            let s = x / 0.9
            let full: Double = if s < -0.014 {
                -0.42889912 * log10(-s * 14.98325 + 1) + 0.07623209
            } else if s <= 0.014 {
                2.3069815 * s + 0.073059361
            } else {
                0.42889912 * log10(s * 14.98325 + 1) + 0.069886632
            }
            return (876 * full + 64) / 1023
        case .vLog:
            return x < 0.01 ? 5.6 * x + 0.125 : 0.241514 * log10(x + 0.00873) + 0.598206
        case .fLog:
            return x >= 0.00089 ? 0.344676 * log10(0.555556 * x + 0.009468) + 0.790453 : 8.735631 * x + 0.092864
        case .fLog2:
            return x >= 0.000889 ? 0.245281 * log10(5.555556 * x + 0.064829) + 0.384316 : 8.799461 * x + 0.092864
        case .nLog:
            return (x < 0.328 ? 650 * pow(x + 0.0075, 1.0 / 3.0) : 150 * log(x) + 619) / 1023
        case .dLog:
            return x <= 0.0078 ? 6.025 * x + 0.0929 : log10(x * 0.9892 + 0.0108) * 0.256663 + 0.584555
        case .appleLog:
            let r0 = -0.05641088, rt = 0.01, c = 47.28711236
            let beta = 0.00964052, gamma = 0.08550479, delta = 0.69336945
            if x >= rt {
                return gamma * log2(x + beta) + delta
            }
            if x >= r0 {
                return c * (x - r0) * (x - r0)
            }
            return 0
        }
    }

    /// The decoded R′G′B′ that carries curve value `value` in a file of the given range.
    static func signal(_ curve: LogCurve, value: Double, fullRange: Bool) -> Double {
        curve == .appleLog || fullRange ? value : (value * 1023 - 64) / 876
    }
}
