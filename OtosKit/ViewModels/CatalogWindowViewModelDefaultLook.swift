import Foundation

/// Settings ▸ General's default look (ADR 0073). The catalog holds the choice, because every
/// stored rendering is drawn under it; the window shows it and is its one editor.
extension CatalogWindowViewModel {
    /// Reads the catalog's choice once the catalog is open. A read that fails leaves the toggle
    /// as it was and is logged; a choice the person made meanwhile wins.
    func readDefaultLook(store: CatalogStore) {
        defaultLookReadTask = Task { [weak self, store] in
            do {
                let applies = try await store.windowReads.defaultLook()
                self?.applyReadDefaultLook(applies)
            } catch {
                OtosLog.catalog.errorOperation("catalog.defaultLook", phase: "readFailed", fields: [
                    "error": String(describing: error),
                ])
            }
        }
    }

    private func applyReadDefaultLook(_ applies: Bool) {
        guard defaultLookChoices == 0 else { return }
        defaultLook = applies
    }

    /// The one writer of the choice. The catalog releases every rendering drawn under it, and
    /// enrichment draws each RAW again; the window draws with the new choice at once.
    func setDefaultLook(_ applies: Bool) {
        defaultLookChoices += 1
        guard defaultLook != applies else { return }
        defaultLook = applies
        OtosLog.ui.noticeOperation("defaultLook", phase: "chosen", fields: ["applies": "\(applies)"])
        submitCatalogMutation(.setDefaultLook(applies))
        editSession.requestLiveEditRender()
        // A video's player was made under the old choice (ADR 0074): made again under the new.
        if let video = loupeVideo {
            clearLoupeVideo()
            prepareLoupeVideo(id: video.id)
        }
    }
}
