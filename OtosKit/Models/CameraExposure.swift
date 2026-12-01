import Foundation

/// Camera exposure guide (issue #37, ADR 0076)
///
/// Auto for a camera's neutral HLG and log video places a clip's midtones with one exposure gain
/// per clip, which becomes its Exposure slider (`CameraAuto`;
/// `docs/research/2026-11-30-default-look-for-camera-hlg.md`, "Specification", S5–S7). This is the
/// one owner of that gain's rule and of the scene facts it reads:
/// - the camera's recorded exposure, EV100 (ENR-039), as scene illuminance E = 2.5 · 2^EV100 lux
///   and as the metered grey's absolute luminance 0.125 · 2^EV100 cd/m² (the reflected-meter
///   constant K = 12.5);
/// - the clip as the camera rendered it: its median and p99 on a 1000 cd/m² HLG display, and the
///   on-screen span between them, which tells a lamp-lit room (about 2 stops) from a night
///   exterior with point lights (7–8 stops) where E cannot.
///
/// The rule is the scene key (owner, 2026-12-01, round 4), and a clip that records no exposure
/// falls back to the bounded lift, which reads only the clip's own rendering (`rule(ev100:)`):
/// - **bounded lift** keeps the camera's own exposure at iPhone brightness (`baseGain`) and lets
///   round 3's median target move it: a lift by at most one stop more (tanh), a darkening
///   without bound;
/// - **scene key** renders the clip's log-average at Krawczyk's key of its absolute scene
///   luminance.
nonisolated enum CameraExposure {
    /// The rule that places a clip's midtones.
    enum Rule: String, CaseIterable, Codable, Sendable {
        case boundedLift
        case sceneKey
    }

    /// The rule a clip is placed by: the scene key when it records its exposure, else the bounded
    /// lift, since the scene key reads the scene's absolute luminance (owner, 2026-12-01).
    static func rule(ev100: Double?) -> Rule {
        ev100 == nil ? .boundedLift : .sceneKey
    }

    /// G0: the gain that renders the camera's metered grey (0.18) at the iPhone's daylight
    /// log-average, 80 cd/m², through the look's curve (S6).
    static let baseGain = pow(2, 1.164)

    /// Below this illuminance the median follows the scene (S5).
    static let lowLightLux = 100.0
    /// A room is rendered as if lit at no less than this: the logistic gives 34 cd/m² here,
    /// inside the iPhone's lamp-lit bedrooms' 22–67 at 6–31 lux.
    static let roomFloorLux = 30.0
    /// A clip with no recorded exposure is treated as lit at this, for its p99 cap (S5).
    static let unknownLux = 2000.0

    /// Scene illuminance in lux from EV100 (incident-meter calibration C = 250).
    static func illuminance(ev100: Double) -> Double {
        2.5 * pow(2, ev100)
    }

    /// The camera's metered grey as absolute scene luminance, cd/m² (reflected-meter K = 12.5).
    static func meteredLuminance(ev100: Double) -> Double {
        0.125 * pow(2, ev100)
    }

    /// The iPhone's rendered median at scene illuminance `lux`, cd/m²: the logistic fitted on a
    /// library's iPhone HDR clips (`docs/research/2026-12-01-iphone-hdr-video-rendering.md`).
    static func iPhoneMedian(lux: Double) -> Double {
        let x = log10(max(lux, 1e-6))
        return pow(10, 0.05 + 2.02 / (1 + exp(-4.02 * (x - 1.23))))
    }

    /// How night-like a clip is, 0…1, from the camera rendering's span from median to p99 in
    /// stops: smoothstep from 3.5 to 6 stops.
    static func nightWeight(span: Double) -> Double {
        smoothstep(3.5, 6.0, span)
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// What S5 decides of a clip's scene: round 3's median target, the illuminance its p99 cap
    /// reads, and how night-like it is.
    struct SceneClass: Equatable, Sendable {
        var medianTarget: Double
        var effectiveLux: Double
        var nightWeight: Double

        var isNightLike: Bool {
            nightWeight >= 0.5
        }
    }

    /// S5. `cameraMedian` and `span` are the camera's own rendering's pooled median (cd/m²) and
    /// log2(p99 / median).
    static func scene(ev100: Double?, cameraMedian: Double, span: Double) -> SceneClass {
        guard let ev100 else {
            return SceneClass(medianTarget: iPhoneMedian(lux: 1e6), effectiveLux: unknownLux, nightWeight: 0)
        }
        let lux = illuminance(ev100: ev100)
        guard lux < lowLightLux else {
            return SceneClass(medianTarget: iPhoneMedian(lux: lux), effectiveLux: lux, nightWeight: 0)
        }
        let w = nightWeight(span: span)
        let room = log10(iPhoneMedian(lux: max(lux, roomFloorLux)))
        let night = log10(iPhoneMedian(lux: lux))
        return SceneClass(
            medianTarget: max(pow(10, (1 - w) * room + w * night), cameraMedian),
            effectiveLux: pow(10, (1 - w) * log10(max(lux, roomFloorLux)) + w * log10(lux)),
            nightWeight: w
        )
    }

    /// The bounded lift's gain from `medianGain`, the gain that puts the median on round 3's
    /// target (S6): G0 · 2^tanh(Δ) for a lift, `medianGain` itself for a darkening.
    static func boundedLift(medianGain: Double) -> Double {
        let correction = log2(medianGain / baseGain)
        return correction > 0 ? baseGain * pow(2, tanh(correction)) : medianGain
    }

    /// Krawczyk's key for a log-average absolute scene luminance `luminance` cd/m²:
    /// α = 1.03 − 2 / (2 + log10(L̄ + 1)).
    static func key(luminance: Double) -> Double {
        1.03 - 2 / (2 + log10(max(luminance, 0) + 1))
    }

    /// The scene key's rendered log-average target for a clip whose log-average absolute scene
    /// luminance is `luminance`, cd/m²: 127 · α, so a daylight α of 0.63 lands on the iPhone's 80.
    static func sceneKeyTarget(luminance: Double) -> Double {
        127 * key(luminance: luminance)
    }

    /// The iPhone's p99 per illuminance bin, at each bin's geometric centre (S7).
    static let iPhoneP99Bins: [(lux: Double, nits: Double)] = [
        (5.5, 293), (17.9, 611), (56.6, 636), (178, 642), (562, 666), (1778, 735), (5623, 708), (17783, 731), (63096, 702),
    ]

    /// The iPhone's p99 at `lux`: linear in log10 lux between the bins, flat outside.
    static func iPhoneP99(lux: Double) -> Double {
        let x = log10(max(lux, 1e-6))
        let bins = iPhoneP99Bins
        if x <= log10(bins[0].lux) {
            return bins[0].nits
        }
        for (low, high) in zip(bins, bins.dropFirst()) where x <= log10(high.lux) {
            let t = (x - log10(low.lux)) / (log10(high.lux) - log10(low.lux))
            return low.nits + (high.nits - low.nits) * t
        }
        return bins[bins.count - 1].nits
    }

    /// The iPhone's p95 per illuminance bin, at each bin's geometric centre
    /// (`docs/research/2026-12-01-iphone-hdr-video-rendering.md`, the bins' medians).
    static let iPhoneP95Bins: [(lux: Double, nits: Double)] = [
        (5.5, 85), (17.9, 366), (56.6, 386), (178, 472), (562, 523), (1778, 500), (5623, 491), (17783, 458), (63096, 497),
    ]

    /// The iPhone's p95 at `lux`: linear in log10 lux between the bins, flat outside.
    static func iPhoneP95(lux: Double) -> Double {
        interpolated(iPhoneP95Bins, lux: lux)
    }

    /// The p95 a clip may reach, cd/m² — the iPhone's for its light plus one frame-to-frame SD
    /// (0.32 stops), and never below the camera's own p95 unless the camera clipped (round 5):
    /// what keeps a bright region the exposure lifts, such as a sky, off the shoulder.
    static func p95Cap(effectiveLux: Double, cameraP95: Double, cameraClipped: Bool) -> Double {
        let cap = iPhoneP95(lux: effectiveLux) * pow(2, 0.32)
        return cameraClipped ? cap : max(cap, cameraP95)
    }

    static func interpolated(_ bins: [(lux: Double, nits: Double)], lux: Double) -> Double {
        let x = log10(max(lux, 1e-6))
        if x <= log10(bins[0].lux) {
            return bins[0].nits
        }
        for (low, high) in zip(bins, bins.dropFirst()) where x <= log10(high.lux) {
            let t = (x - log10(low.lux)) / (log10(high.lux) - log10(low.lux))
            return low.nits + (high.nits - low.nits) * t
        }
        return bins[bins.count - 1].nits
    }

    /// S7: the p99 a clip may reach, cd/m² — the iPhone's for its light plus one frame-to-frame SD
    /// (0.25 stops), and never below the camera's own p99 unless the camera clipped.
    static func p99Cap(effectiveLux: Double, cameraP99: Double, cameraClipped: Bool) -> Double {
        let cap = iPhoneP99(lux: effectiveLux) * pow(2, 0.25)
        return cameraClipped ? cap : max(cap, cameraP99)
    }
}
