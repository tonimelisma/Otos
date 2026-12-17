import Foundation

/// Settings ▸ General's Apply Auto (ADR 0075). The catalog holds the choice, because enrichment
/// applies Auto under it and turning it off takes back what it applied; the window shows it and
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

    /// The one writer of the choice. On, enrichment applies Auto to every unedited RAW and draws
    /// it again; off, the catalog takes Auto back from every photo it applied to that nobody has
    /// changed since; with the other Auto for RAWs, it does both for RAWs. Photos anyone edited
    /// keep their edit either way.
    func setDefaultAuto(_ setting: DefaultAutoSetting) {
        defaultAutoChoices += 1
        guard defaultAuto != setting else { return }
        defaultAuto = setting
        OtosLog.ui.noticeOperation("defaultAuto", phase: "chosen", fields: [
            "applies": "\(setting.applies)", "raw": setting.raw.rawValue,
        ])
        submitCatalogMutation(.setDefaultAuto(setting))
    }
}
