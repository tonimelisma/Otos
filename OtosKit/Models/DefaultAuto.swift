import Foundation
import UniformTypeIdentifiers

/// Default Auto guide (ADR 0075, ADR 0076)
///
/// Otos has one Auto, Lightroom's kind: it sets the visible sliders (ADR 0068), which the person
/// sees and moves. While Settings ▸ General's `Apply Auto to unedited RAW photos and camera
/// videos` is on — Lightroom Classic's Raw Defaults with Auto Settings — Otos applies that same
/// Auto to every RAW and every camera HDR or log video nobody has edited: enrichment reads it with
/// the Edit pane's own reading (`LiveEditRenderer.autoAdjustment` for a RAW, `CameraAuto` through
/// `VideoAutoAdjustment` for a video), writes its values into the item's recipe and draws the
/// item with them, so the grid, the loupe, the edit pane and an export show them like any edit.
/// Nothing is drawn under the sliders.
///
/// The catalog holds the setting (`CatalogStore.setDefaultAuto`) and which recipes Auto wrote by
/// default (`media_asset.default_auto_revision`, the edit revision it wrote; a recipe stays Auto's
/// while nobody has saved over it). A per-photo off is Revert to Original: the sliders go back to
/// zero and the photo is then edited, so Auto is never applied to it again. Turning the setting
/// off takes Auto back from every photo it applied to that nobody has changed since; turning it on
/// applies it to every unedited RAW. A recipe Auto wrote by default is not the person's work: it
/// carries no edited mark and counts as no edit for Photo Info and Duplicates (`EditSQL`).
///
/// A RAW has two Autos, Normal and Vivid (`AutoKind`, ADR 0088), and the setting names the one it
/// gets. Choosing the other takes Auto back from the RAWs it applied to that nobody has changed,
/// and enrichment applies the new one.
nonisolated enum DefaultAuto {
    /// Whether Auto may be applied by default to the item at `url`: a RAW photo, or a video. Which
    /// videos it is applied to only their track says — a camera's neutral HDR or log
    /// (`VideoAutoAdjustment.defaultAutoReading`, ADR 0076) — so the reading decides for each, and
    /// a phone's HDR or an SDR clip keeps no recipe.
    static func covers(_ url: URL) -> Bool {
        ImageRenderer.isRAW(url) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
    }

    /// Whether the item the Edit pane shows, with `facts`, is one Auto may be applied to by default.
    static func covers(_ facts: EditPhotoFacts) -> Bool {
        facts.isRAW || facts.isVideo
    }

    /// The rows Auto may apply to, as SQL over `media_asset` (`alias` with its dot, or empty): RAWs,
    /// and videos no phone maker recorded (`VideoSource.phoneMakers`, whose HDR is finished, ADR
    /// 0071). The catalog does not hold a video's transfer function, so an SDR camera video is
    /// among them: its reading applies nothing.
    static func coveredSQL(_ alias: String = "") -> String {
        let phoneMakers = VideoSource.phoneMakers.sorted().map { "'\($0)'" }.joined(separator: ", ")
        return """
        (\(alias)best_kind = 'raw' OR (\(alias)best_kind = 'video' AND NOT EXISTS (
            SELECT 1 FROM asset_metadata AS dam
            WHERE dam.library_root_id = \(alias.isEmpty ? "media_asset." : alias)library_root_id
              AND dam.relative_path = \(alias.isEmpty ? "media_asset." : alias)relative_path
              AND lower(trim(dam.camera_make)) IN (\(phoneMakers)))))
        """
    }
}

/// Settings' Apply Auto as the catalog holds it: whether Auto is applied to items nobody has
/// edited, and which of its two kinds a RAW gets, then and from the Auto button.
nonisolated struct DefaultAutoSetting: Equatable, Sendable {
    var applies = true
    var raw = AutoKind.normal
}

/// Reads Auto for the item at a URL as Apply Auto applies it: a RAW's
/// (`LiveEditRenderer.defaultAutoReading`), or a video's (`VideoAutoAdjustment.defaultAutoReading`),
/// nil for a video Auto is not applied to by default.
typealias DefaultAutoReader = @Sendable (URL) async throws -> AutoAdjustmentReading?

/// An item's saved edit as enrichment draws it: the recipe, nil when it has none (never edited,
/// or Auto taken back by Settings), the row's edit revision, which a rendering names (ADR 0036)
/// whether or not a recipe is saved, and Settings' Apply Auto as the catalog held it when the
/// edit was read. A rendering of an unedited item Auto covers names the setting, so the catalog
/// refuses one decided under a setting that has since changed (`CatalogStore.EnrichmentResultEdit`).
nonisolated struct RenderingEdit: Equatable, Sendable {
    let saved: EditRecipe?
    let revision: Int64
    let defaultAuto: DefaultAutoSetting

    /// The recipe a rendering draws; neutral when none is saved.
    var recipe: EditRecipe {
        saved ?? .neutral
    }

    /// Whether a rendering of the item at `url` applies Auto first: an item Auto covers with no
    /// recipe saved, while Settings says so.
    func appliesAuto(to url: URL) -> Bool {
        decidingSetting(for: url)?.applies == true
    }

    /// The setting a rendering of the item at `url` is decided under: Settings' value for an
    /// item Auto covers with no recipe saved, nil for any other, whose rendering no setting
    /// changes.
    func decidingSetting(for url: URL) -> DefaultAutoSetting? {
        saved == nil && DefaultAuto.covers(url) ? defaultAuto : nil
    }
}
