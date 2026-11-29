import AVFoundation
import CoreMedia
import Foundation
@testable import OtosKit
import Synchronization
import Testing

/// The fixtures are local files, so nothing is ever fetched.
private let localOriginals = ClosureMaterializationRequester { _ in .cancelled }

/// ADR 0067: an unedited HLG video exports as its original byte for byte plus Dolby Vision
/// 8.4 metadata, and every other video, or one whose container the rewrite would not keep,
/// exports as its original. All media is generated in the test.
@Suite(.testScope)
struct DolbyVisionExportTests {
    // Validates: MED-005
    /// The export's every box but the sample tables, `stsd`, `mdat` and their parents is
    /// the original's; each video sample is the original's bytes followed by one RPU NAL
    /// unit; the sound track's samples are unchanged; and AVFoundation decodes every frame
    /// with the RPU that was added.
    @Test func anHLGVideoExportsAsItsOriginalPlusDolbyVision() async throws {
        let (original, exported) = try await export(GeneratedVideoClip())
        #expect(exported.lastPathComponent == "clip.mp4")
        try await expectOriginalPlusDolbyVision(original: original, exported: exported, level: 1)
    }

    // Validates: MED-005
    /// With the movie box before the media, the box's growth moves every chunk; the
    /// rewritten offsets still find each sample, in a QuickTime movie as in an MP4. The
    /// QuickTime sample description ends its children with a zero terminator, and `dvvC`
    /// goes before it, where AVFoundation reads it.
    @Test func aMovieWithItsMovieBoxFirstMovesEveryChunk() async throws {
        var clip = GeneratedVideoClip()
        clip.fileType = .mov
        clip.movieBoxFirst = true
        let (original, exported) = try await export(clip, named: "first.mov")
        let container = try MovieContainer(contentsOf: original)
        let movieOffset = try #require(container.topLevel.firstIndex { $0.type == .movie })
        let dataOffset = try #require(container.topLevel.firstIndex { $0.type == .mediaData })
        #expect(movieOffset < dataOffset)
        #expect(exported.pathExtension == "mov")
        try await expectOriginalPlusDolbyVision(original: original, exported: exported, level: 1)
    }

    // Validates: MED-005
    /// A camera's top-level `meta` after the movie box (hdlr, iinf, an `iloc` whose item
    /// lives in the box's own `idat`, and XML), as a Sony camera writes it, moves with the
    /// file's growth and is kept byte for byte; the export gains Dolby Vision.
    @Test func aCamerasMetaWithItemsInItsOwnDataIsKept() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "camera.mp4")
        try await GeneratedVideoClip().write(to: original)
        try appendCameraMeta(to: original, constructionMethod: 1)
        let (_, exported) = try await export(at: original, in: directory)
        #expect(try MovieContainer(contentsOf: exported).topLevel.last?.type == .meta)
        try await expectOriginalPlusDolbyVision(original: original, exported: exported, level: 1)
    }

    // Validates: MED-005
    /// An `iloc` that locates its item by file offset would point at moved bytes, so the
    /// export is the original's.
    @Test func anItemLocatedByFileOffsetExportsTheOriginal() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "located.mp4")
        try await GeneratedVideoClip().write(to: original)
        try appendCameraMeta(to: original, constructionMethod: 0)
        #expect(throws: MovieContainerRefusal.unrewrittenOffsets("iloc")) { try MovieContainer(contentsOf: original) }
        let (_, exported) = try await export(at: original, in: directory)
        #expect(try Data(contentsOf: exported) == Data(contentsOf: original))
    }

    // Validates: MED-005
    /// SDR, a source that already carries Dolby Vision, and an HLG video exported as
    /// Original are each exported as the original's bytes.
    @Test func otherVideosAndOriginalExportTheOriginalsBytes() async throws {
        var sdr = GeneratedVideoClip()
        sdr.picture = .sdr
        var dolbyVision = GeneratedVideoClip()
        dolbyVision.picture = .hlgWithDolbyVision
        for clip in [sdr, dolbyVision] {
            let (original, exported) = try await export(clip)
            #expect(try Data(contentsOf: exported) == Data(contentsOf: original))
        }
        var settings = ExportSettings.default
        settings.format = .original
        let (original, exported) = try await export(GeneratedVideoClip(), settings: settings)
        #expect(try Data(contentsOf: exported) == Data(contentsOf: original))
    }

    // Validates: MED-005
    /// A container the rewrite would not keep intact is refused, and the original is
    /// exported as it is: a fragmented movie, and one with two video tracks.
    @Test func aContainerTheRewriteWouldNotKeepExportsTheOriginal() async throws {
        var fragmented = GeneratedVideoClip()
        fragmented.fragmented = true
        fragmented.withSound = false
        var twoVideos = GeneratedVideoClip()
        twoVideos.videoTracks = 2
        for (clip, refusal) in [(fragmented, MovieContainerRefusal.fragmented), (twoVideos, .multipleVideoTracks)] {
            let directory = try makeTestDirectory()
            let original = directory.appending(path: "clip.mp4")
            try await clip.write(to: original)
            #expect(throws: refusal) { try MovieContainer(contentsOf: original).videoTrackIndex() }
            let (_, exported) = try await export(at: original, in: directory)
            #expect(try Data(contentsOf: exported) == Data(contentsOf: original))
        }
    }

    // Validates: MED-005
    /// Cancelled while the metadata is generated, the export stops there and writes
    /// nothing into the folder.
    @Test func cancellingWhileTheMetadataIsGeneratedLeavesNoFile() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "clip.mp4")
        try await GeneratedVideoClip().write(to: original)
        let folder = directory.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let exportItem = try item(at: original, in: directory)
        // The export runs in a task of its own, which its first report cancels from inside
        // it: cancelling the test's task would end the test as skipped.
        let export = Task {
            await MediaExporter.export(
                exportItem,
                settings: .default,
                to: folder,
                materialization: localOriginals,
                volumeCapacity: ampleVolumeCapacity,
                progress: { _ in withUnsafeCurrentTask { $0?.cancel() } }
            )
        }
        let outcome = await export.value
        #expect(export.isCancelled)
        #expect(outcome == .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).isEmpty)
    }

    // Validates: MED-005
    /// The metadata pass blocks its thread on every frame (AVFoundation's reader waits inside
    /// each `next()`), so it runs on a queue of its own and never holds one of the cooperative
    /// pool's threads: on a three-core runner, parallel passes held all of them and starved
    /// the work they waited on. Its progress, reported from inside the pass, says where it ran.
    @Test func theMetadataPassRunsOffTheCooperativePool() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "clip.mp4")
        try await GeneratedVideoClip().write(to: original)
        let folder = directory.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let queues = Mutex<[String]>([])

        let outcome = try await MediaExporter.export(
            item(at: original, in: directory),
            settings: .default,
            to: folder,
            materialization: localOriginals,
            volumeCapacity: ampleVolumeCapacity,
            progress: { _ in queues.withLock { $0.append(String(cString: __dispatch_queue_get_label(nil))) } }
        )
        guard case .exported = outcome else {
            Issue.record("export ended \(outcome)")
            return
        }
        let labels = queues.withLock { $0 }
        #expect(!labels.isEmpty)
        #expect(labels.allSatisfy { $0 == DolbyVisionExport.metadataQueueLabel }, "ran on \(Set(labels))")
    }

    // Validates: MED-005
    /// The level is the lowest of Dolby's table whose pixel rate, width and bitrate cover
    /// the stream: 4K at 59.94 fps is level 9, not the 7 Apple's encoder writes for it.
    @Test func theLevelIsTheLowestOfDolbysTableThatCoversTheStream() {
        func level(_ width: Int, _ height: Int, _ fps: Double, megabits: Int = 10, highTier: Bool = false) -> Int? {
            DolbyVisionLevel.level(for: .init(
                width: width, height: height, frameRate: fps, peakBitsPerSecond: megabits * 1_000_000, highTier: highTier
            ))
        }
        #expect(level(320, 180, 30) == 1)
        #expect(level(1920, 1080, 30) == 4)
        #expect(level(1920, 1080, 60) == 5)
        #expect(level(3840, 2160, 24) == 6)
        #expect(level(3840, 2160, 30) == 7)
        #expect(level(3840, 2160, 60000.0 / 1001) == 9)
        #expect(level(3840, 2160, 60) == 9)
        #expect(level(3840, 2160, 120) == 10)
        // Width alone: 2560 is level 4's widest; a wider 1080-line picture needs level 5.
        #expect(level(2880, 1080, 24) == 5)
        // Bitrate alone: 4K24 at 30 Mbps passes level 6's Main 25 but fits level 8's 40.
        #expect(level(3840, 2160, 24, megabits: 30) == 8)
        #expect(level(3840, 2160, 24, megabits: 30, highTier: true) == 6)
        #expect(level(3840, 2160, 60, megabits: 200, highTier: true) == 10)
        #expect(level(7680, 4320, 240) == nil)
    }

    // Validates: MED-005
    /// The `dvvC` box is the record Apple's own encoder writes for the same stream: version
    /// 1.0, profile 8, the level, an RPU and a base layer, compatibility 4.
    @Test func theConfigurationBoxIsTheRecordApplesEncoderWrites() async throws {
        var clip = GeneratedVideoClip()
        clip.picture = .hlgWithDolbyVision
        clip.withSound = false
        let url = try makeTestDirectory().appending(path: "apple.mp4")
        try await clip.write(to: url)
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        let extensions = try #require(CMFormatDescriptionGetExtensions(format) as? [String: Any])
        let atoms = try #require(extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any])
        let apple = try #require(atoms["dvvC"] as? Data)
        #expect(DolbyVisionExport.configurationBox(level: 1).dropFirst(8) == apple)
    }

    // Validates: MED-005
    /// Frames match samples by presentation order, which reorders the encoder's B-frames;
    /// a frame too many or a frame out of step with its sample is refused.
    @Test func framesMatchSamplesByPresentationOrderOrAreRefused() async throws {
        let url = try makeTestDirectory().appending(path: "order.mp4")
        try await GeneratedVideoClip().write(to: url)
        let container = try MovieContainer(contentsOf: url)
        let track = try container.tracks[#require(try container.videoTrackIndex())]
        let scale = Double(track.mediaTimescale)
        let order = track.presentationTimes.indices.sorted { track.presentationTimes[$0] < track.presentationTimes[$1] }
        let frames = order.enumerated().map { rank, index in
            DolbyVisionExport.Frame(time: Double(track.presentationTimes[index]) / scale + 7, rpu: Data([UInt8(rank)]))
        }
        #expect(order != Array(order.indices), "The encoder reorders frames, so the match is tested")
        let rpus = try DolbyVisionExport.assign(frames.shuffled(), toSamplesOf: track)
        for (rank, index) in order.enumerated() {
            #expect(rpus[index] == Data([UInt8(rank)]))
        }

        let extra = frames + [DolbyVisionExport.Frame(time: 99, rpu: Data())]
        #expect(throws: DolbyVisionExport.Refusal.frameCountMismatch(samples: frames.count, frames: extra.count)) {
            try DolbyVisionExport.assign(extra, toSamplesOf: track)
        }
        var late = frames
        late[3] = DolbyVisionExport.Frame(time: late[3].time + 0.5 / 30 + 0.001, rpu: late[3].rpu)
        #expect(throws: DolbyVisionExport.Refusal.frameTimingMismatch) {
            try DolbyVisionExport.assign(late, toSamplesOf: track)
        }
    }

    // Validates: MED-005
    /// An RPU's NAL unit takes the length field `hvcC` gives, and one that field cannot
    /// hold is refused.
    @Test func anRPUNALUnitTakesTheStreamsLengthField() throws {
        let rpu = Data([0x08, 0x09])
        #expect(try DolbyVisionExport.rpuNALUnit(rpu, lengthSize: 4) == Data([0, 0, 0, 4, 0x7C, 0x01, 0x08, 0x09]))
        #expect(try DolbyVisionExport.rpuNALUnit(rpu, lengthSize: 2) == Data([0, 4, 0x7C, 0x01, 0x08, 0x09]))
        #expect(throws: DolbyVisionExport.Refusal.nalLengthTooShort) {
            try DolbyVisionExport.rpuNALUnit(Data(count: 300), lengthSize: 1)
        }
    }

    // MARK: - Support

    private func export(
        _ clip: GeneratedVideoClip, named name: String = "clip.mp4", settings: ExportSettings = .default
    ) async throws -> (original: URL, exported: URL) {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: name)
        try await clip.write(to: original)
        return try await export(at: original, in: directory, settings: settings)
    }

    private func export(
        at original: URL, in directory: URL, settings: ExportSettings = .default
    ) async throws -> (original: URL, exported: URL) {
        let folder = directory.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outcome = try await MediaExporter.export(
            item(at: original, in: directory), settings: settings, to: folder,
            materialization: localOriginals, volumeCapacity: ampleVolumeCapacity
        )
        guard case let .exported(url) = outcome else {
            Issue.record("export ended \(outcome)")
            throw CancellationError()
        }
        return (original, url)
    }

    /// Appends a top-level ISO `meta` shaped like a camera's: `hdlr` (`nrtm`), `iinf` with
    /// one item, an `iloc` version 1 locating it by `constructionMethod`, its `idat`, and an
    /// `xml ` box.
    private func appendCameraMeta(to url: URL, constructionMethod: UInt16) throws {
        func box(_ type: String, _ payload: Data) -> Data {
            var data = Data()
            data.appendBigEndian(UInt32(8 + payload.count))
            data.append(Data(type.utf8))
            return data + payload
        }
        let itemData = Data("lens profile".utf8)
        var handler = Data(count: 8)
        handler.append(Data("nrtm".utf8))
        handler.append(Data(count: 12))
        handler.append(Data("Non-Real Time Metadata\0".utf8))
        var entry = Data([0, 0, 0, 0, 0, 1, 0, 0])
        entry.append(Data("prof\0".utf8))
        var info = Data([0, 0, 0, 0, 0, 1])
        info.append(box("infe", Data([2, 0, 0, 0]) + entry))
        // Version 1; offsets and lengths 4 bytes, no base offset or index; one item, one
        // extent at offset 0 of the item's data.
        var locations = Data([1, 0, 0, 0, 0x44, 0x00, 0, 1, 0, 1])
        locations.appendBigEndian(constructionMethod)
        locations.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 0])
        locations.appendBigEndian(UInt32(itemData.count))
        let xml = Data("<?xml version=\"1.0\"?><NonRealTimeMeta/>".utf8)
        let meta = box("meta", Data(count: 4) + box("hdlr", handler) + box("iinf", info)
            + box("iloc", locations) + box("idat", itemData) + box("xml ", Data(count: 4) + xml))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: meta)
    }

    private func item(at url: URL, in directory: URL) throws -> EditedMediaItem {
        let id = try MediaAssetID(
            libraryRootPath: CatalogPath.normalizedExistingDirectoryPath(for: directory),
            relativePath: MediaRelativePath(rawValue: url.lastPathComponent)
        )
        return EditedMediaItem(id: id, isVideo: true, recipe: .neutral, sourceSize: nil)
    }

    private func expectOriginalPlusDolbyVision(original: URL, exported: URL, level: Int) async throws {
        let before = try MovieContainer(contentsOf: original)
        let after = try MovieContainer(contentsOf: exported)
        let videoIndex = try #require(try before.videoTrackIndex())
        #expect(before.tracks.count == after.tracks.count)
        #expect(before.tracks.count >= 2, "The clip has a sound track to compare")

        // Boxes: only what the rewrite owns differs.
        let changed: Set<MovieBoxType> = [.movie, .track, .media, .mediaInformation, .sampleTable, .mediaData,
                                          .sampleSizes, .chunkOffsets, .chunkOffsets64, .sampleDescription]
        let beforeLeaves = try leaves(of: before).filter { !changed.contains($0.type) }
        let afterLeaves = try leaves(of: after).filter { !changed.contains($0.type) }
        #expect(beforeLeaves.map(\.type) == afterLeaves.map(\.type))
        #expect(beforeLeaves.map(\.bytes) == afterLeaves.map(\.bytes))
        let videoBefore = before.tracks[videoIndex]
        let videoAfter = after.tracks[videoIndex]
        let entryBefore = try videoBefore.onlySampleEntry()
        let entryAfter = try videoAfter.onlySampleEntry()
        // `dvvC` follows the entry's last child box, ahead of a QuickTime terminator.
        let children = try MovieByteReader(before.bytes).boxes(
            in: entryBefore.offset + DolbyVisionExport.visualSampleEntryHeader ..< entryBefore.end
        )
        let split = try #require(children.last).end - entryBefore.offset
        let oldEntry = before.data(of: entryBefore)
        #expect(oldEntry.dropFirst(8).prefix(split - 8) + DolbyVisionExport.configurationBox(level: level)
            + oldEntry.dropFirst(split) == after.data(of: entryAfter).dropFirst(8))

        // Samples: the sound unchanged, every video sample the original plus one RPU.
        var rpus: [Data] = []
        for (trackBefore, trackAfter) in zip(before.tracks, after.tracks) {
            #expect(trackBefore.sampleSizes.count == trackAfter.sampleSizes.count)
            for index in trackBefore.sampleSizes.indices {
                let old = before.sample(index, of: trackBefore)
                let new = after.sample(index, of: trackAfter)
                if trackBefore.handler != .videoHandler {
                    #expect(new == old)
                    continue
                }
                #expect(new.prefix(old.count) == old)
                let unit = new.dropFirst(old.count)
                let length = unit.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                #expect(length == unit.count - 4)
                #expect(Array(unit.dropFirst(4).prefix(2)) == [0x7C, 0x01])
                rpus.append(Data(unit.dropFirst(6)))
            }
        }
        #expect(rpus.allSatisfy { !$0.isEmpty })

        // AVFoundation: the format carries Dolby Vision, every frame decodes, and each
        // decoded frame carries the RPU added to its sample.
        let decoded = try await DecodedDolbyVision.read(exported)
        #expect(decoded.hasConfiguration)
        #expect(decoded.frames == videoBefore.sampleSizes.count)
        let presentationOrder = videoBefore.presentationTimes.indices.sorted {
            videoBefore.presentationTimes[$0] < videoBefore.presentationTimes[$1]
        }
        #expect(decoded.rpus == presentationOrder.map { rpus[$0] })
        #expect(try await !DecodedDolbyVision.read(original).hasConfiguration)
    }

    /// Every box of the file in depth-first order, descending into the rewrite's containers.
    private func leaves(of container: MovieContainer) throws -> [(type: MovieBoxType, bytes: Data)] {
        let reader = MovieByteReader(container.bytes)
        let descend: Set<MovieBoxType> = [.movie, .track, .media, .mediaInformation, .sampleTable]
        func walk(_ boxes: [MovieBox]) throws -> [(type: MovieBoxType, bytes: Data)] {
            try boxes.flatMap { box -> [(type: MovieBoxType, bytes: Data)] in
                descend.contains(box.type)
                    ? try [(box.type, Data())] + walk(reader.boxes(in: box.payload))
                    : [(box.type, Data(container.data(of: box)))]
            }
        }
        return try walk(container.topLevel)
    }
}

/// AVFoundation's view of an exported file: whether its format carries Dolby Vision, how
/// many frames decode, and each frame's RPU in presentation order. The decode runs on a queue
/// of its own: the reader blocks its thread inside every `next()`, and on the cooperative pool
/// parallel decodes held all of a three-core runner's threads (docs/lessons.md).
nonisolated enum DecodedDolbyVision {
    static func read(_ url: URL) async throws -> (hasConfiguration: Bool, frames: Int, rpus: [Data]) {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
        let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] ?? [:]
        let decoded = try await withTaskExecutorPreference(DispatchQueue(label: "net.melisma.OtosTests.decode", qos: .utility)) {
            try await decode(asset: asset, track: track)
        }
        return (atoms["dvvC"] != nil, decoded.frames, decoded.rpus)
    }

    private static func decode(asset: AVURLAsset, track: AVAssetTrack) async throws -> (frames: Int, rpus: [Data]) {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var frames = 0
        var rpus: [(time: Double, rpu: Data)] = []
        while let sample = try await provider.next() {
            let rpu = sample.withUnsafeSampleBuffer { buffer -> Data? in
                CMSampleBufferGetImageBuffer(buffer).flatMap {
                    CVBufferCopyAttachment($0, "DolbyVisionRPUData" as CFString, nil) as? Data
                }
            }
            frames += 1
            if let rpu {
                rpus.append((sample.presentationTimeStamp.seconds, rpu))
            }
        }
        return (frames, rpus.sorted { $0.time < $1.time }.map(\.rpu))
    }
}
