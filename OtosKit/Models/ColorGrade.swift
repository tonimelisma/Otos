import Foundation

/// Color grade guide (ADR 0088)
///
/// The sliders of the Edit pane's Curve, Color Mixer and Calibration sections, as a recipe holds
/// them. Every value is −100…100 with 0 changing nothing, and all three are drawn by
/// `ColorGradeFilters`. Vivid (`AutoKind.vivid`) sets them, and a person can.
///
/// A recipe's stored text names one only when it is not neutral (`OmittedWhenNeutral`), so the
/// recipe of a photo that uses none reads as it did before they existed.
nonisolated protocol OmittedWhenNeutral: Codable, Equatable {
    static var neutral: Self { get }
}

extension KeyedEncodingContainer {
    /// Chosen over the general `encode(_:forKey:)` by `EditRecipe`'s synthesized encoding.
    nonisolated mutating func encode(_ value: some OmittedWhenNeutral, forKey key: Key) throws {
        guard value != .neutral else { return }
        try encodeIfPresent(Optional(value), forKey: key)
    }
}

/// How far each of ten tones is lifted or lowered, on red, green and blue alike. Tones are as the
/// eye spaces them (the sRGB tone curve); 100 is a quarter of the way from black to white.
nonisolated struct ToneCurve: OmittedWhenNeutral, Hashable, Sendable {
    enum Point: Int, CaseIterable, Hashable, Sendable {
        case black, p4, p10, p20, p35, p50, p70, p85, p95, white

        /// The tone, 0…1.
        var tone: Double {
            [0, 0.04, 0.1, 0.2, 0.35, 0.5, 0.7, 0.85, 0.95, 1][rawValue]
        }

        var title: String {
            switch self {
            case .black: "Black"
            case .white: "White"
            default: "\(Int((tone * 100).rounded()))%"
            }
        }
    }

    /// The share of the tone range a value of 1 moves a tone by.
    static let step = 0.0025
    static let neutral = ToneCurve()

    private(set) var values: [Double]

    /// One value for each point, from black.
    init(_ values: [Double] = Array(repeating: 0, count: Point.allCases.count)) {
        precondition(values.count == Point.allCases.count)
        self.values = values
    }

    init(from decoder: any Decoder) throws {
        values = try decoder.values(count: Point.allCases.count)
    }

    func encode(to encoder: any Encoder) throws {
        try values.encode(to: encoder)
    }

    subscript(point: Point) -> Double {
        get { values[point.rawValue] }
        set { values[point.rawValue] = newValue }
    }

    /// Where `point`'s tone lands, 0…1 and past it.
    func output(_ point: Point) -> Double {
        point.tone + self[point] * Self.step
    }
}

/// The hue, saturation and luminance of each of eight colors, and the saturation and vibrance of
/// all of them.
nonisolated struct ColorMixer: OmittedWhenNeutral, Hashable, Sendable {
    /// The colors in order around the wheel.
    enum Color: Int, CaseIterable, Hashable, Sendable {
        case red, orange, yellow, green, aqua, blue, purple, magenta

        /// The hue the color's sliders act on in full, in degrees of CIELAB; between two colors
        /// the two share.
        var degrees: Double {
            [35, 60, 95, 140, 200, 270, 310, 345][rawValue]
        }

        var title: String {
            switch self {
            case .red: "Red"
            case .orange: "Orange"
            case .yellow: "Yellow"
            case .green: "Green"
            case .aqua: "Aqua"
            case .blue: "Blue"
            case .purple: "Purple"
            case .magenta: "Magenta"
            }
        }
    }

    enum Property: Int, CaseIterable, Hashable, Sendable {
        case hue, saturation, luminance

        var title: String {
            switch self {
            case .hue: "Hue"
            case .saturation: "Saturation"
            case .luminance: "Luminance"
            }
        }
    }

    /// What can be set for every color at once.
    enum AllColors: Int, CaseIterable, Hashable, Sendable {
        case saturation, vibrance

        var title: String {
            self == .saturation ? "Saturation" : "Vibrance"
        }
    }

    static let neutral = ColorMixer()

    private var values: [Double]

    init(
        saturation: Double = 0,
        vibrance: Double = 0,
        hues: [Double] = Array(repeating: 0, count: Color.allCases.count),
        saturations: [Double] = Array(repeating: 0, count: Color.allCases.count),
        luminances: [Double] = Array(repeating: 0, count: Color.allCases.count)
    ) {
        precondition([hues, saturations, luminances].allSatisfy { $0.count == Color.allCases.count })
        values = [saturation, vibrance] + hues + saturations + luminances
    }

    init(from decoder: any Decoder) throws {
        values = try decoder.values(count: AllColors.allCases.count + Property.allCases.count * Color.allCases.count)
    }

    func encode(to encoder: any Encoder) throws {
        try values.encode(to: encoder)
    }

    subscript(all: AllColors) -> Double {
        get { values[all.rawValue] }
        set { values[all.rawValue] = newValue }
    }

    subscript(color: Color, property: Property) -> Double {
        get { values[Self.index(color, property)] }
        set { values[Self.index(color, property)] = newValue }
    }

    /// `property` of every color, in order.
    func all(_ property: Property) -> [Double] {
        Color.allCases.map { self[$0, property] }
    }

    private static func index(_ color: Color, _ property: Property) -> Int {
        AllColors.allCases.count + property.rawValue * Color.allCases.count + color.rawValue
    }
}

/// What red, green and blue themselves are, before anything else acts on them: Lightroom's
/// Calibration. Grays stay gray.
nonisolated struct ColorCalibration: OmittedWhenNeutral, Hashable, Sendable {
    enum Primary: Int, CaseIterable, Hashable, Sendable {
        case red, green, blue

        var title: String {
            switch self {
            case .red: "Red"
            case .green: "Green"
            case .blue: "Blue"
            }
        }
    }

    enum Property: Int, CaseIterable, Hashable, Sendable {
        case hue, saturation

        var title: String {
            self == .hue ? "Hue" : "Saturation"
        }
    }

    /// The share of a primary a value of 1 mixes into another.
    static let step = 0.004
    static let neutral = ColorCalibration()

    private var values: [Double]

    /// Each primary's hue and saturation.
    init(
        red: (hue: Double, saturation: Double) = (0, 0),
        green: (hue: Double, saturation: Double) = (0, 0),
        blue: (hue: Double, saturation: Double) = (0, 0)
    ) {
        values = [red.hue, red.saturation, green.hue, green.saturation, blue.hue, blue.saturation]
    }

    init(from decoder: any Decoder) throws {
        values = try decoder.values(count: Primary.allCases.count * Property.allCases.count)
    }

    func encode(to encoder: any Encoder) throws {
        try values.encode(to: encoder)
    }

    subscript(primary: Primary, property: Property) -> Double {
        get { values[Self.index(primary, property)] }
        set { values[Self.index(primary, property)] = newValue }
    }

    private static func index(_ primary: Primary, _ property: Property) -> Int {
        primary.rawValue * Property.allCases.count + property.rawValue
    }

    /// The rows that make red, green and blue out from red, green and blue in, each adding to 1.
    /// A primary's Hue moves it from one neighbor toward the other: red toward orange, green
    /// toward aqua, blue toward purple. Its Saturation takes both neighbors out of it.
    var rows: (red: SIMD3<Double>, green: SIMD3<Double>, blue: SIMD3<Double>) {
        /// What the primary puts into the neighbor its hue moves toward, and into the other.
        func mixed(_ primary: Primary) -> (toward: Double, away: Double) {
            let (hue, saturation) = (self[primary, .hue] * Self.step, self[primary, .saturation] * Self.step)
            return (hue - saturation, -hue - saturation)
        }
        let (red, green, blue) = (mixed(.red), mixed(.green), mixed(.blue))
        return (
            SIMD3(1 - green.away - blue.toward, green.away, blue.toward),
            SIMD3(red.toward, 1 - red.toward - blue.away, blue.away),
            SIMD3(red.away, green.toward, 1 - red.away - green.toward)
        )
    }
}

private nonisolated extension Decoder {
    /// Exactly `count` numbers; any other list is not a value this Otos knows.
    func values(count: Int) throws -> [Double] {
        let container = try singleValueContainer()
        let values = try container.decode([Double].self)
        guard values.count == count else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(values.count) values, not \(count)")
        }
        return values
    }
}
