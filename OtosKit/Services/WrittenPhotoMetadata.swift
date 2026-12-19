import CoreGraphics
import Foundation
import ImageIO
import MediaMetadata

/// What a photo Otos writes says about itself (MED-010): everything its original says, in
/// Exif, IPTC and XMP alike, but for what the rendering made untrue.
///
/// The original's metadata is read as one tree (`CGImageSourceCopyMetadataAtIndex`, which
/// holds a file's Exif, TIFF, GPS and IPTC fields beside its XMP) and copied tag by tag into
/// a new one. A copy of the tree itself would also carry the maker's notes, which hold no
/// field a rendering can keep: an iPhone's pair a still with its movie and name its burst.
nonisolated enum WrittenPhotoMetadata {
    /// The metadata of `original` for `image`, rendered from it: upright, in its own colour
    /// space, possibly cropped or scaled.
    static func tree(
        of original: URL,
        for image: CGImage,
        removingLocation: Bool,
        isRawConversion: Bool,
        writtenAt: Date = .now
    ) -> CGImageMetadata {
        let tree = CGImageMetadataCreateMutable()
        var carried = 0
        var refused = 0
        var recordsCapture = false
        let source = CGImageSourceCreateWithURL(original as CFURL, nil)
        if let source, let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        {
            recordsCapture = exif[kCGImagePropertyExifDateTimeOriginal] != nil || exif[kCGImagePropertyExifDateTimeDigitized] != nil
        }
        if let source,
           let read = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
           let tags = CGImageMetadataCopyTags(read) as? [CGImageMetadataTag]
        {
            for tag in tags {
                guard let namespace = CGImageMetadataTagCopyNamespace(tag) as String?,
                      let prefix = CGImageMetadataTagCopyPrefix(tag) as String?,
                      let name = CGImageMetadataTagCopyName(tag) as String?
                else {
                    refused += 1
                    continue
                }
                guard isCarried(namespace: namespace, name: name, removingLocation: removingLocation) else {
                    continue
                }
                let path = "\(prefix):\(name)"
                CGImageMetadataRegisterNamespaceForPrefix(tree, namespace as CFString, prefix as CFString, nil)
                if CGImageMetadataSetTagWithPath(tree, nil, path as CFString, tag) {
                    carried += 1
                } else {
                    refused += 1
                }
            }
        }
        if refused > 0 {
            OtosLog.mediaIO.noticeOperation("write.metadata", phase: "tagsRefused", fields: [
                "name": original.lastPathComponent, "refused": "\(refused)", "carried": "\(carried)",
            ])
        }
        set(tree, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, 1 as CFNumber)
        set(tree, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, image.width as CFNumber)
        set(tree, kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, image.height as CFNumber)
        let isSRGB = image.colorSpace?.name == CGColorSpace.sRGB
        set(tree, kCGImagePropertyExifDictionary, kCGImagePropertyExifColorSpace, (isSRGB ? 1 : 65535) as CFNumber)
        // Only a conversion kept in the library says it is one (ADR 0089): a copy made from it
        // for elsewhere is a photo of its own.
        if isRawConversion {
            set(tree, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFSoftware, RawConversionMark.software as CFString)
        } else if text(tree, "xmp:CreatorTool") == RawConversionMark.software {
            CGImageMetadataRemoveTagWithPath(tree, nil, "xmp:CreatorTool" as CFString)
        }
        // The date the file was changed is now, said only beside the date the photo was
        // taken: a reader of a file that has no other date takes this one for it.
        if recordsCapture {
            let (date, offset) = changed(at: writtenAt)
            set(tree, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFDateTime, date as CFString)
            set(tree, kCGImagePropertyExifDictionary, kCGImagePropertyExifOffsetTime, offset as CFString)
            CGImageMetadataRemoveTagWithPath(tree, nil, "exif:SubsecTime" as CFString)
        }
        return tree
    }

    private static let exif = "http://ns.adobe.com/exif/1.0/"
    private static let tiff = "http://ns.adobe.com/tiff/1.0/"

    /// Namespaces that describe the original's own pixels: where its faces are in its frame
    /// (the Metadata Working Group's, Microsoft's and Apple's regions), how a RAW developer
    /// was to develop it (a reader applies those settings again to a picture that says they
    /// are not applied), and Image I/O's own notes on the file it read.
    private static let ofTheOriginalsPixels: Set<String> = [
        "http://www.metadataworkinggroup.com/schemas/regions/",
        "http://ns.microsoft.com/photo/1.2/",
        "http://ns.apple.com/faceinfo/1.0/",
        "http://ns.adobe.com/camera-raw-settings/1.0/",
        "http://ns.apple.com/ImageIO/1.0/",
    ]

    /// Fields the rendering made untrue: the original's turn, size, encoding and colour
    /// space (the turn, the size and the colour space are set for the picture written; Image
    /// I/O writes the rest), the place of its subject in its frame, a thumbnail of it, and the digests of the
    /// Exif block it had.
    private static let ofTheOriginalsEncoding: [String: Set<String>] = [
        exif: [
            "PixelXDimension", "PixelYDimension", "ColorSpace", "SubjectArea", "SubjectLocation", "NativeDigest",
        ],
        tiff: [
            "Orientation", "ImageWidth", "ImageLength", "BitsPerSample", "Compression", "PhotometricInterpretation",
            "SamplesPerPixel", "PlanarConfiguration", "TileWidth", "TileLength", "NativeDigest",
        ],
        "http://ns.adobe.com/xap/1.0/": ["Thumbnails"],
    ]

    /// Fields that name a place, beside Exif's GPS fields.
    private static let places: [String: Set<String>] = [
        "http://ns.adobe.com/photoshop/1.0/": ["City", "State", "Country"],
        "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/": ["Location", "CountryCode"],
        "http://iptc.org/std/Iptc4xmpExt/2008-02-29/": ["LocationShown", "LocationCreated"],
    ]

    static func isCarried(namespace: String, name: String, removingLocation: Bool) -> Bool {
        if ofTheOriginalsPixels.contains(namespace) || ofTheOriginalsEncoding[namespace]?.contains(name) == true {
            return false
        }
        if removingLocation {
            return !(namespace == exif && name.hasPrefix("GPS")) && places[namespace]?.contains(name) != true
        }
        return true
    }

    private static func set(_ tree: CGMutableImageMetadata, _ dictionary: CFString, _ property: CFString, _ value: CFTypeRef) {
        if !CGImageMetadataSetValueMatchingImageProperty(tree, dictionary, property, value) {
            OtosLog.mediaIO.noticeOperation("write.metadata", phase: "propertyRefused", fields: ["property": property as String])
        }
    }

    private static func text(_ tree: CGImageMetadata, _ path: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(tree, nil, path as CFString) as String?
    }

    /// `date` as Exif writes a date and its offset from UTC, in this Mac's time zone.
    static func changed(at date: Date, in zone: TimeZone = .current) -> (date: String, offset: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func two(_ value: Int?) -> String {
            String(format: "%02d", value ?? 0)
        }
        let seconds = zone.secondsFromGMT(for: date)
        return (
            "\(String(format: "%04d", parts.year ?? 0)):\(two(parts.month)):\(two(parts.day)) \(two(parts.hour)):\(two(parts.minute)):\(two(parts.second))",
            "\(seconds < 0 ? "-" : "+")\(two(abs(seconds) / 3600)):\(two(abs(seconds) / 60 % 60))"
        )
    }
}
