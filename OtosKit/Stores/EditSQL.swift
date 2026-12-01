/// Edit SQL guide (ADR 0036, ADR 0075)
///
/// What a row's edit columns say about the person's work. A recipe Auto wrote by default
/// (`default_auto_revision` names the revision it wrote) is Otos's default, not the person's
/// edit, until someone saves over it: it carries no edited mark, and Photo Info and Duplicates
/// count no edit for it. Any recipe saved since — a reverted photo's included — is the person's.
nonisolated enum EditSQL {
    /// Whether the row (`alias` with its dot, or empty) holds an edit the person made.
    static func isAuthored(_ alias: String = "") -> String {
        "(\(alias)edit_recipe_json IS NOT NULL AND \(alias)default_auto_revision IS NOT \(alias)edit_revision)"
    }

    /// Whether the row's recipe is the one Auto wrote by default, unchanged since.
    static func isDefaultAuto(_ alias: String = "") -> String {
        "(\(alias)default_auto_revision IS NOT NULL AND \(alias)default_auto_revision = \(alias)edit_revision)"
    }
}
