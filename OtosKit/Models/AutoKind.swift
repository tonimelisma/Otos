import Foundation

/// The two Autos a RAW has (ADR 0088). Both set sliders the person sees and moves; nothing is
/// drawn under them (ADR 0075).
///
/// - **Normal** reads the photo and sets what Apple's Auto would (ADR 0068). It is the one Auto
///   of every photo and video that is not a RAW.
/// - **Vivid** is Sony's Vivid picture: the same values for every RAW, learned from 189 RAWs
///   and the full-size pictures the camera made of them
///   (`docs/research/2026-12-17-vivid-from-raw-pairs.md`).
///
/// A recipe names the one it came from (`EditRecipe.auto`), which the Auto menu checks and which
/// decides a RAW's HDR: Normal's is the iPhone's look; Vivid shows just the light its own sliders
/// put above white, as the camera's picture does (`ImageRenderer.developedGain`).
nonisolated enum AutoKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case normal
    case vivid

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .normal: "Normal"
        case .vivid: "Vivid"
        }
    }
}

nonisolated extension EditRecipe {
    /// This recipe's framing with Vivid's values and no other adjustment. White lands at 1.22
    /// times white, where the camera's own picture puts it.
    var vivid: EditRecipe {
        var recipe = autoBase
        recipe.auto = .vivid
        recipe.curve = ToneCurve([-13, -16, -15, 4, 45, 63, 57, 42, 31, 37])
        recipe.colorMixer = ColorMixer(
            saturation: 33,
            vibrance: -26,
            hues: [-1, -31, -3, 22, -8, 11, 14, -45],
            saturations: [-5, -1, -6, 21, 54, 14, 18, -2],
            luminances: [-8, -14, -11, 17, 37, 2, 0, 14]
        )
        recipe.calibration = ColorCalibration(red: (1, -3), green: (-31, -35), blue: (-15, -13))
        return recipe
    }
}
