import CoreMedia
import Foundation
import MediaMetadata

/// Video source guide
///
/// The source stage (ADR 0071) decides what a video's recording is before anything renders
/// it: a camera log encoding, converted to HLG (ADR 0066); a camera's neutral HLG, which the
/// look stage will render (issue #37); HDR its device already finished for display, which
/// Auto leaves alone; or SDR. It is detected from the file's own facts, and the person may
/// override it in the Edit pane's Source line (`EditRecipe.source`).
///
/// Detection, in order:
/// 1. A log encoding the file records (ENR-038) is that encoding.
/// 2. A clip that is not HLG or PQ is SDR.
/// 3. HDR is finished when it carries Dolby Vision (the device graded it), is PQ (display-
///    referred: its light is already the display's, BT.2100), or was recorded by a phone
///    maker (`phoneMakers`), whose phones finish every HDR clip.
/// 4. Any other HLG is a camera's neutral HLG.
nonisolated enum VideoSource: Hashable, Sendable {
    case log(LogEncoding)
    case neutral
    case finished
    case sdr

    /// The makers of phones and no cameras that record HDR, by the make a file records,
    /// trimmed and lowercased. A camera maker that also makes phones (Sony) is a camera's: its
    /// HLG is neutral unless it carries Dolby Vision. A phone maker missing here is detected as
    /// neutral, and the Source line overrides it.
    static let phoneMakers: Set<String> = [
        "apple", "google", "samsung", "xiaomi", "huawei", "honor", "oneplus", "oppo", "vivo", "motorola",
    ]

    /// What the file's facts say the recording is.
    static func detected(
        logEncoding: LogEncoding?,
        transferFunction: String?,
        carriesDolbyVision: Bool,
        cameraMake: String?
    ) -> VideoSource {
        if let logEncoding {
            return .log(logEncoding)
        }
        let isHLG = transferFunction == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        let isPQ = transferFunction == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        guard isHLG || isPQ else {
            return .sdr
        }
        if carriesDolbyVision || isPQ || isPhoneMaker(cameraMake) {
            return .finished
        }
        return .neutral
    }

    static func isPhoneMaker(_ make: String?) -> Bool {
        guard let make else {
            return false
        }
        return phoneMakers.contains(make.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// The source with the person's override: the override when there is one, else this.
    func overridden(by choice: VideoSourceChoice?) -> VideoSource {
        choice?.source ?? self
    }

    /// The source in an `op=` log line: `log:<curve>/<gamut>`, `neutral`, `finished`, `sdr`.
    var logValue: String {
        switch self {
        case let .log(encoding): "log:" + [encoding.curve.identifier, encoding.gamut?.identifier].compactMap(\.self).joined(separator: "/")
        case .neutral: "neutral"
        case .finished: "finished"
        case .sdr: "sdr"
        }
    }
}

/// The person's override of a video's detected source (ADR 0071), stored in the recipe as one
/// string: `neutral`, `finished`, or a log encoding's curve and gamut identifiers joined by
/// `/`. Absent is Automatic. There is no SDR override: an SDR reading is what the file is when
/// it is none of the others.
nonisolated enum VideoSourceChoice: Codable, Hashable, Sendable {
    /// Converted as this log encoding, whatever the file records.
    case log(LogEncoding)
    /// A camera's neutral HLG, as recorded: what the look stage renders.
    case neutral
    /// Finished for display: Auto makes no tone change.
    case finished

    /// The source the override says the recording is.
    var source: VideoSource {
        switch self {
        case let .log(encoding): .log(encoding)
        case .neutral: .neutral
        case .finished: .finished
        }
    }

    init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        switch text {
        case "neutral":
            self = .neutral
        case "finished":
            self = .finished
        default:
            let parts = text.split(separator: "/", maxSplits: 1).map(String.init)
            guard let curve = parts.first.flatMap(LogCurve.init(identifier:)) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown video source \(text)"))
            }
            self = .log(LogEncoding(curve: curve, gamut: parts.dropFirst().first.flatMap(LogGamut.init(identifier:))))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .neutral:
            try container.encode("neutral")
        case .finished:
            try container.encode("finished")
        case let .log(encoding):
            try container.encode([encoding.curve.identifier, encoding.gamut?.identifier].compactMap(\.self).joined(separator: "/"))
        }
    }
}
