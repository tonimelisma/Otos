import MediaMetadata

/// The words and the menu of the Edit pane's Log line (`docs/design/edit-panel.md`, ADR 0066):
/// each encoding Otos converts, named as its maker names it, by maker.
nonisolated enum LogEncodingPresentation {
    struct Maker: Identifiable, Equatable, Sendable {
        let name: String
        let encodings: [LogEncoding]

        var id: String {
            name
        }
    }

    /// Every encoding the menu offers: each maker's curves with the gamuts its cameras pair
    /// them with.
    static let makers: [Maker] = [
        Maker(name: "Sony", encodings: [
            LogEncoding(curve: .sLog2, gamut: .sGamut),
            LogEncoding(curve: .sLog3, gamut: .sGamut3),
            LogEncoding(curve: .sLog3, gamut: .sGamut3Cine),
        ]),
        Maker(name: "Canon", encodings: [
            LogEncoding(curve: .canonLog, gamut: .cinemaGamut),
            LogEncoding(curve: .canonLog, gamut: .rec709),
            LogEncoding(curve: .canonLog2, gamut: .cinemaGamut),
            LogEncoding(curve: .canonLog3, gamut: .cinemaGamut),
            LogEncoding(curve: .canonLog3, gamut: .rec2020),
            LogEncoding(curve: .canonLog3, gamut: .rec709),
        ]),
        Maker(name: "Panasonic", encodings: [LogEncoding(curve: .vLog, gamut: .vGamut)]),
        Maker(name: "Fujifilm", encodings: [
            LogEncoding(curve: .fLog, gamut: .fGamut),
            LogEncoding(curve: .fLog2, gamut: .fGamut),
            LogEncoding(curve: .fLog2, gamut: .fGamutC),
        ]),
        Maker(name: "Nikon", encodings: [LogEncoding(curve: .nLog, gamut: .rec2020)]),
        Maker(name: "DJI", encodings: [LogEncoding(curve: .dLog, gamut: .dGamut)]),
        Maker(name: "Apple", encodings: [
            LogEncoding(curve: .appleLog, gamut: .rec2020),
            LogEncoding(curve: .appleLog, gamut: .appleWideGamut),
        ]),
    ]

    /// The encoding's name as its maker writes it: `Sony S-Log3 / S-Gamut3.Cine`; a variant
    /// the maker names on its own by that name (`Apple Log 2`, `Fujifilm F-Log2 C`). A file
    /// that records no gamut is named with the gamut its conversion uses.
    static func name(_ encoding: LogEncoding) -> String {
        let conversion = LogConversion(encoding)
        switch (conversion.curve, conversion.gamut) {
        case (.appleLog, .rec2020):
            return "Apple Log"
        case (.appleLog, .appleWideGamut):
            return "Apple Log 2"
        case (.fLog2, .fGamutC):
            return "Fujifilm F-Log2 C"
        case let (curve, gamut):
            return "\(curveName(curve)) / \(gamutName(gamut))"
        }
    }

    /// The curve with its maker, unless the curve's own name says it (`Canon Log 3`).
    static func curveName(_ curve: LogCurve) -> String {
        switch curve {
        case .sLog2: "Sony S-Log2"
        case .sLog3: "Sony S-Log3"
        case .canonLog: "Canon Log"
        case .canonLog2: "Canon Log 2"
        case .canonLog3: "Canon Log 3"
        case .vLog: "Panasonic V-Log"
        case .fLog: "Fujifilm F-Log"
        case .fLog2: "Fujifilm F-Log2"
        case .nLog: "Nikon N-Log"
        case .dLog: "DJI D-Log"
        case .appleLog: "Apple Log"
        }
    }

    static func gamutName(_ gamut: LogGamut) -> String {
        switch gamut {
        case .sGamut: "S-Gamut"
        case .sGamut3: "S-Gamut3"
        case .sGamut3Cine: "S-Gamut3.Cine"
        case .cinemaGamut: "Cinema Gamut"
        case .rec709: "BT.709"
        case .rec2020: "BT.2020"
        case .vGamut: "V-Gamut"
        case .fGamut: "F-Gamut"
        case .fGamutC: "F-Gamut C"
        case .dGamut: "D-Gamut"
        case .appleWideGamut: "Apple Wide Gamut"
        }
    }

    /// What the Automatic item says: the encoding the file records, or that it records none.
    static func automaticName(recorded: LogEncoding?) -> String {
        recorded.map(name) ?? "None Detected"
    }
}

/// The Log pop-up's selection: Automatic (the recipe's nil), None (as recorded), or an
/// encoding.
nonisolated enum LogEncodingMenuSelection: Hashable, Sendable {
    case automatic
    case asRecorded
    case encoding(LogEncoding)

    init(_ choice: LogEncodingChoice?) {
        switch choice {
        case nil: self = .automatic
        case .asRecorded?: self = .asRecorded
        case let .encoding(encoding)?: self = .encoding(encoding)
        }
    }

    var choice: LogEncodingChoice? {
        switch self {
        case .automatic: nil
        case .asRecorded: .asRecorded
        case let .encoding(encoding): .encoding(encoding)
        }
    }
}
