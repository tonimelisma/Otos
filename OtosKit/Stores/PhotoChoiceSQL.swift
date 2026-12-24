import Foundation
import GRDB

/// One choice for one photo (ADR 0092): Liked, Not Rated or Disliked is said of the photo, so
/// every file of it holds the same one — a RAW, the camera's still, the still Otos converted,
/// an iPhone's original and the copies Photos rendered — with every identical copy of those
/// files (ADR 0054) and the files of the copies' own photos (`PhotoFilesSQL`).
///
/// What makes files one photo is derived and never stored, so no trigger can keep the choice:
/// the Store writes an act on the whole photo (`act`), and brings a photo in line when its
/// files change (`settle`). A burst is many photos: its frames are chosen apart.
///
/// `media_asset.media_choice_sequence` orders the acts. A write here always moves it, so
/// `media_asset_choice_made`, which spreads a bare choice to the copies, stays out of it.
nonisolated enum PhotoChoiceSQL {
    /// Every Liked or Disliked row: a photo whose files disagree has one.
    static let chosenSQL = "SELECT \(PhotoFilesSQL.columns) FROM media_asset INDEXED BY \(ChosenRowsSQL.indexName) WHERE \(ChosenRowsSQL.predicate)"

    private static let writeSQL = """
    UPDATE media_asset SET media_choice = ?, media_choice_sequence = ? WHERE \(AssetKey.exactText())
    """

    static func chosenFiles(db: Database) throws -> [PhotoFilesSQL.File] {
        try Row.fetchAll(db, sql: chosenSQL).map(PhotoFilesSQL.File.init)
    }

    /// Writes the user's `choices` on every file of their photos, each photo's as one act.
    /// Returns what each named file held, for the files there are, and how many files changed.
    static func act(
        _ choices: [AssetKey: MediaChoice], in photos: PhotoFilesSQL.Photos, db: Database
    ) throws -> (previous: [AssetKey: MediaChoice], changedNamed: Int, changed: Int) {
        let named = try PhotoFilesSQL.files(choices.keys, db: db)
        let previous = Dictionary(uniqueKeysWithValues: named.map { ($0.key, MediaChoice(rawValue: $0.choice) ?? .default) })
        var changedNamed = 0
        var changed = 0
        for photo in try PhotoFilesSQL.photos(of: named, in: photos, db: db) {
            // Files of one photo named with different choices, as undoing an act made while they
            // were two photos does: the photo takes one, a choice before none.
            let asked = photo.compactMap { choices[$0.key] }
            guard let choice = asked.first(where: { $0 != .notRated }) ?? asked.first else { continue }
            let differing = photo.filter { $0.choice != choice.rawValue }
            guard !differing.isEmpty else { continue }
            try db.execute(sql: CatalogSchema.nextChoiceAct)
            let act = try Int64.fetchOne(db, sql: "SELECT value FROM choice_sequence")
            try write(choice.rawValue, act: act, to: photo, db: db)
            changed += differing.count
            changedNamed += differing.count { choices[$0.key] != nil }
        }
        return (previous, changedNamed, changed)
    }

    /// Whether the files of `photo` hold different choices.
    static func disagrees(_ photo: [PhotoFilesSQL.File]) -> Bool {
        photo.contains { $0.choice != photo[0].choice }
    }

    /// Gives each of `photos` whose files disagree the latest Like or Dislike on any of
    /// them. Not Rated never takes one away: files disagree only when they were rated apart, and
    /// Not Rated said of one of them then, as when clearing a duplicate, was not said of the
    /// photo. A file in `joining` brings the choice another file of the same picture had, so it
    /// decides only for a photo nobody else's act is on. Returns how many files changed.
    static func settle(_ photos: [[PhotoFilesSQL.File]], joining: Set<AssetKey> = [], db: Database) throws -> Int {
        var changed = 0
        for photo in photos where disagrees(photo) {
            let settled = photo.filter { $0.act != nil && !joining.contains($0.key) }
            let deciding = settled.isEmpty ? photo : settled
            let rated = deciding.filter(\.isRated)
            guard let latest = (rated.isEmpty ? deciding : rated).max(by: { ($0.act ?? .min) < ($1.act ?? .min) }) else { continue }
            let differing = photo.filter { $0.choice != latest.choice }
            try write(latest.choice, act: latest.act, to: differing, db: db)
            changed += differing.count
            for file in differing where file.isRated {
                OtosLog.catalog.noticeOperation("photoChoice.settle", phase: "overruled", fields: [
                    "relativePath": file.key.path.rawValue, "from": file.choice, "to": latest.choice,
                    "decidedBy": latest.key.path.rawValue,
                ])
            }
        }
        return changed
    }

    private static func write(_ choice: String, act: Int64?, to files: [PhotoFilesSQL.File], db: Database) throws {
        let statement = try db.cachedStatement(sql: writeSQL)
        for file in files {
            try statement.execute(arguments: [choice, act] + file.key.arguments)
        }
    }
}
