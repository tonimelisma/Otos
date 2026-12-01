import AVFoundation
import CoreImage
import Foundation
import OSLog

/// Camera rendering guide (issue #37, ADR 0074)
///
/// The default look's stage for a camera's neutral HLG, and for log footage once it is converted
/// to HLG (ADR 0066): per-clip exposure, strong local contrast, then the fixed look at mid slope
/// 1.3, below every slider (`docs/research/2026-11-30-default-look-for-camera-hlg.md`,
/// "Specification"). A clip's stage is one `CameraRenderingPlan`, made once from four of its
/// frames by `CameraRenderingPlanner` and applied to every frame by `applied(_:to:)`, so the
/// player, a poster, the edit pane and an export draw the same picture.
///
/// Per frame: the HLG signal to the look's scene light (`CameraLook.scene`); the local contrast
/// stage at the plan's strengths (`LocalContrast`, the tone mapper Highlights and Shadows use,
/// ADR 0072, in the look's scene stops); the look at the plan's exposure gain
/// (`CameraLook.look`); back to the working space from HLG. Nothing is kept between frames.
nonisolated struct CameraRenderingPlan: Codable, Equatable, Hashable, Sendable {
    /// The exposure rule the plan was made with.
    var rule: CameraExposure.Rule
    /// The exposure gain G, linear, applied after local contrast and inside the look's curve.
    var gain: Double
    /// The darkening half's strength (β_hi) and the lifting half's (β_lo): 1 is no change.
    var betaDarken: Double
    var betaLift: Double
    /// The lifting half's scale S, −1…1, and the darkening half's H, 0 or 1.
    var shadows: Double
    var highlights: Double

    /// The local contrast stage's setting for this plan (S4).
    var localContrast: LocalContrast.Setting {
        CameraRendering.localContrast(
            gain: gain, betaDarken: betaDarken, betaLift: betaLift, shadows: shadows, highlights: highlights
        )
    }

    /// The plan in an `op=` log line.
    var logValue: String {
        String(
            format: "%@ G=%.3f(%+.2fstops) bHi=%.4f bLo=%.4f S=%.4f H=%.0f",
            rule.rawValue, gain, log2(gain), betaDarken, betaLift, shadows, highlights
        )
    }
}

nonisolated enum CameraRendering {
    /// The local contrast stage's log domain: 12 stops under grey to 6 over, in scene stops.
    static let logMin = Float(log2(CameraLook.grey) - 12)
    static let logRange: Float = 18
    /// K: 16 intensity levels.
    static let intensityLevels = 16
    /// σ: one display stop through slope 1.3 and system gamma 1.2.
    static let sigma: Float = 1 / 1.56
    /// The guided regression's ε, 1.3·10⁻³ · 14² / 1.56² scene stops², in the 0…1 domain.
    static let epsilon = Float(1.3e-3 * 14 * 14 / (1.56 * 1.56) / (18 * 18))
    /// BT.2408 reference white and the level the round's "near the peak" share counts from,
    /// cd/m² on a 1000 cd/m² display.
    static let referenceWhiteNits = 203.0
    static let nearPeakNits = 800.0
    /// The black guard, in stops of display luminance under the 1000 cd/m² peak.
    static let blackGuard: ClosedRange<Float> = -13 ... -10

    static func localContrast(
        gain: Double, betaDarken: Double, betaLift: Double, shadows: Double, highlights: Double
    ) -> LocalContrast.Setting {
        LocalContrast.Setting(
            logMin: logMin, logRange: logRange, logPeak: Float(log2(CameraLook.white)),
            levels: intensityLevels, sigma: sigma, betaLift: Float(betaLift), betaDarken: Float(betaDarken),
            shadows: Float(shadows), highlights: Float(highlights),
            luma: SIMD3(Float(CameraLook.luma.x), Float(CameraLook.luma.y), Float(CameraLook.luma.z)),
            blackGuard: .cameraCurve(CameraCurve(gain: gain), blackGuard),
            epsilon: epsilon
        )
    }

    /// `frame`, in the working space as Core Image decodes a camera's HLG (or a log clip's
    /// conversion), rendered with `plan`, back in the working space. A frame keeps its extent.
    static func applied(_ plan: CameraRenderingPlan, to frame: CIImage) throws -> CIImage {
        let scene = try CameraLook.scene(from: frame)
        let contrasted = LocalContrast.applied(plan.localContrast, to: scene)
        return try CameraLook.look(gain: plan.gain, to: contrasted)
    }
}
