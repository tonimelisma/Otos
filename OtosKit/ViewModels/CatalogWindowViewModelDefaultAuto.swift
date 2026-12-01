import Foundation

/// Settings ▸ General's Apply Auto (ADR 0075). The catalog holds the choice, because enrichment
/// applies Auto under it and turning it off takes back what it applied; the window shows it and
/// is its one editor.
extension CatalogWindowViewModel {
    /// Reads the catalog's choice once the catalog is open. A read that fails leaves the toggle
    /// as it was and is logged; a choice the person made meanwhile wins.
    func readDefaultAuto(store: CatalogStore) {
        defaultAutoReadTask = Task { [weak self, store] in
            do {
                let applies = try await store.windowReads.defaultAuto()
                self?.applyReadDefaultAuto(applies)
            } catch {
                OtosLog.catalog.errorOperation("catalog.defaultAuto", phase: "readFailed", fields: [
                    "error": String(describing: error),
                ])
            }
        }
    }

    private func applyReadDefaultAuto(_ applies: Bool) {
        guard defaultAutoChoices == 0 else { return }
        appliesDefaultAuto = applies
    }

    /// The one writer of the choice. On, enrichment applies Auto to every unedited RAW and draws
    /// it again; off, the catalog takes Auto back from every photo it applied to that nobody has
    /// changed since. Photos anyone edited keep their edit either way.
    func setAppliesDefaultAuto(_ applies: Bool) {
        defaultAutoChoices += 1
        guard appliesDefaultAuto != applies else { return }
        appliesDefaultAuto = applies
        OtosLog.ui.noticeOperation("defaultAuto", phase: "chosen", fields: ["applies": "\(applies)"])
        submitCatalogMutation(.setDefaultAuto(applies))
    }
}
