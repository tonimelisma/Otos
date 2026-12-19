import Foundation

/// What a camera's own metadata says its video was recorded as, rewritten for a log clip
/// Otos writes converted to HLG (MED-006): the file would otherwise still say it holds the
/// log recording, and a reader that believes it converts the picture a second time.
///
/// Sony's non-real-time XML, in a `meta` box of the file or of its movie box, names the
/// gamma, the primaries and the coding equations of the recording as three items. They are
/// given Sony firmware's own words for an HLG recording
/// (`docs/research/2026-11-29-log-footage.md`); every other byte of the box is the original's. Apple's log tag needs nothing: it lives in the video sample entry,
/// which a re-encode replaces.
nonisolated enum RecordedLogClaim {
    private static let hlgItems = [
        "CaptureGammaEquation": "rec2100-hlg", "CaptureColorPrimaries": "rec2020", "CodingEquations": "rec2020ncl",
    ]

    /// The boxes of `container` that name a recording's gamma, by their offset, each as the
    /// whole box that says HLG in its place. Empty when the file holds no such box.
    static func boxesSayingHLG(in container: MovieContainer) -> [Int: Data] {
        var replaced: [Int: Data] = [:]
        for box in container.topLevel + container.movieChildren where box.type == .metadataHandler {
            if let rewritten = sayingHLG(container.data(of: box), headerSize: box.headerSize) {
                replaced[box.offset] = rewritten
            }
        }
        return replaced
    }

    /// `meta`, a full box, with the text of its `xml ` child rewritten; nil when it has no
    /// such child, the child names no gamma or is not UTF-8, or a size in it is not a plain
    /// 32-bit one.
    static func sayingHLG(_ meta: Data, headerSize: Int) -> Data? {
        let bytes = [UInt8](meta)
        guard headerSize == 8, bytes.count >= 12 else {
            return nil
        }
        var cursor = 12
        while cursor + 8 <= bytes.count {
            let size = bytes[cursor ..< cursor + 4].reduce(0) { $0 << 8 | Int($1) }
            guard size >= 8, cursor + size <= bytes.count else {
                return nil
            }
            if bytes[cursor + 4 ..< cursor + 8].elementsEqual("xml ".utf8), size >= 12 {
                // Text that is not UTF-8 is left as it is: decoding it loosely would change it.
                guard let text = String(bytes: bytes[cursor + 12 ..< cursor + size], encoding: .utf8),
                      let rewritten = sayingHLG(xml: text)
                else {
                    return nil
                }
                let child = bytes[cursor ..< cursor + 12] + [UInt8](rewritten.utf8)
                var out = Data(bytes[..<cursor]) + Data(child) + Data(bytes[(cursor + size)...])
                write(UInt32(child.count), at: cursor, in: &out)
                write(UInt32(out.count), at: 0, in: &out)
                return out
            }
            cursor += size
        }
        return nil
    }

    /// The XML with each recording item's value replaced; nil when it names no gamma.
    static func sayingHLG(xml: String) -> String? {
        var text = xml
        var namesGamma = false
        for (name, value) in hlgItems {
            guard let item = text.range(of: #"<Item\s+name="\#(name)"\s+value="[^"]*""#, options: .regularExpression) else {
                continue
            }
            namesGamma = namesGamma || name == "CaptureGammaEquation"
            text.replaceSubrange(item, with: #"<Item name="\#(name)" value="\#(value)""#)
        }
        return namesGamma ? text : nil
    }

    private static func write(_ value: UInt32, at offset: Int, in data: inout Data) {
        for index in 0 ..< 4 {
            data[data.startIndex + offset + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(3 - index)))
        }
    }
}
