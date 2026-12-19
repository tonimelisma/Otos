import Foundation

/// What Settings applies Auto to by default (ADR 0075, ADR 0090): unedited RAWs, in Settings ▸
/// RAW Photos, and camera videos, in Settings ▸ General. The catalog holds the choice, because
/// enrichment applies Auto under it and turning it off takes back what it applied; the window shows it and
/// is its one editor.
extension CatalogWindowViewModel {
    /// Reads the catalog's choice once the catalog is open. A read that fails leaves the
    /// controls as they were and is logged; a choice the person made meanwhile wins.
    func readDefaultAuto(store: CatalogStore) {
        defaultAutoReadTask = Task { [weak self, store] in
            do {
                let setting = try await store.windowReads.defaultAuto()
                self?.applyReadDefaultAuto(setting)
            } catch {
                OtosLog.catalog.errorOperation("catalog.defaultAuto", phase: "readFailed", fields: [
                    "error": String(describing: error),
                ])
            }
        }
    }

    private func applyReadDefaultAuto(_ setting: DefaultAutoSetting) {
        guard defaultAutoChoices == 0 else { return }
        defaultAuto = setting
    }

    /// The one writer of the two choices. An Auto chosen for a kind is applied by enrichment to
    /// every unedited item of it, which is drawn again; one given up is taken back from every item
    /// it applied to that nobody has changed since. Items anyone edited keep their edit.
    func setDefaultAuto(_ setting: DefaultAutoSetting) {
        defaultAutoChoices += 1
        guard defaultAuto != setting else { return }
        defaultAuto = setting
        OtosLog.ui.noticeOperation("defaultAuto", phase: "chosen", fields: setting.logFields)
        submitCatalogMutation(.setDefaultAuto(setting))
    }
}
