@testable import OtosKit
import Testing

struct CatalogQueryModelsTests {
    /// A known type's extension takes Apple's preferred spelling whatever its alias; an
    /// unknown type keeps the source's own spelling.
    @Test func canonicalExtensionUsesApplePreferenceForKnownTypesAndKeepsUnknownSpelling() {
        #expect(CanonicalMediaExtension.forDateTimeName(
            contentTypeIdentifier: "public.heif",
            sourceExtension: "HIF"
        ) == "heif")
        #expect(CanonicalMediaExtension.forDateTimeName(
            contentTypeIdentifier: "public.heic",
            sourceExtension: "HEIC"
        ) == "heic")
        #expect(CanonicalMediaExtension.forDateTimeName(
            contentTypeIdentifier: "public.jpeg",
            sourceExtension: "JPG"
        ) == "jpeg")
        #expect(CanonicalMediaExtension.forDateTimeName(
            contentTypeIdentifier: "public.tiff",
            sourceExtension: "TIF"
        ) == "tiff")
        #expect(CanonicalMediaExtension.forDateTimeName(
            contentTypeIdentifier: nil,
            sourceExtension: "Odd"
        ) == "Odd")
        #expect(CanonicalMediaExtension.forDateTimeName(
            contentTypeIdentifier: "dyn.unknown",
            sourceExtension: "Odd"
        ) == "Odd")
    }
}
