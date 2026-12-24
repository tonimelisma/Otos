/// Edit SQL guide (ADR 0036, ADR 0075)
///
/// What a row's edit columns say about the person's work. A recipe Auto wrote by default
/// (`default_auto_revision` names the revision it wrote) is Otos's default, not the person's
/// edit, until someone saves over it: it carries no edited mark, and Photo Info and Duplicates
/// count no edit for it. Any recipe saved since — a reverted photo's included — is the person's.
nonisolated enum EditSQL {
    /// The columns a row's recipe is read from (`CatalogStore.editRecipe(_:)`): the file's own
    /// edit, and the framing it shares with its photo (ADR 0095).
    static func recipeColumns(_ alias: String = "") -> String {
        "\(alias)edit_recipe_json, \(alias)framing_json"
    }

    /// Whether the row (`alias` with its dot, or empty) holds an edit the person made, its
    /// photo's framing included.
    static func isAuthored(_ alias: String = "") -> String {
        "(\(isOwnAuthored(alias)) OR \(alias)framing_json IS NOT NULL)"
    }

    /// Whether the person edited the file itself: anything but the framing its photo shares.
    static func isOwnAuthored(_ alias: String = "") -> String {
        "(\(alias)edit_recipe_json IS NOT NULL AND \(alias)default_auto_revision IS NOT \(alias)edit_revision)"
    }

    /// Whether the file's own edit is Otos's default on a row that holds a recipe: the one Auto
    /// wrote, unchanged since, or none under a framing.
    static func isDefaultAuto(_ alias: String = "") -> String {
        """
        ((\(alias)default_auto_revision IS NOT NULL AND \(alias)default_auto_revision = \(alias)edit_revision)
            OR (\(alias)edit_recipe_json IS NULL AND \(alias)framing_json IS NOT NULL))
        """
    }
}
