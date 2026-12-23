import Foundation

/// RAW versions guide (ADR 0089)
///
/// A photo shot as RAW can have three kinds of file: the RAW, what the camera wrote beside it
/// (a JPEG, a HEIF, or both), and what Otos converted from the RAW. Two independent choices say
/// which there are to be: whether Otos converts RAWs, and which versions of a photo with more than
/// one go to the Trash. Settings ▸ RAW Photos holds them for imports, and Photo ▸ Manage RAW
/// Versions… asks for them for photos already in a library.
///
/// `RawVersionPolicy` is the only place that turns the choices into files, so the sheet's
/// sentence, the import bar and the queue (`RawVersionCoordinator`) cannot disagree. Its one
/// invariant: what it lets go always leaves another version of the photo in the library.
nonisolated enum KeptVersions: String, CaseIterable, Equatable, Sendable {
    case all
    /// The RAW, and Otos's conversion of it, without what the camera wrote beside it.
    case raw
    /// A JPEG or HEIF without the RAW: Otos's conversion when RAWs are converted, else what
    /// there is. A RAW that is the photo's only version stays.
    case processed
}

nonisolated struct RawVersionChoice: Equatable, Sendable {
    /// The format RAWs are converted to; nil when they are not converted.
    var converts: RAWHandOffFormat?
    var keeps: KeptVersions

    static let none = RawVersionChoice(converts: nil, keeps: .all)

    /// Whether the choice asks for anything: with neither, every file stays as it is.
    var changesNothing: Bool {
        converts == nil && keeps == .all
    }

    /// What the choices are shown as names the files that go to the Trash, never the ones kept:
    /// the same `keeps` lets different files go with a conversion and without one, so the words
    /// follow `converts`.
    var trashQuestion: String {
        converts == nil ? "For RAW + JPEG or HEIF pairs, move to Trash:" : "After converting, move to Trash:"
    }

    func trashTitle(_ keeps: KeptVersions) -> String {
        switch (keeps, converts) {
        case (.all, _): "Nothing"
        case (.raw, nil): "JPEG or HEIF"
        case (.raw, _): "Camera’s JPEG or HEIF"
        case (.processed, nil): "RAW"
        case (.processed, _): "RAW and camera’s JPEG or HEIF"
        }
    }

    /// When a photo keeps files the choice would have let go.
    var exception: String {
        converts == nil
            ? "A RAW without a JPEG or HEIF is always kept."
            : "If a photo can’t be converted, all its files are kept."
    }
}

/// The files of one photo that has a RAW.
nonisolated struct RawShot: Equatable, Sendable {
    let raw: MediaAssetID
    /// What the camera wrote beside the RAW.
    var camera: [MediaAssetID] = []
    /// What Otos converted from the RAW, oldest first.
    var conversions: [MediaAssetID] = []
    /// Whether the RAW was edited after the conversion it has, so the conversion shows an
    /// earlier edit.
    var editedSinceConversion = false
}

nonisolated enum RawVersionPolicy {
    /// Whether `choice` has Otos convert the shot's RAW: it has no conversion yet, or one that
    /// shows an earlier edit.
    static func converts(_ shot: RawShot, _ choice: RawVersionChoice) -> Bool {
        choice.converts != nil && (shot.conversions.isEmpty || shot.editedSinceConversion)
    }

    /// The files of `shot` that go to the Trash under `choice`, once `converted`, the
    /// conversion made for this choice, is in the library (nil when none was made). A shot whose
    /// conversion was due and is not there keeps every file it has.
    static func letGo(_ shot: RawShot, _ choice: RawVersionChoice, converted: MediaAssetID?) -> [MediaAssetID] {
        guard converted != nil || !converts(shot, choice) else { return [] }
        // A new conversion takes the place of the ones that show an earlier edit.
        let replaced = converted == nil ? [] : shot.conversions.filter { $0 != converted }
        let hasConversion = converted != nil || !shot.conversions.isEmpty
        switch choice.keeps {
        case .all:
            return replaced
        case .raw:
            return replaced + shot.camera
        case .processed:
            if choice.converts != nil, hasConversion {
                return replaced + shot.camera + [shot.raw]
            }
            return hasConversion || !shot.camera.isEmpty ? replaced + [shot.raw] : replaced
        }
    }

    /// Whether `choice` does anything to `shot`.
    static func changes(_ shot: RawShot, _ choice: RawVersionChoice) -> Bool {
        converts(shot, choice) || !letGo(shot, choice, converted: nil).isEmpty
    }

    /// Whether an edit of the shot's RAW goes to the Trash with it: no conversion will show it.
    static func losesEdit(_ shot: RawShot, _ choice: RawVersionChoice) -> Bool {
        guard !converts(shot, choice), letGo(shot, choice, converted: nil).contains(shot.raw) else { return false }
        return shot.conversions.isEmpty || shot.editedSinceConversion
    }

    /// The version that stays when `letGo` goes, and takes what the person did to the others:
    /// the one the photo shows.
    static func kept(_ shot: RawShot, lettingGo letGo: [MediaAssetID], converted: MediaAssetID?) -> MediaAssetID? {
        let shown = [converted].compactMap(\.self) + shot.conversions.reversed() + shot.camera + [shot.raw]
        return shown.first { !letGo.contains($0) }
    }

    /// What `choice` does to `shots`, counted, for a sentence shown before it is done.
    static func summary(of shots: [RawShot], _ choice: RawVersionChoice) -> RawVersionSummary {
        shots.reduce(into: RawVersionSummary()) { summary, shot in
            // Stands in for the conversion there will be; only whether there is one counts.
            let converts = converts(shot, choice)
            let gone = Set(letGo(shot, choice, converted: converts ? shot.raw : nil))
            summary.converted += converts ? 1 : 0
            summary.raws += gone.contains(shot.raw) ? 1 : 0
            summary.cameraFiles += shot.camera.count(where: gone.contains)
            summary.conversions += shot.conversions.count(where: gone.contains)
        }
    }
}

/// How many photos are converted and how many files go to the Trash.
nonisolated struct RawVersionSummary: Equatable, Sendable {
    var converted = 0
    var raws = 0
    var cameraFiles = 0
    /// Conversions an edit made out of date.
    var conversions = 0

    var trashed: Int {
        raws + cameraFiles + conversions
    }

    /// "Convert 312 photos. Move 312 RAWs and 298 camera files to the Trash."
    var sentence: String {
        var sentences: [String] = []
        if converted > 0 {
            sentences.append("Convert \(Self.count(converted, "photo")).")
        }
        let files = [
            raws > 0 ? Self.count(raws, "RAW") : nil,
            cameraFiles > 0 ? Self.count(cameraFiles, "camera file") : nil,
            conversions > 0 ? Self.count(conversions, "earlier conversion") : nil,
        ].compactMap(\.self)
        if !files.isEmpty {
            sentences.append("Move \(files.formatted(.list(type: .and))) to the Trash.")
        }
        return sentences.isEmpty ? "Nothing to change." : sentences.joined(separator: " ")
    }

    private static func count(_ number: Int, _ noun: String) -> String {
        "\(number.formatted()) \(noun)\(number == 1 ? "" : "s")"
    }
}

/// What the person wished for one RAW's versions, kept until its files match it (ADR 0091).
/// `trashBatch` is the Move to Trash command everything it lets go belongs to, one per import
/// or command, so one undo brings it all back.
nonisolated struct RawVersionWish: Equatable, Sendable {
    let raw: MediaAssetID
    let choice: RawVersionChoice
    /// The import that wished it, which decides only about files it brought in itself.
    let importBatch: ImportBatchID?
    let trashBatch: MediaTrashBatchID
    /// Paused by the person: kept, and not worked on until resumed.
    var paused = false
    /// Its import is still copying: the RAW may be converted, but nothing is let go yet.
    var importCopying = false
}

/// A shot the user may manage, with what the sheet warns about.
nonisolated struct ManagedRawShot: Equatable, Sendable {
    let shot: RawShot
    /// Whether the RAW holds an edit the person made, which goes with it.
    let hasEdit: Bool
    let byteSize: Int64?
    /// A wish for it is not yet met: a choice that changes nothing ends it.
    var isWaiting = false
}

/// A file on a card as an import knows it again: its path there, its size and its date.
nonisolated struct ImportedFileIdentity: Hashable, Sendable {
    let relativePath: MediaRelativePath
    let byteSize: Int64
    let modifiedAtSeconds: Int64
}

/// A conversion published in its library, as the catalog takes it in.
nonisolated struct LandedRawConversion: Sendable {
    /// The shot it was made for, before it.
    let shot: RawShot
    let file: ScannedMediaFile
    /// What its own bytes say.
    let metadata: EnrichedMetadata
    /// The recipe it was drawn with: the RAW's edit, Auto's, or none.
    let recipe: EditRecipe
}

/// What the catalog holds for a wish.
nonisolated enum WishedRawShot: Equatable, Sendable {
    case shot(RawShot)
    /// The RAW is gone, or another RAW shares its name: there is no photo to decide on.
    case none
    /// The wish is met, replaced or paused.
    case withdrawn
}
