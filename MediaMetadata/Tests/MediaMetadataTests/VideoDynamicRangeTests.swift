import Foundation
@testable import MediaMetadata
import XCTest

/// A video's HDR transfer function and Dolby Vision profile, read from its sample entry: the
/// `colr` box, the codec's own parameter sets in a file that carries none, and Dolby Vision's
/// configuration box.
final class VideoDynamicRangeTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - colr

    // Validates: MM-058
    func testColrNamesHLGAndPQInBothItsForms() throws {
        for form in ["nclc", "nclx"] {
            XCTAssertEqual(try video(colr(form, 9, 18, 9)).hdrTransfer, .hlg, form)
            XCTAssertEqual(try video(colr(form, 9, 16, 9)).hdrTransfer, .pq, form)
            XCTAssertNil(try video(colr(form, 1, 1, 1)).hdrTransfer, form)
            XCTAssertNil(try video(colr(form, 9, 2, 9)).hdrTransfer, form)
        }
    }

    // Validates: MM-058
    func testAnICCProfileOrNoColourTagNamesNoHDR() throws {
        XCTAssertNil(try video(box("colr", payload: Data("prof".utf8) + Data(repeating: 0, count: 64))).hdrTransfer)
        XCTAssertNil(try video(Data()).hdrTransfer)
        XCTAssertNil(try video(Data()).dolbyVisionProfile)
    }

    // MARK: - The codec's own parameter sets

    // Validates: MM-058
    func testHEVCsSequenceParameterSetIsReadWhenThereIsNoColr() throws {
        XCTAssertEqual(try video(hvcC(hevcSPS(transfer: 18))).hdrTransfer, .hlg)
        XCTAssertEqual(try video(hvcC(hevcSPS(transfer: 16))).hdrTransfer, .pq)
        XCTAssertNil(try video(hvcC(hevcSPS(transfer: 1))).hdrTransfer)
        // Every optional part before the colour description, each of which moves it.
        XCTAssertEqual(try video(hvcC(hevcSPS(transfer: 18, subLayers: 2))).hdrTransfer, .hlg)
        XCTAssertEqual(try video(hvcC(hevcSPS(transfer: 18, scalingList: true))).hdrTransfer, .hlg)
        XCTAssertEqual(try video(hvcC(hevcSPS(transfer: 16, longTerm: true))).hdrTransfer, .pq)
        XCTAssertEqual(try video(hvcC(hevcSPS(transfer: 16, subLayers: 6, scalingList: true, longTerm: true))).hdrTransfer, .pq)
        XCTAssertNil(try video(hvcC(hevcSPS(transfer: nil))).hdrTransfer)
    }

    // Validates: MM-058
    func testH264sSequenceParameterSetIsReadWhenThereIsNoColr() throws {
        XCTAssertEqual(try video(avcC(avcSPS(transfer: 18)), fourCC: "avc1").hdrTransfer, .hlg)
        XCTAssertEqual(try video(avcC(avcSPS(transfer: 16, profile: 66)), fourCC: "avc1").hdrTransfer, .pq)
        XCTAssertNil(try video(avcC(avcSPS(transfer: 1)), fourCC: "avc1").hdrTransfer)
        XCTAssertNil(try video(avcC(avcSPS(transfer: nil)), fourCC: "avc1").hdrTransfer)
    }

    // Validates: MM-058
    func testVP9sConfigurationIsRead() throws {
        let vpcC = box("vpcC", payload: be32(0x0100_0000) + Data([2, 31, 0xA0, 9, 16, 9, 0, 0]))
        XCTAssertEqual(try video(vpcC, fourCC: "vp09").hdrTransfer, .pq)
    }

    // Validates: MM-058
    func testColrWinsOverTheCodecsOwnTags() throws {
        XCTAssertEqual(try video(hvcC(hevcSPS(transfer: 1)) + colr("nclx", 9, 18, 9)).hdrTransfer, .hlg)
        XCTAssertNil(try video(colr("nclx", 1, 1, 1) + hvcC(hevcSPS(transfer: 18))).hdrTransfer)
    }

    // Validates: MM-058
    func testATruncatedOrOverlongParameterSetNamesNoneAndStillReadsTheCodec() throws {
        let whole = hevcSPS(transfer: 18)
        for length in stride(from: 0, to: whole.count, by: 3) {
            let read = try video(hvcC(whole.prefix(length)))
            XCTAssertNil(read.hdrTransfer, "\(length) bytes")
            XCTAssertEqual(read.codec, .hevc)
        }
        let garbage = Data((0 ..< 200).map { UInt8(truncatingIfNeeded: $0 &* 151 &+ 7) })
        _ = try video(hvcC(garbage))
        _ = try video(avcC(garbage), fourCC: "avc1")
        XCTAssertNil(try video(box("hvcC", payload: Data(repeating: 0xFF, count: 40))).hdrTransfer)
    }

    // MARK: - Dolby Vision

    // Validates: MM-058
    func testDolbyVisionsProfileIsReadFromItsConfiguration() throws {
        // Version 1.0, profile 8, level 4, the flags and compatibility 4 an iPhone writes.
        let profile8 = Data([1, 0, 8 << 1, 4 << 3 | 0b101, 4 << 4]) + Data(repeating: 0, count: 19)
        let iPhone = try video(colr("nclx", 9, 18, 9) + box("dvvC", payload: profile8))
        XCTAssertEqual(iPhone.dolbyVisionProfile, 8)
        XCTAssertEqual(iPhone.hdrTransfer, .hlg)
        let profile5 = Data([1, 0, 5 << 1, 6 << 3 | 0b101, 0]) + Data(repeating: 0, count: 19)
        XCTAssertEqual(try video(box("dvcC", payload: profile5), fourCC: "dvh1").dolbyVisionProfile, 5)
        XCTAssertEqual(try video(box("dvwC", payload: Data([1, 0, 10 << 1, 0, 0]))).dolbyVisionProfile, 10)
    }

    // MARK: - A camera's stale claim

    // Validates: MM-058
    func testAVideoThatSaysHLGIsNotTheLogRecordingItsXMLStillNames() throws {
        let fixtures = LogEncodingTests()
        let sony = fixtures.sonyMeta(gamma: "s-log3-cine", primaries: "s-gamut3-cine")
        let log = try read(fixtures.movie(sampleEntryChildren: colr("nclx", 1, 1, 1)) + sony)
        XCTAssertEqual(log.video?.logEncoding, LogEncoding(curve: .sLog3, gamut: .sGamut3Cine))
        XCTAssertNil(log.video?.hdrTransfer)
        let converted = try read(fixtures.movie(sampleEntryChildren: colr("nclx", 9, 18, 9)) + sony)
        XCTAssertNil(converted.video?.logEncoding)
        XCTAssertEqual(converted.video?.hdrTransfer, .hlg)
        // Apple's own tag sits in the sample entry beside colours that name no HDR.
        let apple = try read(fixtures.movie(sampleEntryChildren: colr("nclc", 9, 2, 9) + fixtures.logs("com.apple.rec2020.apple-log")))
        XCTAssertEqual(apple.video?.logEncoding?.curve, .appleLog)
    }

    // MARK: - Real files

    // Validates: MM-058
    /// The committed Sony A6700 clip was recorded in HLG.
    func testTheCommittedSonyHLGClipSaysHLG() {
        let url = LogEncodingTests.fixturesURL.appendingPathComponent("videometa/sony_a6700.mp4")
        let video = MediaMetadataReader.read(url: url).video
        XCTAssertEqual(video?.hdrTransfer, .hlg)
        XCTAssertNil(video?.dolbyVisionProfile)
    }

    // Validates: MM-058
    func testEveryTransferRoundTripsThroughItsIdentifier() {
        for transfer in HDRTransfer.allCases {
            XCTAssertEqual(HDRTransfer(identifier: transfer.identifier), transfer)
        }
        XCTAssertNil(HDRTransfer(identifier: "sdr"))
    }

    // MARK: - Fixtures

    private func video(_ sampleEntryChildren: Data, fourCC: String = "hvc1") throws -> VideoInfo {
        let fixtures = LogEncodingTests()
        let movie = fixtures.movie(rawSampleEntry: fixtures.sampleEntry(fourCC: fourCC, children: sampleEntryChildren))
        return try XCTUnwrap(read(movie).video)
    }

    private func read(_ movie: Data) throws -> MediaMetadataResult {
        let url = directory.appendingPathComponent("\(UUID().uuidString).mov")
        try movie.write(to: url)
        return MediaMetadataReader.read(url: url)
    }

    private func box(_ type: String, payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    private func be32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    private func be16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    private func colr(_ form: String, _ primaries: UInt16, _ transfer: UInt16, _ matrix: UInt16) -> Data {
        box("colr", payload: Data(form.utf8) + be16(primaries) + be16(transfer) + be16(matrix) + (form == "nclx" ? Data([0]) : Data()))
    }

    /// `hvcC` holding a video parameter set, then `sps` as its one sequence parameter set.
    private func hvcC(_ sps: Data) -> Data {
        var payload = Data([1]) + Data(repeating: 0, count: 21) + Data([2])
        let vps = Data([0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF])
        payload += Data([0x20]) + be16(1) + be16(UInt16(vps.count)) + vps
        payload += Data([0x21]) + be16(1) + be16(UInt16(sps.count)) + sps
        return box("hvcC", payload: payload)
    }

    private func avcC(_ sps: Data) -> Data {
        box("avcC", payload: Data([1, 100, 0, 40, 0xFF, 0xE1]) + be16(UInt16(sps.count)) + sps + Data([0]))
    }

    /// An HEVC sequence parameter set NAL unit (ITU-T H.265 §7.3.2.2) with a conformance
    /// window, PCM, three short-term reference picture sets (the second and third coded as
    /// changes to the one before, the second dropping one picture by its flag and one because
    /// it lands on the picture itself) and video usability information naming `transfer`.
    private func hevcSPS(transfer: UInt8?, subLayers: Int = 0, scalingList: Bool = false, longTerm: Bool = false) -> Data {
        var writer = BitWriter()
        writer.bits(0, 4)
        writer.bits(subLayers, 3)
        writer.bits(1, 1)
        writer.zeros(96)
        for _ in 0 ..< subLayers {
            writer.bits(0b11, 2)
        }
        if subLayers > 0 {
            writer.zeros(2 * (8 - subLayers))
        }
        for _ in 0 ..< subLayers {
            writer.zeros(96)
        }
        writer.ue(0)
        writer.ue(1)
        writer.ue(1920)
        writer.ue(1088)
        writer.bits(1, 1)
        for crop in [0, 0, 0, 4] {
            writer.ue(crop)
        }
        writer.ue(2)
        writer.ue(2)
        writer.ue(4)
        writer.bits(1, 1)
        for _ in 0 ... subLayers {
            writer.ue(4)
            writer.ue(2)
            writer.ue(0)
        }
        for value in [0, 3, 0, 3, 1, 1] {
            writer.ue(value)
        }
        writer.bits(scalingList ? 1 : 0, 1)
        if scalingList {
            writer.bits(1, 1)
            for sizeID in 0 ..< 4 {
                for matrixID in stride(from: 0, to: 6, by: sizeID == 3 ? 3 : 1) {
                    guard matrixID == 0 else {
                        writer.bits(0, 1)
                        writer.ue(0)
                        continue
                    }
                    writer.bits(1, 1)
                    if sizeID > 1 {
                        writer.se(2)
                    }
                    for _ in 0 ..< min(64, 1 << (4 + (sizeID << 1))) {
                        writer.se(-1)
                    }
                }
            }
        }
        writer.bits(0b11, 2)
        writer.bits(1, 1)
        writer.bits(0x77, 8)
        writer.ue(0)
        writer.ue(2)
        writer.bits(0, 1)
        writer.ue(3)
        // Set 0: pictures 1 and 3 before, 1 after.
        writer.ue(2)
        writer.ue(1)
        writer.ue(0)
        writer.bits(1, 1)
        writer.ue(1)
        writer.bits(1, 1)
        writer.ue(0)
        writer.bits(0, 1)
        // Set 1: set 0 moved one back. Its first picture is kept, its second dropped by its
        // flags, its third lands on the picture itself, and the move is a picture: two.
        writer.bits(1, 1)
        writer.bits(1, 1)
        writer.ue(0)
        writer.bits(0b10011, 5)
        // Set 2: set 1 moved one forward, a flag for each of its two pictures and the move.
        writer.bits(1, 1)
        writer.bits(0, 1)
        writer.ue(0)
        writer.bits(0b111, 3)
        writer.bits(longTerm ? 1 : 0, 1)
        if longTerm {
            writer.ue(2)
            writer.bits(5, 8)
            writer.bits(1, 1)
            writer.bits(9, 8)
            writer.bits(0, 1)
        }
        writer.bits(0b11, 2)
        writer.usability(transfer: transfer)
        return Data([0x42, 0x01]) + writer.payload()
    }

    /// An H.264 sequence parameter set NAL unit (ITU-T H.264 §7.3.2.1.1): High profile with a
    /// scaling matrix whose first list ends early, picture order count type 1, interlaced and
    /// cropped; or a Baseline one, which has none of the High profile's fields.
    private func avcSPS(transfer: UInt8?, profile: Int = 100) -> Data {
        var writer = BitWriter()
        writer.bits(profile, 8)
        writer.bits(0, 8)
        writer.bits(40, 8)
        writer.ue(0)
        if profile == 100 {
            writer.ue(1)
            writer.ue(0)
            writer.ue(0)
            writer.bits(0, 1)
            writer.bits(1, 1)
            for list in 0 ..< 8 {
                switch list {
                case 0:
                    writer.bits(1, 1)
                    writer.se(2)
                    writer.se(-10)
                case 6:
                    writer.bits(1, 1)
                    for _ in 0 ..< 64 {
                        writer.se(0)
                    }
                default:
                    writer.bits(0, 1)
                }
            }
        }
        writer.ue(0)
        writer.ue(1)
        writer.bits(0, 1)
        writer.se(-2)
        writer.se(3)
        writer.ue(2)
        writer.se(1)
        writer.se(-1)
        writer.ue(4)
        writer.bits(0, 1)
        writer.ue(119)
        writer.ue(67)
        writer.bits(0, 1)
        writer.bits(1, 1)
        writer.bits(1, 1)
        writer.bits(1, 1)
        for crop in [0, 0, 0, 4] {
            writer.ue(crop)
        }
        writer.usability(transfer: transfer)
        return Data([0x67]) + writer.payload()
    }

    /// Writes bits most significant first, and a NAL unit payload with its emulation
    /// prevention bytes.
    private struct BitWriter {
        private var bitsWritten: [Bool] = []

        mutating func bits(_ value: Int, _ count: Int) {
            for shift in (0 ..< count).reversed() {
                bitsWritten.append(value >> shift & 1 == 1)
            }
        }

        mutating func zeros(_ count: Int) {
            bitsWritten.append(contentsOf: repeatElement(false, count: count))
        }

        mutating func ue(_ value: Int) {
            let code = value + 1
            let length = Int.bitWidth - code.leadingZeroBitCount
            zeros(length - 1)
            bits(code, length)
        }

        mutating func se(_ value: Int) {
            ue(value > 0 ? 2 * value - 1 : -2 * value)
        }

        /// `vui_parameters` up to its colour description: an extended aspect ratio, overscan,
        /// and a video signal type naming `transfer`, or none when it is nil.
        mutating func usability(transfer: UInt8?) {
            bits(1, 1)
            bits(1, 1)
            bits(255, 8)
            bits(1, 16)
            bits(1, 16)
            bits(1, 1)
            bits(0, 1)
            guard let transfer else {
                bits(0, 1)
                return
            }
            bits(1, 1)
            bits(5, 3)
            bits(0, 1)
            bits(1, 1)
            bits(9, 8)
            bits(Int(transfer), 8)
            bits(9, 8)
        }

        func payload() -> Data {
            var all = bitsWritten + [true]
            while all.count % 8 != 0 {
                all.append(false)
            }
            var out = Data()
            var zeros = 0
            for start in stride(from: 0, to: all.count, by: 8) {
                let byte = all[start ..< start + 8].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
                if zeros >= 2, byte <= 3 {
                    out.append(3)
                    zeros = 0
                }
                zeros = byte == 0 ? zeros + 1 : 0
                out.append(byte)
            }
            return out
        }
    }
}
