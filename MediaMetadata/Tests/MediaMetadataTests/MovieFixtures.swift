import Foundation

/// QuickTime movies built box by box for the tests that read a video's sample entry: one
/// track, one visual sample entry, and what a test puts in it and around it.
enum MovieFixtures {
    /// A QuickTime movie with one track whose sample description has one visual sample
    /// entry (`hvc1`) carrying `sampleEntryChildren` after its 78-byte header.
    static func movie(handler: String = "vide", sampleEntryChildren: Data = Data(), udta: Data = Data(), moovChildren: Data = Data()) -> Data {
        movie(handler: handler, rawSampleEntry: sampleEntry(children: sampleEntryChildren), udta: udta, moovChildren: moovChildren)
    }

    static func movie(handler: String = "vide", rawSampleEntry: Data, udta: Data = Data(), moovChildren: Data = Data()) -> Data {
        let stsd = box("stsd", payload: be32(0) + be32(1) + rawSampleEntry)
        let hdlr = box("hdlr", payload: be32(0) + be32(0) + Data(handler.utf8) + Data(repeating: 0, count: 13))
        let mdia = box("mdia", payload: hdlr + box("minf", payload: box("stbl", payload: stsd)))
        let trak = box("trak", payload: mdia)
        let ftyp = box("ftyp", payload: Data("qt  ".utf8) + be32(0) + Data("qt  ".utf8))
        let userData = udta.isEmpty ? Data() : box("udta", payload: udta)
        return ftyp + box("moov", payload: trak + userData + moovChildren)
    }

    /// Sony's non-real-time metadata: a `meta` full box, handler `nrtm`, an `xml ` full box.
    static func sonyMeta(gamma: String, primaries: String?) -> Data {
        let primariesItem = primaries.map { #"<Item name="CaptureColorPrimaries" value="\#($0)"/>"# } ?? ""
        let xml = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20">
        <AcquisitionRecord><Group name="CameraUnitMetadataSet">
        <Item name="CaptureGammaEquation" value="\#(gamma)"/>
        \#(primariesItem)
        <Item name="CodingEquations" value="rec709"/>
        </Group></AcquisitionRecord>
        </NonRealTimeMeta>
        """#
        let handler = box("hdlr", payload: be32(0) + be32(0) + Data("nrtm".utf8) + Data(repeating: 0, count: 13))
        return box("meta", payload: be32(0) + handler + box("xml ", payload: be32(0) + Data(xml.utf8)))
    }

    static func sampleEntry(fourCC: String = "hvc1", children: Data) -> Data {
        // 6 reserved, data-reference index, then the 70 bytes of a visual sample entry.
        var header = Data(repeating: 0, count: 6) + be16(1)
        header += Data(repeating: 0, count: 16) + be16(64) + be16(64)
        header += be32(0x0048_0000) + be32(0x0048_0000) + be32(0) + be16(1)
        header += Data(repeating: 0, count: 32) + be16(0x18) + be16(0xFFFF)
        return box(fourCC, payload: header + children)
    }

    static func colr(_ primaries: UInt16, _ transfer: UInt16, _ matrix: UInt16) -> Data {
        box("colr", payload: Data("nclc".utf8) + be16(primaries) + be16(transfer) + be16(matrix))
    }

    static func logs(_ identifier: String) -> Data {
        box("logs", payload: Data(identifier.utf8))
    }

    static func box(_ type: String, payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    static func be16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    static func be32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }
}
