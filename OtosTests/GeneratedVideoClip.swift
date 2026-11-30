import AVFoundation
import CoreMedia
import Foundation
@testable import OtosKit
import Synchronization
import Testing
import UniformTypeIdentifiers
import VideoToolbox

/// Small videos written in the test with `AVAssetWriter`: HEVC in HLG (with or without the
/// Dolby Vision metadata Apple's encoder adds by default, 4:2:0 or 4:2:2 as a camera records
/// it) or SDR, in MP4 or QuickTime, optionally with an AAC sound track, a timed-metadata track
/// describing the video (one sample per frame, as a camera's `rtmd` track), a title in the
/// container's metadata (and a QuickTime movie's camera maker, as a phone writes it), a second video track, a preferred transform, the movie box first, or
/// as a fragmented MP4 (Apple's HLS fMP4 profile: the initialization segment, then
/// `moof`/`mdat` segments, in one file). `CameraBoxes` appends the top-level boxes a camera
/// writes.
nonisolated struct GeneratedVideoClip {
    enum Picture {
        /// HEVC Main 10, BT.2020 HLG, as a camera records it.
        case hlg
        /// HEVC Main 10, BT.2020 HLG, with Apple's encoder adding Dolby Vision 8.4.
        case hlgWithDolbyVision
        /// HEVC 8-bit, BT.709.
        case sdr
    }

    var picture: Picture = .hlg
    var fileType: AVFileType = .mp4
    var width = 320
    var height = 180
    var frames = 30
    var framesPerSecond: Int32 = 30
    var withSound = true
    /// HEVC Main 4:2:2 10, as a Sony camera records HLG.
    var chroma422 = false
    var withTimedMetadata = false
    var videoTracks = 1
    var movieBoxFirst = false
    var fragmented = false
    /// The video tracks' `preferredTransform`: a quarter turn is how a phone held upright
    /// records, its frames stored on their side.
    var transform: CGAffineTransform = .identity
    /// The camera's maker, written as `com.apple.quicktime.make` in a QuickTime movie's
    /// metadata, as an iPhone writes `Apple`.
    var make: String?

    func write(to url: URL) async throws {
        // A movie writer defragments its file when it finishes, so a fragmented clip comes
        // from the segment writer instead.
        let segments = SegmentCollector()
        let writer: AVAssetWriter
        if fragmented {
            writer = AVAssetWriter(contentType: .mpeg4Movie)
            writer.outputFileTypeProfile = .mpeg4AppleHLS
            writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 3)
            writer.initialSegmentStartTime = .zero
            writer.delegate = segments
        } else {
            writer = try AVAssetWriter(outputURL: url, fileType: fileType)
            writer.shouldOptimizeForNetworkUse = movieBoxFirst
            let title = AVMutableMetadataItem()
            title.identifier = fileType == .mp4 ? .iTunesMetadataSongName : .quickTimeMetadataTitle
            title.value = "Generated clip" as NSString
            writer.metadata = [title] + (make.map { make in
                let item = AVMutableMetadataItem()
                item.identifier = .quickTimeMetadataMake
                item.value = make as NSString
                return [item]
            } ?? [])
        }

        let inputs = (0 ..< videoTracks).map { _ in AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings) }
        let pixelFormat = chroma422 ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let adaptors = inputs.map {
            AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: $0, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            ])
        }
        for input in inputs {
            input.expectsMediaDataInRealTime = true
            input.transform = transform
            writer.add(input)
        }
        let sound = withSound ? AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
        ]) : nil
        if let sound {
            sound.expectsMediaDataInRealTime = true
            writer.add(sound)
        }
        let metadata = try withTimedMetadata ? Self.timedMetadataInput(describing: inputs[0]) : nil
        if let metadata {
            metadata.assetWriterInput.expectsMediaDataInRealTime = true
            writer.add(metadata.assetWriterInput)
        }
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        // Fed by hand, one input after another, so every input is real-time: otherwise the
        // writer holds the video for the sound once the encoder keeps frames back to reorder
        // them, and with a moving picture and sound its video input never became ready again
        // after 40 to 75 frames (measured, at any lead of the sound up to three seconds).
        // Sound is appended alongside each frame, up to that frame's end.
        var soundWritten = 0
        for frame in 0 ..< frames {
            for (input, adaptor) in zip(inputs, adaptors) {
                try await waitForReady(input, of: writer)
                try adaptor.append(pixelBuffer(adaptor, frame: frame), withPresentationTime: CMTime(
                    value: CMTimeValue(frame), timescale: framesPerSecond
                ))
            }
            if let metadata {
                try await waitForReady(metadata.assetWriterInput, of: writer)
                let item = AVMutableMetadataItem()
                item.identifier = Self.frameMetadataIdentifier
                item.dataType = kCMMetadataBaseDataType_UTF8 as String
                item.value = "frame \(frame)" as NSString
                let group = AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(
                    start: CMTime(value: CMTimeValue(frame), timescale: framesPerSecond),
                    duration: CMTime(value: 1, timescale: framesPerSecond)
                ))
                guard metadata.append(group) else {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
            }
            if let sound {
                let through = (frame + 1) * 44100 / Int(framesPerSecond)
                while soundWritten < through {
                    try await waitForReady(sound, of: writer)
                    let count = min(1024, through - soundWritten)
                    try sound.append(toneBuffer(startingAt: soundWritten, count: count))
                    soundWritten += count
                }
            }
        }
        inputs.forEach { $0.markAsFinished() }
        sound?.markAsFinished()
        metadata?.assetWriterInput.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error {
            throw error
        }
        if fragmented {
            try segments.data.withLock { $0 }.write(to: url)
        }
    }

    private var videoSettings: [String: Any] {
        var compression: [String: Any] = [:]
        var settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height]
        switch picture {
        case .hlg, .hlgWithDolbyVision:
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
            compression[AVVideoProfileLevelKey] = chroma422 ? kVTProfileLevel_HEVC_Main42210_AutoLevel : kVTProfileLevel_HEVC_Main10_AutoLevel
            if picture == .hlg {
                compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_None
            }
        case .sdr:
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        }
        settings[AVVideoCompressionPropertiesKey] = compression
        return settings
    }

    static let frameMetadataIdentifier = AVMetadataIdentifier("mdta/net.melisma.OtosTests.frame")

    /// A boxed timed-metadata input whose track describes `video` (`cdsc`), as a camera ties
    /// its per-frame metadata to the picture.
    private static func timedMetadataInput(describing video: AVAssetWriterInput) throws -> AVAssetWriterInputMetadataAdaptor {
        let specification: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: frameMetadataIdentifier.rawValue,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_UTF8 as String,
        ]
        var description: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: nil, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [specification] as CFArray,
            formatDescriptionOut: &description
        )
        let input = try AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: #require(description))
        input.addTrackAssociation(withTrackOf: video, type: AVAssetTrack.AssociationType.metadataReferent.rawValue)
        return AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
    }

    /// Waits for `input` to take more data; a writer that failed never will, so its error
    /// ends the wait.
    private func waitForReady(_ input: AVAssetWriterInput, of writer: AVAssetWriter) async throws {
        while !input.isReadyForMoreMediaData {
            if writer.status == .failed {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
            // time: poll — the writer reports readiness only through this flag here.
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// A moving luma ramp over neutral chroma, 10 bits in the high bits of 16.
    private func pixelBuffer(_ adaptor: AVAssetWriterInputPixelBufferAdaptor, frame: Int) throws -> CVPixelBuffer {
        let pool = try #require(adaptor.pixelBufferPool)
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt16.self)
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        for y in 0 ..< height {
            for x in 0 ..< width {
                luma[y * lumaRow + x] = UInt16(64 + ((x + y + frame * 40) % 876)) << 6
            }
        }
        let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt16.self)
        let chromaCount = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / 2 * CVPixelBufferGetHeightOfPlane(buffer, 1)
        for index in 0 ..< chromaCount {
            chroma[index] = 512 << 6
        }
        return buffer
    }

    /// `count` frames of a 440 Hz tone, 16-bit mono at 44.1 kHz.
    private func toneBuffer(startingAt start: Int, count: Int) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(
            mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format
        )
        var samples = (0 ..< count).map { Int16(sin(Double(start + $0) * 2 * .pi * 440 / 44100) * 8000) }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: count * 2, flags: 0, blockBufferOut: &block
        )
        let data = try #require(block)
        CMBlockBufferReplaceDataBytes(with: &samples, blockBuffer: data, offsetIntoDestination: 0, dataLength: count * 2)
        var buffer: CMSampleBuffer?
        try CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: data, formatDescription: #require(format), sampleCount: count,
            presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 44100), packetDescriptions: nil,
            sampleBufferOut: &buffer
        )
        return try #require(buffer)
    }
}

/// The top-level boxes a camera writes after the movie, appended to a generated clip: an ISO
/// `meta` shaped like Sony's (`hdlr` `nrtm`, `iinf` with one item, an `iloc` version 1 locating
/// it by `constructionMethod`, its `idat`, and an `xml ` box), and a `uuid` box.
nonisolated enum CameraBoxes {
    static let uuidPayload = Data("PROF".utf8) + Data((0 ..< 28).map { UInt8($0) })

    static func appendMeta(to url: URL, constructionMethod: UInt16) throws {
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
        try append(box("meta", Data(count: 4) + box("hdlr", handler) + box("iinf", info)
                + box("iloc", locations) + box("idat", itemData) + box("xml ", Data(count: 4) + xml)), to: url)
    }

    static func appendUUID(to url: URL) throws {
        try append(box("uuid", uuidPayload), to: url)
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        var data = Data()
        data.appendBigEndian(UInt32(8 + payload.count))
        data.append(Data(type.utf8))
        return data + payload
    }

    private static func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }
}

/// The segments a fragmented writer hands its delegate, in order.
final nonisolated class SegmentCollector: NSObject, AVAssetWriterDelegate, Sendable {
    let data = Mutex(Data())

    func assetWriter(_: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType _: AVAssetSegmentType) {
        data.withLock { $0.append(segmentData) }
    }
}
