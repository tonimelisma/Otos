import CoreImage
import CoreVideo
import Foundation
import MediaMetadata
@testable import OtosKit
import simd
import Testing

/// The log conversion (ADR 0066): each maker's published curve and gamut, to HLG by
/// ITU-R BT.2408's scene-light route. The makers' own check values pin the curves, their
/// published matrices pin the gamuts, and generated clips check the whole path from a file.
@Suite(.testScope)
struct LogConversionTests {
    /// BT.2408-9 Table 1: an 18% grey card at 38% HLG (37.83% exactly, from 75% reference
    /// white), 90% white at 73% (72.92%).
    static let greyHLG = HLG.oetf(LogConversion.referenceWhiteGain * 0.18)
    static let whiteHLG = HLG.oetf(LogConversion.referenceWhiteGain * 0.90)

    /// Each maker's published 10-bit code values for 0%, 18% and 90% reflectance, stored
    /// full-range (research 2026-11-29 cites each table; Nikon prints only 18%, around 372,
    /// so its row is the formula's own values, as are Canon Log 2's and 3's).
    struct CheckValues {
        let curve: LogCurve
        let black: Double
        let grey: Double
        let white: Double

        init(_ curve: LogCurve, _ black: Double, _ grey: Double, _ white: Double) {
            self.curve = curve
            self.black = black
            self.grey = grey
            self.white = white
        }
    }

    static let makerCheckValues: [CheckValues] = [
        CheckValues(.sLog2, 90, 347, 582),
        CheckValues(.sLog3, 95, 420, 598),
        CheckValues(.canonLog, 128, 351, 614),
        // Canon's own Log 2 and Log 3 tables were not reachable: these are their formulas'.
        CheckValues(.canonLog2, 95, 407.4, 575.2),
        CheckValues(.canonLog3, 128, 351.3, 577.5),
        CheckValues(.vLog, 128, 433, 602),
        CheckValues(.fLog, 95, 470, 705),
        CheckValues(.fLog2, 95, 400, 570),
        CheckValues(.nLog, 127.23, 372.03, 603.20),
        CheckValues(.dLog, 95, 408, 586),
        CheckValues(.appleLog, 154, 500, 697),
    ]

    // Validates: APP-102
    @Test func aMakersPublishedGreyAndWhiteLandOnBT2408sLevels() throws {
        for row in Self.makerCheckValues {
            let conversion = LogConversion(curve: row.curve, gamut: row.curve.defaultGamut)
            let hlg = try Self.convert(
                [row.black, row.grey, row.white].map { SIMD3<Float>(repeating: Float($0 / 1023)) },
                conversion,
                fullRange: true
            )
            // One code value of rounding in the makers' tables moves HLG by up to 0.002.
            #expect(abs(Double(hlg[0].x)) < 0.01, "\(row.curve) black \(hlg[0])")
            #expect(abs(Double(hlg[1].x) - Self.greyHLG) < 0.002, "\(row.curve) grey \(hlg[1])")
            #expect(abs(Double(hlg[2].x) - Self.whiteHLG) < 0.003, "\(row.curve) white \(hlg[2])")
            let grey: SIMD3<Float> = hlg[1]
            #expect(abs(grey.x - grey.y) < 1e-5 && abs(grey.y - grey.z) < 1e-5, "\(row.curve): grey stays neutral \(grey)")
        }
    }

    // Validates: APP-102
    /// A video-range file stores 64 + 876 R′; the conversion recovers the maker's code value
    /// from it. Apple's curve is on the signal itself, so its range does not move it.
    @Test func aVideoRangeFileReadsTheSameCodeValues() throws {
        for row in Self.makerCheckValues {
            let conversion = LogConversion(curve: row.curve, gamut: row.curve.defaultGamut)
            let signal = MakerLogCurves.signal(row.curve, value: row.grey / 1023, fullRange: false)
            let hlg = try Self.convert([SIMD3<Float>(repeating: Float(signal))], conversion, fullRange: false)
            #expect(abs(Double(hlg[0].x) - Self.greyHLG) < 0.002, "\(row.curve) \(hlg[0])")
        }
    }

    // Validates: APP-102
    /// The makers' forward curves and the conversion's inverse agree for colours across each
    /// curve's range, through each gamut's matrix, to within float precision.
    @Test func everyCurveRoundTripsThroughItsGamut() throws {
        let scenes: [SIMD3<Double>] = [
            [0.18, 0.18, 0.18], [0.02, 0.05, 0.01], [0.9, 0.4, 0.1], [0.05, 0.3, 0.6], [1.5, 1.2, 0.8], [0.4, 0.4, 0.5],
        ]
        for curve in LogCurve.allCases {
            for gamut in [curve.defaultGamut, .rec709] {
                let conversion = LogConversion(curve: curve, gamut: gamut)
                let signals = scenes.map { scene in
                    SIMD3<Float>(scene.map { MakerLogCurves.encode(curve, $0) })
                }
                let hlg = try Self.convert(signals, conversion, fullRange: true)
                let matrix = LogConversion.sceneToHLGScene(gamut)
                for (scene, actual) in zip(scenes, hlg) {
                    let expected = (matrix * scene).map { HLG.oetf(min(max($0, 0), 1)) }
                    for channel in 0 ..< 3 {
                        #expect(
                            abs(Double(actual[channel]) - expected[channel]) < 0.0015,
                            "\(curve)/\(gamut) \(scene): \(actual) vs \(expected)"
                        )
                    }
                }
            }
        }
    }

    // Validates: APP-102
    /// The normalised primary matrices built from the makers' primaries reproduce the
    /// matrices the makers publish (Panasonic to six decimals, DJI as printed to four) and
    /// BT.2020's at full precision (BT.2408-9 Annex 7).
    @Test func gamutMatricesMatchTheMakersPublishedOnes() {
        func expectRows(_ gamut: Primaries, _ rows: [[Double]], tolerance: Double) {
            let matrix = gamut.rgbToXYZ
            for row in 0 ..< 3 {
                for column in 0 ..< 3 {
                    #expect(abs(matrix[column][row] - rows[row][column]) < tolerance, "\(gamut) [\(row)][\(column)]")
                }
            }
        }
        expectRows(LogGamut.vGamut.primaries, [
            [0.679644, 0.152211, 0.118600], [0.260686, 0.774894, -0.035580], [-0.009310, -0.004612, 1.102980],
        ], tolerance: 1e-6)
        expectRows(LogGamut.dGamut.primaries, [
            [0.6482, 0.1940, 0.1082], [0.2830, 0.8132, -0.0962], [-0.0183, -0.0832, 1.1903],
        ], tolerance: 3e-4)
        expectRows(Primaries.rec2020, [
            [0.6369580483, 0.1446169036, 0.1688809752],
            [0.2627002120, 0.6779980715, 0.0593017165],
            [0.0000000000, 0.0280726930, 1.0609850577],
        ], tolerance: 1e-9)
        // Apple Wide Gamut → BT.2020 as the research computed it from Apple's primaries.
        let awgTo2020 = Primaries.rec2020.rgbToXYZ.inverse * LogGamut.appleWideGamut.primaries.rgbToXYZ
        let published: [[Double]] = [[1.028101, 0.098979, -0.127080], [0.002520, 1.170850, -0.173370], [-0.022088, -0.064050, 1.086138]]
        for row in 0 ..< 3 {
            for column in 0 ..< 3 {
                #expect(abs(awgTo2020[column][row] - published[row][column]) < 1e-5)
            }
        }
    }

    // Validates: APP-102
    /// White stays white whatever the gamut: every matrix row sums to the gain, so a neutral
    /// scene converts to a neutral signal.
    @Test func everyGamutKeepsNeutralsNeutral() {
        for gamut in LogGamut.allCases {
            let white = LogConversion.sceneToHLGScene(gamut) * SIMD3(repeating: 1.0)
            for channel in 0 ..< 3 {
                #expect(abs(white[channel] - LogConversion.referenceWhiteGain) < 1e-9, "\(gamut)")
            }
        }
    }

    // MARK: - Generated clips

    // Validates: APP-102
    /// An Apple Log clip written by AVFoundation, decoded as a composition decodes it,
    /// converts to the HLG its scene reflectances call for, within ProRes's 10-bit step.
    @Test func aGeneratedAppleLogClipConvertsFromTheFile() async throws {
        // One 10-bit step of the log signal is under 0.006 of HLG anywhere on these curves.
        let error = try await Self.largestError(.appleLog, gamut: .rec2020, tagging: .appleLog(wideGamut: false))
        #expect(error < 0.006)
    }

    // Validates: APP-102
    @Test func aGeneratedSonySLog3ClipConvertsFromTheFile() async throws {
        // One 10-bit step of the log signal is under 0.006 of HLG anywhere on these curves.
        let error = try await Self.largestError(
            .sLog3, gamut: .sGamut3Cine, tagging: .sony(gammaEquation: "s-log3-cine", colorPrimaries: "s-gamut3-cine")
        )
        #expect(error < 0.006)
    }

    // Validates: APP-102
    @Test func aGeneratedUntaggedVLogClipConvertsFromTheFile() async throws {
        // One 10-bit step of the log signal is under 0.006 of HLG anywhere on these curves.
        let error = try await Self.largestError(.vLog, gamut: .vGamut, tagging: .untagged)
        #expect(error < 0.006)
    }

    // MARK: - Support

    static let scenes: [SIMD3<Double>] = [[0.18, 0.18, 0.18], [0.9, 0.9, 0.9], [0.6, 0.25, 0.08], [0.05, 0.12, 0.3]]

    /// Writes a clip of `scenes` encoded with `curve`, decodes its first frame as a video
    /// composition receives it, converts it and returns the largest difference from the HLG
    /// the scene reflectances call for.
    static func largestError(_ curve: LogCurve, gamut: LogGamut, tagging: LogClipFixtures.Tagging) async throws -> Double {
        let url = try makeTestDirectory().appending(path: "clip.mov")
        let signals = scenes.map { scene in
            SIMD3<Float>(scene.map { MakerLogCurves.signal(curve, value: MakerLogCurves.encode(curve, $0), fullRange: false) })
        }
        try await LogClipFixtures.write(to: url, signals: signals, tagging: tagging)
        let decoded = try await LogClipFixtures.firstFrame(of: url)
        #expect(!decoded.fullRange)
        let converted = try LogConversion(curve: curve, gamut: gamut).hlg(from: decoded.frame, fullRange: decoded.fullRange)
        let hlg = LogClipFixtures.hlgPatches(converted, count: scenes.count)
        let matrix = LogConversion.sceneToHLGScene(gamut)
        var largest = 0.0
        for (scene, actual) in zip(scenes, hlg) {
            let expected = (matrix * scene).map { HLG.oetf(min(max($0, 0), 1)) }
            for channel in 0 ..< 3 {
                largest = max(largest, abs(Double(actual[channel]) - expected[channel]))
            }
        }
        return largest
    }

    /// Converts one pixel per signal, each built as a decoder hands a frame over (a pixel
    /// buffer of R′G′B′ with no transfer function, which Core Image tags sRGB), and reads
    /// back the HLG signal.
    static func convert(_ signals: [SIMD3<Float>], _ conversion: LogConversion, fullRange: Bool) throws -> [SIMD3<Float>] {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, signals.count, 1, kCVPixelFormatType_128RGBAFloat, nil, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: Float.self)
        for (index, signal) in signals.enumerated() {
            base[index * 4] = signal.x
            base[index * 4 + 1] = signal.y
            base[index * 4 + 2] = signal.z
            base[index * 4 + 3] = 1
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let image = CIImage(cvPixelBuffer: buffer)
        #expect(image.colorSpace != nil, "a decoded frame is colour-managed")
        let converted = try conversion.hlg(from: image, fullRange: fullRange)
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAf])
        var pixels = [Float](repeating: 0, count: signals.count * 4)
        context.render(
            converted, toBitmap: &pixels, rowBytes: signals.count * 16,
            bounds: CGRect(x: 0, y: 0, width: signals.count, height: 1),
            format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        )
        return (0 ..< signals.count).map { SIMD3(pixels[$0 * 4], pixels[$0 * 4 + 1], pixels[$0 * 4 + 2]) }
    }
}

private extension SIMD3 where Scalar == Double {
    func map(_ transform: (Double) -> Double) -> SIMD3<Double> {
        SIMD3(transform(x), transform(y), transform(z))
    }
}
