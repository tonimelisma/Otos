import Foundation

/// Default look guide (ADR 0073)
///
/// A RAW photo is shown with a look under its sliders, as Lightroom shows a profile: the
/// grid, the loupe and an export all draw it, before anyone presses Auto, and every slider
/// sits at zero on top of it. A RAW's look is Apple's Auto (`AppleAuto`), read once from the
/// photo as shot (`ImageRenderer.defaultLookReading`) and applied right after development.
/// A camera's neutral HLG and log video take the camera rendering instead (ADR 0074,
/// `CameraRendering`), once its exposure rule is chosen; a photo that is not a RAW, finished HDR
/// and SDR video have none.
///
/// Whether an item draws it is two choices: Settings ▸ General's, which the catalog holds
/// (`CatalogStore.setDefaultLook`), and the item's own in the Edit pane
/// (`EditRecipe.defaultLook`), which overrides it. A renderer is handed the Settings value
/// with the recipe and resolves the two here, so the grid, the loupe, the edit pane and an
/// export decide it the same way.
nonisolated enum DefaultLook {
    /// Whether `recipe` is drawn with the default look while Settings says `setting`.
    static func isOn(_ recipe: EditRecipe, setting: Bool) -> Bool {
        recipe.defaultLook ?? setting
    }

    /// Whether a video read as `source` takes the camera rendering as its default look
    /// (ADR 0074): a camera's neutral HLG, and log footage converted to HLG. Finished HDR and SDR
    /// have no default look.
    static func rendersCamera(_ source: VideoSource) -> Bool {
        switch source {
        case .neutral, .log: true
        case .finished, .sdr: false
        }
    }

    /// Whether the item the Edit pane edits, with `facts` and drawn with `recipe`, has a default
    /// look to turn on or off: a RAW, or a video whose source takes the camera rendering while
    /// the look covers video.
    static func applies(facts: EditPhotoFacts, recipe: EditRecipe) -> Bool {
        if facts.isRAW {
            return true
        }
        guard facts.isVideo, coversVideo, let detected = facts.videoSource else {
            return false
        }
        return rendersCamera(detected.overridden(by: recipe.source))
    }

    /// Whether the default look covers camera video yet: only once the owner chose the exposure
    /// rule (`CameraExposure.chosenRule`).
    static var coversVideo: Bool {
        CameraExposure.chosenRule != nil
    }

    /// `recipe` with its look decided, as a renderer draws it: true or false for an item that
    /// has a default look (`hasLook`), nil for one that has none, so such an item's recipe —
    /// and the render it keys — is exactly what it was without a look.
    static func resolved(_ recipe: EditRecipe, setting: Bool, hasLook: Bool) -> EditRecipe {
        var resolved = recipe
        resolved.defaultLook = hasLook ? isOn(recipe, setting: setting) : nil
        return resolved
    }
}

/// An item's saved edit as a renderer draws it: the recipe and the revision it was saved as,
/// nil when it was never edited, and Settings' default look as the catalog held it when the
/// edit was read. A rendering names both, so the catalog refuses one drawn under a setting
/// that has since changed (`CatalogStore.EnrichmentResultEdit.rendering`).
nonisolated struct RenderingEdit: Equatable, Sendable {
    let stored: StoredEditRecipe?
    let defaultLook: Bool

    /// The saved recipe; neutral when it was never edited.
    var recipe: EditRecipe {
        stored?.recipe ?? .neutral
    }

    /// The revision the recipe was saved as; 0 when it was never edited.
    var revision: Int64 {
        stored?.revision ?? 0
    }
}
