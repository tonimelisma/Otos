import Foundation
@testable import OtosKit
import Testing

/// The two candidate exposure rules' shared inputs for a camera's neutral HLG (issue #37,
/// `docs/research/2026-11-30-default-look-for-camera-hlg.md`), checked against the values the
/// research notes give.
struct CameraExposureTests {
    /// The iPhone's median by scene illuminance: the logistic's values in the iPhone note.
    @Test func theIPhoneMedianFollowsTheFittedLogistic() {
        for (lux, median) in [(1000.0, 118.0), (100, 97), (50, 64), (30, 34), (17, 12), (10, 4.3), (1, 1.2)] {
            let fitted = CameraExposure.iPhoneMedian(lux: lux)
            #expect(abs(log2(fitted / median)) < 0.1, "\(lux) lux: \(fitted) against \(median)")
        }
    }

    /// EV100 as illuminance and as metered luminance: the Sony night clip at EV100 −1.1 is about
    /// 1.2 lux; a daylight key of 0.63 lands the scene key on the iPhone's log-average of 80.
    @Test func recordedExposureGivesTheScenesLight() {
        #expect(abs(CameraExposure.illuminance(ev100: -1.1) - 1.17) < 0.01)
        #expect(abs(CameraExposure.meteredLuminance(ev100: 13) - 1024) < 0.01)
        #expect(abs(CameraExposure.sceneKeyLogAverage(ev100: 13) - 80) < 1)
        #expect(CameraExposure.sceneKeyLogAverage(ev100: -1) < CameraExposure.sceneKeyLogAverage(ev100: 6))
    }

    /// Round 3's low-light rule: a lamp-lit room (about 2 stops of span) is rendered as if lit at
    /// 30 lux, about 34 cd/m²; a night exterior (7–8 stops) follows the logistic at its own light;
    /// neither goes below the camera's own median; daylight is the flat 117.
    @Test func theMedianTargetTellsARoomFromANight() {
        let room = CameraExposure.medianTarget(lux: CameraExposure.illuminance(ev100: 0.6), span: 2, cameraMedian: 3.3)
        #expect(abs(room - 33.4) < 0.5, "room \(room)")
        let night = CameraExposure.medianTarget(lux: CameraExposure.illuminance(ev100: -1.1), span: 7.5, cameraMedian: 0.5)
        #expect(abs(night - CameraExposure.iPhoneMedian(lux: CameraExposure.illuminance(ev100: -1.1))) < 0.01)
        #expect(CameraExposure.medianTarget(lux: 2, span: 7.5, cameraMedian: 9) == 9)
        #expect(CameraExposure.medianTarget(lux: 5000, span: 7.5, cameraMedian: 2) == 117)
        #expect(CameraExposure.nightWeight(span: 3.5) == 0 && CameraExposure.nightWeight(span: 6) == 1)
    }

    /// The bounded lift: at most one stop over the camera's own exposure at iPhone brightness,
    /// a darkening unbounded.
    @Test func theBoundedLiftLiftsAtMostAStop() {
        #expect(CameraExposure.boundedLiftStops(correction: 0) == CameraExposure.baseStops)
        #expect(CameraExposure.boundedLiftStops(correction: 5) < CameraExposure.baseStops + 1)
        #expect(CameraExposure.boundedLiftStops(correction: 5) > CameraExposure.baseStops + 0.99)
        #expect(CameraExposure.boundedLiftStops(correction: -2.5) == CameraExposure.baseStops - 2.5)
    }
}
