@testable import OtosKit

extension RenderingEdit {
    /// An item never edited, with Apply Auto off: what a test that is not about Auto hands the
    /// enricher.
    static let noEdit = RenderingEdit(saved: nil, revision: 0, defaultAuto: DefaultAutoSetting(applies: false))
}
