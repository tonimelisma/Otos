import Foundation
@testable import OtosKit
import Testing

struct CameraFileDateTests {
    private static let creation = Date(timeIntervalSince1970: 1000)
    private static let modification = Date(timeIntervalSince1970: 2000)
    private static let epochZero = Date(timeIntervalSince1970: 0)

    struct Case: Sendable, CustomTestStringConvertible {
        enum Read: Sendable { case capture, modification }
        let name: String
        let read: Read
        var creationDate: Date?
        var exifCreationDate: Date?
        var fileCreationDate: Date?
        var modificationDate: Date?
        var fileModificationDate: Date?
        var exifModificationDate: Date?
        let expected: Date
        var testDescription: String {
            name
        }
    }

    private static let cases: [Case] = [
        Case(
            name: "capture date is creation first", read: .capture,
            creationDate: creation, modificationDate: modification, expected: creation
        ),
        Case(
            name: "modification date is modification first", read: .modification,
            creationDate: creation, modificationDate: modification, expected: modification
        ),
        Case(
            name: "capture date falls back through precedence", read: .capture,
            exifModificationDate: modification, expected: modification
        ),
        Case(
            name: "modification date falls back through precedence", read: .modification,
            fileCreationDate: creation, expected: creation
        ),
        Case(
            name: "epoch zero is invalid and skipped", read: .capture,
            creationDate: epochZero, exifCreationDate: epochZero, fileCreationDate: epochZero,
            modificationDate: modification, expected: modification
        ),
    ]

    /// Each date reads its fields in precedence order: the capture date creation first, the
    /// modification date modification first, each falling back past nil fields to the last,
    /// and an epoch-zero date is invalid and skipped.
    @Test(arguments: cases)
    func aDateReadsItsFieldsInPrecedenceOrder(_ dates: Case) {
        let result = switch dates.read {
        case .capture:
            CameraFileDate.captureDate(
                creationDate: dates.creationDate,
                exifCreationDate: dates.exifCreationDate,
                fileCreationDate: dates.fileCreationDate,
                modificationDate: dates.modificationDate,
                fileModificationDate: dates.fileModificationDate,
                exifModificationDate: dates.exifModificationDate
            )
        case .modification:
            CameraFileDate.modificationDate(
                creationDate: dates.creationDate,
                exifCreationDate: dates.exifCreationDate,
                fileCreationDate: dates.fileCreationDate,
                modificationDate: dates.modificationDate,
                fileModificationDate: dates.fileModificationDate,
                exifModificationDate: dates.exifModificationDate
            )
        }
        #expect(result == dates.expected)
    }
}
