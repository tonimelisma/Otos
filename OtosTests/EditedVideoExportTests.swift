import AVFoundation
import CoreMedia
import Foundation
@testable import OtosKit
import Synchronization
import Testing

/// The fixtures are local files, so nothing is ever fetched.
private let localOriginals = ClosureMaterializationRequester { _ in .cancelled }

/// ADR 0069: an edited video's export (and hand-off) is its source re-encoded through its edit
/// in the source's own format, in the source's container rewritten box by box, so every other
/// track and box survives; an HLG one carries Dolby Vision 8.4. A trim cuts every track. All
/// media is generated in the test.
@Suite(.testScope)
struct EditedVideoExportTests {
    private let brighter = EditRecipe(exposure: 1)

    // Validates: MED-006
    /// An edited HLG camera clip keeps its container, its sound and timed-metadata samples
    /// byte for byte and its camera boxes; its video is HEVC 10-bit HLG again, every frame,
    /// drawn through the edit, with Dolby Vision 8.4 on every frame.
    @Test func anEditedHLGVideoKeepsItsContainerAndTracksAndGainsDolbyVision() async throws {
        var clip = GeneratedVideoClip()
        clip.withTimedMetadata = true
        let (original, exported) = try await export(clip, recipe: brighter, cameraBoxes: true)
        #expect(exported.pathExtension == "mp4")

        let before = try MovieContainer(contentsOf: original)
        let after = try MovieContainer(contentsOf: exported)
        try expectSameBoxes(of: before, and: after, types: ["ftyp", "uuid", "meta"])
        #expect(before.tracks.map(\.handler) == after.tracks.map(\.handler))
        for (old, new) in zip(before.tracks, after.tracks) where old.handler != .videoHandler {
            #expect(samples(of: old, in: before) == samples(of: new, in: after), "\(old.handler) samples unchanged")
        }

        let format = try await VideoFormatFacts.read(exported)
        #expect(format.codec == kCMVideoCodecType_HEVC)
        #expect(format.bitsPerComponent == 10)
        #expect(format.transfer == AVVideoTransferFunction_ITU_R_2100_HLG)
        #expect(format.primaries == AVVideoColorPrimaries_ITU_R_2020)
        #expect(format.dolbyVision == DolbyVisionExport.configurationBox(level: 1).dropFirst(8))
        let decoded = try await DecodedDolbyVision.read(exported)
        #expect(decoded.frames == clip.frames)
        #expect(decoded.rpus.count == clip.frames)
        // Drawn through the edit: brighter. The ramp reaches the HLG peak, and HDR Exposure keeps
        // the white on the peak (APP-111), so the frame brightens by less than the gain: 0.50 →
        // 0.53 measured.
        let (lumaBefore, lumaAfter) = try await (meanLuma(original, at: 0.5), meanLuma(exported, at: 0.5))
        #expect(lumaAfter > lumaBefore + 0.02, "mean luma \(lumaBefore) → \(lumaAfter)")
    }

    // Validates: MED-006
    /// An edited SDR QuickTime movie stays a QuickTime movie in SDR, HEVC at the source's bit
    /// depth in BT.709, with no Dolby Vision.
    @Test func anEditedSDRVideoStaysSDR() async throws {
        var clip = GeneratedVideoClip()
        clip.picture = .sdr
        clip.fileType = .mov
        let (original, exported) = try await export(clip, named: "clip.mov", recipe: brighter)
        #expect(exported.pathExtension == "mov")
        let format = try await VideoFormatFacts.read(exported)
        #expect(format.codec == kCMVideoCodecType_HEVC)
        #expect(try await format.bitsPerComponent == VideoFormatFacts.read(original).bitsPerComponent)
        #expect(format.transfer == AVVideoTransferFunction_ITU_R_709_2)
        #expect(format.dolbyVision == nil)
        #expect(try await DecodedDolbyVision.read(exported).frames == clip.frames)
    }

    // Weekly (ADR 0078): pull requests leave it out of the build.
    #if !OTOS_SKIP_WEEKLY_TESTS
        // Validates: MED-006
        /// HLG recorded 4:2:2, as a Sony camera records it, stays 4:2:2. Apple's encoder writes no
        /// Dolby Vision for it, so the export adds the metadata itself, one RPU per frame.
        @Test func anEdited422HLGVideoStays422WithDolbyVision() async throws {
            var clip = GeneratedVideoClip()
            clip.chroma422 = true
            let started = Date()
            let (original, exported) = try await export(clip, recipe: brighter)
            let format = try await VideoFormatFacts.read(exported)
            #expect(format.chroma == 2)
            #expect(format.bitsPerComponent == 10)
            #expect(format.dolbyVision != nil)
            let decoded = try await DecodedDolbyVision.read(exported)
            // Each stage's count, so a frame lost on the way says where: the generated source, the
            // encoder's reader and writer (its log line), the export, or the decode that reads the
            // RPUs back.
            let encodeLines = try LoggedLines.read(
                .mediaIO, since: started, prefix: "op=video.encode", naming: original.path(percentEncoded: false)
            )
            let counts = try "source \(videoSampleCount(original)) samples, export \(videoSampleCount(exported)) samples, "
                + "decoded \(decoded.frames) frames, \(decoded.rpus.count) RPUs; encode: \(encodeLines)"
            #expect(decoded.frames == clip.frames, "\(counts)")
            #expect(decoded.rpus.count == clip.frames, "\(counts)")
        }
    #endif

    // Validates: MED-006
    /// A trim cuts every track to its range: the movie, its video, its sound and its timed
    /// metadata each last the range, and the metadata kept is the original's, the samples the
    /// range covers.
    @Test func aTrimCutsEveryTrack() async throws {
        var clip = GeneratedVideoClip()
        clip.withTimedMetadata = true
        var recipe = brighter
        recipe.trimStart = 0.2
        recipe.trimEnd = 0.6
        let (original, exported) = try await export(clip, recipe: recipe)
        try await expectEveryTrackLasts(0.4, exported)
        let before = try MovieContainer(contentsOf: original)
        let after = try MovieContainer(contentsOf: exported)
        let metadataBefore = try #require(before.tracks.first { $0.handler == MovieBoxType("meta") })
        let metadataAfter = try #require(after.tracks.first { $0.handler == MovieBoxType("meta") })
        let kept = samples(of: metadataAfter, in: after)
        #expect((11 ... 14).contains(kept.count), "about 0.4 s of 30 fps, \(kept.count)")
        let all = samples(of: metadataBefore, in: before)
        #expect(all.indices.contains { Array(all.dropFirst($0).prefix(kept.count)) == kept })
    }

    // Weekly (ADR 0078): pull requests leave it out of the build.
    #if !OTOS_SKIP_WEEKLY_TESTS
        // Validates: MED-006
        /// A trim that starts or ends between frames is drawn from the first frame it shows to the
        /// end of its last: every encoded frame lasts a frame, so the stream's frame rate is its
        /// own and Dolby Vision's level applies. Composing from a time between frames gave the
        /// encoder an extra frame a tick long, and Dolby Vision was refused as beyond every level.
        @Test func aTrimBetweenFramesEncodesWholeFrames() async throws {
            var recipe = brighter
            recipe.trimStart = 0.21
            recipe.trimEnd = 0.59
            let (_, exported) = try await export(GeneratedVideoClip(), recipe: recipe)
            let after = try MovieContainer(contentsOf: exported)
            let video = try after.tracks[#require(try after.videoTrackIndex())]
            // Frames 7 to 17 of 30 fps: 7/30 s is the first to start inside the trim.
            #expect(video.sampleCount == 11)
            #expect(video.minimumSampleDuration == video.mediaTimescale / 30)
            #expect(try await VideoFormatFacts.read(exported).dolbyVision != nil)
        }
    #endif

    // Validates: MED-006
    /// A trim alone re-encodes nothing: the video kept is a run of the original's samples from
    /// a sync sample, each with Dolby Vision added for an HLG clip, and every track lasts the
    /// range.
    @Test func aTrimAloneCopiesTheRangeWithoutReencoding() async throws {
        var clip = GeneratedVideoClip()
        clip.frames = 60
        let (original, exported) = try await export(clip, recipe: EditRecipe(trimStart: 0.9, trimEnd: 1.5))
        try await expectEveryTrackLasts(0.6, exported)
        let before = try MovieContainer(contentsOf: original)
        let after = try MovieContainer(contentsOf: exported)
        let videoBefore = try before.tracks[#require(try before.videoTrackIndex())]
        let videoAfter = try after.tracks[#require(try after.videoTrackIndex())]
        let originals = samples(of: videoBefore, in: before)
        let kept = samples(of: videoAfter, in: after)
        let first = try #require(originals.firstIndex { kept.first?.starts(with: $0) == true })
        #expect(videoBefore.syncSamples?.contains(first) ?? true)
        #expect(kept.count < originals.count)
        for (offset, sample) in kept.enumerated() {
            #expect(sample.starts(with: originals[first + offset]))
            #expect(sample.count > originals[first + offset].count, "an RPU follows each sample")
        }
        #expect(try await VideoFormatFacts.read(exported).dolbyVision != nil)
    }

    // Validates: MED-006
    /// Removing location keeps the picture and the sound and drops every box that can carry a
    /// place: the timed metadata, the container's metadata and the camera's boxes.
    @Test func removingLocationDropsEveryMetadataBox() async throws {
        var clip = GeneratedVideoClip()
        clip.withTimedMetadata = true
        var settings = ExportSettings.default
        settings.removesLocation = true
        let (_, exported) = try await export(clip, recipe: brighter, settings: settings, cameraBoxes: true)
        let after = try MovieContainer(contentsOf: exported)
        #expect(after.tracks.map(\.handler) == [.videoHandler, MovieBoxType("soun")])
        #expect(Set(after.topLevel.map(\.type)).isSubset(of: [MovieBoxType("ftyp"), .movie, .mediaData, MovieBoxType("wide")]))
        let movieChildren = try MovieByteReader(after.bytes).boxes(in: after.movie.payload).map(\.type)
        #expect(!movieChildren.contains(.userData) && !movieChildren.contains(.meta))
    }

    // Weekly (ADR 0078): pull requests leave it out of the build.
    #if !OTOS_SKIP_WEEKLY_TESTS
        // Validates: MED-006
        /// A track that carries places under another handler — a 360 camera's `camm` motion and
        /// GPS track — is dropped too: removing location keeps the picture and the sound alone.
        @Test func removingLocationDropsATrackOfAnyOtherHandler() async throws {
            var clip = GeneratedVideoClip()
            clip.withTimedMetadata = true
            let directory = try makeTestDirectory()
            let original = directory.appending(path: "camera.mp4")
            try await clip.write(to: original)
            // Relabel the timed-metadata track's handler as Google's camera motion metadata.
            var bytes = try Data(contentsOf: original)
            let container = try MovieContainer(bytes: bytes)
            let track = try #require(container.tracks.first { $0.handler == .metadataHandler })
            let reader = MovieByteReader(bytes)
            let handler = try reader.child(.handler, of: reader.boxes(in: track.media.payload))
            bytes.replaceSubrange(handler.payload.lowerBound + 8 ..< handler.payload.lowerBound + 12, with: Data("camm".utf8))
            try bytes.write(to: original)
            var settings = ExportSettings.default
            settings.removesLocation = true
            let outcome = try await MediaExporter.export(
                item(at: original, in: directory, recipe: EditRecipe(trimStart: 0.2)), settings: settings,
                to: makeFolder(in: directory), materialization: localOriginals, volumeCapacity: ampleVolumeCapacity
            )
            guard case let .exported(exported) = outcome else {
                Issue.record("export ended \(outcome)")
                return
            }
            #expect(try MovieContainer(contentsOf: exported).tracks.map(\.handler) == [.videoHandler, .soundHandler])
        }
    #endif

    // Validates: MED-006
    /// A sample-to-group run longer than the track ends with the track's samples: a table that
    /// claims four billion samples is read in no more steps than the track has.
    @Test func aSampleGroupRunEndsWithTheTrack() throws {
        var payload = Data([0, 0, 0, 0]) + Data("roll".utf8)
        payload.appendBigEndian(UInt32(1))
        payload.appendBigEndian(UInt32.max)
        payload.appendBigEndian(UInt32(1))
        var box = Data()
        box.appendBigEndian(UInt32(8 + payload.count))
        box.append(Data("sbgp".utf8))
        box.append(payload)
        let reader = MovieByteReader(box)
        let parsed = try #require(try reader.boxes(in: 0 ..< box.count).first)
        let start = ContinuousClock.now
        let groups = try reader.sampleGroups(parsed, sampleCount: 3)
        #expect(groups.indices == [1, 1, 1])
        // time: measurement — four billion steps take minutes; three take microseconds.
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    // Validates: MED-006
    /// ProRes is written in QuickTime whatever the source's extension, since MPEG-4 cannot
    /// carry it; HEVC and H.264 keep the source's container.
    @Test func proResIsWrittenInQuickTime() {
        let source = VideoEncodingFormat.Source(
            codec: kCMVideoCodecType_AppleProRes422HQ, bitsPerComponent: 10, chromaFormat: 2, fullRange: false,
            bitsPerSecond: 700_000_000, frameRate: 30, uprightSize: CGSize(width: 1920, height: 1080)
        )
        var configuration = AVVideoComposition.Configuration()
        configuration.renderSize = CGSize(width: 1920, height: 1080)
        configuration.frameDuration = CMTime(value: 1, timescale: 30)
        let composition = AVVideoComposition(configuration: configuration)
        #expect(VideoEncodingFormat.matching(source, composition: composition, fileType: .mp4).fileType == .mov)
        let hevc = VideoEncodingFormat.Source(
            codec: kCMVideoCodecType_HEVC, bitsPerComponent: 10, chromaFormat: 1, fullRange: false,
            bitsPerSecond: 50_000_000, frameRate: 30, uprightSize: CGSize(width: 1920, height: 1080)
        )
        #expect(VideoEncodingFormat.matching(hevc, composition: composition, fileType: .mp4).fileType == .mp4)
    }

    // Validates: MED-006
    /// Cancelled while it encodes, the export stops there and leaves nothing in the folder.
    @Test func cancellingWhileEncodingLeavesNoFile() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "clip.mp4")
        try await GeneratedVideoClip().write(to: original)
        let folder = try makeFolder(in: directory)
        let exportItem = try item(at: original, in: directory, recipe: brighter)
        // The export runs in a task of its own, which its first report cancels from inside
        // it: cancelling the test's task would end the test as skipped.
        let export = Task {
            await MediaExporter.export(
                exportItem, settings: .default, to: folder, materialization: localOriginals,
                volumeCapacity: ampleVolumeCapacity,
                progress: { _ in withUnsafeCurrentTask { $0?.cancel() } }
            )
        }
        let outcome = await export.value
        #expect(export.isCancelled)
        #expect(outcome == .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).isEmpty)
    }

    // Validates: MED-006
    /// The encode blocks its thread on every frame, so it runs on a queue of its own, never on
    /// the cooperative pool (docs/lessons.md); it reports the seconds encoded as it goes, and
    /// then the Dolby Vision pass over the encoded video reports its own, on its own queue.
    @Test func theEncodeRunsOffTheCooperativePoolAndCountsSeconds() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "clip.mp4")
        var clip = GeneratedVideoClip()
        clip.frames = 60
        try await clip.write(to: original)
        let reports = Mutex<[(queue: String, progress: ExportItemProgress)]>([])
        let outcome = try await MediaExporter.export(
            item(at: original, in: directory, recipe: brighter), settings: .default, to: makeFolder(in: directory),
            materialization: localOriginals, volumeCapacity: ampleVolumeCapacity,
            progress: { progress in
                reports.withLock { $0.append((String(cString: __dispatch_queue_get_label(nil)), progress)) }
            }
        )
        guard case .exported = outcome else {
            Issue.record("export ended \(outcome)")
            return
        }
        let seen = reports.withLock { $0 }
        let encoding = seen.filter { $0.progress.work == .encoding }
        let metadata = seen.filter { $0.progress.work == .addingDolbyVision }
        #expect(!encoding.isEmpty && !metadata.isEmpty)
        #expect(encoding.allSatisfy { $0.queue == VideoEncoder.queueLabel }, "ran on \(Set(encoding.map(\.queue)))")
        #expect(metadata.allSatisfy { $0.queue == DolbyVisionExport.metadataQueueLabel })
        #expect(seen.firstIndex { $0.progress.work == .addingDolbyVision } ?? 0 > seen.lastIndex { $0.progress.work == .encoding } ?? 0)
        #expect(abs((encoding.last?.progress.durationSeconds ?? 0) - 2) < 0.05)
        #expect(encoding.last?.progress.processedSeconds == encoding.last?.progress.durationSeconds)
    }

    // Weekly (ADR 0078): pull requests leave it out of the build.
    #if !OTOS_SKIP_WEEKLY_TESTS
        // Validates: MED-006
        /// An encode that comes out with fewer frames than the source's range holds is refused,
        /// never written short. A composition drawing 5 frames a second over a 30-frame clip
        /// stands in for a pipeline that loses frames.
        @Test func anEncodeShortOfTheSourcesFramesIsRefused() async throws {
            let directory = try makeTestDirectory()
            let original = directory.appending(path: "clip.mov")
            var clip = GeneratedVideoClip()
            clip.picture = .sdr
            clip.fileType = .mov
            clip.withSound = false
            try await clip.write(to: original)
            let asset = AVURLAsset(url: original)
            let facts = try await VideoTrackFacts.read(asset)
            var configuration = AVVideoComposition.Configuration()
            configuration.customVideoCompositorClass = VideoEditCompositor.self
            configuration.frameDuration = CMTime(value: 1, timescale: 5)
            configuration.renderSize = facts.uprightSize
            configuration.instructions = [VideoEditInstruction(
                timeRange: CMTimeRange(start: .zero, duration: facts.duration), trackID: facts.trackID,
                preferredTransform: facts.preferredTransform, colorSpace: facts.colorSpace, recipe: brighter
            )]
            let composition = AVVideoComposition(configuration: configuration)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let format = try await VideoEncodingFormat.matching(
                VideoEncodingFormat.Source.read(track, facts: facts), composition: composition, fileType: .mov
            )
            let encoded = directory.appending(path: "encoded.mov")
            await #expect(throws: VideoEncoder.EncodeError.framesMissing(expected: clip.frames, written: 5)) {
                try await VideoEncoder.encode(
                    original, composition: composition, timeRange: CMTimeRange(start: .zero, duration: facts.duration),
                    format: format, expectedFrames: clip.frames, to: encoded, progress: { _ in }
                )
            }
            #expect(!FileManager.default.fileExists(atPath: encoded.path(percentEncoded: false)))
        }
    #endif

    // Validates: MED-006
    /// Free space is checked twice: for the estimate before encoding, which bounds the file
    /// written from above, and for the file's exact size before it is written.
    @Test func roomIsCheckedForTheEstimateAndThenTheExactSize() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "clip.mp4")
        try await GeneratedVideoClip().write(to: original)
        let output = directory.appending(path: "out.mp4")
        let asked = Mutex<[Int64]>([])
        try await MediaFileWriter.writeVideo(
            original, recipe: brighter, removingLocation: false, addingDolbyVision: true, to: output,
            requireRoom: { bytes in asked.withLock { $0.append(bytes) } }
        )
        let size = try #require(try FileManager.default.attributesOfItem(atPath: output.path(percentEncoded: false))[.size] as? Int64)
        let requests = asked.withLock { $0 }
        #expect(requests.count == 2)
        #expect(requests.first.map { $0 >= size } == true, "the estimate \(requests) bounds \(size)")
        #expect(requests.last == size)

        let folder = try makeFolder(in: directory)
        let justAboveTheFloor: @Sendable (URL) -> Int64? = { _ in FreeSpaceFloor.bytes + size / 2 }
        let outcome = try await MediaExporter.export(
            item(at: original, in: directory, recipe: brighter), settings: .default, to: folder,
            materialization: localOriginals, volumeCapacity: justAboveTheFloor
        )
        #expect(outcome == .belowFloor)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).isEmpty)
    }

    // Weekly (ADR 0078): pull requests leave it out of the build.
    #if !OTOS_SKIP_WEEKLY_TESTS
        // Validates: MED-006
        /// A container the rewrite cannot keep (a fragmented movie) still exports its edit: the
        /// video re-encoded in its format and its sound, in a container AVFoundation writes.
        @Test func aContainerTheRewriteCannotKeepStillExportsTheEdit() async throws {
            var clip = GeneratedVideoClip()
            clip.fragmented = true
            let (_, exported) = try await export(clip, recipe: brighter)
            let asset = AVURLAsset(url: exported)
            #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
            let format = try await VideoFormatFacts.read(exported)
            #expect(format.transfer == AVVideoTransferFunction_ITU_R_2100_HLG)
            #expect(format.bitsPerComponent == 10)
            #expect(try await DecodedDolbyVision.read(exported).frames == clip.frames)
        }
    #endif

    // Validates: MED-006
    /// The target bitrate is the source's, scaled by the share of its pixels the edit keeps.
    @Test func theBitrateIsTheSourcesScaledByPixels() {
        let source = CGSize(width: 3840, height: 2160)
        #expect(VideoBitrate.target(sourceBitsPerSecond: 96_000_000, sourceSize: source, outputSize: source) == 96_000_000)
        #expect(VideoBitrate.target(
            sourceBitsPerSecond: 96_000_000, sourceSize: source, outputSize: CGSize(width: 1920, height: 1080)
        ) == 24_000_000)
        // A turned frame keeps its pixels.
        #expect(VideoBitrate.target(
            sourceBitsPerSecond: 50_000_000, sourceSize: source, outputSize: CGSize(width: 2160, height: 3840)
        ) == 50_000_000)
    }

    // MARK: - Support

    private func export(
        _ clip: GeneratedVideoClip,
        named name: String = "clip.mp4",
        recipe: EditRecipe,
        settings: ExportSettings = .default,
        cameraBoxes: Bool = false
    ) async throws -> (original: URL, exported: URL) {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: name)
        let started = Date()
        try await clip.write(to: original)
        if cameraBoxes {
            try CameraBoxes.appendUUID(to: original)
            try CameraBoxes.appendMeta(to: original, constructionMethod: 1)
        }
        let outcome = try await MediaExporter.export(
            item(at: original, in: directory, recipe: recipe), settings: settings, to: makeFolder(in: directory),
            materialization: localOriginals, volumeCapacity: ampleVolumeCapacity
        )
        guard case let .exported(url) = outcome else {
            // The outcome names no cause; the export's own lines do: its `export.item` line (the
            // error) and every media line naming the original (encode, Dolby Vision, writer).
            let reasons = try LoggedLines.read(.mediaIO, since: started, prefix: "op=export.item", naming: "error=")
                + LoggedLines.read(.mediaIO, since: started, prefix: "op=", naming: directory.path(percentEncoded: false))
            Issue.record("export ended \(outcome); logged: \(reasons.joined(separator: " | "))")
            throw CancellationError()
        }
        return (original, url)
    }

    private func makeFolder(in directory: URL) throws -> URL {
        let folder = directory.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func item(at url: URL, in directory: URL, recipe: EditRecipe) throws -> EditedMediaItem {
        let id = try MediaAssetID(
            libraryRootPath: CatalogPath.normalizedExistingDirectoryPath(for: directory),
            relativePath: MediaRelativePath(rawValue: url.lastPathComponent)
        )
        return EditedMediaItem(id: id, isVideo: true, recipe: recipe, sourceSize: nil)
    }

    /// The number of samples in the file's video track.
    private func videoSampleCount(_ url: URL) throws -> Int {
        try #require(MovieContainer(contentsOf: url).tracks.first { $0.handler == .videoHandler }).sampleCount
    }

    private func samples(of track: MovieTrack, in container: MovieContainer) -> [Data] {
        (0 ..< track.sampleCount).map { container.sample($0, of: track) }
    }

    /// The top-level boxes of `types`, one of each, are the same, in the same order, byte for
    /// byte.
    private func expectSameBoxes(of before: MovieContainer, and after: MovieContainer, types: Set<String>) throws {
        func boxes(_ container: MovieContainer) -> [Data] {
            container.topLevel.filter { types.contains($0.type.description) }.map { Data(container.data(of: $0)) }
        }
        #expect(boxes(before).count == types.count)
        #expect(boxes(before) == boxes(after))
    }

    /// The movie and each of its tracks last `seconds`, to within a frame and a sound packet.
    private func expectEveryTrackLasts(_ seconds: Double, _ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        #expect(try await abs(asset.load(.duration).seconds - seconds) < 0.05)
        let tracks = try await asset.load(.tracks)
        #expect(tracks.count >= 2)
        for track in tracks {
            let range = try await track.load(.timeRange)
            #expect(abs(range.duration.seconds - seconds) < 0.05, "\(track.mediaType.rawValue) lasts \(range.duration.seconds)")
        }
    }

    /// The mean of a frame's pixels drawn in SDR, 0…1.
    private func meanLuma(_ url: URL, at seconds: Double) async throws -> Double {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let width = 32
        let height = 18
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let sum = stride(from: 0, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) + Int(pixels[$1 + 1]) + Int(pixels[$1 + 2]) }
        return Double(sum) / Double(width * height * 3 * 255)
    }
}

/// What AVFoundation reads of a file's video format: its codec, bit depth, chroma format
/// (`hvcC`'s `chroma_format_idc`: 1 is 4:2:0, 2 is 4:2:2), colour, and its `dvvC` record.
nonisolated struct VideoFormatFacts {
    let codec: FourCharCode
    let bitsPerComponent: Int?
    let chroma: Int?
    let transfer: String?
    let primaries: String?
    let dolbyVision: Data?

    static func read(_ url: URL) async throws -> VideoFormatFacts {
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
        let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        let hevc = atoms["hvcC"] as? Data
        return VideoFormatFacts(
            codec: CMFormatDescriptionGetMediaSubType(format),
            bitsPerComponent: extensions[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int,
            chroma: hevc.flatMap { $0.count > 16 ? Int($0[$0.startIndex + 16] & 0x03) : nil },
            transfer: extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String,
            primaries: extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String,
            dolbyVision: atoms["dvvC"] as? Data
        )
    }
}
