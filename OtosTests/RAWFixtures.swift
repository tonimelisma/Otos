import Foundation

/// RAW photos written by the test: a linear DNG (DNG 1.4, `LinearRaw`, three 16-bit samples per
/// pixel, uncompressed), which `CIRAWFilter` develops like a camera's RAW, RAW9 included. Its
/// camera space is linear sRGB (`ColorMatrix1` is the XYZ-to-sRGB matrix) and its as-shot
/// neutral is white, so a value written is the scene's linear sRGB light.
enum RAWFixtures {
    /// An underexposed scene: a left-to-right ramp over four stops, from 2 % to 32 % of white,
    /// its lower half one stop darker, warm on the left. Apple's Auto brightens it with a tone
    /// curve.
    static func writeDarkScene(to url: URL) throws {
        try linearDNG(width: 300, height: 200) { x, y in
            let value = 0.02 * pow(2, Double(x) / 300 * 4) * (y < 100 ? 1 : 0.5)
            return SIMD3(value * 1.1, value, value * 0.85)
        }.write(to: url)
    }

    /// One TIFF directory entry: its tag, field type, value count and value bytes.
    private struct Entry {
        let tag: UInt16
        let type: UInt16
        let count: UInt32
        let value: [UInt8]
    }

    /// A DNG of `width` × `height` whose pixel at (`x`, `y`), top-left origin, is `pixel`'s
    /// linear red, green and blue, each 0…1.
    static func linearDNG(width: Int, height: Int, pixel: (Int, Int) -> SIMD3<Double>) -> Data {
        var entries: [Entry] = []
        func short(_ value: UInt16) -> [UInt8] {
            [UInt8(value & 0xFF), UInt8(value >> 8)]
        }
        func long(_ value: UInt32) -> [UInt8] {
            (0 ..< 4).map { UInt8((value >> (8 * UInt32($0))) & 0xFF) }
        }
        func shorts(_ tag: UInt16, _ values: [UInt16]) {
            entries.append(Entry(tag: tag, type: 3, count: UInt32(values.count), value: values.flatMap(short)))
        }
        func longs(_ tag: UInt16, _ values: [UInt32]) {
            entries.append(Entry(tag: tag, type: 4, count: UInt32(values.count), value: values.flatMap(long)))
        }
        func bytes(_ tag: UInt16, _ values: [UInt8]) {
            entries.append(Entry(tag: tag, type: 1, count: UInt32(values.count), value: values))
        }
        func ascii(_ tag: UInt16, _ text: String) {
            let value = Array(text.utf8) + [0]
            entries.append(Entry(tag: tag, type: 2, count: UInt32(value.count), value: value))
        }
        func rationals(_ tag: UInt16, signed: Bool, _ values: [Double]) {
            let encoded = values.flatMap { value -> [UInt8] in
                let numerator = Int32((value * 10000).rounded())
                return long(signed ? UInt32(bitPattern: numerator) : UInt32(numerator)) + long(10000)
            }
            entries.append(Entry(tag: tag, type: signed ? 10 : 5, count: UInt32(values.count), value: encoded))
        }

        var pixels: [UInt8] = []
        pixels.reserveCapacity(width * height * 6)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let light = pixel(x, y)
                for value in [light.x, light.y, light.z] {
                    pixels += short(UInt16((min(max(value, 0), 1) * 65535).rounded()))
                }
            }
        }
        let pixelOffset: UInt32 = 8
        longs(254, [0])
        longs(256, [UInt32(width)])
        longs(257, [UInt32(height)])
        shorts(258, [16, 16, 16])
        shorts(259, [1])
        shorts(262, [34892])
        ascii(271, "Otos")
        ascii(272, "Test Linear")
        longs(273, [pixelOffset])
        shorts(274, [1])
        shorts(277, [3])
        longs(278, [UInt32(height)])
        longs(279, [UInt32(pixels.count)])
        shorts(284, [1])
        bytes(50706, [1, 4, 0, 0])
        bytes(50707, [1, 1, 0, 0])
        ascii(50708, "Otos Test Linear")
        rationals(50721, signed: true, [3.2406, -1.5372, -0.4986, -0.9689, 1.8758, 0.0415, 0.0557, -0.2040, 1.0570])
        rationals(50728, signed: false, [1, 1, 1])
        shorts(50778, [21])
        entries.sort { $0.tag < $1.tag }

        // The header, the pixels (an even count, so the directory starts on a word), the
        // directory, then the values too long for its entries.
        let directoryOffset = pixelOffset + UInt32(pixels.count)
        var file: [UInt8] = [0x49, 0x49, 42, 0] + long(directoryOffset) + pixels
        let valuesOffset = directoryOffset + 2 + UInt32(entries.count) * 12 + 4
        var directory = short(UInt16(entries.count))
        var values: [UInt8] = []
        for entry in entries {
            directory += short(entry.tag) + short(entry.type) + long(entry.count)
            if entry.value.count <= 4 {
                directory += entry.value + [UInt8](repeating: 0, count: 4 - entry.value.count)
            } else {
                directory += long(valuesOffset + UInt32(values.count))
                values += entry.value
                if values.count % 2 == 1 {
                    values.append(0)
                }
            }
        }
        directory += long(0)
        file += directory + values
        return Data(file)
    }
}
