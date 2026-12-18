import Foundation
import UniformTypeIdentifiers

/// Recognized useful companion files that may travel with a primary during import
/// or reorganization. Otos never generates these; it only inventories and
/// optionally transfers user-owned companions.
nonisolated enum MediaCompanionKind: String, Equatable, Sendable {
    case xmp
    case srt

    static func recognize(fileExtension: String) -> MediaCompanionKind? {
        switch fileExtension.lowercased() {
        case "xmp":
            .xmp
        case "srt":
            .srt
        default:
            nil
        }
    }
}

/// One inventoried companion under a library root. Identity is
/// `(library_root_id, relative_path)`. `primaryRelativePath` is nil when unpaired.
nonisolated struct MediaCompanion: Equatable, Sendable {
    let relativePath: MediaRelativePath
    let primaryRelativePath: MediaRelativePath?
    let kind: MediaCompanionKind
    let byteSize: Int64?
    let contentModifiedAt: Date?
}

/// Filesystem facts for one companion observed during scan or targeted reconcile.
nonisolated struct ScannedCompanionFile: Equatable, Sendable {
    let relativePath: MediaRelativePath
    let kind: MediaCompanionKind
    let byteSize: Int64?
    let contentModifiedAt: Date?
}

/// Completed scan observation used for reconciliation. Media still stream through
/// the batch handler; companions are collected during enumeration and applied
/// once at scan completion so pairing sees the full primary set for the root.
nonisolated struct CatalogScanObservation: Equatable, Sendable {
    let mediaPaths: Set<MediaRelativePath>
    let companions: [ScannedCompanionFile]
    let skippedPackageCount: Int
    /// The directories the walk listed, its starting one included.
    let directoriesRead: Int
    /// The entries whose resource values the walk read.
    let itemsStatted: Int

    init(
        mediaPaths: Set<MediaRelativePath>,
        companions: [ScannedCompanionFile],
        skippedPackageCount: Int,
        directoriesRead: Int = 0,
        itemsStatted: Int = 0
    ) {
        self.mediaPaths = mediaPaths
        self.companions = companions
        self.skippedPackageCount = skippedPackageCount
        self.directoriesRead = directoriesRead
        self.itemsStatted = itemsStatted
    }

    var companionPaths: Set<MediaRelativePath> {
        Set(companions.map(\.relativePath))
    }

    static let empty = CatalogScanObservation(
        mediaPaths: [],
        companions: [],
        skippedPackageCount: 0
    )

    static func mediaOnly(_ paths: Set<MediaRelativePath>) -> CatalogScanObservation {
        CatalogScanObservation(mediaPaths: paths, companions: [], skippedPackageCount: 0)
    }
}

/// Pure companion pairing for one directory: a companion belongs to the media file whose
/// stem key it shares (`FilesystemNamespaceSemantics.stemKey`, the volume's own name
/// equality). RAW+JPEG prefer-raw; otherwise the deterministically first primary by
/// natural name.
nonisolated enum MediaCompanionPairing {
    static func pair(
        companions: [ScannedCompanionFile],
        primaries: [ScannedMediaFile],
        capabilities: VolumeNamespaceCapabilities
    ) -> [MediaCompanion] {
        let primariesByStem = Dictionary(exactlyGrouping: primaries) {
            FilesystemNamespaceSemantics.stemKey(relativePath: $0.relativePath, capabilities: capabilities)
        }
        return companions.map { companion in
            let stem = FilesystemNamespaceSemantics.stemKey(
                relativePath: companion.relativePath,
                capabilities: capabilities
            )
            let matches = primariesByStem[stem] ?? []
            let primary = preferredPrimary(among: matches)
            return MediaCompanion(
                relativePath: companion.relativePath,
                primaryRelativePath: primary?.relativePath,
                kind: companion.kind,
                byteSize: companion.byteSize,
                contentModifiedAt: companion.contentModifiedAt
            )
        }
    }

    /// Re-derives pairings for companions that share a directory with the given
    /// relative paths (targeted FSEvents / single-file reconcile).
    static func directoryKey(of relativePath: MediaRelativePath) -> String {
        relativePath.folder
    }

    static func preferredPrimary(among matches: [ScannedMediaFile]) -> ScannedMediaFile? {
        guard !matches.isEmpty else {
            return nil
        }
        if let raw = matches.first(where: { $0.kind == .raw }) {
            return raw
        }
        return matches.min { left, right in
            let leftKey = MediaSortKey.naturalKey(left.name ?? left.relativePath.rawValue)
            let rightKey = MediaSortKey.naturalKey(right.name ?? right.relativePath.rawValue)
            if leftKey != rightKey {
                return leftKey < rightKey
            }
            return left.relativePath.rawValue < right.relativePath.rawValue
        }
    }
}

/// User preferences for import behavior, persisted in the window's preference domain under
/// these keys (`ImportPreferencesStore`); this type is the typed owner (ARC-047).
nonisolated struct ImportPreferences: Equatable, Sendable {
    static let sidecarImportKey = "import.sidecarFiles"
    static let deleteSourceAfterImportKey = "import.deleteSourceAfterImport"
    static let autoEjectAfterImportKey = "import.autoEjectAfterImport"
    static let destinationFolderPolicyKey = "import.destinationFolderPolicy"
    static let destinationNamePolicyKey = "import.destinationNamePolicy"
    static let convertsRawKey = "import.convertsRaw"
    static let rawConversionFormatKey = "import.rawConversionFormat"
    static let keptVersionsKey = "import.keptVersions"

    var importSidecarFiles: Bool
    var deleteSourceAfterImport: Bool
    var autoEjectAfterImport: Bool
    var destinationFolderPolicy: DestinationFolderPolicy
    var destinationNamePolicy: DestinationNamePolicy
    /// Whether an import converts its RAWs (ADR 0089).
    var convertsRaw = false
    /// What it converts them to, kept while it converts none.
    var rawConversionFormat = RAWHandOffFormat.heif
    /// Which versions of a photo with more than one it keeps.
    var keptVersions = KeptVersions.all

    /// What an import does with the RAWs it brings in.
    var rawVersions: RawVersionChoice {
        RawVersionChoice(converts: convertsRaw ? rawConversionFormat : nil, keeps: keptVersions)
    }

    static let `default` = ImportPreferences(
        importSidecarFiles: true,
        deleteSourceAfterImport: false,
        autoEjectAfterImport: false,
        destinationFolderPolicy: .yearMonth,
        destinationNamePolicy: .captureDateTime
    )
}

nonisolated enum DestinationFolderPolicy: String, Equatable, Sendable, CaseIterable {
    case none
    case yearMonth
}

nonisolated enum DestinationNamePolicy: String, Equatable, Sendable, CaseIterable {
    case original
    case captureDateTime
}

// `UserDefaults` is documented thread-safe. Callers that need it across an
// isolation boundary must not rely on a retroactive `Sendable` conformance
// (ARC-042); instead they either read a `Sendable` value before the hop or
// hold the `UserDefaults` on the single owning actor
// with a scoped comment.

/// Typed read/write owner for import preferences. Keys are stable for the
/// Settings Import tab.
nonisolated enum ImportPreferencesStore {
    static func load(defaults: any PreferenceStore) -> ImportPreferences {
        ImportPreferences(
            importSidecarFiles: defaults.object(forKey: ImportPreferences.sidecarImportKey) as? Bool
                ?? ImportPreferences.default.importSidecarFiles,
            deleteSourceAfterImport: defaults.object(forKey: ImportPreferences.deleteSourceAfterImportKey) as? Bool
                ?? ImportPreferences.default.deleteSourceAfterImport,
            autoEjectAfterImport: defaults.object(forKey: ImportPreferences.autoEjectAfterImportKey) as? Bool
                ?? ImportPreferences.default.autoEjectAfterImport,
            destinationFolderPolicy: DestinationFolderPolicy(
                rawValue: defaults.string(forKey: ImportPreferences.destinationFolderPolicyKey)
                    ?? ImportPreferences.default.destinationFolderPolicy.rawValue
            ) ?? ImportPreferences.default.destinationFolderPolicy,
            destinationNamePolicy: DestinationNamePolicy(
                rawValue: defaults.string(forKey: ImportPreferences.destinationNamePolicyKey)
                    ?? ImportPreferences.default.destinationNamePolicy.rawValue
            ) ?? ImportPreferences.default.destinationNamePolicy,
            convertsRaw: defaults.object(forKey: ImportPreferences.convertsRawKey) as? Bool
                ?? ImportPreferences.default.convertsRaw,
            rawConversionFormat: defaults.string(forKey: ImportPreferences.rawConversionFormatKey)
                .flatMap(RAWHandOffFormat.init) ?? ImportPreferences.default.rawConversionFormat,
            keptVersions: defaults.string(forKey: ImportPreferences.keptVersionsKey)
                .flatMap(KeptVersions.init) ?? ImportPreferences.default.keptVersions
        )
    }

    static func save(_ preferences: ImportPreferences, defaults: any PreferenceStore) {
        defaults.set(preferences.importSidecarFiles, forKey: ImportPreferences.sidecarImportKey)
        defaults.set(preferences.deleteSourceAfterImport, forKey: ImportPreferences.deleteSourceAfterImportKey)
        defaults.set(preferences.autoEjectAfterImport, forKey: ImportPreferences.autoEjectAfterImportKey)
        defaults.set(preferences.destinationFolderPolicy.rawValue, forKey: ImportPreferences.destinationFolderPolicyKey)
        defaults.set(preferences.destinationNamePolicy.rawValue, forKey: ImportPreferences.destinationNamePolicyKey)
        defaults.set(preferences.convertsRaw, forKey: ImportPreferences.convertsRawKey)
        defaults.set(preferences.rawConversionFormat.rawValue, forKey: ImportPreferences.rawConversionFormatKey)
        defaults.set(preferences.keptVersions.rawValue, forKey: ImportPreferences.keptVersionsKey)
    }
}
