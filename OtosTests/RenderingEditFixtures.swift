@testable import OtosKit

extension RenderingEdit {
    /// An item never edited, drawn with no default look: what a test that is not about the look
    /// hands the enricher.
    static let noEdit = RenderingEdit(stored: nil, defaultLook: false)
}
