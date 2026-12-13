import CoreGraphics
import CoreML
import Darwin
import Foundation
import ImageIO
@testable import OtosKit
import Testing

/// The bundled search model (ADR 0048): the tokenizer reproduces the one SigLIP 2 was trained
/// with, the int8 text path reproduces the full-precision embeddings, and the two towers
/// agree about what a picture shows.
struct SearchModelTests {
    private static let bundle = Bundle(for: CatalogWindowViewModel.self)
    private static let fixtures = SourceTree.root.appending(path: "OtosTests/Fixtures/Search")

    // Validates: ENR-027
    /// 2,682 strings — the bake-off's queries in 17 languages, their translations, dictionary
    /// words and edge cases — tokenize to exactly open_clip's ids.
    @Test func theTokenizerMatchesTheTrainedOne() throws {
        let tokenizer = try SearchTextTokenizer(bundle: Self.bundle)
        let reference = try String(decoding: Data(contentsOf: Self.fixtures.appending(path: "tokenizer-reference.tsv")), as: UTF8.self)
        var checked = 0
        var mismatches: [String] = []
        for line in reference.split(separator: "\n", omittingEmptySubsequences: false) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 2 else { continue }
            let expected = fields[1].split(separator: " ").compactMap { Int32($0) }
            if tokenizer.tokenIDs(for: String(fields[0])) != expected {
                mismatches.append(String(fields[0]))
            }
            checked += 1
        }
        #expect(checked == 2682)
        #expect(mismatches.isEmpty, "\(mismatches.prefix(5))")
    }

    @Test func canonicalTextIsLowerCaseWithoutPunctuation() {
        #expect(SearchTextTokenizer.canonical("  Child’s  red-hat! ") == "childs redhat")
        #expect(SearchTextTokenizer.canonical("ﬁsh_tank") == "fish tank")
        #expect(SearchTextTokenizer.canonical("ＡＢＣ") == "abc")
    }

    // Validates: ENR-027
    /// The shipped text path — int8 weights and the int8 token table — gives the
    /// full-precision model's embeddings, in four scripts.
    @Test func theTextPathReproducesFullPrecision() throws {
        let tokenizer = try SearchTextTokenizer(bundle: Self.bundle)
        let model = try SearchTextModel(bundle: Self.bundle)
        let data = try Data(contentsOf: Self.fixtures.appending(path: "text-embeddings.json"))
        let reference = try JSONDecoder().decode([String: [Float]].self, from: data)
        #expect(reference.count == 4)
        for (text, expected) in reference {
            let embedding = try model.embedding(of: tokenizer.tokenIDs(for: text))
            #expect(embedding.count == SearchEmbedding.dimensions)
            #expect(Self.cosine(embedding, expected) > 0.99, "\(text)")
        }
    }

    // Validates: ENR-027
    /// The text tower computes in 16 bits, so the program Core ML's CPU path maps for it is half
    /// what a 32-bit one would be: that is what macOS drops under pressure and a first search
    /// reads back (`docs/research/2026-12-06-the-first-search-on-a-new-library.md`).
    @Test(.testScope) func theTextTowersProgramIsMappedAtSixteenBits() throws {
        // Copies at paths of their own: Core ML maps one program per compiled model and process,
        // shared by every instance, so no other test's tower shares these.
        let earlierCopy = try Self.copyOfTheTextTower()
        let copy = try Self.copyOfTheTextTower()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = SearchEmbedding.computeUnits
        let shape = [1, SearchTextTokenizer.contextLength, SearchEmbedding.dimensions].map { NSNumber(value: $0) }
        let tokens = try MLMultiArray(shape: shape, dataType: .float32)
        let input = try MLDictionaryFeatureProvider(dictionary: ["tokens": MLFeatureValue(multiArray: tokens)])
        // Another tower is loaded for the first look and gone before the copy loads, as another
        // suite's is now and then: the copy's program then maps at the address that one left.
        var earlier: MLModel? = try MLModel(contentsOf: earlierCopy, configuration: configuration)
        _ = try earlier?.prediction(from: input)
        let before = Self.mappedPrograms()
        earlier = nil
        var model: MLModel? = try MLModel(contentsOf: copy, configuration: configuration)
        _ = try model?.prediction(from: input)
        let loaded = Self.mappedPrograms()
        model = nil
        let released = Self.mappedPrograms()
        // The programs mapped by the load and gone with the release, by file. Other suites run
        // in this process at the same time, and a model one of them loads and releases in this
        // window is a file of its own; the copy's program is the largest, one file per model.
        // Compared by file, never by address: a freed program's address goes to the next one.
        let programs = loaded.filter { before[$0.key] == nil && released[$0.key] == nil }
        let bytes = try #require(programs.values.max(), "no compiled program was mapped for the text tower")
        let mapped = programs.map { "\($0.value) B \($0.key)" }.sorted()
        #expect(bytes < Self.textTowerProgramBoundBytes, "the text tower maps \(bytes) B; mapped by the load: \(mapped)")
    }

    /// The bundled text tower, copied to a test directory.
    private static func copyOfTheTextTower() throws -> URL {
        let source = try #require(BundledModel.url(named: "SigLIP2Text", in: bundle))
        let copy = try makeTestDirectory().appending(path: "SigLIP2Text.mlmodelc", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: source, to: copy)
        // The bundle's files are read-only; the copy is made writable so the test directory can
        // be removed.
        for item in try FileManager.default.subpathsOfDirectory(atPath: copy.path) + [""] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.appending(path: item).path)
        }
        return copy
    }

    /// Between the program at 16 bits and the same program at 32 bits, which maps twice as much:
    /// measured on an M-series Mac, 171.5 MB and 342.9 MB; on CI's runner, 180.4 MB at 16 bits.
    static let textTowerProgramBoundBytes: UInt64 = 256_000_000

    /// The bytes this process has mapped from each compiled Core ML CPU program (`.bnnsir`),
    /// by file.
    static func mappedPrograms() -> [String: UInt64] {
        var programs: [String: UInt64] = [:]
        var address: mach_vm_address_t = 0
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        while true {
            var size: mach_vm_size_t = 0
            var info = vm_region_basic_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
            var object: mach_port_t = 0
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                    mach_vm_region(mach_task_self_, &address, &size, VM_REGION_BASIC_INFO_64, $0, &count, &object)
                }
            }
            guard result == KERN_SUCCESS else { return programs }
            if proc_regionfilename(getpid(), address, &path, UInt32(path.count)) > 0 {
                let file = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if file.hasSuffix(".bnnsir") {
                    programs[file, default: 0] += size
                }
            }
            address += size
        }
    }

    // Validates: ENR-027
    /// A red picture is nearer "red" than "blue", and a blue one the other way: the towers
    /// share one space. The same picture embeds the same twice, at unit length.
    @Test func theTowersAgreeAboutColour() throws {
        let tokenizer = try SearchTextTokenizer(bundle: Self.bundle)
        let text = try SearchTextModel(bundle: Self.bundle)
        let image = try SearchImageModel(bundle: Self.bundle)
        let red = try image.embedding(of: Self.solid(red: 1, green: 0, blue: 0))
        let blue = try image.embedding(of: Self.solid(red: 0, green: 0, blue: 1))
        let redText = try text.embedding(of: tokenizer.tokenIDs(for: "red"))
        let blueText = try text.embedding(of: tokenizer.tokenIDs(for: "blue"))

        #expect(Self.cosine(red, redText) > Self.cosine(red, blueText))
        #expect(Self.cosine(blue, blueText) > Self.cosine(blue, redText))
        #expect(try image.embedding(of: Self.solid(red: 1, green: 0, blue: 0)) == red)
        #expect(abs(Self.cosine(red, red) - 1) < 1e-3)
    }

    /// The resize reproduces PIL's bicubic, which the model was trained and measured with,
    /// when enlarging and when shrinking: every channel within 1 of PIL's.
    @Test(arguments: [
        ("resample-source.png", "resample-pil-256.png"),
        ("resample-source-large.png", "resample-pil-256-from-large.png"),
    ])
    func theResizeIsPILsBicubic(source: String, expected: String) throws {
        let image = try Self.decode(Self.fixtures.appending(path: source))
        let square = try #require(SearchImageResampler.square(image, side: 256))
        let reference = try Self.rgb(Self.decode(Self.fixtures.appending(path: expected)))
        let got = try Self.rgb(square)
        #expect(got.count == reference.count)
        let worst = zip(got, reference).map { abs(Int($0) - Int($1)) }.max() ?? 0
        #expect(worst <= 1)
    }

    static func decode(_ url: URL) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// The image's values as stored, 3 bytes a pixel.
    static func rgb(_ image: CGImage) throws -> [UInt8] {
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let space = try #require(image.colorSpace)
        rgba.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return rgba.enumerated().compactMap { $0.offset % 4 == 3 ? nil : $0.element }
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
            / ((a.reduce(0) { $0 + $1 * $1 }).squareRoot() * (b.reduce(0) { $0 + $1 * $1 }).squareRoot())
    }

    static func solid(red: CGFloat, green: CGFloat, blue: CGFloat, width: Int = 320, height: Int = 240) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}
