import CoreGraphics
import Foundation
import GRDB

/// The byte form of a face's vectors in the catalog (ADR 0047), in `Float32Storage`'s form:
/// the landmarks on the `face` row, five (x, y) pairs, and the embedding in its own
/// `face_embedding` row (`FaceEmbeddingSQL`), `FaceEmbeddingModel.dimensions` values.
nonisolated enum FaceStorage {
    static func embeddingData(_ embedding: FaceEmbedding) -> Data {
        Float32Storage.data(Array(embedding.values))
    }

    /// Nil unless `data` holds exactly one embedding, still unit length.
    static func embedding(from data: Data) -> FaceEmbedding? {
        Float32Storage.floats(from: data, count: FaceEmbeddingModel.dimensions).flatMap(FaceEmbedding.init(stored:))
    }

    static func landmarksData(_ landmarks: FaceAlignment.Landmarks) -> Data {
        Float32Storage.data(landmarks.points.flatMap { [Float($0.x), Float($0.y)] })
    }

    /// Nil unless `data` holds exactly five points.
    static func landmarks(from data: Data) -> FaceAlignment.Landmarks? {
        guard let values = Float32Storage.floats(from: data, count: 5 * 2) else { return nil }
        return FaceAlignment.Landmarks(points: stride(from: 0, to: values.count, by: 2).map {
            CGPoint(x: Double(values[$0]), y: Double(values[$0 + 1]))
        })
    }
}

/// A face's embedding row (v66, ADR 0047): `face_embedding`, one row per face, keyed by the
/// face with cascades from it, numbered by `id` in the order readings wrote them. A reading
/// writes a new row, and `AUTOINCREMENT` never repeats a number, so a reader that holds the
/// vectors up to some `id` is owed exactly the rows above it.
nonisolated enum FaceEmbeddingSQL {
    /// The unique index of the face key, which every join from a face reaches its vector by.
    static let faceIndexName = "idx_face_embedding_face"

    /// Joins `face` (as `face`) to its vector's row (as `embedding`); a face whose row is
    /// missing is no reading's and joins NULL.
    static func join(face: String, embedding: String) -> String {
        """
        LEFT JOIN face_embedding AS \(embedding)
            ON \(embedding).library_root_id = \(face).library_root_id
            AND \(embedding).relative_path = \(face).relative_path
            AND \(embedding).face_index = \(face).face_index
        """
    }

    static let insertSQL = """
    INSERT INTO face_embedding (library_root_id, relative_path, face_index, embedding) VALUES (?, ?, ?, ?)
    """
}

/// Which face of a new reading each face of the previous reading of the same photo became
/// (ADR 0047): the user's acts — a person given, a removed name, a key photo, rejections, "not
/// a face" — move to it, so reading a photo again never loses what the user decided. Faces are
/// matched one to one, the closest pair first. A still's faces match by the overlap of their
/// boxes (intersection over union); an overlap under `minimumOverlap` is a different face. A
/// video's faces match by likeness, the one-per-person rule of `VideoFaceReader`: each box is a
/// fraction of the frame its face was read in, and two readings may keep a person from
/// different frames, where one box can hold someone else.
nonisolated enum FaceCarryOver {
    static let minimumOverlap = 0.5

    /// How a reading's faces are matched to the previous reading's.
    enum Match {
        /// A still's: by the overlap of their boxes.
        case box
        /// A video's: by likeness.
        case likeness
    }

    /// `[new index: previous index]`, by likeness: a pair is one person when both faces are
    /// recognisable and their cosine reaches assignment's threshold, as `VideoFaceReader`
    /// keeps one face per person.
    static func matches(previous: [FaceEmbedding], new: [FaceEmbedding]) -> [Int: Int] {
        var pairs: [(likeness: Float, previous: Int, new: Int)] = []
        for (p, old) in previous.enumerated() where FaceRecognisability.isRecognisable(old) {
            for (n, embedding) in new.enumerated() where FaceRecognisability.isRecognisable(embedding) {
                let likeness = old.cosine(with: embedding)
                if likeness >= FaceAssignmentPolicy.threshold {
                    pairs.append((likeness, p, n))
                }
            }
        }
        var result: [Int: Int] = [:], usedPrevious: Set<Int> = []
        for pair in pairs.sorted(by: { ($0.likeness, $1.new, $1.previous) > ($1.likeness, $0.new, $0.previous) })
            where result[pair.new] == nil && !usedPrevious.contains(pair.previous)
        {
            result[pair.new] = pair.previous
            usedPrevious.insert(pair.previous)
        }
        return result
    }

    /// `[new index: previous index]`.
    static func matches(previous: [CGRect], new: [CGRect]) -> [Int: Int] {
        var pairs: [(overlap: Double, previous: Int, new: Int)] = []
        for (p, old) in previous.enumerated() {
            for (n, box) in new.enumerated() {
                let overlap = intersectionOverUnion(old, box)
                if overlap >= minimumOverlap {
                    pairs.append((overlap, p, n))
                }
            }
        }
        var result: [Int: Int] = [:], usedPrevious: Set<Int> = []
        for pair in pairs.sorted(by: { $0.overlap > $1.overlap })
            where result[pair.new] == nil && !usedPrevious.contains(pair.previous)
        {
            result[pair.new] = pair.previous
            usedPrevious.insert(pair.previous)
        }
        return result
    }

    static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> Double {
        let intersection = a.intersection(b)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        let shared = Double(intersection.width * intersection.height)
        let union = Double(a.width * a.height + b.width * b.height) - shared
        return union > 0 ? shared / union : 0
    }
}

/// A face row's key in the catalog: its library's row, the photo's path, its place in the
/// reading.
nonisolated struct FaceRowKey: Hashable {
    let rootID: Int64
    let path: MediaRelativePath
    let index: Int

    /// The photo the face is in.
    var photo: AssetKey {
        AssetKey(rootID: rootID, path: path)
    }

    init(_ row: Row) {
        rootID = row["library_root_id"]
        path = MediaRelativePath(rawValue: row["relative_path"])
        index = row["face_index"]
    }

    init(rootID: Int64, path: MediaRelativePath, index: Int) {
        self.rootID = rootID
        self.path = path
        self.index = index
    }

    /// The key of `face`; throws when its library is not cataloged.
    init(_ face: FaceID, rowIDs: [LibraryRootPath: Int64]) throws {
        guard let rootID = rowIDs[face.asset.libraryRootPath] else {
            throw PeopleRuleViolation.unknownFace
        }
        self.rootID = rootID
        path = face.asset.relativePath
        index = face.index
    }
}

/// A person's birthday (ADR 0047): a whole date, or only a year, which counts from 1 January
/// so no face from that year is ever excluded by it. The catalog stores it as `text`
/// (`YYYY-MM-DD`, or `YYYY`); it is parsed once, where text enters Otos, so every reader
/// holds a valid birthday.
nonisolated struct PersonBirthday: Hashable, Sendable {
    let year: Int
    /// The month and day; nil when only the year is known.
    let monthDay: MonthDay?
    /// Midnight UTC of the day, or of 1 January, in seconds since 1970: a birthday is a
    /// calendar date, so it compares with a photo's local capture time day for day.
    let seconds: Double

    nonisolated struct MonthDay: Hashable, Sendable {
        let month: Int
        let day: Int
    }

    var isExact: Bool {
        monthDay != nil
    }

    /// The stored form.
    var text: String {
        guard let monthDay else { return String(format: "%04d", year) }
        return String(format: "%04d-%02d-%02d", year, monthDay.month, monthDay.day)
    }

    /// Nil unless `text` is `YYYY` or `YYYY-MM-DD` and a real date.
    init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 3,
              zip(parts, [4, 2, 2]).allSatisfy({ $0.count == $1 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let year = Int(parts[0])
        else {
            return nil
        }
        let monthDay = parts.count == 3 ? Int(parts[1]).flatMap { month in Int(parts[2]).map { MonthDay(month: month, day: $0) } } : nil
        self.init(year: year, monthDay: monthDay)
    }

    /// The UTC calendar day of `date`, as a date picker in UTC gives it.
    init?(utcDay date: Date) {
        let parts = Self.calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        self.init(year: year, monthDay: MonthDay(month: month, day: day))
    }

    private init?(year: Int, monthDay: MonthDay?) {
        var components = DateComponents()
        components.year = year
        components.month = monthDay?.month ?? 1
        components.day = monthDay?.day ?? 1
        guard (1 ... 9999).contains(year), components.isValidDate(in: Self.calendar),
              let date = Self.calendar.date(from: components)
        else {
            return nil
        }
        self.year = year
        self.monthDay = monthDay
        seconds = date.timeIntervalSince1970
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()
}

/// `face.assignment` as the catalog stores it, beside `person_id` (ADR 0047). The rules
/// about whose word an assignment is belong to `FaceAssignment`; SQL reads them through
/// `sqlList(where:)`, never as its own copy of the values.
nonisolated enum FaceAssignmentColumn: Int, CaseIterable {
    case open = 0
    case model = 1
    case seed = 2
    case user = 3
    case held = 4

    init(_ assignment: FaceAssignment) {
        switch assignment {
        case .open: self = .open
        case .model: self = .model
        case .seed: self = .seed
        case .user: self = .user
        case .held: self = .held
        }
    }

    /// A stored row that no assignment can hold: a value no case has, a person under an open
    /// or held face, or no person under a guess, a seed or the user's word. No write produces
    /// either: deleting a person opens their faces first (v82).
    struct Malformed: Error, Equatable {
        let column: Int
        let person: Int64?
    }

    /// The assignment a stored row holds: open and held name no person, and a guess, a seed
    /// and the user's word name one.
    static func assignment(column: Int, person: Int64?) throws -> FaceAssignment {
        guard let kind = FaceAssignmentColumn(rawValue: column) else { throw Malformed(column: column, person: person) }
        guard let person = person.map(PersonID.init(rawValue:)) else {
            switch kind {
            case .open: return .open
            case .held: return .held
            case .model, .seed, .user: throw Malformed(column: column, person: nil)
            }
        }
        switch kind {
        case .open, .held: throw Malformed(column: column, person: person.rawValue)
        case .model: return .model(person)
        case .seed: return .seed(person)
        case .user: return .user(person)
        }
    }

    /// The stored values whose assignments `rule` holds for, as an SQL list for `IN`.
    static func sqlList(where rule: (FaceAssignment) -> Bool) -> String {
        let anyone = PersonID(rawValue: 0)
        let values = allCases.filter { kind in
            let assignment: FaceAssignment = switch kind {
            case .open: .open
            case .held: .held
            case .model: .model(anyone)
            case .seed: .seed(anyone)
            case .user: .user(anyone)
            }
            return rule(assignment)
        }
        return "(" + values.map { "\($0.rawValue)" }.joined(separator: ", ") + ")"
    }
}

/// An act on faces or people that ADR 0047's hard rules refuse.
nonisolated enum PeopleRuleViolation: Error, Equatable {
    /// Two of the faces are in one photo, and one person is in a photo once.
    case twoFacesOfOnePhoto
    /// The user already gave another face of the photo to the person.
    case personAlreadyInPhoto
    /// The photo was taken before the person's birthday.
    case beforeBirthday
    /// The photos and videos the user gave the person predate the birthday.
    case confirmedBeforeBirthday(MediaCount)
    /// Another person already has the name; merging them is the act.
    case nameTaken
    /// The face's library is not cataloged.
    case unknownFace
    /// A person merged into themself: there is no second person, and deleting the one merged
    /// away would delete them.
    case mergeIntoSelf
}

/// A still whose faces are owed from its stored preview (ADR 0047): the preview's file under
/// the thumbnail directory, the source stamp it was made from, the edit revision it shows and
/// that edit, by which its faces are carried back onto the upright photo.
nonisolated struct PreviewFaceCandidate: Equatable, Sendable {
    let id: MediaAssetID
    let previewPath: String
    let sourceSize: Int64?
    let sourceMTimeSeconds: Int?
    let renderedRevision: Int64
    /// The edit the preview shows; neutral for a preview of the unedited photo.
    let recipe: EditRecipe
}

/// Where a page of preview face candidates ended: its last row, in catalog order.
nonisolated struct PreviewFaceCursor: Equatable, Sendable {
    let rootID: Int64
    let relativePath: String
}

/// One page of stills owed faces, and where the next page starts; no next page when this one
/// reached the end.
nonisolated struct PreviewFacePage: Equatable, Sendable {
    let candidates: [PreviewFaceCandidate]
    let next: PreviewFaceCursor?
}

/// The People snapshot's face columns, in `SELECT` order (`selectList`), so the snapshot
/// reads each by position and the list and the reads cannot disagree. What assignment reads,
/// never a tile: the surfaces read tiles by key (`FaceTileColumn`).
nonisolated enum PeopleFaceColumn: Int, CaseIterable {
    case rootID, path, faceIndex, vector, personID, assignment, likeness, isKeyPhoto
    case captureLocal, isVideo
    /// The face's file's copy key while it has a present copy, else NULL: the photos whose
    /// copies People reads (`PhotoFaceSQL.presentCopiesOfKey`), from the row this read joins
    /// anyway. NULL for a file with no copy, so the read copies no key it does not use.
    case copiedKey
    /// The catalog holds the face but People leaves it out: its photo is in the Trash, the user
    /// said it is not a face, or it is a Live Photo's movie, whose faces are its still's
    /// (ADR 0041). Such a face can come back unchanged (Put Back, Undo, a pairing that ends),
    /// so its vector stays held (`PeopleSnapshot.setAsideVectors`).
    case isSetAside

    /// The expression each column is read from, over `face f` joined to `media_asset m` and
    /// to its vector's row `e` (`FaceEmbeddingSQL.join`).
    var sql: String {
        switch self {
        case .rootID: "f.library_root_id"
        case .path: "f.relative_path"
        case .faceIndex: "f.face_index"
        case .vector: "e.id"
        case .personID: "f.person_id"
        case .assignment: "f.assignment"
        case .likeness: "f.likeness"
        case .isKeyPhoto: "f.is_key_photo"
        case .captureLocal: "m.best_capture_local"
        case .isVideo: "m.best_kind = 'video'"
        case .copiedKey: "CASE WHEN m.has_copies = 1 THEN m.copy_key END"
        case .isSetAside: "(m.trash_path IS NOT NULL OR f.is_not_face <> 0 OR \(LivePhotoSQL.isPairedMotion("m")))"
        }
    }

    static let selectList = allCases.map(\.sql).joined(separator: ", ")
}

/// The People gallery's read (`CatalogStore.peopleGallery`, ADR 0047): the people, each with
/// their stored gallery facts and the tiles of their key photo and newest face, sought by key;
/// the faces that define them, from `idx_face_anchor`; and whether any face is stored. None
/// walks every face. `PeopleStoreTests` pins their plans.
nonisolated enum PeopleGallerySQL {
    /// Where the key photo's tile columns start in `people`; the newest face's follow them.
    static let keyPhotoTileAt = 9

    /// Columns 0–4 the person, 5 whether People stored their facts, 6–7 the counts, 8 whether
    /// the key photo still counts (a face, out of the Trash, no Live Photo's movie), then the
    /// two tiles (`FaceTileColumn`).
    static let people = """
    SELECT p.id, p.name, p.birthday, p.is_hidden, p.is_favorite,
           s.person_id IS NOT NULL, s.photos, s.videos,
           k.is_not_face = 0 AND km.trash_path IS NULL AND NOT \(LivePhotoSQL.isPairedMotion("km")),
           \(FaceTileColumn.selectList(face: "k", asset: "km")),
           \(FaceTileColumn.selectList(face: "c", asset: "cm"))
    FROM person p
    LEFT JOIN person_summary s ON s.person_id = p.id
    LEFT JOIN face k INDEXED BY idx_face_key_photo ON k.person_id = p.id AND k.is_key_photo = 1
    LEFT JOIN media_asset km ON km.library_root_id = k.library_root_id AND km.relative_path = k.relative_path
    LEFT JOIN face c ON c.library_root_id = s.cover_library_root_id
        AND c.relative_path = s.cover_relative_path AND c.face_index = s.cover_face_index
    LEFT JOIN media_asset cm ON cm.library_root_id = c.library_root_id AND cm.relative_path = c.relative_path
    ORDER BY p.id
    """

    /// The partial index of the faces that define a person (v73), and the condition it holds:
    /// the user's word (3) or a seed (2), still a face, with a person.
    static let anchorIndexName = "idx_face_anchor"
    static let anchorPredicate = "assignment IN (2, 3) AND is_not_face = 0 AND person_id IS NOT NULL"

    /// Each face on the user's word, of a photo out of the Trash: its person, photo, the
    /// photo's capture time and whether it is a video. The anchor index's own condition is
    /// repeated so the partial index serves it.
    static let userFaces = """
    SELECT f.person_id, f.library_root_id, f.relative_path,
           m.best_capture_local, m.best_kind = 'video'
    FROM face f INDEXED BY \(anchorIndexName)
    JOIN media_asset m ON m.library_root_id = f.library_root_id AND m.relative_path = f.relative_path
    WHERE f.assignment IN (2, 3) AND f.assignment = 3 AND f.is_not_face = 0 AND f.person_id IS NOT NULL
      AND m.trash_path IS NULL AND NOT \(LivePhotoSQL.isPairedMotion("m"))
    """

    /// Whether any stored face is still a face, of a photo out of the Trash.
    static let hasFaces = """
    SELECT EXISTS (
        SELECT 1 FROM face f
        JOIN media_asset m ON m.library_root_id = f.library_root_id AND m.relative_path = f.relative_path
        WHERE f.is_not_face = 0 AND m.trash_path IS NULL
    )
    """
}

/// The columns a face tile is read from, in `SELECT` order, over a face and its photo's row
/// under the aliases the read names (`selectList(face:asset:)`): where the face is, the image
/// it is cut from and the edit that image shows, and when the photo was taken. Every read of a
/// tile — the gallery's covers, a photo's faces, the Person sheet's row — reads these.
nonisolated enum FaceTileColumn: Int, CaseIterable {
    case rootID, path, faceIndex
    case boxX, boxY, boxWidth, boxHeight, frameIndex
    case captureLocal, isVideo, previewPath, renderedRevision, editRecipeJSON, framingJSON, previewEditIsKnown, faceFramesPath

    func sql(face f: String, asset m: String) -> String {
        switch self {
        case .rootID: "\(f).library_root_id"
        case .path: "\(f).relative_path"
        case .faceIndex: "\(f).face_index"
        case .boxX: "\(f).box_x"
        case .boxY: "\(f).box_y"
        case .boxWidth: "\(f).box_width"
        case .boxHeight: "\(f).box_height"
        case .frameIndex: "\(f).frame_index"
        case .captureLocal: "\(m).best_capture_local"
        case .isVideo: "\(m).best_kind = 'video'"
        case .previewPath: "\(m).preview_path"
        case .renderedRevision: "\(m).rendered_revision"
        case .editRecipeJSON: "\(m).edit_recipe_json"
        case .framingJSON: "\(m).framing_json"
        case .previewEditIsKnown: "(\(m).rendered_revision = 0 OR \(m).rendered_revision = \(m).edit_revision)"
        case .faceFramesPath: "\(m).face_frames_path"
        }
    }

    static func selectList(face: String, asset: String) -> String {
        allCases.map { $0.sql(face: face, asset: asset) }.joined(separator: ", ")
    }
}

/// Which stored preview a still has and what its faces are owed, as SQL over `media_asset`
/// (ADR 0047). The stored preview is Otos's rendering when it has one (ADR 0035), else the
/// source's own preview (an Immich preview, ADR 0046 §7).
nonisolated enum PreviewFaceSQL {
    /// The stamp of the source the stored preview was made from: the rendering's, else the
    /// source preview's. NULL when neither is known.
    static let previewSize = "CASE WHEN rendered_source_size IS NOT NULL THEN rendered_source_size ELSE source_products_size END"
    static let previewMTime = "CASE WHEN rendered_source_size IS NOT NULL THEN rendered_source_mtime ELSE source_products_mtime END"

    /// The stored preview's edit is known: revision 0, the unedited photo, or the edit the
    /// row holds now. Otherwise a rendering of the new edit is owed, and its faces wait for
    /// it rather than be read through an edit no longer stored.
    static let previewEditIsKnown = "(rendered_revision = 0 OR rendered_revision = edit_revision)"

    /// A still with a stored preview whose faces were not read from it: their stamp does not
    /// name that preview's source.
    static let owesFaces = """
    preview_path IS NOT NULL
      AND (\(previewSize)) IS NOT NULL
      AND (faces_source_size IS NOT (\(previewSize)) OR faces_source_mtime IS NOT (\(previewMTime)))
    """

    /// A still whose stored preview is still to come: no preview yet, and a rendering or a
    /// source preview still owed. A still rendered without a preview (QuickLook's thumbnail,
    /// a decoder that could not read it) is not waiting: it has no faces Otos can read.
    static let awaitsPreview = """
    preview_path IS NULL
      AND source_products_size IS NULL
      AND (\(EnrichmentClaimGateway.renderingStalenessSQLPredicate()))
    """

    /// A still out of the Trash owed faces from its stored preview: the condition of the
    /// partial index `CatalogSchema.stillOwesFacesIndexName`, which its migration froze. A
    /// query states it as these AND terms, so SQLite reads it from that index.
    static let stillOwesFaces = "kind IN ('image', 'raw') AND trash_path IS NULL AND \(owesFaces)"
    /// A still out of the Trash whose stored preview is still to come; the condition of
    /// `CatalogSchema.stillAwaitsPreviewIndexName`.
    static let stillAwaitsPreview = "kind IN ('image', 'raw') AND trash_path IS NULL AND \(awaitsPreview)"
    /// Such a still whose preview Otos will make or fetch unasked. One its source said it holds
    /// no image of is downloaded and rendered only once it is opened (ADR 0046 §7), so nothing
    /// a count of work left can wait for is coming. Not the index's condition, which is frozen.
    static let stillPreviewIsComing = "\(stillAwaitsPreview) AND source_products_absent = 0"
    /// A video out of the Trash whose frames are not yet read for faces; the condition of
    /// `CatalogSchema.videoOwesFacesIndexName`.
    static let videoOwesFaces = "trash_path IS NULL AND \(EnrichmentClaimGateway.videoFacesStalenessSQLPredicate())"

    /// The preview reader's page of candidates in `rootCount` roots (`CatalogStore.previewFaceCandidates`),
    /// read from the stills-owing index; its arguments are the roots, the cursor's root and
    /// path, and the limit.
    static func candidatesSQL(rootCount: Int) -> String {
        """
        SELECT library_root_id, relative_path, preview_path, rendered_revision, \(EditSQL.recipeColumns()),
               \(previewSize) AS preview_source_size,
               \(previewMTime) AS preview_source_mtime
        FROM media_asset
        WHERE library_root_id IN (\(placeholders(rootCount)))
          AND \(stillOwesFaces)
          AND \(previewEditIsKnown)
          AND (library_root_id, relative_path) > (?, ?)
        ORDER BY library_root_id, relative_path
        LIMIT ?
        """
    }

    /// One still, by its key (binds the root and the path), when it is owed faces by the walk's
    /// rule: a seek of its own row (`CatalogStore.previewFaceCandidates(among:lane:)`).
    static let keyedCandidateSQL = """
    SELECT library_root_id, relative_path, preview_path, rendered_revision, \(EditSQL.recipeColumns()),
           \(previewSize) AS preview_source_size,
           \(previewMTime) AS preview_source_mtime
    FROM media_asset
    WHERE \(AssetKey.exactText())
      AND \(stillOwesFaces)
      AND \(previewEditIsKnown)
    """

    /// What is not yet read for faces in `rootCount` roots (`CatalogStore.uncheckedForFaces`):
    /// the stills owed faces, the stills waiting for a preview, and the videos whose frames
    /// are unread, each counted from its own partial index, named: SQLite would otherwise seek
    /// every video through the stack candidates' index, and every still of a root through the
    /// date order's, which carries the visibility columns these counts test (v55).
    ///
    /// A photo is counted once however many of its identical copies (ADR 0054) are unread:
    /// each copy is read for its faces, and a photo is not yet checked while any present copy
    /// in these roots is not. A row with a present copy (`has_copies`, on the row these counts
    /// already read) is counted only when no copy ranked before it is unread too, asked
    /// through the copy key's index; a row with no copy costs what it did. Its arguments are the
    /// roots, six times.
    static func uncheckedSQL(rootCount: Int) -> String {
        let roots = placeholders(rootCount)
        let visible = """
        library_root_id IN (\(roots))
          AND pending_trash_batch_unix_ms IS NULL
          AND hidden_by_source = 0
          AND awaiting_presence = 0
        """
        let readsVideoFaces = """
        library_root_id IN (
            SELECT id FROM library_root WHERE kind IN (\(LibraryRootKind.sqlLiteralList(\.readsVideoFaces)))
        )
        """
        // Unqualified, each predicate is of the copy the subquery reads.
        let firstUnread = { (unread: String) in
            """
            NOT (media_asset.has_copies = 1 AND EXISTS (
                SELECT 1 FROM media_asset AS copy INDEXED BY \(PhotoCopySQL.indexName)
                WHERE \(PhotoCopySQL.isCopy("copy", of: "media_asset"))
                  AND \(CatalogVisibilitySQL.isPresent("copy"))
                  AND copy.library_root_id IN (\(roots))
                  AND (\(CatalogSchema.copyRank("copy"))) < (\(CatalogSchema.copyRank("media_asset")))
                  AND (\(unread))
            ))
            """
        }
        let stillUnread = firstUnread("(\(stillOwesFaces)) OR (\(stillPreviewIsComing))")
        return """
        SELECT
            (SELECT COUNT(*) FROM media_asset INDEXED BY \(CatalogSchema.stillOwesFacesIndexName)
                WHERE \(visible) AND \(stillOwesFaces) AND \(stillUnread)),
            (SELECT COUNT(*) FROM media_asset INDEXED BY \(CatalogSchema.stillAwaitsPreviewIndexName)
                WHERE \(visible) AND \(stillPreviewIsComing) AND \(stillUnread)),
            (SELECT COUNT(*) FROM media_asset INDEXED BY \(CatalogSchema.videoOwesFacesIndexName)
                WHERE \(visible) AND \(videoOwesFaces) AND \(readsVideoFaces)
                AND NOT \(LivePhotoSQL.isPairedMotion("media_asset"))
                AND \(firstUnread("(\(videoOwesFaces)) AND \(readsVideoFaces)")))
        """
    }

    /// How many times `uncheckedSQL` binds its roots.
    static let uncheckedRootBindings = 6

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ", ")
    }
}

/// The faces read from one candidate's preview; none when it decoded and held no face, which is
/// recorded so the row is not offered again until a new preview arrives.
nonisolated struct PreviewFaceResult: Equatable, Sendable {
    let candidate: PreviewFaceCandidate
    let faces: EnrichedFaces
}
