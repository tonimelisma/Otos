import Foundation
@testable import OtosKit
import Testing

/// The precomputed sort key replaces localized collation per comparison. These
/// tests pin the order-preserving properties the cheap key must keep: numeric-aware
/// ordering, case insensitivity, and library-then-path grouping.
struct MediaSortKeyTests {
    private func key(_ string: String) -> String {
        MediaSortKey.naturalKey(string)
    }

    // Validates: ARC-037
    /// Digit runs order numerically, case is ignored, and an asset's key groups by library
    /// before its path.
    @Test func theKeyOrdersNumbersNumericallyCaselesslyAndByLibraryFirst() {
        // "2" sorts before "10" even though "10" is lexically smaller.
        #expect(key("img2.jpg") < key("img10.jpg"))
        #expect(key("img10.jpg") < key("img100.jpg"))

        #expect(key("Photo.JPG") == key("photo.jpg"))

        let inLibraryA = MediaAsset(
            libraryRootPath: LibraryRootPath(rawValue: "/A"),
            relativePath: MediaRelativePath(rawValue: "z.jpg"),
            name: nil,
            contentTypeIdentifier: nil,
            byteSize: nil,
            createdAt: nil,
            contentModifiedAt: nil
        )
        let inLibraryB = MediaAsset(
            libraryRootPath: LibraryRootPath(rawValue: "/B"),
            relativePath: MediaRelativePath(rawValue: "a.jpg"),
            name: nil,
            contentTypeIdentifier: nil,
            byteSize: nil,
            createdAt: nil,
            contentModifiedAt: nil
        )

        // Library /A precedes /B regardless of the within-library filename.
        #expect(inLibraryA.sortKey < inLibraryB.sortKey)
    }
}
