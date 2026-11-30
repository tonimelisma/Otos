import MediaMetadata

/// The words and the menu of the Edit pane's Source line (`docs/design/edit-panel.md`, ADR 0071):
/// each source by name, and each log encoding Otos converts named as its maker names it, by
/// maker (ADR 0066).
nonisolated enum VideoSourcePresentation {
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

    /// The source as the line names it: a log encoding by its maker's name, `Neutral HLG`,
    /// `Finished` or `SDR`.
    static func name(_ source: VideoSource) -> String {
        switch source {
        case let .log(encoding): name(encoding)
        case .neutral: "Neutral HLG"
        case .finished: "Finished"
        case .sdr: "SDR"
        }
    }

    /// What the Automatic item says: the detected source, or `Automatic` before the file is
    /// read, which claims nothing.
    static func automaticName(detected: VideoSource?) -> String {
        detected.map(name) ?? "Automatic"
    }
}

/// The Source pop-up's selection: Automatic (the recipe's nil) or an override.
nonisolated enum VideoSourceMenuSelection: Hashable, Sendable {
    case automatic
    case log(LogEncoding)
    case neutral
    case finished

    init(_ choice: VideoSourceChoice?) {
        switch choice {
        case nil: self = .automatic
        case let .log(encoding)?: self = .log(encoding)
        case .neutral?: self = .neutral
        case .finished?: self = .finished
        }
    }

    var choice: VideoSourceChoice? {
        switch self {
        case .automatic: nil
        case let .log(encoding): .log(encoding)
        case .neutral: .neutral
        case .finished: .finished
        }
    }
}
