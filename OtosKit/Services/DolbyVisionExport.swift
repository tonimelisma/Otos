import AVFoundation
import CoreMedia
import Foundation

/// Dolby Vision export guide
///
/// An unedited HLG video's export carries Dolby Vision 8.4 metadata (issue 7, ADR 0067):
/// the file is the original byte for byte, plus one RPU NAL unit (type 62, header `7c 01`)
/// at the end of each video sample's access unit and a `dvvC` box (profile 8, base-layer
/// compatibility 4, HLG) beside `hvcC`. Nothing is re-encoded.
///
/// 1. **Eligible** (AVFoundation's format description, the platform's decode facts): one
///    HEVC video track, BT.2020 primaries with the HLG transfer function, and no Dolby
///    Vision configuration (`dvcC`, `dvvC`, `dvwC`) already. Anything else is
///    `notApplicable`, and the caller copies the original.
/// 2. **Structure** (`MovieContainer`): a container a rewrite keeps intact, or a typed
///    refusal, after which the caller copies the original and the refusal is logged.
/// 3. **Metadata** comes from Apple: the video is decoded once through a video composition
///    whose `perFrameHDRDisplayMetadataPolicy` is `.generate`, timed by the source track,
///    and each frame's `DolbyVisionRPUData` attachment is that frame's RPU. Frames arrive
///    in presentation order; the k-th earliest sample is the k-th frame, checked by count
///    and by timing. This is the long part — decoding 4K60 runs at about 0.45× real time —
///    so it reports progress by seconds decoded and stops at the first frame after its
///    task is cancelled.
/// 4. **Level** (`DolbyVisionLevel`): the lowest level of Dolby's table whose pixel rate,
///    width and bitrate cover the stream.
/// 5. **Write** (`MovieContainerWriter`): planned in full, so the caller checks free space
///    for the exact size, then streamed.
///
/// Stateless: everything is a value in, an outcome out, run in `@concurrent` work.
nonisolated enum DolbyVisionExport {
    enum Outcome: Equatable, Sendable {
        /// The file was written with Dolby Vision added.
        case written(samples: Int, level: Int)
        /// The video is not one Dolby Vision 8.4 applies to; nothing was written.
        case notApplicable(NotApplicable)
        /// The video holds something the rewrite would not keep or could not match;
        /// nothing was written.
        case refused(Refusal)
    }

    enum NotApplicable: String, Equatable, Sendable {
        case noVideoTrack
        case notHEVC
        case notHLG
        case alreadyDolbyVision
    }

    /// Why an eligible video is exported without Dolby Vision.
    enum Refusal: Error, Equatable, Sendable {
        /// The container holds a structure a rewrite would not keep intact.
        case container(MovieContainerRefusal)
        /// The sample entry is not `hvc1` or `hev1`, though AVFoundation read HEVC.
        case unexpectedSampleEntry(String)
        /// An edit list that reorders, repeats or speeds up media: frames would not follow
        /// the samples' presentation order.
        case unsupportedEditList
        case frameCountMismatch(samples: Int, frames: Int)
        case frameTimingMismatch
        /// Apple generated no metadata for a frame.
        case frameWithoutMetadata
        /// `hvcC` gives NAL units a length field too short for an RPU.
        case nalLengthTooShort
        /// The stream is beyond level 13 of Dolby's table.
        case beyondLevels

        /// The case as an `op=` field value.
        var diagnosticName: String {
            switch self {
            case let .container(refusal): refusal.diagnosticName
            case let .unexpectedSampleEntry(type): "unexpectedSampleEntry(\(type))"
            case .unsupportedEditList: "unsupportedEditList"
            case let .frameCountMismatch(samples, frames): "frameCountMismatch(samples:\(samples),frames:\(frames))"
            case .frameTimingMismatch: "frameTimingMismatch"
            case .frameWithoutMetadata: "frameWithoutMetadata"
            case .nalLengthTooShort: "nalLengthTooShort"
            case .beyondLevels: "beyondLevels"
            }
        }
    }

    /// The Dolby Vision configuration boxes; a source carrying any of them already has it.
    private static let configurationAtoms: Set<String> = ["dvcC", "dvvC", "dvwC"]
    /// The RPU NAL unit's header: `forbidden_zero_bit 0, nal_unit_type 62, layer 0, tid 1`.
    private static let rpuHeader = Data([0x7C, 0x01])

    /// Writes `original` with Dolby Vision added to `url`, or says why not. `requireRoom`
    /// is asked for the file's exact size before anything is written; `progress` hears the
    /// seconds decoded. Throws `CancellationError` when cancelled and any I/O error.
    @concurrent
    static func write(
        _ original: URL,
        to url: URL,
        requireRoom: @Sendable (Int64) throws -> Void,
        progress: @Sendable (ExportItemProgress) -> Void
    ) async throws -> Outcome {
        let start = ContinuousClock.now
        do {
            return try await rewrite(original, to: url, requireRoom: requireRoom, progress: progress, start: start)
        } catch is CancellationError {
            OtosLog.mediaIO.noticeOperation("export.dolbyVision", phase: "cancelled", fields: [
                "name": original.lastPathComponent, "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            throw CancellationError()
        }
    }

    private static func rewrite(
        _ original: URL,
        to url: URL,
        requireRoom: @Sendable (Int64) throws -> Void,
        progress: @Sendable (ExportItemProgress) -> Void,
        start: ContinuousClock.Instant
    ) async throws -> Outcome {
        let asset = AVURLAsset(url: original)
        let videos = try await asset.loadTracks(withMediaType: .video)
        guard let video = videos.first else {
            return skip(.noVideoTrack, original)
        }
        if let reason = try await notApplicable(video) {
            return skip(reason, original)
        }
        let plan: MovieContainerWriter.Plan
        let addition: Addition
        do {
            let container = try MovieContainer(contentsOf: original)
            guard let trackIndex = try container.videoTrackIndex() else {
                return skip(.noVideoTrack, original)
            }
            let track = container.tracks[trackIndex]
            guard track.hasSimpleTimeline else {
                throw Refusal.unsupportedEditList
            }
            OtosLog.mediaIO.noticeOperation("export.dolbyVision", phase: "start", fields: [
                "name": original.lastPathComponent, "samples": "\(track.sampleCount)",
            ])
            let frames = try await metadataFrames(asset: asset, video: video, timeRange: nil, progress: progress)
            addition = try self.addition(frames, to: track, samples: 0 ..< track.sampleCount, in: container)
            plan = try MovieContainerWriter.plan(container, MovieContainerWriter.Rewrite(
                tracks: container.tracks.indices.map { index in
                    index == trackIndex
                        ? MovieContainerWriter.Track(
                            source: .original(index: index), sampleSuffixes: addition.suffixes,
                            sampleEntryBoxes: addition.entryBoxes
                        )
                        : MovieContainerWriter.Track(source: .original(index: index))
                }
            ))
        } catch let refusal as MovieContainerRefusal {
            return refuse(.container(refusal), original)
        } catch let refusal as Refusal {
            return refuse(refusal, original)
        }
        try requireRoom(Int64(plan.outputSize))
        try await MovieContainerWriter.write(plan, to: url)
        OtosLog.mediaIO.noticeOperation("export.dolbyVision", phase: "finish", fields: [
            "name": original.lastPathComponent,
            "samples": "\(addition.suffixes.count)",
            "level": "\(addition.level)",
            "insertedBytes": "\(addition.suffixes.reduce(0) { $0 + $1.count })",
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
        ])
        return .written(samples: addition.suffixes.count, level: addition.level)
    }

    /// What Dolby Vision adds to a video track's samples: an RPU NAL unit after each, and the
    /// `dvvC` box for its sample entry, at the level its stream needs.
    struct Addition: Sendable {
        let suffixes: [Data]
        let entryBoxes: Data
        let level: Int
    }

    /// The addition for `samples` of `track`, whose frames are `frames` (one per sample).
    static func addition(_ frames: [Frame], to track: MovieTrack, samples: Range<Int>, in container: MovieContainer) throws -> Addition {
        let entry = try track.onlySampleEntry()
        guard entry.type == MovieBoxType("hvc1") || entry.type == MovieBoxType("hev1") else {
            throw Refusal.unexpectedSampleEntry(entry.type.description)
        }
        let lengthSize = try nalLengthSize(of: entry, in: container)
        let suffixes = try assign(frames, toSamples: samples, of: track).map { try rpuNALUnit($0, lengthSize: lengthSize) }
        let sizes = zip(samples, suffixes).map { track.size(ofSample: $0) + $1.count }
        guard let level = try DolbyVisionLevel.level(for: stream(track, samples: samples, entry: entry, sizes: sizes, in: container)) else {
            throw Refusal.beyondLevels
        }
        return Addition(suffixes: suffixes, entryBoxes: configurationBox(level: level), level: level)
    }

    // MARK: - Eligibility

    /// Why Dolby Vision 8.4 does not apply to `video`, or nil when it does.
    static func notApplicable(_ video: AVAssetTrack) async throws -> NotApplicable? {
        guard let format = try await video.load(.formatDescriptions).first else {
            return .noVideoTrack
        }
        if carriesDolbyVision(format) {
            return .alreadyDolbyVision
        }
        let codec = CMFormatDescriptionGetMediaSubType(format)
        guard codec == kCMVideoCodecType_HEVC || codec == fourCharCode("hev1") else {
            return .notHEVC
        }
        let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
        let transfer = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let primaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        guard transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String,
              primaries == kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String
        else {
            return .notHLG
        }
        return nil
    }

    /// Whether a video stream already carries Dolby Vision: a Dolby Vision HEVC sample entry
    /// (`dvh1`, `dvhe`), or one of Dolby's configuration boxes beside the HEVC one, as an
    /// iPhone writes every HDR clip.
    static func carriesDolbyVision(_ format: CMFormatDescription) -> Bool {
        let codec = CMFormatDescriptionGetMediaSubType(format)
        if codec == kCMVideoCodecType_DolbyVisionHEVC || codec == fourCharCode("dvhe") {
            return true
        }
        let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
        let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        return !configurationAtoms.isDisjoint(with: atoms.keys)
    }

    private static func fourCharCode(_ name: StaticString) -> FourCharCode {
        MovieBoxType(name).rawValue
    }

    // MARK: - Metadata

    /// One decoded frame's presentation time in seconds and its RPU.
    struct Frame: Equatable, Sendable {
        let time: Double
        let rpu: Data
    }

    /// Decodes the video once — all of it, or the frames presented in `timeRange` of movie
    /// time — through a composition that generates Dolby Vision metadata, and returns each
    /// frame's RPU in presentation order.
    static func metadataFrames(
        asset: AVURLAsset, video: AVAssetTrack, timeRange: CMTimeRange?, progress: @Sendable (ExportItemProgress) -> Void
    ) async throws -> [Frame] {
        var configuration = try await AVVideoComposition.Configuration(for: asset)
        configuration.colorPrimaries = AVVideoColorPrimaries_ITU_R_2020
        configuration.colorTransferFunction = AVVideoTransferFunction_ITU_R_2100_HLG
        configuration.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_2020
        configuration.perFrameHDRDisplayMetadataPolicy = .generate
        configuration.sourceTrackIDForFrameTiming = video.trackID
        let duration: Double = if let timeRange {
            timeRange.duration.seconds
        } else {
            try await video.load(.timeRange).duration.seconds
        }
        // The reader blocks its thread inside every `next()` while the frame decodes, for the
        // whole pass: minutes for a long 4K video. The pass therefore runs on a queue of its
        // own, never on one of the cooperative pool's few threads, which every other task in
        // the process shares (on a three-core machine, three passes held them all).
        let queue = DispatchQueue(label: metadataQueueLabel, qos: .utility)
        return try await withTaskExecutorPreference(queue) {
            try await readFrames(
                asset: asset, video: video, configuration: configuration, timeRange: timeRange, duration: duration, progress: progress
            )
        }
    }

    /// The label of the queue each metadata pass runs on.
    static let metadataQueueLabel = "net.melisma.Otos.dolbyVision.metadata"

    private static func readFrames(
        asset: AVURLAsset,
        video: AVAssetTrack,
        configuration: AVVideoComposition.Configuration,
        timeRange: CMTimeRange?,
        duration: Double,
        progress: @Sendable (ExportItemProgress) -> Void
    ) async throws -> [Frame] {
        let reader = try AVAssetReader(asset: asset)
        if let timeRange {
            reader.timeRange = timeRange
        }
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        ])
        output.videoComposition = AVVideoComposition(configuration: configuration)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer {
            reader.cancelReading()
        }
        var frames: [Frame] = []
        var reportedSecond = -1
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            let rpu = sample.withUnsafeSampleBuffer { buffer -> Data? in
                CMSampleBufferGetImageBuffer(buffer).flatMap {
                    CVBufferCopyAttachment($0, "DolbyVisionRPUData" as CFString, nil) as? Data
                }
            }
            let time = sample.presentationTimeStamp.seconds
            guard let rpu else {
                throw Refusal.frameWithoutMetadata
            }
            frames.append(Frame(time: time, rpu: rpu))
            let processed = time - (frames.first?.time ?? time)
            if Int(processed) > reportedSecond {
                reportedSecond = Int(processed)
                progress(ExportItemProgress(work: .addingDolbyVision, processedSeconds: processed, durationSeconds: duration))
            }
        }
        progress(ExportItemProgress(work: .addingDolbyVision, processedSeconds: duration, durationSeconds: duration))
        return frames
    }

    /// Each sample's RPU, for `samples` of `track` in decode order: the k-th earliest sample
    /// is shown as the k-th frame. The frames must be as many as the samples and keep the
    /// samples' spacing in time to within half the shortest frame, or the match is refused.
    static func assign(_ frames: [Frame], toSamples samples: Range<Int>, of track: MovieTrack) throws -> [Data] {
        let times = Array(track.timing().presentationTimes[samples])
        let count = times.count
        guard frames.count == count, count > 0 else {
            throw Refusal.frameCountMismatch(samples: count, frames: frames.count)
        }
        let frames = frames.sorted { $0.time < $1.time }
        let order = times.indices.sorted { times[$0] < times[$1] }
        let scale = Double(track.mediaTimescale)
        let tolerance = Double(track.minimumSampleDuration ?? 1) / scale / 2
        let firstSample = Double(times[order[0]]) / scale
        var rpus = [Data](repeating: Data(), count: count)
        for (rank, index) in order.enumerated() {
            let sampleOffset = Double(times[index]) / scale - firstSample
            let frameOffset = frames[rank].time - frames[0].time
            guard abs(sampleOffset - frameOffset) < tolerance, rank == 0 || times[index] > times[order[rank - 1]] else {
                throw Refusal.frameTimingMismatch
            }
            rpus[index] = frames[rank].rpu
        }
        return rpus
    }

    /// The size of the length field before each NAL unit, from `hvcC`'s
    /// `lengthSizeMinusOne` (byte 21 of the HEVC decoder configuration record).
    private static func nalLengthSize(of entry: MovieBox, in container: MovieContainer) throws -> Int {
        let reader = MovieByteReader(container.bytes)
        let children = try reader.boxes(in: entry.offset + visualSampleEntryHeader ..< entry.end)
        let configuration = try reader.child(.hevcConfiguration, of: children)
        return try Int(reader.uint8(at: configuration.payload.lowerBound + 21) & 0x03) + 1
    }

    /// The bytes of a visual sample entry before its child boxes, in MP4 and QuickTime alike.
    static let visualSampleEntryHeader = 86

    static func rpuNALUnit(_ rpu: Data, lengthSize: Int) throws -> Data {
        let length = rpuHeader.count + rpu.count
        guard length < 1 << (8 * lengthSize) else {
            throw Refusal.nalLengthTooShort
        }
        var unit = Data()
        for shift in stride(from: 8 * (lengthSize - 1), through: 0, by: -8) {
            unit.append(UInt8(truncatingIfNeeded: length >> shift))
        }
        unit.append(rpuHeader)
        unit.append(rpu)
        return unit
    }

    /// What the level rule needs to know about `samples` of the stream, with the RPUs added.
    private static func stream(
        _ track: MovieTrack, samples: Range<Int>, entry: MovieBox, sizes: [Int], in container: MovieContainer
    ) throws -> DolbyVisionLevel.Stream {
        let reader = MovieByteReader(container.bytes)
        let width = try Int(reader.uint16(at: entry.offset + 32))
        let height = try Int(reader.uint16(at: entry.offset + 34))
        let children = try reader.boxes(in: entry.offset + visualSampleEntryHeader ..< entry.end)
        let configuration = try reader.child(.hevcConfiguration, of: children)
        let highTier = try reader.uint8(at: configuration.payload.lowerBound + 1) & 0x20 != 0
        let scale = track.mediaTimescale
        let frameRate = Double(scale) / Double(track.minimumSampleDuration ?? scale)
        let decodeTimes = Array(track.timing().decodeTimes[samples])
        // The most bytes any one second of decode time holds.
        var peak = 0
        var windowBytes = 0
        var first = 0
        for (index, time) in decodeTimes.enumerated() {
            windowBytes += sizes[index]
            while decodeTimes[first] <= time - scale {
                windowBytes -= sizes[first]
                first += 1
            }
            peak = max(peak, windowBytes)
        }
        return DolbyVisionLevel.Stream(
            width: width, height: height, frameRate: frameRate, peakBitsPerSecond: peak * 8, highTier: highTier
        )
    }

    // MARK: - Configuration record

    /// The `dvvC` box: Dolby's `DOVIDecoderConfigurationRecord` for profile 8 with an RPU and
    /// a base layer, no enhancement layer, base-layer signal compatibility 4 (HLG).
    static func configurationBox(level: Int) -> Data {
        var record = Data([1, 0])
        let profile = 8
        let fields = profile << 9 | level << 3 | 1 << 2 | 0 << 1 | 1
        record.appendBigEndian(UInt16(fields))
        record.append(4 << 4)
        record.append(Data(count: 19))
        var box = Data()
        box.appendBigEndian(UInt32(8 + record.count))
        box.appendBigEndian(MovieBoxType("dvvC").rawValue)
        return box + record
    }

    // MARK: - Logging

    private static func skip(_ reason: NotApplicable, _ original: URL) -> Outcome {
        OtosLog.mediaIO.noticeOperation("export.dolbyVision", phase: "notApplicable", fields: [
            "name": original.lastPathComponent, "reason": reason.rawValue,
        ])
        return .notApplicable(reason)
    }

    private static func refuse(_ refusal: Refusal, _ original: URL) -> Outcome {
        OtosLog.mediaIO.errorOperation("export.dolbyVision", phase: "refused", fields: [
            "name": original.lastPathComponent, "reason": refusal.diagnosticName,
        ])
        return .refused(refusal)
    }
}

/// Dolby's level table (Dolby Vision Profiles and Levels; ADR 0067 cites the sources): each
/// level's maximum pixel rate, decoded width and bitrate. A stream's level is the lowest
/// whose limits all cover it.
nonisolated enum DolbyVisionLevel {
    struct Stream: Equatable, Sendable {
        let width: Int
        let height: Int
        /// The highest frame rate, from the shortest sample duration.
        let frameRate: Double
        /// The most bits any one second of the stream holds.
        let peakBitsPerSecond: Int
        /// HEVC's tier, which picks the table's Main or High bitrate column.
        let highTier: Bool
    }

    private struct Limit {
        let level: Int
        let pixelRate: Int
        let width: Int
        let mainMbps: Int
        let highMbps: Int
    }

    private static let table: [Limit] = [
        Limit(level: 1, pixelRate: 22_118_400, width: 1280, mainMbps: 20, highMbps: 50),
        Limit(level: 2, pixelRate: 27_648_000, width: 1280, mainMbps: 20, highMbps: 50),
        Limit(level: 3, pixelRate: 49_766_400, width: 1920, mainMbps: 20, highMbps: 70),
        Limit(level: 4, pixelRate: 62_208_000, width: 2560, mainMbps: 20, highMbps: 70),
        Limit(level: 5, pixelRate: 124_416_000, width: 3840, mainMbps: 20, highMbps: 70),
        Limit(level: 6, pixelRate: 199_065_600, width: 3840, mainMbps: 25, highMbps: 130),
        Limit(level: 7, pixelRate: 248_832_000, width: 3840, mainMbps: 25, highMbps: 130),
        Limit(level: 8, pixelRate: 398_131_200, width: 3840, mainMbps: 40, highMbps: 130),
        Limit(level: 9, pixelRate: 497_664_000, width: 3840, mainMbps: 40, highMbps: 130),
        Limit(level: 10, pixelRate: 995_328_000, width: 3840, mainMbps: 60, highMbps: 240),
        Limit(level: 11, pixelRate: 995_328_000, width: 7680, mainMbps: 60, highMbps: 240),
        Limit(level: 12, pixelRate: 1_990_656_000, width: 7680, mainMbps: 120, highMbps: 480),
        Limit(level: 13, pixelRate: 3_981_312_000, width: 7680, mainMbps: 240, highMbps: 800),
    ]

    /// The lowest level covering `stream`, or nil when even level 13 does not.
    static func level(for stream: Stream) -> Int? {
        // A frame rate is a ratio such as 60000/1001; the pixel rate is rounded down so a
        // 59.94 fps stream is measured as itself, not as the next whole frame.
        let pixelRate = Int((Double(stream.width * stream.height) * stream.frameRate).rounded(.down))
        return table.first { limit in
            let megabits = stream.highTier ? limit.highMbps : limit.mainMbps
            return pixelRate <= limit.pixelRate && stream.width <= limit.width
                && stream.peakBitsPerSecond <= megabits * 1_000_000
        }?.level
    }
}
