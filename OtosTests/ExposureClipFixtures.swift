import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import Testing

/// Generated clips that record their exposure the way an iPhone HDR clip does, written by
/// AVFoundation itself: per-frame scene illuminance (`com.apple.quicktime.milli-lux`) with the
/// SMPTE-derived ISO and shutter keys in a `mebx` timed-metadata track beside a short video
/// track, and the lens iris as movie-level metadata.
nonisolated enum ExposureClipFixtures {
    static let illuminance = "mdta/com.apple.quicktime.scene-illuminance"
    static let isoSensitivity = "mdta/org.smpte.rdd18.camera.isosensitivity"
    static let shutterSpeedTime = "mdta/org.smpte.rdd18.camera.shutterspeed_time"
    static let lensIrisFNumber = "mdta/com.apple.quicktime.camera.lens_irisfnumber"
    /// `kCMMetadataDataType_QuickTimeMetadataMilliLux`.
    static let milliLux = "com.apple.quicktime.milli-lux"

    /// One frame per entry of `milliLux`, each recording that illuminance with `iso` and
    /// `shutter`; the movie records `fNumber` as its iris.
    static func write(to url: URL, milliLux: [UInt32], iso: String, shutter: String, fNumber: String) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
        ])
        let metadata = try AVAssetWriterInput(
            mediaType: .metadata, outputSettings: nil, sourceFormatHint: formatDescription()
        )
        let groups = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadata)
        writer.add(video)
        writer.add(metadata)
        writer.metadata = [item(lensIrisFNumber, fNumber as NSString, dataType: kCMMetadataBaseDataType_UTF8 as String)]
        #expect(writer.startWriting(), "\(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)
        let frame = try blackFrame(pixels)
        for (index, value) in milliLux.enumerated() {
            let time = CMTime(value: CMTimeValue(index), timescale: 30)
            while !video.isReadyForMoreMediaData || !metadata.isReadyForMoreMediaData {
                // time: poll — the writer reports readiness only through these flags here.
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(pixels.append(frame, withPresentationTime: time))
            let items = [
                item(illuminance, NSNumber(value: value), dataType: Self.milliLux),
                item(isoSensitivity, iso as NSString, dataType: kCMMetadataBaseDataType_UTF8 as String),
                item(shutterSpeedTime, shutter as NSString, dataType: kCMMetadataBaseDataType_UTF8 as String),
            ]
            let range = CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 30))
            #expect(groups.append(AVTimedMetadataGroup(items: items, timeRange: range)))
        }
        video.markAsFinished()
        metadata.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
    }

    /// A three-frame animated HEIF (`public.heics`), written by ImageIO: a still whose movie
    /// header gives it a duration.
    static func writeImageSequence(to url: URL) throws {
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, "public.heics" as CFString, 3, nil)
        )
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for frame in 0 ..< 3 {
            context.setFillColor(red: CGFloat(frame) / 3, green: 0.5, blue: 0.5, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            let properties = [kCGImagePropertyHEICSDictionary: [kCGImagePropertyHEICSDelayTime: 0.1]]
            try CGImageDestinationAddImage(destination, #require(context.makeImage()), properties as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
    }

    private static func formatDescription() throws -> CMFormatDescription {
        let specifications = [
            (illuminance, milliLux),
            (isoSensitivity, kCMMetadataBaseDataType_UTF8 as String),
            (shutterSpeedTime, kCMMetadataBaseDataType_UTF8 as String),
        ].map { identifier, dataType in
            [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: identifier,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: dataType,
            ]
        }
        var description: CMFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: specifications as CFArray,
            formatDescriptionOut: &description
        )
        #expect(status == noErr)
        return try #require(description)
    }

    private static func item(
        _ identifier: String, _ value: NSCopying & NSObjectProtocol, dataType: String
    ) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataIdentifier(rawValue: identifier)
        item.value = value
        item.dataType = dataType
        return item
    }

    private static func blackFrame(_ adaptor: AVAssetWriterInputPixelBufferAdaptor) throws -> CVPixelBuffer {
        let pool = try #require(adaptor.pixelBufferPool)
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        memset(base, 0, CVPixelBufferGetDataSize(buffer))
        return buffer
    }
}
