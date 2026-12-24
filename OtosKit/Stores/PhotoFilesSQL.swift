import Foundation
import GRDB

/// Which files are one photo, for what is said of the photo rather than the file: its choice
/// (`PhotoChoiceSQL`, ADR 0092) and its framing (`PhotoFramingSQL`, ADR 0095). A photo's files
/// are a RAW, the camera's still, the still Otos converted, an iPhone's original and the copies
/// Photos rendered, with every identical copy of those files (ADR 0054) and the files of the
/// copies' own photos.
///
/// What makes files one photo is `PhotoStackRule`'s answer, derived on every read and never
/// stored. A burst is many photos: its frames are apart.
nonisolated enum PhotoFilesSQL {
    /// What decides which files are one photo in a transaction: the roots and how the user
    /// pairs a RAW with its processed file.
    struct Photos: Sendable {
        let rootPaths: [Int64: LibraryRootPath]
        let pairing: RawPairing
    }

    /// One row, with what its photo's choice and framing are decided from.
    struct File: Sendable {
        let key: AssetKey
        let seeds: PhotoStackSQL.Seeds
        /// What its identical copies share; null when it has no digest or mirror.
        let copyKey: DatabaseValue
        let choice: String
        /// The order of the act that set the choice; nil when nobody ever chose.
        let act: Int64?
        let framing: EditFraming
        /// The order of the act that framed it, or took its framing off; nil when nobody ever did.
        let framingAct: Int64?

        /// Whether the choice is a Like or a Dislike.
        var isRated: Bool {
            choice != MediaChoice.notRated.rawValue
        }

        init(_ row: Row) throws {
            key = AssetKey(rootID: row[0], path: MediaRelativePath(rawValue: row[1]))
            copyKey = row[2]
            choice = row[3]
            act = row[4]
            framing = try CatalogStore.framing(json: row[5])
            framingAct = row[6]
            seeds = PhotoStackSQL.Seeds(row, at: 7)
        }
    }

    static let columns = """
    media_asset.library_root_id, media_asset.relative_path, media_asset.copy_key, media_asset.media_choice, \
    media_asset.media_choice_sequence, media_asset.framing_json, media_asset.framing_sequence, \
    \(PhotoStackSQL.Seeds.columns(of: "media_asset"))
    """

    static let fileSQL = "SELECT \(columns) FROM media_asset WHERE \(AssetKey.exactText())"

    static let copiesSQL = "SELECT \(columns) FROM media_asset INDEXED BY idx_media_asset_copy_key WHERE copy_key = ?"

    static func files(_ keys: some Sequence<AssetKey>, db: Database) throws -> [File] {
        let statement = try db.cachedStatement(sql: fileSQL)
        return try keys.compactMap { try Row.fetchOne(statement, arguments: $0.arguments).map(File.init) }
    }

    /// The photos `files` are of, each with every file and copy that is it. A copy
    /// can be a file of another photo, whose files are then its too, so each round asks for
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
}

/// Which files are one photo, as they are found to be: a union-find over their keys.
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
