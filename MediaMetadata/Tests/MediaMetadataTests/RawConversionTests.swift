import Foundation
@testable import MediaMetadata
import XCTest

/// A still Otos converted from a RAW says so in its TIFF `Software` tag, whatever container
/// holds the Exif; nothing else is one.
final class RawConversionTests: XCTestCase {
    private let softwareTag: UInt16 = 0x0131

    // Validates: MM-057
    func testAConvertedStillReportsItInEveryContainerOtosWrites() {
        let exif = StillImageFixtures.exifTIFF(ifd0: [(softwareTag, .ascii(RawConversionMark.software))], exif: [])
        let heif = StillImageFixtures.heif(exifItem: StillImageFixtures.exifPrefix + exif)
        XCTAssertTrue(read(heif).isRawConversion)
        XCTAssertTrue(read(jpeg(exif)).isRawConversion)
    }

    // Validates: MM-057
    func testAnyOtherSoftwareIsNotAConversion() {
        for software in ["Otos", "ILCE-7M4 v3.00", RawConversionMark.software + " 2", ""] {
            let exif = StillImageFixtures.exifTIFF(ifd0: [(softwareTag, .ascii(software))], exif: [])
            XCTAssertFalse(read(jpeg(exif)).isRawConversion, software)
        }
        XCTAssertFalse(read(jpeg(StillImageFixtures.exifTIFF(ifd0: [], exif: []))).isRawConversion)
    }

    // Validates: MM-057
    func testATruncatedTagIsNotAConversionAndNeverFails() {
        let exif = StillImageFixtures.exifTIFF(ifd0: [(softwareTag, .ascii(RawConversionMark.software))], exif: [])
        for length in stride(from: 0, to: exif.count, by: 3) {
            XCTAssertFalse(read(jpeg(Data(exif.prefix(length)))).isRawConversion, "\(length) bytes")
        }
    }

    private func read(_ data: Data) -> MediaMetadataResult {
        MediaMetadataReader.read(source: BytesSource(bytes: data))
    }

    private struct BytesSource: MediaByteSource {
        let bytes: Data
        var size: UInt64 {
            UInt64(bytes.count)
        }

        func data(offset: UInt64, length: Int) throws -> Data? {
            guard offset < size, length > 0 else { return nil }
            let start = Int(offset)
            return Data(bytes[start ..< min(start + length, bytes.count)])
        }

        func close() {}
    }

    private func jpeg(_ exif: Data) -> Data {
        let app1 = Data("Exif".utf8) + Data([0, 0]) + exif
        let length = UInt16(app1.count + 2)
        return Data([0xFF, 0xD8, 0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)]) + app1 + Data([0xFF, 0xD9])
    }
}
