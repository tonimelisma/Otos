import CoreImage
import Foundation
@testable import OtosKit
import Testing

/// Camera Auto's target (ADR 0076): the camera look's tone and colour for a neutral HLG, against the
/// specification's S1 and S3 (`docs/research/2026-11-30-default-look-for-camera-hlg.md`): the curve's
/// anchors, and the kernel against an independent rendering of S3 in double precision.
struct CameraAutoTargetTests {
    // Validates: APP-110
    /// Grey after the gain stays 0.18 and the camera's white lands on 3.74 for every gain whose
    /// white reaches the shoulder; the curve rises everywhere.
    @Test func theCurveKeepsGreyAndPutsTheCamerasWhiteOnThePeak() {
        for gain in [0.5, 1, 2, 2.24, 8, 32] {
            let curve = CameraCurve(gain: gain)
            #expect(abs(curve(CameraAutoTarget.grey / gain) - 0.18) < 1e-12, "grey at G \(gain)")
            #expect(abs(curve(CameraAutoTarget.white) - 3.74) < 1e-9, "white at G \(gain)")
            var previous = 0.0
            for step in 1 ... 400 {
                let value = curve(pow(2, Double(step) / 20 - 16))
                #expect(value >= previous)
                previous = value
            }
        }
        #expect(CameraCurve(gain: 1)(0) == 0)
    }

    // Validates: APP-110
    /// The kernel draws S3 as the specification defines it: pixels across the tone range, grey,
    /// saturated, skin-hued and beyond the gamut, at three gains, within a few ten-thousandths of
    /// HLG signal of the double-precision rendering.
    @Test func theKernelDrawsTheSpecification() throws {
        let pixels: [SIMD3<Double>] = [
            SIMD3(0.18, 0.18, 0.18), SIMD3(0.01, 0.008, 0.006), SIMD3(0.5, 0.3, 0.2), SIMD3(0.35, 0.22, 0.15),
            SIMD3(0.05, 0.2, 0.6), SIMD3(2.5, 2.0, 1.2), SIMD3(3.7, 0.4, 0.1), SIMD3(0.002, 0.004, 0.0008),
            SIMD3(1.2, 1.25, 1.3), SIMD3(0, 0.3, 0),
        ]
        for gain in [0.7, 2.24, 9.0] {
            let drawn = try Self.kernelSignals(pixels, gain: gain)
            for (index, pixel) in pixels.enumerated() {
                let expected = Self.lookSignal(pixel, gain: gain)
                for channel in 0 ..< 3 {
                    #expect(
                        abs(drawn[index][channel] - expected[channel]) < 5e-4,
                        "G \(gain) pixel \(pixel) channel \(channel): \(drawn[index][channel]) against \(expected[channel])"
                    )
                }
            }
        }
    }

    // Validates: APP-110
    /// S1: a frame in the working space goes to 3.74 · HLG⁻¹ of its HLG signal.
    @Test func sceneLightIsTheHLGSignalsInverse() throws {
        let signals: [Double] = [0.1, 0.38, 0.5, 0.75, 0.95]
        let hlg = try #require(CGColorSpace(name: CGColorSpace.itur_2100_HLG))
        var data = [Float]()
        for signal in signals {
            data += [Float(signal), Float(signal), Float(signal), 1]
        }
        let frame = CIImage(
            bitmapData: data.withUnsafeBytes { Data($0) }, bytesPerRow: signals.count * 16,
            size: CGSize(width: signals.count, height: 1), format: .RGBAf, colorSpace: hlg
        )
        let scene = try Self.render(CameraAutoTarget.scene(from: frame), width: signals.count)
        for (index, signal) in signals.enumerated() {
            let expected = 3.74 * HLG.inverseOETF(signal)
            #expect(abs(scene[index].x - expected) < 2e-3 * max(expected, 0.1), "signal \(signal): \(scene[index].x) against \(expected)")
        }
    }

    // Validates: APP-110
    /// The two kernels are never taken for one another: a render of the look right after a render
    /// of the scene light draws the look. Compiled from one source, Core Image cached them as one
    /// kernel and returned the scene light's pixels for the look's.
    @Test func theLookIsNeverDrawnAsTheSceneLight() throws {
        let hlg = try #require(CGColorSpace(name: CGColorSpace.itur_2100_HLG))
        var data = [Float]()
        for signal in [0.1, 0.38, 0.5, 0.75, 0.95] {
            data += [Float(signal), Float(signal), Float(signal), 1]
        }
        let ramp = CIImage(
            bitmapData: data.withUnsafeBytes { Data($0) }, bytesPerRow: 80, size: CGSize(width: 5, height: 1),
            format: .RGBAf, colorSpace: hlg
        ).transformed(by: CGAffineTransform(scaleX: 1, y: 64))
        let flat = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 5, height: 1))
        _ = try Self.render(CameraAutoTarget.scene(from: ramp), width: 5)
        let looked = try Self.render(CameraAutoTarget.look(gain: 1, to: flat), width: 5)
        #expect(looked.allSatisfy { abs($0.x - looked[0].x) < 1e-6 }, "\(looked.map(\.x))")
    }

    // MARK: The specification, in double precision

    static let toXYZ = [[0.636958, 0.144617, 0.168881], [0.262700, 0.677998, 0.059302], [0, 0.028073, 1.060985]]
    static let m1 = [[0.8189330101, 0.3618667424, -0.1288597137], [0.0329845436, 0.9293118715, 0.0361456387], [0.0482003018, 0.2643662691, 0.6338517070]]
    static let m2 = [[0.2104542553, 0.7936177850, -0.0040720468], [1.9779984951, -2.4285922050, 0.4505937099], [0.0259040371, 0.7827717662, -0.8086757660]]

    static func multiply(_ m: [[Double]], _ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(m[0][0] * v.x + m[0][1] * v.y + m[0][2] * v.z, m[1][0] * v.x + m[1][1] * v.y + m[1][2] * v.z, m[2][0] * v.x + m[2][1] * v.y + m[2][2] * v.z)
    }

    static func inverse(_ m: [[Double]]) -> [[Double]] {
        let a = m[0][0], b = m[0][1], c = m[0][2], d = m[1][0], e = m[1][1], f = m[1][2], g = m[2][0], h = m[2][1], i = m[2][2]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        return [
            [(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
            [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
            [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det],
        ]
    }

    static func luminance(_ rgb: SIMD3<Double>) -> Double {
        0.2627 * rgb.x + 0.6780 * rgb.y + 0.0593 * rgb.z
    }

    static func envelope(_ nits: Double) -> Double {
        let points: [(Double, Double)] = [
            (0.25, 0.72), (1, 0.85), (3.16, 0.83), (7.07, 0.91), (14.1, 0.96), (31.6, 1.0), (70.7, 1.0), (141, 0.91), (283, 0.76),
            (529, 0.46), (837, 0.21),
        ]
        let x = log10(max(nits, 1e-6))
        if x <= log10(points[0].0) {
            return points[0].1
        }
        for (low, high) in zip(points, points.dropFirst()) where x <= log10(high.0) {
            let t = (x - log10(low.0)) / (log10(high.0) - log10(low.0))
            return low.1 + (high.1 - low.1) * t
        }
        return points[points.count - 1].1
    }

    static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = min(max((x - e0) / (e1 - e0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// S3, steps 1–7, for one scene pixel at gain `gain`: the HLG signal.
    static func lookSignal(_ input: SIMD3<Double>, gain: Double) -> SIMD3<Double> {
        let y = luminance(input)
        let yt = CameraCurve(gain: gain)(max(y, 0))
        var rgb = y > 1e-9 ? input * (yt / y) : SIMD3(0, 0, 0)
        let lms = multiply(m1, multiply(toXYZ, rgb))
        let root = SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        var lab = multiply(m2, root)
        let chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        let hue = atan2(lab.z, lab.y) * 180 / .pi
        let sat = lab.x > 1e-6 ? chroma / lab.x : 0
        let xOut = log2(max(yt, 1e-12) / 0.18)
        let wMid = smoothstep(-5, -2, xOut) * (1 - smoothstep(1.5, 3.5, xOut))
        let wLow = min(max(1 - sat / 0.30, 0), 1)
        let dh = (hue - 46 + 180).truncatingRemainder(dividingBy: 360)
        let wrapped = (dh < 0 ? dh + 360 : dh) - 180
        let wSkin = exp(-0.5 * (wrapped / 15) * (wrapped / 15))
        let k = envelope(CameraAutoTarget.nits(yt)) * (1 + 0.30 * wMid * wLow * (1 - 0.70 * wSkin))
        lab.y *= k
        lab.z *= k
        let back = multiply(inverse(m2), lab)
        rgb = multiply(inverse(toXYZ), multiply(inverse(m1), back * back * back))
        let y2 = luminance(rgb)
        if y2 > 1e-9 {
            rgb *= yt / y2
        }
        let ach = max(rgb.x, rgb.y, rgb.z)
        if ach > 1e-9 {
            let thr = 0.80, lim = 1.20, p = 1.2
            let scl = (lim - thr) / pow(pow((1 - thr) / (lim - thr), -p) - 1, 1 / p)
            func compress(_ c: Double) -> Double {
                var d = (ach - c) / ach
                if d > thr {
                    let n = max((d - thr) / scl, 0)
                    d = thr + scl * n / pow(1 + pow(n, p), 1 / p)
                }
                return max(ach - d * ach, 0)
            }
            rgb = SIMD3(compress(rgb.x), compress(rgb.y), compress(rgb.z))
        }
        let y3 = luminance(rgb)
        let mx = max(rgb.x, rgb.y, rgb.z)
        if mx > 3.74 {
            let t = min(max((3.74 - y3) / (mx - y3), 0), 1)
            rgb = SIMD3(repeating: y3) + (rgb - SIMD3(repeating: y3)) * t
        }
        func encode(_ c: Double) -> Double {
            min(max(HLG.oetf(max(c / 3.74, 0)), 0), 1)
        }
        return SIMD3(encode(rgb.x), encode(rgb.y), encode(rgb.z))
    }

    // MARK: Rendering

    static let context = CIContext(options: [.workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])

    static func render(_ image: CIImage, width: Int, colorSpace: CGColorSpace? = nil) throws -> [SIMD3<Double>] {
        var data = [Float](repeating: 0, count: width * 4)
        context.render(
            image, toBitmap: &data, rowBytes: width * 16, bounds: CGRect(x: 0, y: 0, width: width, height: 1),
            format: .RGBAf, colorSpace: colorSpace
        )
        return (0 ..< width).map { SIMD3(Double(data[$0 * 4]), Double(data[$0 * 4 + 1]), Double(data[$0 * 4 + 2])) }
    }

    /// The kernel's HLG signal for scene pixels at `gain`.
    static func kernelSignals(_ pixels: [SIMD3<Double>], gain: Double) throws -> [SIMD3<Double>] {
        var data = [Float]()
        for pixel in pixels {
            data += [Float(pixel.x), Float(pixel.y), Float(pixel.z), 1]
        }
        let scene = CIImage(
            bitmapData: data.withUnsafeBytes { Data($0) }, bytesPerRow: pixels.count * 16,
            size: CGSize(width: pixels.count, height: 1), format: .RGBAf, colorSpace: nil
        )
        let looked = try CameraAutoTarget.look(gain: gain, to: scene)
        return try render(looked, width: pixels.count, colorSpace: CameraAutoTarget.hlgSpace)
    }
}
