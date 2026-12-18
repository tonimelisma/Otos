import Foundation

/// How a photo converted from a RAW is named (ADR 0089): the RAW's own stem, then ` (Otos)`,
/// or ` (Otos 2)` where that name is taken, so it never meets the camera's own JPEG or HEIF.
///
/// The name alone proves nothing: a file is a conversion because its bytes say so
/// (`MediaMetadataResult.isRawConversion`). The name says which RAW it came from, and follows
/// that RAW when Otos renames it.
nonisolated enum RawConversionName {
    /// The stem of a conversion of the RAW named `rawStem`; `attempt` counts from 1.
    static func stem(ofRaw rawStem: String, attempt: Int = 1) -> String {
        rawStem + (attempt <= 1 ? " (Otos)" : " (Otos \(attempt))")
    }

    /// The part of a conversion's `stem` that Otos added, or nil when it added none: what a
    /// rename keeps after the RAW's new name.
    static func suffix(of stem: String) -> String? {
        guard let range = stem.range(of: #" \(Otos( [0-9]+)?\)$"#, options: [.regularExpression, .caseInsensitive]),
              range.lowerBound > stem.startIndex
        else {
            return nil
        }
        return String(stem[range])
    }

    /// The stem of the RAW a conversion with this `stem` came from: the stem itself for one
    /// the user renamed, which then belongs with whatever shares its name.
    static func rawStem(of stem: String) -> String {
        suffix(of: stem).map { String(stem.dropLast($0.count)) } ?? stem
    }

    /// The same cut on a stored stem key (`FilesystemNamespaceSemantics.stemKey`), whose
    /// letters a case-insensitive volume has folded.
    static func rawStemKey(of key: FilesystemNameKey) -> FilesystemNameKey {
        FilesystemNameKey(rawValue: rawStem(of: key.rawValue))
    }
}
