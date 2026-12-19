import Foundation

/// Walks a JPEG's segments before its image data, once: where its Exif is, and its gain
/// map, in each form one is recorded:
/// - ISO 21496-1: an APP2 segment of the picture that starts with the standard's URN;
/// - Adobe's specification and Android's Ultra HDR: `hdrgm:Version` in the picture's XMP;
/// - Apple's: an auxiliary image, listed in the picture's Multi-Picture Format index (CIPA
///   DC-007), whose own XMP names the gain map's auxiliary type.
///
/// The first two are read from the picture's own segments. Apple's is in a later image of
/// the file, so those are read only for a picture whose Apple maker notes hold an HDR
/// headroom: a camera's JPEG with preview images in its index costs nothing more.
struct JPEGSegments {
    /// Where the Exif segment's TIFF structure starts; nil when the file has none.
    private(set) var exifTIFFOffset: UInt64?
    /// Where in the picture's own segments the evidence of a gain map is.
    private(set) var gainMapPath: String?
    /// The Multi-Picture index, a TIFF structure, when the picture has one.
    private(set) var multiPicture: Range<UInt64>?

    private static let exifHeader = [UInt8]("Exif\0\0".utf8)
    private static let xmpHeader = [UInt8]("http://ns.adobe.com/xap/1.0/\0".utf8)
    private static let isoHeader = [UInt8]((StillHDREvidence.isoGainMapSegment + "\0").utf8)
    private static let multiPictureHeader = [UInt8]("MPF\0".utf8)
    private static let maxSegments = 256
    private static let segmentHeadLength = 4 + 32
    private static let maxAuxiliaryImages = 16
    /// An auxiliary image's XMP follows its start-of-image marker and its JFIF or Exif header.
    private static let auxiliaryHeadLength = 8192

    init(source: MediaByteSource) {
        var offset: UInt64 = 2
        for _ in 0 ..< Self.maxSegments {
            // A segment's marker and length, and the start of its payload, which names what
            // it holds, in one read.
            guard offset + 4 <= source.size,
                  let head = Self.bytes(source, offset, Int(min(UInt64(Self.segmentHeadLength), source.size - offset))),
                  head[0] == 0xFF
            else {
                break
            }
            let marker = head[1]
            if marker == 0xDA || marker == 0xD9 {
                break
            }
            let length = UInt64(head[2]) << 8 | UInt64(head[3])
            guard length >= 2 else {
                break
            }
            let payload = (offset + 4) ..< (offset + 2 + length)
            let start = head[4...].prefix(Int(length) - 2)
            if marker == 0xE1 {
                if exifTIFFOffset == nil, start.starts(with: Self.exifHeader) {
                    exifTIFFOffset = payload.lowerBound + 6
                } else if gainMapPath == nil, start.starts(with: Self.xmpHeader), payload.upperBound <= source.size,
                          let xmp = Self.bytes(source, payload.lowerBound, Int(payload.count)),
                          Self.contains(xmp, [UInt8](StillHDREvidence.xmpGainMapVersion.utf8))
                {
                    gainMapPath = "jpeg.APP1.xmp"
                }
            } else if marker == 0xE2 {
                if start.starts(with: Self.isoHeader) {
                    gainMapPath = gainMapPath ?? "jpeg.APP2.iso21496"
                } else if multiPicture == nil, start.starts(with: Self.multiPictureHeader), payload.upperBound <= source.size {
                    multiPicture = (payload.lowerBound + 4) ..< payload.upperBound
                }
            }
            offset += 2 + length
        }
    }

    /// Where the evidence of a gain map is, or nil when the file has none.
    func gainMapEvidencePath(source: MediaByteSource, hasAppleHeadroom: Bool) -> String? {
        if let gainMapPath {
            return gainMapPath
        }
        if hasAppleHeadroom, let multiPicture, Self.appleGainMapIsListed(source: source, index: multiPicture) {
            return "jpeg.APP2.MPF.auxiliary"
        }
        return nil
    }

    /// Reads the Multi-Picture index (a TIFF structure whose offsets count from its own start)
    /// and looks in the head of each later image for the gain map's auxiliary type.
    private static func appleGainMapIsListed(source: MediaByteSource, index: Range<UInt64>) -> Bool {
        guard index.count >= 8, index.count <= 65536, let data = bytes(source, index.lowerBound, Int(index.count)) else {
            return false
        }
        let littleEndian: Bool
        switch (data[0], data[1]) {
        case (0x49, 0x49): littleEndian = true
        case (0x4D, 0x4D): littleEndian = false
        default: return false
        }
        func number(_ at: Int, _ width: Int) -> Int? {
            guard at >= 0, at + width <= data.count else {
                return nil
            }
            let slice = data[at ..< at + width]
            return (littleEndian ? Array(slice.reversed()) : Array(slice)).reduce(0) { $0 << 8 | Int($1) }
        }
        guard let directory = number(4, 4), let entryCount = number(directory, 2), entryCount <= 64 else {
            return false
        }
        for entry in 0 ..< entryCount {
            let at = directory + 2 + entry * 12
            // MPEntry (0xB002): sixteen bytes an image, its size and offset the second and third longs.
            guard number(at, 2) == 0xB002, let count = number(at + 4, 4), let values = number(at + 8, 4) else {
                continue
            }
            for image in 1 ..< min(max(count / 16, 1), maxAuxiliaryImages) {
                guard let size = number(values + image * 16 + 4, 4), let offset = number(values + image * 16 + 8, 4), offset > 0 else {
                    continue
                }
                let start = index.lowerBound + UInt64(offset)
                guard start < source.size else {
                    continue
                }
                let length = min(min(size, auxiliaryHeadLength), Int(source.size - start))
                if length > 0, let head = bytes(source, start, length),
                   contains(head, [UInt8](StillHDREvidence.appleGainMapAuxiliaryType.utf8))
                {
                    return true
                }
            }
        }
        return false
    }

    private static func bytes(_ source: MediaByteSource, _ offset: UInt64, _ length: Int) -> [UInt8]? {
        guard let data = try? source.data(offset: offset, length: length), data.count == length else {
            return nil
        }
        return [UInt8](data)
    }

    private static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else {
            return false
        }
        return (0 ... (haystack.count - needle.count)).contains { start in
            haystack[start] == needle[0] && haystack[start ..< start + needle.count].elementsEqual(needle)
        }
    }
}
