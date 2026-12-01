import Foundation

/// Default Auto guide (ADR 0075)
///
/// Otos has one Auto, Lightroom's kind: it sets the visible sliders (ADR 0068), which the person
/// sees and moves. While Settings ▸ General's `Apply Auto to unedited RAW photos` is on — Lightroom
/// Classic's Raw Defaults with Auto Settings — Otos applies that same Auto to every RAW nobody has
/// edited: enrichment reads it with the Edit pane's own reading (`LiveEditRenderer.autoAdjustment`),
/// writes its values into the photo's recipe and draws the photo with them, so the grid, the
/// loupe, the edit pane and an export show them like any edit. Nothing is drawn under the sliders.
///
/// The catalog holds the setting (`CatalogStore.setDefaultAuto`) and which recipes Auto wrote by
/// default (`media_asset.default_auto_revision`, the edit revision it wrote; a recipe stays Auto's
/// while nobody has saved over it). A per-photo off is Revert to Original: the sliders go back to
/// zero and the photo is then edited, so Auto is never applied to it again. Turning the setting
/// off takes Auto back from every photo it applied to that nobody has changed since; turning it on
/// applies it to every unedited RAW. A recipe Auto wrote by default is not the person's work: it
/// carries no edited mark and counts as no edit for Photo Info and Duplicates (`EditSQL`).
nonisolated enum DefaultAuto {
    /// Whether Auto is applied by default to the item at `url`: a RAW photo. Camera video joins
    /// it once Auto reads it (issue #37).
    static func covers(_ url: URL) -> Bool {
        ImageRenderer.isRAW(url)
    }

    /// The rows `covers` names, as SQL over `media_asset` (`alias` with its dot, or empty).
    static func coveredSQL(_ alias: String = "") -> String {
        "\(alias)best_kind = 'raw'"
    }
}

/// Reads Auto for the RAW at a URL as Apply Auto applies it (`LiveEditRenderer.defaultAutoReading`).
typealias DefaultAutoReader = @Sendable (URL) async throws -> AutoAdjustmentReading

/// An item's saved edit as enrichment draws it: the recipe, nil when it has none (never edited,
/// or Auto taken back by Settings), the row's edit revision, which a rendering names (ADR 0036)
/// whether or not a recipe is saved, and Settings' Apply Auto as the catalog held it when the
/// edit was read. A rendering of an unedited item Auto covers names the setting, so the catalog
/// refuses one decided under a setting that has since changed (`CatalogStore.EnrichmentResultEdit`).
nonisolated struct RenderingEdit: Equatable, Sendable {
    let saved: EditRecipe?
    let revision: Int64
    let defaultAuto: Bool

    /// The recipe a rendering draws; neutral when none is saved.
    var recipe: EditRecipe {
        saved ?? .neutral
    }

    /// Whether a rendering of the item at `url` applies Auto first: an item Auto covers with no
    /// recipe saved, while Settings says so.
    func appliesAuto(to url: URL) -> Bool {
        decidingSetting(for: url) == true
    }

    /// The setting a rendering of the item at `url` is decided under: Settings' value for an
    /// item Auto covers with no recipe saved, nil for any other, whose rendering no setting
    /// changes.
    func decidingSetting(for url: URL) -> Bool? {
        saved == nil && DefaultAuto.covers(url) ? defaultAuto : nil
    }
}
