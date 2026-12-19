import Foundation
@testable import MediaMetadata
import XCTest

/// How a still holds light above white, read from each place a file records it.
final class StillHDRTests: XCTestCase {
    private typealias Fixtures = StillImageFixtures
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - HEIF

    // Validates: MM-059
    func testAHEIFWithApplesGainMapAuxiliaryImageSaysGainMap() throws {
        let auxC = Fixtures.box("auxC", Data([0, 0, 0, 0]) + Data("urn:com:apple:photo:2020:aux:hdrgainmap".utf8) + Data([0]))
        XCTAssertEqual(try read(heif(properties: [iccColr(), auxC], primary: [1])).stillHDR, .gainMap)
        // A depth map is an auxiliary image too, and no gain map.
        let depth = Fixtures.box("auxC", Data([0, 0, 0, 0]) + Data("urn:com:apple:photo:2020:aux:depth".utf8) + Data([0]))
        XCTAssertNil(try read(heif(properties: [iccColr(), depth], primary: [1])).stillHDR)
    }

    // Validates: MM-059
    func testAHEIFWithAToneMapItemSaysGainMap() throws {
        // The tone-map item's own colours are the HDR rendition's, PQ here: still a gain map.
        let file = heif(properties: [iccColr(), nclx(transfer: 16)], primary: [1], items: [(2, "tmap", [2])])
        XCTAssertEqual(try read(file).stillHDR, .gainMap)
    }

    // Validates: MM-059
    func testAHEIFWhosePrimaryImageIsHLGOrPQSaysSo() throws {
        XCTAssertEqual(try read(heif(properties: [nclx(transfer: 18)], primary: [1])).stillHDR, .hlg)
        XCTAssertEqual(try read(heif(properties: [nclx(transfer: 16)], primary: [1]), extension: "avif").stillHDR, .pq)
        XCTAssertNil(try read(heif(properties: [nclx(transfer: 13)], primary: [1])).stillHDR)
        XCTAssertNil(try read(heif(properties: [iccColr()], primary: [1])).stillHDR)
    }

    // Validates: MM-059
    func testAnotherItemsHLGIsNotThePhotos() throws {
        let file = heif(properties: [nclx(transfer: 13), nclx(transfer: 18)], primary: [1], items: [(2, "hvc1", [2])])
        XCTAssertNil(try read(file).stillHDR)
    }

    // MARK: - JPEG

    // Validates: MM-059
    func testAJPEGWithTheISOGainMapSegmentSaysGainMap() throws {
        let iso = segment(0xE2, Data("urn:iso:std:iso:ts:21496:-1".utf8) + Data([0, 0, 0, 0, 0]))
        XCTAssertEqual(try read(jpeg([exifSegment(), iso]), extension: "jpg").stillHDR, .gainMap)
        XCTAssertEqual(try read(jpeg([iso]), extension: "jpg").stillHDR, .gainMap)
    }

    // Validates: MM-059
    func testAJPEGWhoseXMPNamesAGainMapVersionSaysGainMap() throws {
        let xmp = segment(0xE1, Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data(#"<rdf:Description hdrgm:Version="1.0">"#.utf8))
        XCTAssertEqual(try read(jpeg([exifSegment(), xmp]), extension: "jpg").stillHDR, .gainMap)
        let plain = segment(0xE1, Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data(#"<rdf:Description xmp:Rating="4">"#.utf8))
        XCTAssertNil(try read(jpeg([exifSegment(), plain]), extension: "jpg").stillHDR)
    }

    // Validates: MM-059
    func testAnApplesJPEGsGainMapIsFoundInItsAuxiliaryImage() throws {
        let gainMapXMP = Data(#"<rdf:Description apdi:AuxiliaryImageType="urn:com:apple:photo:2020:aux:hdrgainmap">"#.utf8)
        let auxiliary = Data([0xFF, 0xD8]) + segment(0xE1, Data("http://ns.adobe.com/xap/1.0/\0".utf8) + gainMapXMP) + Data([0xFF, 0xD9])
        let preview = Data([0xFF, 0xD8]) + segment(0xE0, Data("JFIF\0".utf8) + Data(repeating: 0, count: 9)) + Data([0xFF, 0xD9])

        XCTAssertEqual(try read(appleJPEG(headroom: true, images: [preview, auxiliary]), extension: "jpg").stillHDR, .gainMap)
        // A preview image is no gain map, and without Apple's headroom the later images are not read.
        XCTAssertNil(try read(appleJPEG(headroom: true, images: [preview]), extension: "jpg").stillHDR)
        // The picture's image data stands between its segments and the later images.
        let far = Data(repeating: 0x55, count: 4 << 20)
        let found = try extract(appleJPEG(headroom: true, images: [far + preview, auxiliary]))
        XCTAssertEqual(MediaMetadataResult(found).stillHDR, .gainMap)
        XCTAssertGreaterThan(found.readMetrics.highestReadEndOffset, UInt64(far.count))
        let unread = try extract(appleJPEG(headroom: false, images: [far + preview, auxiliary]))
        XCTAssertNil(MediaMetadataResult(unread).stillHDR)
        XCTAssertLessThan(unread.readMetrics.highestReadEndOffset, UInt64(far.count))
    }

    // Validates: MM-059
    func testATruncatedOrMalformedJPEGSaysNothingAndStillReads() throws {
        let whole = appleJPEG(headroom: true, images: [Data([0xFF, 0xD8, 0xFF, 0xD9])])
        for length in stride(from: 4, to: whole.count, by: 7) {
            let result = try read(Data(whole.prefix(length)), extension: "jpg")
            XCTAssertNil(result.stillHDR, "\(length) bytes")
        }
        // An index that points past the file, and one whose directory loops onto itself.
        var wild = whole
        wild.replaceSubrange((wild.count - 12) ..< (wild.count - 8), with: Fixtures.be32(0x7FFF_FFFF))
        XCTAssertNil(try read(wild, extension: "jpg").stillHDR)
    }

    // MARK: - PNG, and what says nothing

    // Validates: MM-059
    func testAPNGsCodingIndependentCodePointsNameHLGAndPQ() throws {
        XCTAssertEqual(try read(png(cICP: [9, 16, 0, 1]), extension: "png").stillHDR, .pq)
        XCTAssertEqual(try read(png(cICP: [9, 18, 0, 1]), extension: "png").stillHDR, .hlg)
        XCTAssertNil(try read(png(cICP: [1, 13, 0, 1]), extension: "png").stillHDR)
        XCTAssertNil(try read(Fixtures.png(width: 4, height: 4), extension: "png").stillHDR)
    }

    // Validates: MM-059
    func testAVideoHasNoStillHDR() throws {
        let fixtures = LogEncodingTests()
        let colr = fixtures.box("colr", payload: Data("nclx".utf8) + Fixtures.be16(9) + Fixtures.be16(18) + Fixtures.be16(9) + Data([0]))
        let result = try read(fixtures.movie(sampleEntryChildren: colr), extension: "mov")
        XCTAssertNil(result.stillHDR)
        XCTAssertEqual(result.video?.hdrTransfer, .hlg)
    }

    // Validates: MM-059
    func testEveryKindRoundTripsThroughItsIdentifier() {
        for kind in StillHDR.allCases {
            XCTAssertEqual(StillHDR(identifier: kind.identifier), kind)
        }
    }

    // MARK: - Fixtures

    private func read(_ data: Data, extension fileExtension: String = "heic") throws -> MediaMetadataResult {
        let url = directory.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
        try data.write(to: url)
        return MediaMetadataReader.read(url: url)
    }

    private func extract(_ data: Data) throws -> ParsedMetadata {
        let url = directory.appendingPathComponent("\(UUID().uuidString).jpg")
        try data.write(to: url)
        return MediaMetadataReader.extract(url: url)
    }

    private func iccColr() -> Data {
        Fixtures.box("colr", Data("prof".utf8) + Data(repeating: 0, count: 32))
    }

    private func nclx(transfer: UInt16) -> Data {
        Fixtures.box("colr", Data("nclx".utf8) + Fixtures.be16(9) + Fixtures.be16(transfer) + Fixtures.be16(9) + Data([0x80]))
    }

    /// A HEIF whose primary item (1) has the properties at `primary`'s one-based indices, with
    /// more `items` beside it: each an ID, a type and its properties.
    private func heif(properties: [Data], primary: [UInt8], items: [(id: UInt16, type: String, properties: [UInt8])] = []) -> Data {
        let all = [(id: UInt16(1), type: "hvc1", properties: primary)] + items
        let entries = all.map { Fixtures.box("infe", Data([2, 0, 0, 0]) + Fixtures.be16($0.id) + Fixtures.be16(0) + Data($0.type.utf8)) }
        let iinf = Fixtures.box("iinf", Data([0, 0, 0, 0]) + Fixtures.be16(UInt16(all.count)) + entries.reduce(Data(), +))
        var associations = Data([0, 0, 0, 0]) + Fixtures.be32(UInt32(all.count))
        for item in all {
            associations += Fixtures.be16(item.id) + Data([UInt8(item.properties.count)]) + Data(item.properties)
        }
        let iprp = Fixtures.box("iprp", Fixtures.box("ipco", properties.reduce(Data(), +)) + Fixtures.box("ipma", associations))
        let pitm = Fixtures.box("pitm", Data([0, 0, 0, 0]) + Fixtures.be16(1))
        let ftyp = Fixtures.box("ftyp", Data("heic".utf8) + Fixtures.be32(0) + Data("mif1heic".utf8))
        return ftyp + Fixtures.box("meta", Data([0, 0, 0, 0]) + pitm + iinf + iprp)
    }

    private func segment(_ marker: UInt8, _ payload: Data) -> Data {
        Data([0xFF, marker]) + Fixtures.be16(UInt16(payload.count + 2)) + payload
    }

    private func exifSegment(_ tiff: Data = Fixtures.standardExif()) -> Data {
        segment(0xE1, Data("Exif\0\0".utf8) + tiff)
    }

    private func jpeg(_ segments: [Data]) -> Data {
        Data([0xFF, 0xD8]) + segments.reduce(Data(), +) + Data([0xFF, 0xDA, 0, 2, 0xFF, 0xD9])
    }

    /// An iPhone's JPEG: Exif whose Apple maker notes hold the HDR headroom or not, a
    /// Multi-Picture index listing the picture and `images`, the picture, then the images.
    private func appleJPEG(headroom: Bool, images: [Data]) -> Data {
        var note = Data("Apple iOS".utf8) + Data([0, 0, 1]) + Data("MM".utf8)
        note += Fixtures.be16(1)
        note += Fixtures.be16(headroom ? 0x0021 : 0x0001) + Fixtures.be16(9) + Fixtures.be32(1) + Fixtures.be32(1)
        note += Fixtures.be32(0)
        let exifIFDOffset: UInt32 = 8 + 2 + 12 + 4
        var tiff = Data("MM".utf8) + Fixtures.be16(42) + Fixtures.be32(8)
        tiff += Fixtures.be16(1) + Fixtures.be16(0x8769) + Fixtures.be16(4) + Fixtures.be32(1) + Fixtures.be32(exifIFDOffset) + Fixtures.be32(0)
        tiff += Fixtures.be16(1) + Fixtures.be16(0x927C) + Fixtures.be16(7) + Fixtures.be32(UInt32(note.count))
        tiff += Fixtures.be32(exifIFDOffset + 2 + 12 + 4) + Fixtures.be32(0) + note
        let exif = exifSegment(tiff)

        // The index: a big-endian TIFF whose one directory holds the entry table, sixteen
        // bytes an image, each offset counted from the index's own start.
        let count = images.count + 1
        let entriesOffset = 8 + 2 + 12 + 4
        let indexLength = entriesOffset + 16 * count
        let indexStart = 2 + exif.count + 4 + 4
        let pictureEnd = indexStart + indexLength + 6
        var index = Data("MM".utf8) + Fixtures.be16(42) + Fixtures.be32(8)
        index += Fixtures.be16(1) + Fixtures.be16(0xB002) + Fixtures.be16(7) + Fixtures.be32(UInt32(16 * count)) + Fixtures.be32(UInt32(entriesOffset))
        index += Fixtures.be32(0)
        index += Fixtures.be32(0x0003_0000) + Fixtures.be32(UInt32(pictureEnd)) + Fixtures.be32(0) + Fixtures.be32(0)
        var offset = pictureEnd
        for image in images {
            index += Fixtures.be32(0) + Fixtures.be32(UInt32(image.count)) + Fixtures.be32(UInt32(offset - indexStart)) + Fixtures.be32(0)
            offset += image.count
        }
        return Data([0xFF, 0xD8]) + exif + segment(0xE2, Data("MPF\0".utf8) + index) + Data([0xFF, 0xDA, 0, 2, 0xFF, 0xD9])
            + images.reduce(Data(), +)
    }

    private func png(cICP: [UInt8]) -> Data {
        let ihdr = Fixtures.be32(4) + Fixtures.be32(4) + Data([8, 6, 0, 0, 0])
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Fixtures.pngChunk("IHDR", ihdr)
            + Fixtures.pngChunk("cICP", Data(cICP)) + Fixtures.pngChunk("IDAT", Data(repeating: 0x55, count: 16))
            + Fixtures.pngChunk("IEND", Data())
    }
}
