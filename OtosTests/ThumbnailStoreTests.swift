import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
@testable import OtosKit
import Testing
import UniformTypeIdentifiers

@Suite(.testScope)
struct ThumbnailStoreTests {
    // Validates: ENR-016
    /// An encode that runs on the cooperative pool anyway — a caller that skipped
    /// `offThePool` — is reported where it happens (`op=thumbnail.stage phase=onCooperativePool`),
    /// so the next hang report names it. Tests' own encodes on the pool held a 3-core runner's
    /// threads beside a video encode (PR 60's CI).
    @Test func anEncodeOnThePoolIsReported() throws {
        let directory = try makeTestDirectory()
        let started = Date()
        let name = "\(UUID().uuidString).jpg"
        let image = try #require(gradientImage(width: 8, height: 8))
        _ = try ThumbnailStore.stage(image, finalRelativeName: name, in: directory)
        let line = try #require(try LoggedLines.read(
            .thumbnails, since: started, prefix: "op=thumbnail.stage phase=onCooperativePool", naming: name
        ).first, "an encode on the pool was not reported")
        #expect(LoggedLines.fields(of: line)["queue"]?.hasSuffix(".cooperative") == true, "\(line)")
    }

    // Validates: ENR-016
    /// An encode blocks its thread until VideoToolbox's work for it comes back, so a caller on
    /// the cooperative pool encodes on a queue of its own: a source's products, a video's face
    /// frames and an edited video's poster. On the pool, such encodes held every thread of a
    /// 3-core runner while the encoder's work waited for one (PR 60).
    @Test func encodesFromThePoolRunOnTheirOwnQueue() async throws {
        let directory = try makeTestDirectory()
        let thumbnails = directory.appending(path: "Thumbnails", directoryHint: .isDirectory)
        let started = Date()
        let id = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: directory.path(percentEncoded: false)),
            relativePath: MediaRelativePath(rawValue: "source.jpg")
        )
        let image = try #require(gradientImage(width: 64, height: 48))
        _ = try await SourceProducts.stage(image, for: id, kind: .image, byteSize: 1, contentModifiedAtSeconds: 1, in: thumbnails)

        let frames = "\(UUID().uuidString).faces.heic"
        _ = try await VideoFaceReader.read(
            AVURLAsset(url: VideoFaceTests.fixture),
            analyzeFaces: { _ in VideoFaceTests.analysis([VideoFaceTests.face(person: 1, quality: 0.5)]) },
            framesRelativeName: frames,
            in: thumbnails
        )

        let video = directory.appending(path: "clip.mov")
        try FileManager.default.copyItem(at: VideoFaceTests.fixture, to: video)
        let videoID = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: directory.path(percentEncoded: false)),
            relativePath: MediaRelativePath(rawValue: "clip.mov")
        )
        let size = try #require(try FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int64)
        let edited = RenderingEdit(stored: StoredEditRecipe(recipe: EditRecipe(exposure: 0.5), revision: 1), defaultLook: false)
        let enricher = MediaEnricher.live(
            thumbnailDirectory: thumbnails, readinessChecker: TestEnrichmentReadinessChecker(result: .materialized)
        )
        let outcome = await enricher.enrich(
            videoID, .localFile(video), size, 1, [.rendering], edited
        )
        guard case .complete = outcome else {
            Issue.record("expected .complete, got \(outcome)")
            return
        }

        for name in [
            ThumbnailStore.previewRelativeName(for: id), ThumbnailStore.relativeName(for: id), frames,
            ThumbnailStore.previewRelativeName(for: videoID),
        ] {
            let line = try #require(try LoggedLines.read(
                .thumbnails, since: started, prefix: "op=thumbnail.stage phase=finished", naming: name
            ).last, "\(name) was not staged")
            #expect(LoggedLines.fields(of: line)["queue"] == ThumbnailStore.encodeQueueLabel, "\(line)")
        }
    }

    // Validates: ENR-016
    /// ADR 0035: the preview is an 8-bit Display P3 HEIC under the asset's `.heic` name, and
    /// `scaled` never enlarges.
    @Test func previewStagesAsDisplayP3HEICAndScalingNeverEnlarges() async throws {
        let temp = try makeTestDirectory()
        let directory = temp.appending(path: "Thumbnails", directoryHint: .isDirectory)
        let id = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/Lib"),
            relativePath: MediaRelativePath(rawValue: "a.jpg")
        )
        #expect(ThumbnailStore.previewRelativeName(for: id).hasSuffix(".heic"))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let image = try #require(context.makeImage())

        let staged = try await ThumbnailStore.offThePool { try ThumbnailStore.stagePreview(
            image, finalRelativeName: ThumbnailStore.previewRelativeName(for: id), in: directory
        ) }
        let name = try ThumbnailStore.promote(staged, in: directory)
        let source = try #require(CGImageSourceCreateWithURL(ThumbnailStore.url(for: name, in: directory) as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.heic.identifier)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyDepth] as? Int == 8)
        #expect((properties[kCGImagePropertyProfileName] as? String)?.contains("P3") == true)

        #expect(try ThumbnailStore.scaled(image, toLongEdge: 100).width == 100)
        #expect(try ThumbnailStore.scaled(image, toLongEdge: 1000).width == 400)
    }

    @Test func stageAndPromoteNormalizeToLoadableJPEG() async throws {
        let temp = try makeTestDirectory()
        let directory = temp.appending(path: "Thumbnails", directoryHint: .isDirectory)
        let image = try makeThumbnailTestImage()

        let generated = try await ThumbnailStore.offThePool { try ThumbnailStore.stage(image, finalRelativeName: "thumb.jpg", in: directory) }
        let relativeName = try ThumbnailStore.promote(generated, in: directory)
        let thumbnailURL = ThumbnailStore.url(for: relativeName, in: directory)
        let data = try Data(contentsOf: thumbnailURL)
        #expect(Array(data.prefix(2)) == [0xFF, 0xD8])

        let source = try #require(CGImageSourceCreateWithURL(thumbnailURL as CFURL, nil))
        let typeIdentifier = try #require(CGImageSourceGetType(source))
        #expect(typeIdentifier as String == UTType.jpeg.identifier)

        let loaded = try #require(ThumbnailStore.load(relativeName, in: directory))
        #expect(loaded.width == image.width)
        #expect(loaded.height == image.height)
    }

    @Test func stageDoesNotPublishUntilPromoted() async throws {
        let temp = try makeTestDirectory()
        let directory = temp.appending(path: "Thumbnails", directoryHint: .isDirectory)
        let image = try makeThumbnailTestImage()

        let generated = try await ThumbnailStore.offThePool { try ThumbnailStore.stage(image, finalRelativeName: "thumb.jpg", in: directory) }
        let finalURL = ThumbnailStore.url(for: generated.finalRelativePath, in: directory)
        let stagedURL = ThumbnailStore.url(for: generated.stagedRelativePath, in: directory)
        #expect(!FileManager.default.fileExists(atPath: finalURL.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: stagedURL.path(percentEncoded: false)))

        let promotedName = try ThumbnailStore.promote(generated, in: directory)
        #expect(promotedName == "thumb.jpg")
        #expect(FileManager.default.fileExists(atPath: finalURL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path(percentEncoded: false)))
    }

    @Test func stageCopyUsesIndependentDestinationIdentity() async throws {
        let temp = try makeTestDirectory()
        let directory = temp.appending(path: "Thumbnails", directoryHint: .isDirectory)
        let image = try makeThumbnailTestImage()
        let sourceID = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/Card"),
            relativePath: MediaRelativePath(rawValue: "source.jpg")
        )
        let destinationID = MediaAssetID(
            libraryRootPath: LibraryRootPath(rawValue: "/Pictures"),
            relativePath: MediaRelativePath(rawValue: "2026/destination.jpg")
        )

        let source = try await ThumbnailStore.offThePool { try ThumbnailStore.stage(
            image,
            finalRelativeName: ThumbnailStore.relativeName(for: sourceID),
            in: directory
        ) }
        let sourceName = try ThumbnailStore.promote(source, in: directory)
        let copied = try ThumbnailStore.stageCopy(
            sourceRelativeName: sourceName,
            destinationRelativeName: ThumbnailStore.relativeName(for: destinationID),
            in: directory
        )
        let destinationName = try ThumbnailStore.promote(copied, in: directory)

        #expect(destinationName != sourceName)
        #expect(try Data(contentsOf: ThumbnailStore.url(for: sourceName, in: directory))
            == Data(contentsOf: ThumbnailStore.url(for: destinationName, in: directory)))
    }

    @Test func deleteAllPurgesOnlyThumbnailDirectoryContents() throws {
        let temp = try makeTestDirectory()
        let directory = temp.appending(path: "Thumbnails", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let nested = directory.appending(path: "thumb.jpg", directoryHint: .notDirectory)
        let outside = temp.appending(path: "original.jpg", directoryHint: .notDirectory)
        try Data("thumb".utf8).write(to: nested)
        try Data("original".utf8).write(to: outside)

        ThumbnailStore.deleteAll(in: directory)

        #expect(!FileManager.default.fileExists(atPath: nested.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: outside.path(percentEncoded: false)))
    }

    // Validates: ENR-004
    /// Staging has its own subdirectory, so the startup sweep lists only what was staged —
    /// never the finished images beside it, which number in the tens of thousands.
    @Test func startupClearsOnlyTheStagingSubdirectory() async throws {
        let temp = try makeTestDirectory()
        let directory = temp.appending(path: "Thumbnails", directoryHint: .isDirectory)
        let image = try makeThumbnailTestImage()
        let promoted = try await ThumbnailStore.offThePool { try ThumbnailStore.stage(image, finalRelativeName: "kept.jpg", in: directory) }
        try ThumbnailStore.promote(promoted, in: directory)
        let abandoned = try await ThumbnailStore.offThePool { try ThumbnailStore.stage(image, finalRelativeName: "abandoned.jpg", in: directory) }
        let hiddenBeside = directory.appending(path: ".beside.tmp", directoryHint: .notDirectory)
        try Data("not staged".utf8).write(to: hiddenBeside)

        #expect(abandoned.stagedRelativePath.hasPrefix(ThumbnailStore.stagingDirectoryName + "/"))
        #expect(ThumbnailStore.clearStaging(in: directory) == 1)

        let staged = ThumbnailStore.url(for: abandoned.stagedRelativePath, in: directory)
        #expect(!FileManager.default.fileExists(atPath: staged.path(percentEncoded: false)))
        #expect(ThumbnailStore.load("kept.jpg", in: directory) != nil)
        #expect(FileManager.default.fileExists(atPath: hiddenBeside.path(percentEncoded: false)))
        #expect(ThumbnailStore.clearStaging(in: temp.appending(path: "Missing", directoryHint: .isDirectory)) == 0)
    }

    /// A missing folder is a missing file whichever call finds it: a listing reports
    /// `NSFileReadNoSuchFileError`, a removal `NSFileNoSuchFileError`.
    @Test func aMissingFileIsRecognizedFromAReadAndARemoval() throws {
        let missing = try makeTestDirectory().appending(path: "Missing", directoryHint: .isDirectory)
        #expect(throws: (any Error).self) {
            do {
                _ = try FileManager.default.contentsOfDirectory(at: missing, includingPropertiesForKeys: nil)
            } catch {
                #expect(ErrorDiagnostics.isMissingFile(error))
                throw error
            }
        }
        #expect(throws: (any Error).self) {
            do {
                try FileManager.default.removeItem(at: missing)
            } catch {
                #expect(ErrorDiagnostics.isMissingFile(error))
                throw error
            }
        }
    }
}

private func makeThumbnailTestImage() throws -> CGImage {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue
        | CGImageAlphaInfo.premultipliedLast.rawValue
    let context = try #require(CGContext(
        data: nil,
        width: 4,
        height: 3,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ))

    context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 0.7))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
    return try #require(context.makeImage())
}
