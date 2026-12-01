import Foundation
@testable import OtosKit
import Testing

/// The default look's exposure facts for a camera's neutral HLG (ADR 0074), checked against the
/// numbers of `docs/research/2026-11-30-default-look-for-camera-hlg.md`'s specification (S5–S7)
/// and the iPhone note it cites.
struct CameraExposureTests {
    // Validates: APP-110
    /// The iPhone's median by scene illuminance: the logistic's values in the iPhone note.
    @Test func theIPhoneMedianFollowsTheFittedLogistic() {
        for (lux, median) in [(1000.0, 118.0), (100, 97), (50, 64), (30, 34), (17, 12), (10, 4.3), (1, 1.2)] {
            let fitted = CameraExposure.iPhoneMedian(lux: lux)
            #expect(abs(log2(fitted / median)) < 0.1, "\(lux) lux: \(fitted) against \(median)")
        }
        #expect(abs(CameraExposure.iPhoneMedian(lux: 1e6) - 117.5) < 0.5)
    }

    // Validates: APP-110
    /// EV100 as illuminance and metered luminance; G0 renders metered grey at 80 cd/m²; a daylight
    /// key of 0.63 lands the scene key on the iPhone's log-average of 80.
    @Test func recordedExposureGivesTheScenesLight() {
        #expect(abs(CameraExposure.illuminance(ev100: -1.1) - 1.17) < 0.01)
        #expect(abs(CameraExposure.meteredLuminance(ev100: 13) - 1024) < 0.01)
        let grey = CameraAutoTarget.nits(CameraCurve(gain: CameraExposure.baseGain)(CameraAutoTarget.grey))
        #expect(abs(grey - 80) < 0.1, "G0 renders grey at \(grey)")
        #expect(abs(CameraExposure.sceneKeyTarget(luminance: 999) - 80) < 0.1)
    }

    // Validates: APP-110
    /// S5: no recorded exposure is daylight; at and above 100 lux the target is the logistic's; a
    /// lamp-lit room (about 2 stops of span) is rendered as if lit at 30 lux; a night exterior
    /// (7–8 stops) follows the logistic at its own light and is night-like; neither falls below
    /// the camera's own median.
    @Test func theSceneClassTellsARoomFromANight() {
        let unknown = CameraExposure.scene(ev100: nil, cameraMedian: 5, span: 7)
        #expect(abs(unknown.medianTarget - 117.5) < 0.5 && unknown.effectiveLux == 2000 && unknown.nightWeight == 0)
        let daylight = CameraExposure.scene(ev100: 13, cameraMedian: 5, span: 7)
        #expect(daylight.medianTarget == CameraExposure.iPhoneMedian(lux: CameraExposure.illuminance(ev100: 13)))
        let room = CameraExposure.scene(ev100: 0.6, cameraMedian: 3.3, span: 2)
        #expect(abs(room.medianTarget - 33.4) < 0.5 && abs(room.effectiveLux - 30) < 1e-9 && !room.isNightLike)
        let lux = CameraExposure.illuminance(ev100: -1.1)
        let night = CameraExposure.scene(ev100: -1.1, cameraMedian: 0.5, span: 7.5)
        #expect(abs(night.medianTarget - CameraExposure.iPhoneMedian(lux: lux)) < 1e-9)
        #expect(abs(night.effectiveLux - lux) < 1e-9 && night.isNightLike)
        #expect(CameraExposure.scene(ev100: -1.1, cameraMedian: 9, span: 7.5).medianTarget == 9)
        #expect(CameraExposure.nightWeight(span: 3.5) == 0 && CameraExposure.nightWeight(span: 6) == 1)
    }

    // Validates: APP-110
    /// S6's bounded lift: at most one stop over G0 for a lift, the median's own gain for a darkening.
    @Test func theBoundedLiftLiftsAtMostAStop() {
        let base = CameraExposure.baseGain
        #expect(CameraExposure.boundedLift(medianGain: base) == base)
        let lifted = CameraExposure.boundedLift(medianGain: base * 32)
        #expect(lifted < base * 2 && lifted > base * 1.99)
        #expect(CameraExposure.boundedLift(medianGain: base / 4) == base / 4)
    }

    // Validates: APP-110
    /// S7: the iPhone's p99 by bin, linear in log lux and flat outside, plus 0.25 stops; never
    /// below the camera's own p99 unless the camera clipped.
    @Test func theP99CapFollowsTheIPhone() {
        #expect(CameraExposure.iPhoneP99(lux: 1) == 293)
        #expect(CameraExposure.iPhoneP99(lux: 5.5) == 293)
        #expect(CameraExposure.iPhoneP99(lux: 1e6) == 702)
        #expect(abs(CameraExposure.iPhoneP99(lux: (178.0 * 562).squareRoot()) - 654) < 0.01)
        let cap = CameraExposure.iPhoneP99(lux: 2000) * pow(2, 0.25)
        #expect(CameraExposure.p99Cap(effectiveLux: 2000, cameraP99: 990, cameraClipped: true) == cap)
        #expect(CameraExposure.p99Cap(effectiveLux: 2000, cameraP99: 990, cameraClipped: false) == 990)
        #expect(CameraExposure.p99Cap(effectiveLux: 2000, cameraP99: 300, cameraClipped: false) == cap)
    }
}
