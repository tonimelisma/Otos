import CoreGraphics
import Foundation
import ImageIO
@testable import OtosKit
import Testing
import UniformTypeIdentifiers

/// MED-010: a photo Otos writes carries what its original says about it, and nothing the
/// rendering made untrue.
@Suite(.testScope)
struct WrittenPhotoMetadataTests {
    // Validates: MED-010
    @Test(arguments: [UTType.jpeg, UTType.heic])
    func everythingTheOriginalSaysIsCarried(_ type: UTType) async throws {
        let (original, written) = try await write(as: type)
        let before = try properties(of: original), after = try properties(of: written)

        // The lens and serial number a camera records in its auxiliary block.
        let aux = try #require(after[kCGImagePropertyExifAuxDictionary] as? [CFString: Any])
        #expect(aux[kCGImagePropertyExifAuxLensModel] as? String == "Test 50mm f/1.4")
        #expect(aux[kCGImagePropertyExifAuxSerialNumber] as? String == "0012345")
        // What only XMP holds: no Exif or IPTC field carries these.
        let tags = try xmp(of: written)
        #expect(tags["xmpRights:Marked"] == "True")
        #expect(tags["xmp:Label"] == "Review")
        #expect(tags["lr:hierarchicalSubject"] != nil)
        // And what was carried before still is.
        let exif = try #require(after[kCGImagePropertyExifDictionary] as? [CFString: Any])
        #expect(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2020:01:02 03:04:05")
        #expect(exif[kCGImagePropertyExifLensModel] as? String == "Test Lens")
        let tiff = try #require(after[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect(tiff[kCGImagePropertyTIFFMake] as? String == "Testcam")
        #expect(tiff[kCGImagePropertyTIFFArtist] as? String == "Sam Example")
        let iptc = try #require(after[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        #expect(iptc[kCGImagePropertyIPTCKeywords] as? [String] == ["one", "two"])
        #expect(after[kCGImagePropertyGPSDictionary] != nil)
        #expect(before[kCGImagePropertyGPSDictionary] != nil)
    }

    // Validates: MED-010
    @Test(arguments: [UTType.jpeg, UTType.heic])
    func whatRenderingMadeUntrueIsNotCarried(_ type: UTType) async throws {
        let (original, written) = try await write(as: type)
        let before = try properties(of: original), after = try properties(of: written)

        // The original says sRGB, turned, with a tagged face.
        let exifBefore = try #require(before[kCGImagePropertyExifDictionary] as? [CFString: Any])
        #expect(exifBefore[kCGImagePropertyExifColorSpace] as? Int == 1)
        #expect(before[kCGImagePropertyOrientation] as? Int == 6)
        #expect(try xmp(of: original).keys.contains { $0.hasPrefix("mwg-rs:") })

        // The written pixels are Display P3 and upright: the file says so, or says nothing.
        let exif = try #require(after[kCGImagePropertyExifDictionary] as? [CFString: Any])
        let space = exif[kCGImagePropertyExifColorSpace] as? Int
        #expect(space == nil || space == 65535)
        #expect(after[kCGImagePropertyOrientation] as? Int == 1)
        #expect(exif[kCGImagePropertyExifPixelXDimension] as? Int == 48)
        #expect(exif[kCGImagePropertyExifPixelYDimension] as? Int == 32)
        // A face's place in the original's frame is not its place in this one.
        let tags = try xmp(of: written)
        #expect(!tags.keys.contains { $0.hasPrefix("mwg-rs:") })
        // Apple's maker notes pair a still with its movie and name its burst: a file written
        // alone is neither.
        #expect(before[kCGImagePropertyMakerAppleDictionary] != nil)
        #expect(after[kCGImagePropertyMakerAppleDictionary] == nil)
    }

    // Validates: MED-010
    @Test(arguments: [UTType.jpeg, UTType.heic])
    func theFileIsDatedWhenItWasWrittenOnlyBesideItsCaptureDate(_ type: UTType) async throws {
        let (_, written) = try await write(as: type)
        let tiff = try #require(properties(of: written)[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        let changed = try #require(tiff[kCGImagePropertyTIFFDateTime] as? String)
        #expect(changed != "2020:01:02 03:04:05")
        #expect(changed.hasPrefix("\(Calendar.current.component(.year, from: .now)):"))

        // A file whose only date is this one keeps it: a reader with nothing else would date
        // the photo to the day it was written.
        let (_, undated) = try await write(as: type, capturedAt: nil)
        let kept = try #require(properties(of: undated)[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect(kept[kCGImagePropertyTIFFDateTime] as? String == "2020:01:02 03:04:05")
    }

    // Validates: MED-010
    @Test(arguments: [UTType.jpeg, UTType.heic])
    func removingLocationRemovesEveryPlaceTheFileNames(_ type: UTType) async throws {
        let (original, written) = try await write(as: type, removingLocation: true)
        #expect(try xmp(of: original)["photoshop:City"] == "Testville")

        let after = try properties(of: written)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        let iptc = after[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        #expect(iptc[kCGImagePropertyIPTCCity] == nil)
        #expect(iptc[kCGImagePropertyIPTCCountryPrimaryLocationName] == nil)
        #expect(iptc[kCGImagePropertyIPTCSubLocation] == nil)
        let tags = try xmp(of: written)
        #expect(tags.keys.filter { $0.hasPrefix("exif:GPS") || $0.hasPrefix("photoshop:C") || $0.contains("Location") } == [])
        // Everything else stays.
        #expect(iptc[kCGImagePropertyIPTCKeywords] as? [String] == ["one", "two"])
        #expect(tags["xmp:Label"] == "Review")
    }

    // Validates: MED-010
    @Test func anOriginalThatSaysNothingWritesAPlainFile() async throws {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "plain.jpg")
        try writeGradientJPEG(to: original)
        let written = directory.appending(path: "written.heic")
        try await MediaFileWriter.writeImage(
            Self.picture(), gain: nil, as: .heic, quality: 0.9, metadataOf: original, removingLocation: false, to: written
        )
        let after = try properties(of: written)
        #expect(after[kCGImagePropertyOrientation] as? Int == 1)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        #expect((after[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFDateTime] == nil)
    }

    // MARK: - Support

    /// A 48 × 32 Display P3 picture, as a rendering is.
    private static func picture() throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try #require(CGContext(
            data: nil, width: 48, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
        return try #require(context.makeImage())
    }

    /// Writes an original that says a great deal, then the picture with that original's
    /// metadata, as an export does.
    private func write(
        as type: UTType,
        capturedAt: String? = "2020:01:02 03:04:05",
        removingLocation: Bool = false
    ) async throws -> (original: URL, written: URL) {
        let directory = try makeTestDirectory()
        let original = directory.appending(path: "original.jpg")
        try Self.writeOriginal(to: original, capturedAt: capturedAt)
        let written = directory.appending(path: "written.\(type.preferredFilenameExtension ?? "out")")
        try await MediaFileWriter.writeImage(
            Self.picture(), gain: nil, as: type, quality: 0.9, metadataOf: original, removingLocation: removingLocation, to: written
        )
        return (original, written)
    }

    private static func writeOriginal(to url: URL, capturedAt: String?) throws {
        let staged = url.deletingLastPathComponent().appending(path: "staged.jpg")
        var exif: [CFString: Any] = [kCGImagePropertyExifColorSpace: 1, kCGImagePropertyExifLensModel: "Test Lens"]
        exif[kCGImagePropertyExifDateTimeOriginal] = capturedAt
        let image = try #require(gradientImage(width: 96, height: 64))
        let first = try #require(CGImageDestinationCreateWithURL(staged as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(first, image, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyExifAuxDictionary: [
                kCGImagePropertyExifAuxLensModel: "Test 50mm f/1.4", kCGImagePropertyExifAuxSerialNumber: "0012345",
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Testcam", kCGImagePropertyTIFFOrientation: 6, kCGImagePropertyTIFFArtist: "Sam Example",
                kCGImagePropertyTIFFDateTime: "2020:01:02 03:04:05",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 60.17, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 24.94, kCGImagePropertyGPSLongitudeRef: "E",
            ],
            kCGImagePropertyMakerAppleDictionary: ["17": "0000-PAIRING-ID", "11": "0000-BURST-ID"],
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCKeywords: ["one", "two"], kCGImagePropertyIPTCCity: "Testville",
                kCGImagePropertyIPTCCountryPrimaryLocationName: "Testland", kCGImagePropertyIPTCSubLocation: "Test Square",
            ],
        ] as CFDictionary)
        try #require(CGImageDestinationFinalize(first))

        // The fields only XMP holds are added to the tree Image I/O read back.
        let source = try #require(CGImageSourceCreateWithURL(staged as CFURL, nil))
        let read = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        let tree = try #require(CGImageMetadataCreateMutableCopy(read))
        for (uri, prefix) in [
            ("http://ns.adobe.com/lightroom/1.0/", "lr"), ("http://www.metadataworkinggroup.com/schemas/regions/", "mwg-rs"),
        ] {
            #expect(CGImageMetadataRegisterNamespaceForPrefix(tree, uri as CFString, prefix as CFString, nil))
        }
        #expect(CGImageMetadataSetValueWithPath(tree, nil, "xmpRights:Marked" as CFString, "True" as CFString))
        #expect(CGImageMetadataSetValueWithPath(tree, nil, "xmp:Label" as CFString, "Review" as CFString))
        #expect(CGImageMetadataSetValueWithPath(tree, nil, "lr:hierarchicalSubject" as CFString, ["Places|Home"] as CFArray))
        #expect(CGImageMetadataSetValueWithPath(tree, nil, "mwg-rs:Regions" as CFString, "a face at 0.5, 0.5" as CFString))
        let second = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(second, image, tree, nil)
        try #require(CGImageDestinationFinalize(second))
        try FileManager.default.removeItem(at: staged)
    }

    private func properties(of url: URL) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    /// The file's top-level XMP tags by `prefix:name`, each with its value as text (empty for
    /// a structure).
    private func xmp(of url: URL) throws -> [String: String] {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        guard let tree = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let tags = CGImageMetadataCopyTags(tree) as? [CGImageMetadataTag]
        else {
            return [:]
        }
        var found: [String: String] = [:]
        for tag in tags {
            guard let prefix = CGImageMetadataTagCopyPrefix(tag) as String?, let name = CGImageMetadataTagCopyName(tag) as String? else {
                continue
            }
            found["\(prefix):\(name)"] = CGImageMetadataTagCopyValue(tag) as? String ?? ""
        }
        return found
    }
}
