import Foundation
@testable import OtosKit
import Testing
import UniformTypeIdentifiers

struct MediaEligibilityTests {
    // Validates: ARC-035
    /// Image and movie types are catalog media; no type, plain text, audio, documents and
    /// source code are not.
    @Test func catalogMediaIsImagesAndMoviesOnly() {
        #expect(MediaEligibility.isCatalogMedia(contentType: .jpeg))
        #expect(MediaEligibility.isCatalogMedia(contentType: .heic))
        #expect(MediaEligibility.isCatalogMedia(contentType: .png))
        #expect(MediaEligibility.isCatalogMedia(contentType: .mpeg4Movie))
        #expect(MediaEligibility.isCatalogMedia(contentType: .quickTimeMovie))
        #expect(MediaEligibility.isCatalogMedia(contentTypeIdentifier: "public.jpeg"))
        #expect(MediaEligibility.isCatalogMedia(contentTypeIdentifier: "public.mpeg-4"))
        #expect(!MediaEligibility.isCatalogMedia(contentType: nil))
        #expect(!MediaEligibility.isCatalogMedia(contentTypeIdentifier: nil))
        #expect(!MediaEligibility.isCatalogMedia(contentType: .plainText))
        #expect(!MediaEligibility.isCatalogMedia(contentType: .mp3))
        #expect(!MediaEligibility.isCatalogMedia(contentType: .pdf))
        #expect(!MediaEligibility.isCatalogMedia(contentTypeIdentifier: "public.swift-source"))
    }

    // Validates: ARC-045
    @Test func skipsDeviceArtifactAndTrashPaths() {
        #expect(MediaEligibility.shouldSkipDirectory(name: ".Trash-1000"))
        #expect(MediaEligibility.shouldSkipDirectory(name: "$RECYCLE.BIN"))
        #expect(MediaEligibility.shouldSkipRelativePath(MediaRelativePath(rawValue: "M4ROOT/THMBNL/a.jpg")))
        #expect(MediaEligibility.shouldSkipRelativePath(MediaRelativePath(rawValue: "M4ROOT/CLIP/clip.xml")))
        #expect(MediaEligibility.shouldSkipRelativePath(MediaRelativePath(rawValue: "M4ROOT/SUB/a.jpg")))
        #expect(!MediaEligibility.shouldSkipRelativePath(MediaRelativePath(rawValue: "M4ROOT/CLIP/clip.mp4")))
        #expect(MediaEligibility.isRecognizedCompanion(relativePath: MediaRelativePath(rawValue: "a.xmp")))
        #expect(!MediaEligibility.isRecognizedCompanion(relativePath: MediaRelativePath(rawValue: "a.lrc")))
        #expect(MediaCompanionKind.recognize(fileExtension: "lrc") == nil)
        #expect(MediaCompanionKind.recognize(fileExtension: "XMP") == .xmp)
        #expect(MediaCompanionKind.recognize(fileExtension: "srt") == .srt)
    }

    // Validates: APP-032
    @Test func sourceEraseClassificationIsCaseInsensitiveAndLeavesUnknownUntouched() {
        #expect(SourceFileClass.classify(relativePath: MediaRelativePath(rawValue: "PRIVATE/M4ROOT/THMBNL/a.jpg"))
            == .sourceArtifact("sonyThumbnailDirectory"))
        #expect(SourceFileClass.classify(relativePath: MediaRelativePath(rawValue: "private/m4root/clip/C1.XML"))
            == .sourceArtifact("sonyClipXML"))
        #expect(SourceFileClass.classify(relativePath: MediaRelativePath(rawValue: "A.XMP")) == .usefulSidecar)
        #expect(SourceFileClass.classify(relativePath: MediaRelativePath(rawValue: "DCIM/A.AAE")) == .cruftSidecar)
        #expect(SourceFileClass.classify(relativePath: MediaRelativePath(rawValue: "notes.txt")) == .unknown)
    }
}
