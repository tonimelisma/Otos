import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

/// Writes a photo as Otos shows it, or a video's edited range, to a file for a hand-off
/// (ADR 0037) or an export (ADR 0038). One owner, so both write the same file for the same
/// photo:
/// - a rendered image as JPEG or HEIC, carrying the original's Exif, GPS, TIFF and IPTC
///   metadata except what rendering made untrue: the pixels are upright and may be
///   cropped or scaled, so orientation and pixel size are reset rather than copied;
/// - a video's range: copied without re-encoding, its metadata kept, when its edit is only a
///   trim; re-encoded through its edit otherwise.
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

    @concurrent
    static func writeImage(
        _ image: CGImage,
        as type: UTType,
        quality: Double,
        metadataOf original: URL,
        removingLocation: Bool,
        to url: URL
    ) async throws {
        guard type == .jpeg || type == .heic else {
            throw WriteError.unsupportedType
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let source = CGImageSourceCreateWithURL(original as CFURL, nil),
           let originalProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        {
            var keys = [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary]
            if !removingLocation {
                keys.append(kCGImagePropertyGPSDictionary)
            }
            for key in keys {
                properties[key] = originalProperties[key]
            }
        }
        properties[kCGImagePropertyOrientation] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            properties[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension)
            exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension)
            properties[kCGImagePropertyExifDictionary] = exif
        }
        // Encoded into memory and then written, so the two can fail apart: Image I/O
        // reports only that a destination did not finalize, while the file write throws
        // the volume's own error (`ENOSPC` on a full disk).
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded as CFMutableData, type.identifier as CFString, 1, nil) else {
            throw WriteError.encodeFailed
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw WriteError.encodeFailed
        }
        do {
            try (encoded as Data).write(to: url)
        } catch {
            throw FreeSpaceFloor.refusedForSpace(error) ? WriteError.outOfSpace : error
        }
    }

    /// The recipe's range of a video (the whole video when it is untrimmed) as a QuickTime
    /// movie. A recipe that changes no pixel copies the range without re-encoding, a log clip
    /// too (an unedited export is the original, issue #7); any other re-encodes the video
    /// drawn through its edit (`VideoEditComposition`), keeping the source's dynamic range —
    /// HEVC for an HEVC or HDR source and for a log clip, which its conversion makes HLG
    /// (ADR 0066), H.264 otherwise. Removing
    /// location applies AVFoundation's sharing filter, which drops location and other
    /// identifying metadata.
    @concurrent
    static func writeVideo(_ original: URL, recipe: EditRecipe, removingLocation: Bool, to url: URL) async throws {
        let session = try await videoExportSession(original, recipe: recipe)
        if removingLocation {
            session.metadataItemFilter = .forSharing()
        }
        let started = ContinuousClock.now
        do {
            try await session.export(to: url, as: .mov)
        } catch {
            throw Self.isDiskFull(error) ? WriteError.outOfSpace : error
        }
        OtosLog.mediaIO.noticeOperation("video.write", phase: "finish", fields: [
            "reencoded": "\(session.videoComposition != nil)",
            "preset": session.presetName,
            "ms": "\(DiagnosticsTiming.milliseconds(ContinuousClock.now - started))",
        ])
    }

    /// The bytes `writeVideo` is expected to write for the recipe's range: AVFoundation's
    /// estimate for a re-encode, the range's share of the original for a copy.
    @concurrent
    static func estimatedVideoBytes(_ original: URL, recipe: EditRecipe, originalBytes: Int64) async throws -> Int64 {
        let session = try await videoExportSession(original, recipe: recipe)
        guard session.videoComposition != nil else {
            return originalBytes
        }
        return try await max(originalBytes, session.estimatedOutputFileLengthInBytes)
    }

    private static func videoExportSession(_ original: URL, recipe: EditRecipe) async throws -> AVAssetExportSession {
        let asset = AVURLAsset(url: original)
        let duration = try await asset.load(.duration)
        let start = recipe.trimStart.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .zero
        let end = recipe.trimEnd.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? duration
        // Only an edit re-encodes: a log clip's conversion alone is how Otos shows it, not a
        // change of the file.
        let composition = recipe.editsPixels ? try await VideoEditComposition.make(for: asset, recipe: recipe) : nil
        let preset: String = if let composition {
            try await Self.keepsHEVC(asset, composition: composition)
                ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        } else {
            AVAssetExportPresetPassthrough
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw WriteError.exportUnavailable
        }
        session.timeRange = CMTimeRange(start: start, end: end)
        session.videoComposition = composition
        return session
    }

    /// Whether a re-encode of `asset` stays HEVC: its video is HEVC already, or HDR — as
    /// recorded or as its composition writes it — which H.264 does not carry.
    private static func keepsHEVC(_ asset: AVAsset, composition: AVVideoComposition) async throws -> Bool {
        if composition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG {
            return true
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first
        else {
            return false
        }
        if CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC {
            return true
        }
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        return transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            || transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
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
