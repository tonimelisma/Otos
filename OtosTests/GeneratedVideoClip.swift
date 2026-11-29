import AVFoundation
import CoreMedia
import Foundation
import Synchronization
import Testing
import UniformTypeIdentifiers
import VideoToolbox

/// Small videos written in the test with `AVAssetWriter`: HEVC in HLG (with or without the
/// Dolby Vision metadata Apple's encoder adds by default) or SDR, in MP4 or QuickTime,
/// optionally with an AAC sound track, a title in the container's metadata, a second video
/// track, the movie box first, or as a fragmented MP4 (Apple's HLS fMP4 profile: the
/// initialization segment, then `moof`/`mdat` segments, in one file).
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
    var videoTracks = 1
    var movieBoxFirst = false
    var fragmented = false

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
            writer.metadata = [title]
        }

        let inputs = (0 ..< videoTracks).map { _ in AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings) }
        let adaptors = inputs.map {
            AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: $0, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            ])
        }
        inputs.forEach(writer.add)
        let sound = withSound ? AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
        ]) : nil
        if let sound {
            writer.add(sound)
        }
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        // The writer interleaves its inputs and stops taking one that runs ahead of the
        // others, so sound is appended alongside each frame, up to that frame's end.
        var soundWritten = 0
        for frame in 0 ..< frames {
            for (input, adaptor) in zip(inputs, adaptors) {
                try await waitForReady(input, of: writer)
                try adaptor.append(pixelBuffer(adaptor, frame: frame), withPresentationTime: CMTime(
                    value: CMTimeValue(frame), timescale: framesPerSecond
                ))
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
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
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

/// The segments a fragmented writer hands its delegate, in order.
final nonisolated class SegmentCollector: NSObject, AVAssetWriterDelegate, Sendable {
    let data = Mutex(Data())

    func assetWriter(_: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType _: AVAssetSegmentType) {
        data.withLock { $0.append(segmentData) }
    }
}
