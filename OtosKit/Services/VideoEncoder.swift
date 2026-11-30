import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Video encoder guide
///
/// An edited video's export or hand-off re-encodes its video track, drawn through its edit
/// (`VideoEditComposition`), in the source's own format (issue #7, ADR 0069): one pass of
/// `AVAssetReader` (the composition's frames) into `AVAssetWriter` (the encoder), writing a
/// movie of the video alone, which `MediaFileWriter` then puts in the source's container in
/// place of its video track.
///
/// - **Format** (`VideoEncodingFormat.matching`): the source's codec family where Apple has
///   an encoder — HEVC stays HEVC at its bit depth and chroma (4:2:2 stays 4:2:2), H.264
///   stays H.264, ProRes keeps its flavour; HDR or 10-bit H.264 and anything else becomes
///   HEVC, at 10 bits when the source has more than 8 or the picture is HDR. The colour is
///   the composition's: the source's own, or HLG BT.2020 for a converted log clip.
/// - **Bitrate** (`VideoBitrate`): the source's, scaled by the share of its pixels the edit
///   keeps (docs/research/2026-11-29-edited-video-bitrate.md). ProRes takes none.
/// - **Dolby Vision**: the encoder's own insertion is off, because it writes none for 4:2:2;
///   `DolbyVisionExport` adds the metadata to the encoded samples afterwards, from one decode
///   of the encoded video, the same way for every chroma format and as for an unedited clip
///   (AVFoundation generates no metadata for a custom compositor's frames).
///
/// The reader blocks its thread inside `copyNextSampleBuffer` while a frame is composed, for
/// the whole pass: minutes for a long 4K video. The pass therefore runs on a queue of its own,
/// never on one of the cooperative pool's few threads (docs/lessons.md). A custom
/// compositor's frames never reach `outputProvider(for:)`'s provider, so the synchronous
/// read is the one that works, and its buffers go to the writer's synchronous `append`.
/// Progress reports seconds encoded; cancellation stops at the next frame.
nonisolated enum VideoEncoder {
    /// The label of the queue each encode runs on.
    static let queueLabel = "net.melisma.Otos.video.encode"

    /// What the pass encoded: when its first frame shows, in the source's movie time.
    struct Encoded: Sendable {
        let firstFrame: CMTime
    }

    enum EncodeError: Error, Equatable {
        case noFrames
        /// The encoded track holds fewer or more frames than the source's range: a pipeline
        /// that lost frames, never written as if it were the video.
        case framesMissing(expected: Int, written: Int)
        case readerFailed(String)
        case writerFailed(String)
    }

    /// Encodes `timeRange` of `source`'s video, drawn by `composition`, in `format`, into a
    /// movie of `format.fileType` at `url`. `expectedFrames` is how many of the source's
    /// frames the range holds, when the caller knows: the encoded track must hold as many.
    /// `progress` hears the seconds encoded.
    @concurrent
    static func encode(
        _ source: URL,
        composition: AVVideoComposition,
        timeRange: CMTimeRange,
        format: VideoEncodingFormat,
        expectedFrames: Int?,
        to url: URL,
        progress: @escaping @Sendable (ExportItemProgress) -> Void
    ) async throws -> Encoded {
        let queue = DispatchQueue(label: queueLabel, qos: .utility)
        return try await withTaskExecutorPreference(queue) {
            try await run(
                source, composition: composition, timeRange: timeRange, format: format, expectedFrames: expectedFrames,
                to: url, progress: progress
            )
        }
    }

    private static func run(
        _ source: URL,
        composition: AVVideoComposition,
        timeRange: CMTimeRange,
        format: VideoEncodingFormat,
        expectedFrames: Int?,
        to url: URL,
        progress: @Sendable (ExportItemProgress) -> Void
    ) async throws -> Encoded {
        let asset = AVURLAsset(url: source)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoEditComposition.CompositionError.noVideoTrack
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: format.pixelFormat,
        ])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        // AVFoundation raises rather than throws for an output or input it cannot take.
        guard reader.canAdd(output) else {
            throw EncodeError.readerFailed("cannot add the composition's output")
        }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: url, fileType: format.fileType)
        guard writer.canApply(outputSettings: format.outputSettings, forMediaType: .video) else {
            throw EncodeError.writerFailed("cannot encode \(format.codec.rawValue) in \(format.fileType.rawValue)")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: format.outputSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw EncodeError.writerFailed("cannot add the video input")
        }
        writer.add(input)
        guard reader.startReading() else {
            throw EncodeError.readerFailed(String(describing: reader.error))
        }
        defer {
            reader.cancelReading()
        }
        guard writer.startWriting() else {
            throw writer.error ?? EncodeError.writerFailed(String(describing: writer.status))
        }
        let duration = timeRange.duration.seconds
        var firstFrame: CMTime?
        var lastFrame: CMTime?
        var framesRead = 0
        var reportedSecond = -1
        do {
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                framesRead += 1
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                lastFrame = time
                if firstFrame == nil {
                    firstFrame = time
                    writer.startSession(atSourceTime: time)
                }
                try await waitUntilReady(input, of: writer)
                guard input.append(sample) else {
                    throw writer.error ?? EncodeError.writerFailed(String(describing: writer.status))
                }
                let processed = (time - timeRange.start).seconds
                if Int(processed) > reportedSecond {
                    reportedSecond = Int(processed)
                    progress(ExportItemProgress(work: .encoding, processedSeconds: max(0, processed), durationSeconds: duration))
                }
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        guard reader.status == .completed else {
            writer.cancelWriting()
            throw EncodeError.readerFailed(String(describing: reader.error))
        }
        guard let firstFrame else {
            writer.cancelWriting()
            throw EncodeError.noFrames
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: timeRange.end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error.map { MediaFileWriter.isDiskFull($0) ? MediaFileWriter.WriteError.outOfSpace : $0 }
                ?? EncodeError.writerFailed(String(describing: writer.status))
        }
        let written = try writtenFrames(url)
        // Each stage's count, so a frame lost on the way says where: the composition's reader,
        // or the encoder.
        OtosLog.mediaIO.noticeOperation("video.encode", phase: "finish", fields: [
            "path": source.path(percentEncoded: false),
            "framesRead": "\(framesRead)", "framesWritten": "\(written)",
            "framesExpected": expectedFrames.map(String.init) ?? "unknown",
            "firstFrame": "\(firstFrame.seconds)", "lastFrame": "\(lastFrame?.seconds ?? .nan)",
            "rangeEnd": "\(timeRange.end.seconds)",
        ])
        if let expectedFrames, written != expectedFrames {
            OtosLog.mediaIO.errorOperation("video.encode", phase: "framesMissing", fields: [
                "path": source.path(percentEncoded: false),
                "framesExpected": "\(expectedFrames)", "framesWritten": "\(written)",
            ])
            MediaFileWriter.removeScratch(url)
            throw EncodeError.framesMissing(expected: expectedFrames, written: written)
        }
        progress(ExportItemProgress(work: .encoding, processedSeconds: duration, durationSeconds: duration))
        return Encoded(firstFrame: firstFrame)
    }

    /// How many samples the encoded movie's video track holds.
    private static func writtenFrames(_ url: URL) throws -> Int {
        let movie = try MovieContainer(contentsOf: url)
        guard let index = try movie.videoTrackIndex() else {
            throw EncodeError.writerFailed("the encoded movie has no video track")
        }
        return movie.tracks[index].sampleCount
    }

    /// Waits until the encoder takes another frame. It reports that only through
    /// `isReadyForMoreMediaData`: its callback API would need the reader inside a `@Sendable`
    /// closure, and its receiver API takes a sample buffer the reader's region still holds.
    /// A writer that failed never becomes ready, so its error ends the wait.
    private static func waitUntilReady(_ input: AVAssetWriterInput, of writer: AVAssetWriter) async throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else {
                throw writer.error ?? EncodeError.writerFailed(String(describing: writer.status))
            }
            // time: poll — the encoder reports readiness only through this flag here.
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// The encoding an edited video is written in, chosen from its source (ADR 0069).
nonisolated struct VideoEncodingFormat: Equatable, Sendable {
    let codec: AVVideoCodecType
    /// VideoToolbox's profile, for HEVC and H.264.
    let profile: String?
    /// The pixel format the composition's frames are handed to the encoder in.
    let pixelFormat: OSType
    let size: CGSize
    let frameRate: Float
    let colorPrimaries: String?
    let transferFunction: String?
    let yCbCrMatrix: String?
    /// The target average bitrate; nil for ProRes, whose flavour sets its rate.
    let bitsPerSecond: Int?
    let fileType: AVFileType

    /// What the encoder needs to know of a source's video, read from AVFoundation's format
    /// description.
    struct Source: Equatable, Sendable {
        let codec: FourCharCode
        let bitsPerComponent: Int
        /// `hvcC`'s `chroma_format_idc`: 1 is 4:2:0, 2 is 4:2:2, 3 is 4:4:4; 1 for codecs
        /// without one.
        let chromaFormat: Int
        let fullRange: Bool
        let bitsPerSecond: Int
        let frameRate: Float
        /// The source's frame as displayed, which the bitrate scales from.
        let uprightSize: CGSize

        /// The whole file's rate, which bounds the video's from above, for a track AVFoundation
        /// reports no rate for.
        private static func fileBitsPerSecond(_ track: AVAssetTrack, seconds: Double) throws -> Int {
            guard let url = (track.asset as? AVURLAsset)?.url, seconds > 0 else {
                throw VideoEditComposition.CompositionError.noVideoTrack
            }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            return Int(Double(size) * 8 / seconds)
        }

        static func read(_ track: AVAssetTrack, facts: VideoTrackFacts) async throws -> Source {
            let (formats, rate, fps, range) = try await track.load(
                .formatDescriptions, .estimatedDataRate, .nominalFrameRate, .timeRange
            )
            guard let format = formats.first else {
                throw VideoEditComposition.CompositionError.noVideoTrack
            }
            let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
            let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
            // HEVCDecoderConfigurationRecord: chroma_format_idc is the low 2 bits of byte 16,
            // bitDepthLumaMinus8 the low 3 of byte 17.
            let hevc = atoms["hvcC"] as? Data
            let chroma = hevc.flatMap { $0.count > 16 ? Int($0[$0.startIndex + 16] & 0x03) : nil } ?? 1
            let hevcBits = hevc.flatMap { $0.count > 17 ? Int($0[$0.startIndex + 17] & 0x07) + 8 : nil }
            let bitsPerSecond = try rate > 0 ? Int(rate) : fileBitsPerSecond(track, seconds: range.duration.seconds)
            return Source(
                codec: CMFormatDescriptionGetMediaSubType(format),
                bitsPerComponent: extensions[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int ?? hevcBits ?? 8,
                chromaFormat: chroma,
                fullRange: facts.fullRange,
                bitsPerSecond: bitsPerSecond,
                frameRate: fps,
                uprightSize: facts.uprightSize
            )
        }
    }

    private static let proResCodecs: [FourCharCode: AVVideoCodecType] = [
        kCMVideoCodecType_AppleProRes422: .proRes422,
        kCMVideoCodecType_AppleProRes422HQ: .proRes422HQ,
        kCMVideoCodecType_AppleProRes422LT: .proRes422LT,
        kCMVideoCodecType_AppleProRes422Proxy: .proRes422Proxy,
        kCMVideoCodecType_AppleProRes4444: .proRes4444,
        kCMVideoCodecType_AppleProRes4444XQ: AVVideoCodecType(rawValue: "ap4x"),
    ]

    /// The encoding for `source` drawn by `composition`, in a movie of `fileType`.
    static func matching(_ source: Source, composition: AVVideoComposition, fileType: AVFileType) -> VideoEncodingFormat {
        let transfer = composition.colorTransferFunction
        let hdr = transfer == AVVideoTransferFunction_ITU_R_2100_HLG || transfer == AVVideoTransferFunction_SMPTE_ST_2084_PQ
        let tenBit = hdr || source.bitsPerComponent > 8
        let size = composition.renderSize
        let bitrate = VideoBitrate.target(
            sourceBitsPerSecond: source.bitsPerSecond, sourceSize: source.uprightSize, outputSize: size
        )
        func format(
            fileType: AVFileType = fileType, _ codec: AVVideoCodecType, profile: String?, pixelFormat: OSType, bitrate: Int?
        ) -> VideoEncodingFormat {
            VideoEncodingFormat(
                codec: codec, profile: profile, pixelFormat: pixelFormat, size: size, frameRate: source.frameRate,
                colorPrimaries: composition.colorPrimaries, transferFunction: transfer,
                yCbCrMatrix: composition.colorYCbCrMatrix, bitsPerSecond: bitrate, fileType: fileType
            )
        }
        if let proRes = proResCodecs[source.codec] {
            let fourFourFour = proRes == .proRes4444 || proRes.rawValue == "ap4x"
            // MPEG-4 cannot carry ProRes: it is written in QuickTime.
            return format(fileType: .mov,
                          proRes, profile: nil,
                          pixelFormat: fourFourFour ? kCVPixelFormatType_4444AYpCbCr16 : kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                          bitrate: nil)
        }
        if source.codec == kCMVideoCodecType_H264, !tenBit {
            return format(
                .h264, profile: AVVideoProfileLevelH264HighAutoLevel,
                pixelFormat: source.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                bitrate: bitrate
            )
        }
        let fourTwoTwo = source.codec == kCMVideoCodecType_HEVC && source.chromaFormat == 2
        let profile: CFString
        let pixelFormat: OSType
        if fourTwoTwo {
            profile = kVTProfileLevel_HEVC_Main42210_AutoLevel
            pixelFormat = source.fullRange ? kCVPixelFormatType_422YpCbCr10BiPlanarFullRange : kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        } else if tenBit {
            profile = kVTProfileLevel_HEVC_Main10_AutoLevel
            pixelFormat = source.fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        } else {
            profile = kVTProfileLevel_HEVC_Main_AutoLevel
            pixelFormat = source.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        return format(.hevc, profile: profile as String, pixelFormat: pixelFormat, bitrate: bitrate)
    }

    /// `AVAssetWriterInput`'s output settings for this encoding. ProRes takes no compression
    /// properties: its flavour sets them, and an encoder may refuse any it does not know
    /// (CI's runner raised on an expected frame rate for ProRes 422 HQ).
    var outputSettings: [String: Any] {
        var settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ]
        if codec == .hevc || codec == .h264 {
            var compression: [String: Any] = [AVVideoExpectedSourceFrameRateKey: max(1, Int(frameRate.rounded()))]
            if let profile {
                compression[AVVideoProfileLevelKey] = profile
            }
            if let bitsPerSecond {
                compression[AVVideoAverageBitRateKey] = bitsPerSecond
            }
            if codec == .hevc {
                // Dolby Vision is added after the encode, for every chroma format alike.
                compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_None
            }
            settings[AVVideoCompressionPropertiesKey] = compression
        }
        if let colorPrimaries, let transferFunction, let yCbCrMatrix {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: colorPrimaries,
                AVVideoTransferFunctionKey: transferFunction,
                AVVideoYCbCrMatrixKey: yCbCrMatrix,
            ]
        }
        return settings
    }

    /// The bytes the encode is expected to write for `seconds`: the target rate, with the
    /// encoder's measured overshoot; for ProRes, which has no target, an upper bound of its
    /// flavour's published rate at this size.
    func estimatedBytes(seconds: Double) -> Int64 {
        let rate = bitsPerSecond.map { Double($0) * VideoBitrate.overshoot }
            ?? Double(size.width * size.height) * Double(frameRate) * VideoBitrate.proResBitsPerPixel
        return Int64((rate * seconds / 8).rounded(.up))
    }
}

/// The bitrate an edited video is encoded at (docs/research/2026-11-29-edited-video-bitrate.md):
/// the source's own rate, scaled by the share of its pixels the edit keeps. Measured on camera
/// HLG and SDR and on iPhone HLG, re-encoding at the source's rate keeps PSNR-Y near 48 dB
/// and SSIM-Y above 0.99, at the knee of the quality curve, and a crop given its share of the
/// rate comes out no worse than the whole frame.
nonisolated enum VideoBitrate {
    /// A bound on how far the encoder exceeds its target over a clip: it was measured at most
    /// 5% over.
    static let overshoot = 1.1
    /// ProRes 4444 XQ, the highest flavour, is about 1.7 Gbit/s at 4096×2160 and 30 fps
    /// (Apple's ProRes white paper): under 7 bits a pixel.
    static let proResBitsPerPixel = 7.0

    static func target(sourceBitsPerSecond: Int, sourceSize: CGSize, outputSize: CGSize) -> Int {
        let sourcePixels = max(1, sourceSize.width * sourceSize.height)
        return Int((Double(sourceBitsPerSecond) * outputSize.width * outputSize.height / sourcePixels).rounded())
    }
}
