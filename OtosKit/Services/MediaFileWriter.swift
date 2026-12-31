import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MediaMetadata
import OSLog
import UniformTypeIdentifiers

/// Writes a photo as Otos shows it, or a video's edited range, to a file for a hand-off
/// (ADR 0037) or an export (ADR 0038). One owner, so both write the same file for the same
/// photo:
/// - a rendered image as JPEG or HEIC, saying what its original says about itself but for
///   what rendering made untrue (`WrittenPhotoMetadata`, MED-010). An HDR photo's gain map
///   goes with it in both forms an iPhone writes (`GainMap`, ADR 0087);
/// - a video: its range cut from the original's samples, or re-encoded through its edit in
///   the source's own format, in the source's container rewritten box by box (`writeVideo`).
///
/// Location can be removed from either. A write its volume refused for space throws
/// `outOfSpace`, so a caller can say so rather than name some other cause.
nonisolated enum MediaFileWriter {
    enum WriteError: Error, Equatable {
        case unsupportedType
        case encodeFailed
        case exportUnavailable
        case outOfSpace
    }

    /// Writes a photo as another app or a library gets it: a copy or share (ADR 0037), or a RAW's
    /// conversion (ADR 0089). A HEIC's gain map is half the picture's width and height, as an
    /// iPhone's is: a RAW's whole one alone can take 13 MB (ADR 0098).
    @concurrent
    static func writeStill(
        _ rendered: ImageRenderer.Rendered,
        as format: RAWHandOffFormat,
        metadataOf original: URL,
        isRawConversion: Bool = false,
        to url: URL
    ) async throws {
        let hdr = format == .heif ? ImageRenderer.halvedGain(rendered.hdr, of: rendered.image) : rendered.hdr
        try await writeImage(
            rendered.image, gain: hdr.kept(), as: format.type, quality: format.quality, metadataOf: original,
            removingLocation: false, isRawConversion: isRawConversion, to: url
        )
    }

    @concurrent
    static func writeImage(
        _ image: CGImage,
        gain: GainMap?,
        as type: UTType,
        quality: Double,
        metadataOf original: URL,
        removingLocation: Bool,
        isRawConversion: Bool = false,
        to url: URL
    ) async throws {
        guard type == .jpeg || type == .heic else {
            throw WriteError.unsupportedType
        }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if removingLocation {
            options[kCGImageMetadataShouldExcludeGPS] = true
        }
        // The maker's notes are not the original's (`WrittenPhotoMetadata`): an HDR photo's
        // are the two values its gain map is read with.
        if let gain {
            options[kCGImagePropertyMakerAppleDictionary] = gain.makerNotes
        }
        let metadata = WrittenPhotoMetadata.tree(
            of: original, for: image, removingLocation: removingLocation, isRawConversion: isRawConversion
        )
        // Encoded into memory and then written, so the two can fail apart: Image I/O
        // reports only that a destination did not finalize, while the file write throws
        // the volume's own error (`ENOSPC` on a full disk).
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded as CFMutableData, type.identifier as CFString, 1, nil) else {
            throw WriteError.encodeFailed
        }
        CGImageDestinationAddImageAndMetadata(destination, image, metadata, options as CFDictionary)
        gain?.add(to: destination, as: GainMap.FileForm.allCases)
        guard CGImageDestinationFinalize(destination) else {
            throw WriteError.encodeFailed
        }
        do {
            try (encoded as Data).write(to: url)
        } catch {
            throw FreeSpaceFloor.refusedForSpace(error) ? WriteError.outOfSpace : error
        }
        OtosLog.mediaIO.debugOperation("still.write", phase: "finish", fields: [
            "type": type.preferredFilenameExtension ?? type.identifier, "quality": "\(quality)", "bytes": "\(encoded.length)",
            "width": "\(image.width)", "height": "\(image.height)",
            "mapWidth": "\(gain?.width ?? 0)", "mapHeight": "\(gain?.height ?? 0)",
        ])
    }

    /// What `writeVideo` did.
    enum VideoWrite: Equatable, Sendable {
        /// The file was written at the URL asked for.
        case written
        /// Nothing about the video changes: the original is the file, and nothing was written.
        case original
    }

    /// Writes a video as an export (ADR 0038) or hand-off (ADR 0037) gives it (ADR 0069):
    /// - **edited pixels:** the recipe's range re-encoded through its edit, in the source's own
    ///   format (`VideoEncoder`), in the source's container rewritten box by box
    ///   (`MovieContainerWriter`) so every other track and box survives, each cut to the range;
    /// - **a trim, or location removed:** the same rewrite of the original's samples, with no
    ///   re-encode, a trim taking the video from the sync sample before its start;
    /// - **neither:** the original; with `addingDolbyVision`, an HLG one gains Dolby Vision
    ///   (`DolbyVisionExport`).
    ///
    /// With `addingDolbyVision` (an export), an HLG result carries Dolby Vision 8.4 too: a
    /// re-encode's samples get theirs from one decode of the encoded video, and a trim's kept
    /// samples from one decode of the range. Removing location drops every box that
    /// can carry a place. A container the rewrite refuses is written by AVFoundation instead:
    /// the video (re-encoded or copied) and the sound, the container's metadata as
    /// AVFoundation reads it, and no other track. `requireRoom` is asked for the estimate
    /// before a re-encode (the encode and the file it goes into, both held at once) and for
    /// the file's exact size before it is written; `progress` hears the seconds encoded or
    /// decoded. Throws `CancellationError` when cancelled.
    @concurrent
    @discardableResult
    static func writeVideo(
        _ original: URL,
        recipe: EditRecipe,
        removingLocation: Bool,
        addingDolbyVision: Bool = false,
        to url: URL,
        requireRoom: @escaping @Sendable (Int64) throws -> Void = { _ in },
        progress: @escaping @Sendable (ExportItemProgress) -> Void = { _ in }
    ) async throws -> VideoWrite {
        let started = ContinuousClock.now
        let asset = AVURLAsset(url: original)
        let duration = try await asset.load(.duration)
        let range = trimmedRange(recipe, duration: duration)
        let facts = try await VideoTrackFacts.read(asset)
        // Only an edit re-encodes: a log clip's conversion alone is how Otos shows it, not a
        // change of the file.
        let edited = recipe.editsPixels ? VideoEditComposition.make(for: facts, recipe: recipe) : nil
        if edited == nil, range == nil, !removingLocation {
            guard addingDolbyVision,
                  case .written = try await DolbyVisionExport.write(original, to: url, requireRoom: requireRoom, progress: progress)
            else {
                return .original
            }
            return .written
        }
        let job = VideoJob(
            original: original, asset: asset, duration: duration, range: range, removingLocation: removingLocation,
            addingDolbyVision: addingDolbyVision, url: url, requireRoom: requireRoom, progress: progress
        )
        let path: String = if let edited {
            try await reencode(job, facts: facts, composition: edited)
        } else {
            try await cut(job)
        }
        OtosLog.mediaIO.noticeOperation("video.write", phase: "finish", fields: [
            "name": original.lastPathComponent,
            "path": path,
            "reencoded": "\(edited != nil)",
            "trimmed": "\(range != nil)",
            "removesLocation": "\(removingLocation)",
            "bytes": "\(fileSize(url) ?? -1)",
            "ms": "\(DiagnosticsTiming.milliseconds(ContinuousClock.now - started))",
        ])
        return .written
    }

    /// The extension a written video is published under: the original's, for the containers
    /// a rewrite and AVFoundation both write (MPEG-4 and QuickTime), QuickTime's otherwise.
    static func videoFileExtension(for original: URL) -> String {
        ["mp4", "m4v", "mov", "qt"].contains(original.pathExtension.lowercased()) ? original.pathExtension : "mov"
    }

    /// The file type AVFoundation writes for `original`'s extension.
    private static func fileType(for original: URL) -> AVFileType {
        ["mp4", "m4v"].contains(original.pathExtension.lowercased()) ? .mp4 : .mov
    }

    /// One video write's inputs.
    private struct VideoJob: Sendable {
        let original: URL
        let asset: AVURLAsset
        let duration: CMTime
        /// The movie time kept; nil for all of it.
        let range: CMTimeRange?
        let removingLocation: Bool
        let addingDolbyVision: Bool
        let url: URL
        let requireRoom: @Sendable (Int64) throws -> Void
        let progress: @Sendable (ExportItemProgress) -> Void

        var keptRange: CMTimeRange {
            range ?? CMTimeRange(start: .zero, duration: duration)
        }

        /// The job with its trim moved to `range`; an untrimmed job stays untrimmed.
        func keeping(_ range: CMTimeRange) -> VideoJob {
            VideoJob(
                original: original, asset: asset, duration: duration, range: self.range == nil ? nil : range,
                removingLocation: removingLocation, addingDolbyVision: addingDolbyVision, url: url,
                requireRoom: requireRoom, progress: progress
            )
        }
    }

    /// `range` with each end moved forward to the start of a source frame: the frames' own
    /// start times when the container gives them, else a whole number of `frameDuration`s
    /// from the start; the end kept within the video.
    static func framed(_ range: CMTimeRange, frameStarts: [CMTime]?, frameDuration: CMTime, duration: CMTime) -> CMTimeRange {
        // A thousandth of a frame of slack: a time already on a frame's start stays there.
        let slack = frameDuration.isNumeric && frameDuration > .zero
            ? CMTimeMultiplyByFloat64(frameDuration, multiplier: 0.001) : .zero
        func boundary(atOrAfter time: CMTime) -> CMTime {
            if let frameStarts {
                return frameStarts.first { $0 >= time - slack } ?? duration
            }
            guard frameDuration.isNumeric, frameDuration > .zero else {
                return time
            }
            let frames = (time.seconds / frameDuration.seconds - 0.001).rounded(.up)
            return CMTimeMultiply(frameDuration, multiplier: Int32(max(0, frames)))
        }
        let start = boundary(atOrAfter: range.start)
        let end = min(boundary(atOrAfter: range.end), duration)
        return end > start ? CMTimeRange(start: start, end: end) : range
    }

    /// When each of the video track's frames starts showing, in movie time and in order; nil
    /// when the track has no one video track or its edit list is not simple.
    private static func frameStarts(_ container: MovieContainer) -> [CMTime]? {
        do {
            guard let index = try container.videoTrackIndex(), container.tracks[index].hasSimpleTimeline else {
                return nil
            }
            let track = container.tracks[index]
            let edits = track.edits ?? []
            let delay = CMTime(
                value: CMTimeValue(edits.prefix { $0.isEmpty }.reduce(0) { $0 + $1.duration }),
                timescale: CMTimeScale(container.movieTimescale)
            )
            let mediaStart = edits.first { !$0.isEmpty }?.mediaTime ?? 0
            return track.timing().presentationTimes.sorted().map {
                delay + CMTime(value: CMTimeValue($0 - mediaStart), timescale: CMTimeScale(track.mediaTimescale))
            }
        } catch let refusal as MovieContainerRefusal {
            // Two video tracks: the rewrite refuses the container, and the grid stands in.
            OtosLog.mediaIO.noticeOperation("video.write", phase: "frameStartsUnread", fields: [
                "reason": refusal.diagnosticName,
            ])
            return nil
        } catch {
            return nil
        }
    }

    /// The recipe's trim as movie time, or nil when it keeps the whole video.
    private static func trimmedRange(_ recipe: EditRecipe, duration: CMTime) -> CMTimeRange? {
        let start = CMTime(seconds: max(0, recipe.trimStart ?? 0), preferredTimescale: 600)
        let end = min(recipe.trimEnd.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? duration, duration)
        guard start > .zero || end < duration, end > start else {
            return nil
        }
        return CMTimeRange(start: start, end: end)
    }

    /// Re-encodes the job's range through `composition` and puts it in the source's container.
    /// Returns which path wrote the file.
    private static func reencode(
        _ job: VideoJob, facts: VideoTrackFacts, composition: AVVideoComposition
    ) async throws -> String {
        guard let video = try await job.asset.loadTracks(withMediaType: .video).first else {
            throw VideoEditComposition.CompositionError.noVideoTrack
        }
        let source = try await VideoEncodingFormat.Source.read(video, facts: facts)
        let format = VideoEncodingFormat.matching(source, composition: composition, fileType: fileType(for: job.original))
        let dolbyVision = job.addingDolbyVision && format.codec == .hevc
            && composition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG
        // A container the rewrite refuses is still encoded; AVFoundation writes it instead.
        let container: MovieContainer?
        let containerRefusal: MovieContainerRefusal?
        do {
            container = try MovieContainer(contentsOf: job.original)
            containerRefusal = nil
        } catch let refusal as MovieContainerRefusal {
            container = nil
            containerRefusal = refusal
        }

        // The composition draws a frame at the range's start even between two of the source's
        // frames, which would give the encoder a frame a tick long: the range runs from the
        // first frame that starts inside it to the start of the first after it.
        let frameStarts = container.flatMap(frameStarts)
        let range = framed(job.keptRange, frameStarts: frameStarts, frameDuration: facts.frameDuration, duration: job.duration)
        let job = job.keeping(range)
        let seconds = range.duration.seconds
        let videoBytes = format.estimatedBytes(seconds: seconds)
        let metadataBytes = dolbyVision ? Int64(seconds * Double(max(source.frameRate, 1)) * 1024) : 0
        try job.requireRoom(2 * videoBytes + metadataBytes + otherBytes(job, container: container))

        let encodedURL = job.url.deletingLastPathComponent()
            .appending(path: ".encoded-\(UUID().uuidString).\(format.fileType == .mp4 ? "mp4" : "mov")")
        defer { removeScratch(encodedURL) }
        let encoded = try await VideoEncoder.encode(
            job.original, composition: composition, timeRange: job.keptRange, format: format,
            expectedFrames: frameStarts.map { starts in starts.count { job.keptRange.containsTime($0) } },
            to: encodedURL, progress: job.progress
        )
        do {
            guard let original = container else {
                throw containerRefusal ?? MovieContainerRefusal.noMovieBox
            }
            let encodedMovie = try MovieContainer(contentsOf: encodedURL)
            guard let videoIndex = try original.videoTrackIndex(),
                  let encodedIndex = try encodedMovie.videoTrackIndex()
            else {
                throw MovieContainerRefusal.malformed("no video track")
            }
            var replacement = MovieContainerWriter.Track(source: .replacement(
                encodedMovie, index: encodedIndex, replacing: videoIndex,
                firstFrame: ticks(encoded.firstFrame, in: original)
            ))
            if dolbyVision, let addition = try await encodedDolbyVision(encodedURL, movie: encodedMovie, track: encodedIndex, job: job) {
                replacement.sampleSuffixes = addition.suffixes
                replacement.sampleEntryBoxes = addition.entryBoxes
            }
            var window: MovieWindow?
            if let range = job.range {
                let start = max(ticks(range.start, in: original), ticks(encoded.firstFrame, in: original))
                window = MovieWindow(start: start, duration: ticks(range.end, in: original) - start)
            }
            let tracks = original.tracks.indices.compactMap { index -> MovieContainerWriter.Track? in
                index == videoIndex ? replacement : MovieContainerWriter.Track(source: .original(index: index))
            }
            // A log recording written converted to HLG no longer says it is that recording.
            let convertedFromLog = facts.logEncoding != nil
                && composition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG
            let claims = convertedFromLog ? RecordedLogClaim.boxesSayingHLG(in: original) : [:]
            try await rewrite(original, tracks: tracks, window: window, job: job, replacedBoxes: claims)
            if convertedFromLog {
                OtosLog.mediaIO.noticeOperation("video.write", phase: "logClaimRewritten", fields: [
                    "name": job.original.lastPathComponent, "boxes": "\(claims.count)",
                ])
            }
            return "rewrite"
        } catch let refusal as MovieContainerRefusal {
            OtosLog.mediaIO.errorOperation("video.write", phase: "containerRefused", fields: [
                "name": job.original.lastPathComponent, "reason": refusal.diagnosticName,
            ])
            try await exportThroughAVFoundation(job, encodedVideo: encodedURL, firstFrame: encoded.firstFrame)
            return "avFoundation"
        }
    }

    /// Dolby Vision for the encoded video, from one decode of it through a composition that
    /// generates the metadata, as for an unedited clip; nil, logged, when it cannot be matched.
    private static func encodedDolbyVision(
        _ url: URL, movie: MovieContainer, track index: Int, job: VideoJob
    ) async throws -> DolbyVisionExport.Addition? {
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            return nil
        }
        do {
            let track = movie.tracks[index]
            let frames = try await DolbyVisionExport.metadataFrames(asset: asset, video: video, timeRange: nil, progress: job.progress)
            return try DolbyVisionExport.addition(frames, to: track, samples: 0 ..< track.sampleCount, in: movie)
        } catch let refusal as DolbyVisionExport.Refusal {
            logDolbyVisionRefused(refusal.diagnosticName, job)
            return nil
        } catch let refusal as MovieContainerRefusal {
            // A structure Dolby Vision cannot read costs the metadata, not the rewrite.
            logDolbyVisionRefused(refusal.diagnosticName, job)
            return nil
        }
    }

    private static func logDolbyVisionRefused(_ reason: String, _ job: VideoJob) {
        OtosLog.mediaIO.errorOperation("video.write", phase: "dolbyVisionRefused", fields: [
            "name": job.original.lastPathComponent, "reason": reason,
        ])
    }

    /// Cuts the job's range (or keeps it whole while dropping metadata) without re-encoding,
    /// adding Dolby Vision to an HLG video's kept samples when asked.
    private static func cut(_ job: VideoJob) async throws -> String {
        do {
            let container = try MovieContainer(contentsOf: job.original)
            let window = job.range.map {
                MovieWindow(start: ticks($0.start, in: container), duration: ticks($0.end, in: container) - ticks($0.start, in: container))
            }
            var tracks = container.tracks.indices.map { MovieContainerWriter.Track(source: .original(index: $0)) }
            if job.addingDolbyVision, let videoIndex = try container.videoTrackIndex(),
               let addition = try await dolbyVision(job, container: container, videoIndex: videoIndex, window: window)
            {
                tracks[videoIndex].sampleSuffixes = addition.suffixes
                tracks[videoIndex].sampleEntryBoxes = addition.entryBoxes
            }
            try await rewrite(container, tracks: tracks, window: window, job: job)
            return "rewrite"
        } catch let refusal as MovieContainerRefusal {
            OtosLog.mediaIO.errorOperation("video.write", phase: "containerRefused", fields: [
                "name": job.original.lastPathComponent, "reason": refusal.diagnosticName,
            ])
            try await exportThroughAVFoundation(job, encodedVideo: nil, firstFrame: .zero)
            return "avFoundation"
        }
    }

    /// Dolby Vision for the samples `window` keeps of an HLG video, or nil when it does not
    /// apply or the metadata cannot be matched to the samples (logged).
    private static func dolbyVision(
        _ job: VideoJob, container: MovieContainer, videoIndex: Int, window: MovieWindow?
    ) async throws -> DolbyVisionExport.Addition? {
        guard let video = try await job.asset.loadTracks(withMediaType: .video).first,
              try await DolbyVisionExport.notApplicable(video) == nil
        else {
            return nil
        }
        let track = container.tracks[videoIndex]
        do {
            guard track.hasSimpleTimeline else {
                throw DolbyVisionExport.Refusal.unsupportedEditList
            }
            var samples = 0 ..< track.sampleCount
            var timeRange: CMTimeRange?
            if let window {
                guard let selection = try MovieContainerWriter.selection(of: track, in: container, window: window) else {
                    return nil
                }
                samples = selection.samples
                timeRange = movieTimeRange(of: samples, of: track, in: container)
            }
            let frames = try await DolbyVisionExport.metadataFrames(
                asset: job.asset, video: video, timeRange: timeRange, progress: job.progress
            )
            do {
                return try DolbyVisionExport.addition(frames, to: track, samples: samples, in: container)
            } catch let refusal as MovieContainerRefusal {
                // A structure Dolby Vision cannot read costs the metadata, not the rewrite.
                logDolbyVisionRefused(refusal.diagnosticName, job)
                return nil
            }
        } catch let refusal as DolbyVisionExport.Refusal {
            logDolbyVisionRefused(refusal.diagnosticName, job)
            return nil
        }
    }

    /// The movie time `samples` of a track with a simple timeline present over: from the
    /// earliest one's presentation to the end of the latest.
    private static func movieTimeRange(of samples: Range<Int>, of track: MovieTrack, in container: MovieContainer) -> CMTimeRange {
        let timing = track.timing()
        let edits = track.edits ?? []
        let delay = edits.prefix { $0.isEmpty }.reduce(0) { $0 + $1.duration }
        let mediaStart = edits.first { !$0.isEmpty }?.mediaTime ?? 0
        let first = samples.map { timing.presentationTimes[$0] }.min() ?? 0
        let end = samples.map { timing.presentationTimes[$0] + timing.durations[$0] }.max() ?? first
        let scale = CMTimeScale(track.mediaTimescale)
        let offset = CMTime(value: CMTimeValue(delay), timescale: CMTimeScale(container.movieTimescale))
        return CMTimeRange(
            start: offset + CMTime(value: CMTimeValue(first - mediaStart), timescale: scale),
            end: offset + CMTime(value: CMTimeValue(end - mediaStart), timescale: scale)
        )
    }

    /// Plans `tracks` of `container` (dropping timed metadata when removing location), checks
    /// room for the exact size, and writes the file.
    private static func rewrite(
        _ container: MovieContainer, tracks: [MovieContainerWriter.Track], window: MovieWindow?, job: VideoJob,
        replacedBoxes: [Int: Data] = [:]
    ) async throws {
        let plan = try MovieContainerWriter.plan(container, MovieContainerWriter.Rewrite(
            tracks: tracks, window: window, keepsMetadata: !job.removingLocation, replacedBoxes: replacedBoxes
        ))
        try job.requireRoom(Int64(plan.outputSize))
        do {
            try await MovieContainerWriter.write(plan, to: job.url)
        } catch {
            throw FreeSpaceFloor.refusedForSpace(error) ? WriteError.outOfSpace : error
        }
    }

    /// The bytes the job keeps of every track but the video, with the original's boxes
    /// around its samples; for a container the rewrite refuses, the range's share of the file.
    private static func otherBytes(_ job: VideoJob, container: MovieContainer?) -> Int64 {
        let fileBytes = Int64(fileSize(job.original) ?? 0)
        guard let container else {
            return Int64(Double(fileBytes) * job.keptRange.duration.seconds / max(job.duration.seconds, 0.001))
        }
        var samples: Int64 = 0
        var kept: Int64 = 0
        let window = job.range.map {
            MovieWindow(start: ticks($0.start, in: container), duration: ticks($0.end, in: container) - ticks($0.start, in: container))
        }
        for track in container.tracks {
            let all = track.byteCount(ofSamples: 0 ..< track.sampleCount)
            samples += Int64(all)
            guard track.handler != .videoHandler else { continue }
            guard let window else {
                kept += Int64(all)
                continue
            }
            do {
                let selection = try MovieContainerWriter.selection(of: track, in: container, window: window)
                kept += Int64(selection.map { track.byteCount(ofSamples: $0.samples) } ?? 0)
            } catch {
                // The rewrite will refuse this track's trim and AVFoundation will write the
                // file; for the estimate, the track counts whole.
                kept += Int64(all)
            }
        }
        return kept + max(0, fileBytes - samples)
    }

    /// Writes the job through `AVAssetExportSession` without re-encoding: the original's range,
    /// or the encoded video with the original's sound, and the container's metadata as
    /// AVFoundation reads it (filtered for sharing when location is removed).
    private static func exportThroughAVFoundation(_ job: VideoJob, encodedVideo: URL?, firstFrame: CMTime) async throws {
        let session: AVAssetExportSession?
        if let encodedVideo {
            let composition = AVMutableComposition()
            let encoded = AVURLAsset(url: encodedVideo)
            let range = job.keptRange
            for track in try await encoded.loadTracks(withMediaType: .video) {
                let added = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                try await added?.insertTimeRange(track.load(.timeRange), of: track, at: max(.zero, firstFrame - range.start))
            }
            for track in try await job.asset.loadTracks(withMediaType: .audio) {
                let added = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try added?.insertTimeRange(range, of: track, at: .zero)
            }
            session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
            session?.metadata = try await job.asset.load(.metadata)
        } else {
            session = AVAssetExportSession(asset: job.asset, presetName: AVAssetExportPresetPassthrough)
            session?.timeRange = job.keptRange
        }
        guard let session else {
            throw WriteError.exportUnavailable
        }
        if job.removingLocation {
            session.metadataItemFilter = .forSharing()
        }
        do {
            try await session.export(to: job.url, as: fileType(for: job.original))
        } catch {
            throw isDiskFull(error) ? WriteError.outOfSpace : error
        }
    }

    /// `time` in the container's movie timescale.
    private static func ticks(_ time: CMTime, in container: MovieContainer) -> Int {
        Int(time.convertScale(CMTimeScale(container.movieTimescale), method: .roundHalfAwayFromZero).value)
    }

    private static func fileSize(_ url: URL) -> Int? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? Int
        } catch {
            // The size is for the log and the estimate alone; a file that cannot be read says so.
            OtosLog.mediaIO.errorOperation("video.write", phase: "sizeUnread", fields: [
                "path": url.lastPathComponent, "error": String(describing: error),
            ])
            return nil
        }
    }

    /// Removes a scratch file a write made, logging one that could not be.
    static func removeScratch(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            // The scratch folder around it goes with the export; this says one was left.
            OtosLog.mediaIO.errorOperation("video.write", phase: "scratchNotRemoved", fields: [
                "path": url.path(percentEncoded: false), "error": String(describing: error),
            ])
        }
    }

    /// Whether `error` is a write refused for space, as this writer types it or as a
    /// file-system error carries it in its chain.
    static func refusedForSpace(_ error: Error) -> Bool {
        error as? WriteError == .outOfSpace || FreeSpaceFloor.refusedForSpace(error)
    }

    /// AVFoundation reports a full disk as its own `diskFull` code, or with a file-system
    /// cause in the error's chain.
    static func isDiskFull(_ error: Error) -> Bool {
        if let error = error as? AVError, error.code == .diskFull {
            return true
        }
        return FreeSpaceFloor.refusedForSpace(error)
    }
}
