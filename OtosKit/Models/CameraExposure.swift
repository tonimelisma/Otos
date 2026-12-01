import Foundation

/// Camera exposure guide (issue #37)
///
/// The default look for a camera's neutral HLG places a clip's midtones with one exposure gain
/// per clip, the first part of its rendering stage (`docs/research/2026-11-30-default-look-for-camera-hlg.md`,
/// round 4). This is the one owner of that gain's rule. Two rules are candidates and the owner
/// chooses between them; both read the same inputs:
/// - the camera's recorded exposure, EV100 (ENR-039), as scene illuminance E = 2.5 · 2^EV100 lux
///   and as the metered grey's luminance 0.125 · 2^EV100 cd/m² (the reflected-meter constant);
/// - the clip as the camera rendered it: its median and p99 on a 1000 cd/m² HLG display, and the
///   on-screen span between them, which tells a lamp-lit room (about 2 stops) from a night
///   exterior with point lights (7–8 stops) where E cannot.
///
/// **Bounded lift** keeps the camera's own exposure at iPhone brightness (`baseStops`) and lets
/// the iPhone's median target move it, a lift by at most one stop more (`tanh`), a darkening
/// without bound. **Scene key** renders the clip's log-average at Krawczyk's key of its absolute
/// scene luminance.
nonisolated enum CameraExposure {
    /// The rule that places a clip's midtones.
    enum Rule: String, CaseIterable, Sendable {
        case boundedLift
        case sceneKey
    }

    /// G0: the gain that renders the camera's metered grey (scene 0.18) at the iPhone's daylight
    /// log-average, 80 cd/m², in stops.
    static let baseStops = 1.16

    /// The iPhone's median above about 100 lux, cd/m² (round 3's flat target).
    static let daylightMedian = 117.0

    /// Below this illuminance the median follows the scene; at and above it, `daylightMedian`.
    static let lowLightLux = 100.0

    /// A room is rendered as if lit at no less than this: the logistic gives 34 cd/m² here,
    /// inside the iPhone's lamp-lit bedrooms' 22–67 at 6–31 lux.
    static let roomFloorLux = 30.0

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
        let t = min(max((span - 3.5) / (6.0 - 3.5), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Round 3's median target, cd/m²: the iPhone's flat daylight median at and above 100 lux;
    /// below, a blend in log between a room's (lit at no less than 30 lux) and the night
    /// exterior's (the logistic at E), by `nightWeight`, and never below the camera's own median.
    static func medianTarget(lux: Double, span: Double, cameraMedian: Double) -> Double {
        guard lux < lowLightLux else {
            return daylightMedian
        }
        let w = nightWeight(span: span)
        let room = log10(iPhoneMedian(lux: max(lux, roomFloorLux)))
        let night = log10(iPhoneMedian(lux: lux))
        return max(pow(10, (1 - w) * room + w * night), cameraMedian)
    }

    /// The bounded lift's gain in stops, from the correction `correction` (stops) the median
    /// target asks for on top of `baseStops`: a lift bounded to one stop by tanh, a darkening not.
    static func boundedLiftStops(correction: Double) -> Double {
        baseStops + (correction > 0 ? tanh(correction) : correction)
    }

    /// Krawczyk's key for a log-average absolute scene luminance `luminance` cd/m²:
    /// α = 1.03 − 2 / (2 + log10(L̄ + 1)).
    static func key(luminance: Double) -> Double {
        1.03 - 2 / (2 + log10(max(luminance, 0) + 1))
    }

    /// The scene key's rendered log-average target, cd/m²: 127 · α of the clip's metered
    /// luminance, so a daylight α of 0.63 lands on the iPhone's 80.
    static func sceneKeyLogAverage(ev100: Double) -> Double {
        127 * key(luminance: meteredLuminance(ev100: ev100))
    }
}
