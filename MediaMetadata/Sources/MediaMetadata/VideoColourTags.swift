import Foundation

/// An HDR transfer function a file's own colour tags name, as ITU-T H.273 numbers its
/// transfer characteristics. Every other transfer function is standard dynamic range, or a
/// camera's log curve the colour tags cannot name (``LogEncoding``).
public enum HDRTransfer: String, CaseIterable, Hashable, Sendable {
    /// SMPTE ST 2084, the perceptual quantizer of HDR10 and Dolby Vision: H.273's 16.
    case pq
    /// ARIB STD-B67, hybrid log-gamma: H.273's 18.
    case hlg

    init?(transferCharacteristics: Int) {
        switch transferCharacteristics {
        case 16: self = .pq
        case 18: self = .hlg
        default: return nil
        }
    }

    /// A stable string for storing the transfer function, round-trippable through
    /// ``init(identifier:)``.
    public var identifier: String {
        rawValue
    }

    public init?(identifier: String) {
        self.init(rawValue: identifier)
    }
}

/// How a still holds light above white, as its file says.
public enum StillHDR: String, CaseIterable, Hashable, Sendable {
    /// A standard dynamic range picture with a gain map beside it, in Apple's form, the
    /// ISO 21496-1 form or Adobe's and Android's XMP form.
    case gainMap
    /// A picture encoded in hybrid log-gamma.
    case hlg
    /// A picture encoded with the perceptual quantizer.
    case pq

    /// A stable string for storing it, round-trippable through ``init(identifier:)``.
    public var identifier: String {
        rawValue
    }

    public init?(identifier: String) {
        self.init(rawValue: identifier)
    }
}

/// Where a still's HDR is read, and how its evidence becomes one answer.
enum StillHDREvidence {
    static let namespace = "hdr"
    static let key = "still"
    /// Noted when Apple's maker notes hold an HDR headroom (tag `0x0021`), which an iPhone
    /// writes beside a gain map: it says where to look for one, not that one is there.
    static let appleHeadroomKey = "appleHeadroom"
    /// The auxiliary image type of Apple's gain map, in a HEIF `auxC` property and in the XMP
    /// of a JPEG's auxiliary image.
    static let appleGainMapAuxiliaryType = "urn:com:apple:photo:2020:aux:hdrgainmap"
    /// The APP2 segment that marks an ISO 21496-1 gain map in a JPEG.
    static let isoGainMapSegment = "urn:iso:std:iso:ts:21496:-1"
    /// The attribute Adobe's gain map specification and Android's Ultra HDR put in the XMP of
    /// a JPEG that has a gain map, and of the gain map itself.
    static let xmpGainMapVersion = "hdrgm:Version"

    /// A gain map is what the file is; a picture that is HLG or PQ itself has none.
    static func value(in findings: [MetadataFinding]) -> StillHDR? {
        let found = Set(findings.lazy.filter { $0.namespace == namespace && $0.key == key }.compactMap { StillHDR(identifier: $0.rawValue) })
        return [StillHDR.gainMap, .hlg, .pq].first(where: found.contains)
    }
}

/// Reads the colour tags of a video sample entry's child boxes: the transfer characteristics
/// of `colr`, and of the codec's own parameter sets where a file carries no `colr` (H.264's
/// and HEVC's sequence parameter sets, VP9's configuration), and Dolby Vision's profile.
enum VideoColourTags {
    /// `colr` (ISO/IEC 14496-12 §12.1.5, QuickTime's `nclc` the same three codes): the
    /// transfer characteristics of an `nclx` or `nclc` box; nil for an ICC profile.
    static func transferCharacteristics(colr payload: [UInt8]) -> Int? {
        guard payload.count >= 10 else {
            return nil
        }
        let type = String(decoding: payload[0 ..< 4], as: UTF8.self)
        guard type == "nclx" || type == "nclc" else {
            return nil
        }
        return Int(payload[6]) << 8 | Int(payload[7])
    }

    /// `vpcC` (VP Codec ISO Media File Format Binding): a full box whose seventh byte is the
    /// transfer characteristics.
    static func transferCharacteristics(vpcC payload: [UInt8]) -> Int? {
        payload.count >= 9 ? Int(payload[8]) : nil
    }

    /// `dvcC`, `dvvC` and `dvwC` (Dolby Vision Streams Within the ISO Base Media File
    /// Format): two version bytes, then the profile in seven bits.
    static func dolbyVisionProfile(configuration payload: [UInt8]) -> Int? {
        payload.count >= 4 ? Int(payload[2] >> 1) : nil
    }

    /// `hvcC` (ISO/IEC 14496-15 §8.3.3): the transfer characteristics of its first sequence
    /// parameter set's video usability information; nil when it holds no such set or the set
    /// names no colour.
    static func transferCharacteristics(hvcC payload: [UInt8]) -> Int? {
        guard payload.count > 23 else {
            return nil
        }
        var cursor = 23
        for _ in 0 ..< Int(payload[22]) {
            guard cursor + 3 <= payload.count else {
                return nil
            }
            let type = payload[cursor] & 0x3F
            let count = Int(payload[cursor + 1]) << 8 | Int(payload[cursor + 2])
            cursor += 3
            for _ in 0 ..< count {
                guard cursor + 2 <= payload.count else {
                    return nil
                }
                let length = Int(payload[cursor]) << 8 | Int(payload[cursor + 1])
                cursor += 2
                guard cursor + length <= payload.count else {
                    return nil
                }
                if type == 33, length > 2 {
                    return hevcTransferCharacteristics(sequenceParameterSet: payload[(cursor + 2) ..< (cursor + length)])
                }
                cursor += length
            }
        }
        return nil
    }

    /// `avcC` (ISO/IEC 14496-15 §5.3.3): the same, of its first sequence parameter set.
    static func transferCharacteristics(avcC payload: [UInt8]) -> Int? {
        guard payload.count > 8, payload[5] & 0x1F >= 1 else {
            return nil
        }
        let length = Int(payload[6]) << 8 | Int(payload[7])
        guard length > 1, 8 + length <= payload.count else {
            return nil
        }
        return avcTransferCharacteristics(sequenceParameterSet: payload[9 ..< (8 + length)])
    }

    // MARK: - HEVC (ITU-T H.265 §7.3.2.2, §E.2.1)

    private static func hevcTransferCharacteristics(sequenceParameterSet bytes: ArraySlice<UInt8>) -> Int? {
        var reader = BitReader(payload: bytes)
        reader.skip(4)
        let subLayers = reader.bits(3)
        reader.skip(1)
        // profile_tier_level: the general profile and level, then each sub-layer's.
        reader.skip(96)
        let present = (0 ..< subLayers).map { _ in (profile: reader.flag(), level: reader.flag()) }
        if subLayers > 0 {
            reader.skip(2 * (8 - subLayers))
        }
        for layer in present {
            reader.skip((layer.profile ? 88 : 0) + (layer.level ? 8 : 0))
        }
        reader.skipExpGolomb(1)
        if reader.expGolomb() == 3 {
            reader.skip(1)
        }
        reader.skipExpGolomb(2)
        if reader.flag() {
            reader.skipExpGolomb(4)
        }
        reader.skipExpGolomb(2)
        let orderCountBits = reader.expGolomb() + 4
        let everySubLayer = reader.flag()
        reader.skipExpGolomb(3 * (everySubLayer ? subLayers + 1 : 1))
        reader.skipExpGolomb(6)
        if reader.flag(), reader.flag() {
            for sizeID in 0 ..< 4 {
                for _ in stride(from: 0, to: 6, by: sizeID == 3 ? 3 : 1) {
                    if !reader.flag() {
                        reader.skipExpGolomb(1)
                    } else {
                        reader.skipExpGolomb((sizeID > 1 ? 1 : 0) + min(64, 1 << (4 + (sizeID << 1))))
                    }
                }
            }
        }
        reader.skip(2)
        if reader.flag() {
            reader.skip(8)
            reader.skipExpGolomb(2)
            reader.skip(1)
        }
        let setCount = reader.expGolomb()
        guard setCount <= 64 else {
            return nil
        }
        var sets: [ReferencePictureSet] = []
        for index in 0 ..< setCount {
            guard let set = referencePictureSet(&reader, after: index == 0 ? nil : sets[index - 1]) else {
                return nil
            }
            sets.append(set)
        }
        if reader.flag() {
            let count = reader.expGolomb()
            guard count <= 32, orderCountBits <= 16 else {
                return nil
            }
            reader.skip(count * (orderCountBits + 1))
        }
        reader.skip(2)
        return usabilityTransferCharacteristics(&reader)
    }

    /// A short-term reference picture set's picture order count deltas, before and after the
    /// picture: a later set may be coded as a change to the one before it, with one flag for
    /// each of that set's pictures, so each set's pictures have to be counted to read the next.
    private struct ReferencePictureSet {
        var before: [Int] = []
        var after: [Int] = []
    }

    private static func referencePictureSet(_ reader: inout BitReader, after previous: ReferencePictureSet?) -> ReferencePictureSet? {
        var set = ReferencePictureSet()
        if let previous, reader.flag() {
            let negative = reader.flag()
            let change = (negative ? -1 : 1) * (reader.expGolomb() + 1)
            let kept = (0 ... (previous.before.count + previous.after.count)).map { _ in reader.flag() ? true : reader.flag() }
            let keptBefore = Array(kept.prefix(previous.before.count))
            let keptAfter = Array(kept.dropFirst(previous.before.count).prefix(previous.after.count))
            let moved = (before: previous.before.map { $0 + change }, after: previous.after.map { $0 + change })
            for index in moved.after.indices.reversed() where moved.after[index] < 0 && keptAfter[index] {
                set.before.append(moved.after[index])
            }
            if change < 0, kept[kept.count - 1] {
                set.before.append(change)
            }
            for index in moved.before.indices where moved.before[index] < 0 && keptBefore[index] {
                set.before.append(moved.before[index])
            }
            for index in moved.before.indices.reversed() where moved.before[index] > 0 && keptBefore[index] {
                set.after.append(moved.before[index])
            }
            if change > 0, kept[kept.count - 1] {
                set.after.append(change)
            }
            for index in moved.after.indices where moved.after[index] > 0 && keptAfter[index] {
                set.after.append(moved.after[index])
            }
            return reader.isValid ? set : nil
        }
        let before = reader.expGolomb(), after = reader.expGolomb()
        guard before <= 16, after <= 16 else {
            return nil
        }
        var count = 0
        for _ in 0 ..< before {
            count -= reader.expGolomb() + 1
            reader.skip(1)
            set.before.append(count)
        }
        count = 0
        for _ in 0 ..< after {
            count += reader.expGolomb() + 1
            reader.skip(1)
            set.after.append(count)
        }
        return reader.isValid ? set : nil
    }

    // MARK: - H.264 (ITU-T H.264 §7.3.2.1.1, §E.1.1)

    private static let avcHighProfiles: Set<Int> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]

    private static func avcTransferCharacteristics(sequenceParameterSet bytes: ArraySlice<UInt8>) -> Int? {
        var reader = BitReader(payload: bytes)
        let profile = reader.bits(8)
        reader.skip(16)
        reader.skipExpGolomb(1)
        if avcHighProfiles.contains(profile) {
            let chroma = reader.expGolomb()
            if chroma == 3 {
                reader.skip(1)
            }
            reader.skipExpGolomb(2)
            reader.skip(1)
            if reader.flag() {
                for index in 0 ..< (chroma == 3 ? 12 : 8) where reader.flag() {
                    var last = 8, next = 8
                    for _ in 0 ..< (index < 6 ? 16 : 64) where next != 0 {
                        next = (last + reader.signedExpGolomb() + 256) % 256
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        reader.skipExpGolomb(1)
        switch reader.expGolomb() {
        case 0:
            reader.skipExpGolomb(1)
        case 1:
            reader.skip(1)
            reader.skipExpGolomb(2)
            let count = reader.expGolomb()
            guard count <= 255 else {
                return nil
            }
            reader.skipExpGolomb(count)
        default:
            break
        }
        reader.skipExpGolomb(1)
        reader.skip(1)
        reader.skipExpGolomb(2)
        if !reader.flag() {
            reader.skip(1)
        }
        reader.skip(1)
        if reader.flag() {
            reader.skipExpGolomb(4)
        }
        return usabilityTransferCharacteristics(&reader)
    }

    /// The start of `vui_parameters`, the same in H.264 and HEVC up to the colour description:
    /// its presence flag, the aspect ratio, the overscan, then the video signal type.
    private static func usabilityTransferCharacteristics(_ reader: inout BitReader) -> Int? {
        guard reader.flag() else {
            return nil
        }
        if reader.flag(), reader.bits(8) == 255 {
            reader.skip(32)
        }
        if reader.flag() {
            reader.skip(1)
        }
        guard reader.flag() else {
            return nil
        }
        reader.skip(4)
        guard reader.flag() else {
            return nil
        }
        reader.skip(8)
        let transfer = reader.bits(8)
        return reader.isValid ? transfer : nil
    }

    /// Reads bits from a NAL unit's payload, most significant first, leaving out the
    /// emulation prevention byte that follows two zero bytes (H.264 and H.265 §7.4.1). A read
    /// past the end reads zeros and makes the reader invalid.
    private struct BitReader {
        private let bytes: [UInt8]
        private var position = 0
        private(set) var isValid = true

        init(payload: ArraySlice<UInt8>) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(payload.count)
            var zeros = 0
            for byte in payload {
                if zeros >= 2, byte == 3 {
                    zeros = 0
                    continue
                }
                zeros = byte == 0 ? zeros + 1 : 0
                bytes.append(byte)
            }
            self.bytes = bytes
        }

        mutating func flag() -> Bool {
            bits(1) == 1
        }

        mutating func bits(_ count: Int) -> Int {
            var value = 0
            for _ in 0 ..< count {
                guard position < bytes.count * 8 else {
                    isValid = false
                    return 0
                }
                value = value << 1 | Int(bytes[position / 8] >> (7 - position % 8) & 1)
                position += 1
            }
            return value
        }

        mutating func skip(_ count: Int) {
            guard count >= 0, position + count <= bytes.count * 8 else {
                isValid = false
                position = bytes.count * 8
                return
            }
            position += count
        }

        /// An unsigned Exp-Golomb code, `ue(v)`.
        mutating func expGolomb() -> Int {
            var zeros = 0
            while isValid, bits(1) == 0 {
                zeros += 1
                guard zeros <= 31 else {
                    isValid = false
                    return 0
                }
            }
            return isValid ? (1 << zeros) - 1 + bits(zeros) : 0
        }

        /// A signed Exp-Golomb code, `se(v)`.
        mutating func signedExpGolomb() -> Int {
            let code = expGolomb()
            return code % 2 == 0 ? -(code / 2) : (code + 1) / 2
        }

        mutating func skipExpGolomb(_ count: Int) {
            for _ in 0 ..< count where isValid {
                _ = expGolomb()
            }
        }
    }
}
