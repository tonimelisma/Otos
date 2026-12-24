import Foundation
import GRDB

/// One choice for one photo (ADR 0092): Liked, Not Rated or Disliked is said of the photo, so
/// every file of it holds the same one — a RAW, the camera's still, the still Otos converted,
/// an iPhone's original and the copies Photos rendered — with every identical copy of those
/// files (ADR 0054) and the files of the copies' own photos.
///
/// What makes files one photo is `PhotoStackRule`'s answer, derived on every read and never
/// stored, so no trigger can keep the choice: the Store writes an act on the whole photo
/// (`act`), and brings a photo in line when its files change (`settle`). A burst is many
/// photos: its frames are chosen apart.
///
/// `media_asset.media_choice_sequence` orders the acts. A write here always moves it, so
/// `media_asset_choice_made`, which spreads a bare choice to the copies, stays out of it.
nonisolated enum PhotoChoiceSQL {
    /// What decides which files are one photo in a transaction: the roots and how the user
    /// pairs a RAW with its processed file.
    struct Photos: Sendable {
        let rootPaths: [Int64: LibraryRootPath]
        let pairing: RawPairing
    }

    /// One row as its photo's choice is decided from it.
    struct File: Sendable {
        let key: AssetKey
        let seeds: PhotoStackSQL.Seeds
        /// What its identical copies share; null when it has no digest or mirror.
        let copyKey: DatabaseValue
        let choice: String
        /// The order of the act that set the choice; nil when nobody ever chose.
        let act: Int64?

        /// Whether the choice is a Like or a Dislike.
        var isRated: Bool {
            choice != MediaChoice.notRated.rawValue
        }

        init(_ row: Row) {
            key = AssetKey(rootID: row[0], path: MediaRelativePath(rawValue: row[1]))
            copyKey = row[2]
            choice = row[3]
            act = row[4]
            seeds = PhotoStackSQL.Seeds(row, at: 5)
        }
    }

    private static let columns = """
    media_asset.library_root_id, media_asset.relative_path, media_asset.copy_key, media_asset.media_choice, \
    media_asset.media_choice_sequence, \(PhotoStackSQL.Seeds.columns(of: "media_asset"))
    """

    static let fileSQL = "SELECT \(columns) FROM media_asset WHERE \(AssetKey.exactText())"

    static let copiesSQL = "SELECT \(columns) FROM media_asset INDEXED BY idx_media_asset_copy_key WHERE copy_key = ?"

    /// Every Liked or Disliked row: a photo whose files disagree has one.
    static let chosenSQL = "SELECT \(columns) FROM media_asset INDEXED BY \(ChosenRowsSQL.indexName) WHERE \(ChosenRowsSQL.predicate)"

    private static let writeSQL = """
    UPDATE media_asset SET media_choice = ?, media_choice_sequence = ? WHERE \(AssetKey.exactText())
    """

    static func files(_ keys: some Sequence<AssetKey>, db: Database) throws -> [File] {
        let statement = try db.cachedStatement(sql: fileSQL)
        return try keys.compactMap { try Row.fetchOne(statement, arguments: $0.arguments).map(File.init) }
    }

    static func chosenFiles(db: Database) throws -> [File] {
        try Row.fetchAll(db, sql: chosenSQL).map(File.init)
    }

    /// The photos `files` are of, each with every file and copy that shares its choice. A copy
    /// can be a file of another photo, whose files then share it too, so each round asks for
    /// the files the last one found until it finds none.
    static func photos(of files: [File], in photos: Photos, db: Database) throws -> [[File]] {
        let rootIDs = Dictionary(photos.rootPaths.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        var found: [AssetKey: File] = [:]
        var groups = FileGroups()
        var askedStacks = Set<PhotoStackID>()
        var askedCopies = Set<DatabaseValue>()
        var frontier: [File] = []
        for file in files where found.updateValue(file, forKey: file.key) == nil {
            frontier.append(file)
        }
        while !frontier.isEmpty {
            let stacks = try stacks(holding: frontier, in: photos, db: db)
            var next: [File] = []
            func join(_ other: File, to file: File) {
                if found[other.key] == nil {
                    found[other.key] = other
                    next.append(other)
                }
                groups.join(other.key, file.key)
            }
            for file in frontier {
                if let root = photos.rootPaths[file.key.rootID],
                   let id = stacks.photoOfMember[MediaAssetID(libraryRootPath: root, relativePath: file.key.path)],
                   askedStacks.insert(id).inserted, let photo = stacks.stacks[id]
                {
                    let members = photo.members.compactMap { member in
                        rootIDs[member.libraryRootPath].map { AssetKey(rootID: $0, path: member.relativePath) }
                    }
                    for member in try Self.files(members, db: db) {
                        join(member, to: file)
                    }
                }
                if !file.copyKey.isNull, askedCopies.insert(file.copyKey).inserted {
                    for copy in try Row.fetchAll(db.cachedStatement(sql: copiesSQL), arguments: [file.copyKey]).map(File.init) {
                        join(copy, to: file)
                    }
                }
            }
            frontier = next
        }
        return Dictionary(exactlyGrouping: found.values) { groups.representative(of: $0.key) }.values.map { photo in
            photo.sorted { ($0.key.rootID, $0.key.path.rawValue) < ($1.key.rootID, $1.key.path.rawValue) }
        }
    }

    /// The stacks holding `files`: their own folders' for a few, every one past the count where
    /// reading them all costs less (`PhotoStackSQL.rowsSpanMostRows`).
    private static func stacks(holding files: [File], in photos: Photos, db: Database) throws -> CatalogStacks {
        guard files.count <= PhotoStackSQL.rowsSpanMostRows else {
            return try PhotoStackSQL.build(rootPaths: photos.rootPaths, pairing: photos.pairing, db: db).stacks
        }
        let rows = files.map { file in
            CatalogQueryGateway.OrderedAssetIDRow(
                libraryRootID: file.key.rootID, relativePath: file.key.path, captureLocalTime: nil, coordinate: nil, seeds: file.seeds
            )
        }
        return try PhotoStackSQL.build(rootPaths: photos.rootPaths, holding: rows, pairing: photos.pairing, db: db).stacks
    }

    /// Writes the user's `choices` on every file of their photos, each photo's as one act.
    /// Returns what each named file held, for the files there are, and how many files changed.
    static func act(
        _ choices: [AssetKey: MediaChoice], in photos: Photos, db: Database
    ) throws -> (previous: [AssetKey: MediaChoice], changedNamed: Int, changed: Int) {
        let named = try files(choices.keys, db: db)
        let previous = Dictionary(uniqueKeysWithValues: named.map { ($0.key, MediaChoice(rawValue: $0.choice) ?? .default) })
        var changedNamed = 0
        var changed = 0
        for photo in try self.photos(of: named, in: photos, db: db) {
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

    /// The photos among `files` whose files hold different choices.
    static func disagreeing(_ files: [File], in photos: Photos, db: Database) throws -> [[File]] {
        try self.photos(of: files, in: photos, db: db).filter { photo in
            photo.contains { $0.choice != photo[0].choice }
        }
    }

    /// Gives each photo of `files` whose files disagree the latest Like or Dislike on any of
    /// them. Not Rated never takes one away: files disagree only when they were rated apart, and
    /// Not Rated said of one of them then, as when clearing a duplicate, was not said of the
    /// photo. A file in `joining` brings the choice another file of the same picture had, so it
    /// decides only for a photo nobody else's act is on. Returns how many files changed.
    static func settle(_ files: [File], joining: Set<AssetKey> = [], in photos: Photos, db: Database) throws -> Int {
        var changed = 0
        for photo in try disagreeing(files, in: photos, db: db) {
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

    private static func write(_ choice: String, act: Int64?, to files: [File], db: Database) throws {
        let statement = try db.cachedStatement(sql: writeSQL)
        for file in files {
            try statement.execute(arguments: [choice, act] + file.key.arguments)
        }
    }
}

/// Which files share a choice, as they are found to: a union-find over their keys.
private nonisolated struct FileGroups {
    private var parents: [AssetKey: AssetKey] = [:]

    func representative(of key: AssetKey) -> AssetKey {
        var key = key
        while let parent = parents[key] {
            key = parent
        }
        return key
    }

    mutating func join(_ one: AssetKey, _ other: AssetKey) {
        let (one, other) = (representative(of: one), representative(of: other))
        if one != other {
            parents[one] = other
        }
    }
}
