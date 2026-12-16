import CoreGraphics
import CryptoKit
import Foundation

// People models (ADR 0047, `docs/design/people.md`)
//
// What the store reads for People in one transaction (`PeopleSnapshot`), what assignment
// writes back (`FaceAssignmentPlan`), what `PeopleAssignment` publishes (`CatalogPeopleState`)
// and answers about selected photos (`SelectionFaces`), and the user's acts on faces and
// people (`PeopleAct`) with the record that undoes one (`PeopleRestore`). Values only: the
// store writes, the owner derives, and the views render these.

/// One face as a tile shows it: where it is in its photo and the stored image it is cut from:
/// a still's preview (ADR 0035), or the frame of a video it was read in (ADR 0047).
nonisolated struct FaceTile: Hashable, Sendable, Identifiable {
    let id: FaceID
    /// Fractions of the upright photo, or of a video's frame, top-left origin.
    let box: CGRect
    /// Nil before a preview is made, and while the one stored shows an edit no longer saved:
    /// its rendering of the new edit is owed, and the tile waits for it rather than cut
    /// through an edit it cannot know. Nil for a video's face kept from an earlier reading,
    /// whose frame the new reading replaced.
    let preview: FacePreview?
    /// The photo's local capture time (`CaptureLocalTime.seconds`); nil when the photo has
    /// no date. Its UTC day is the day the photo was taken, the same day a birthday names.
    let captureSeconds: Double?
    /// The face was read in one frame of a video: its box belongs to that frame, so it is
    /// never outlined on the video, and a video's face is no person's key photo (ADR 0047).
    var isInVideo = false

    var captureLocalTime: CaptureLocalTime? {
        captureSeconds.map(CaptureLocalTime.init(seconds:))
    }

    /// Capture order, newest first; faces with no date last, then by photo and place.
    static func newestFirst(_ lhs: FaceTile, _ rhs: FaceTile) -> Bool {
        switch (lhs.captureSeconds, rhs.captureSeconds) {
        case let (left?, right?) where left != right:
            left > right
        case (.some, nil):
            true
        case (nil, .some):
            false
        default:
            FaceAssignmentPolicy.pathOrder(lhs.id, rhs.id)
        }
    }
}

/// A stored image a face is cut from and the edit it shows (`.neutral` for the unedited
/// photo and for a video's frame): the face box, a fraction of the upright photo, is carried
/// through that edit onto the image.
nonisolated struct FacePreview: Hashable, Sendable {
    /// The file's name in the derived-image directory: a still's preview, or a video's face
    /// frames.
    let name: String
    let recipe: EditRecipe
    /// Which image of the file: 0 for a preview, the frame for a video's face frames.
    let image: Int

    init(name: String, recipe: EditRecipe, image: Int = 0) {
        self.name = name
        self.recipe = recipe
        self.image = image
    }
}

/// The faces of a People snapshot, held as columns (ADR 0047, "The kernel and its memory"):
/// each face is a few numbers in flat arrays, and its photo a position in one table of the
/// photos' IDs, each held once per run of its faces, so 103k faces are a handful of arrays,
/// never an array, a dictionary entry or a path string per face. The faces of a photo come
/// together in every read (the catalog's order), so a photo is held once with no lookup to find
/// it. A face read from it (`subscript`) is a value made on the spot, whose ID shares its
/// photo's strings with the table.
nonisolated struct PeopleFaces: RandomAccessCollection, Equatable, Sendable {
    /// Each photo with a face, once per run of its faces.
    private var photos: [MediaAssetID] = []
    private var photo: [Int32] = []
    private var index: [Int32] = []
    /// The capture time; NaN for none.
    private var capture: [Double] = []
    /// The vector's number; 0, which no vector row has, for a person tag.
    private var vector: [Int64] = []
    /// `FaceAssignmentColumn`, with `videoFlag` set for a face read in a video.
    private var kind: [UInt8] = []
    /// The person; 0 for none.
    private var person: [Int64] = []
    /// The stored likeness; NaN for none.
    private var likeness: [Float] = []
    /// The few faces the user said are not someone, by position.
    private var rejected: [Int32: Set<PersonID>] = [:]

    private static let videoFlag: UInt8 = 0x80

    init() {}

    init(_ faces: some Sequence<PeopleSnapshot.Face>) {
        for face in faces {
            append(face)
        }
    }

    /// The faces a read collected (`MappedArrayBuilder`), each column made at its length once:
    /// no column outgrows a buffer while a library-scale snapshot is read.
    /// Those `isIncluded` keeps; room is made for all of them.
    init(
        collected faces: borrowing MappedArrayBuilder<PeopleSnapshot.Face>,
        where isIncluded: (PeopleSnapshot.Face) -> Bool = { _ in true }
    ) {
        reserveCapacity(faces.count)
        faces.withElements { faces in
            for face in faces where isIncluded(face) {
                append(face)
            }
        }
    }

    /// Room for `count` faces in every column; the photo table holds at most one per face.
    mutating func reserveCapacity(_ count: Int) {
        photos.reserveCapacity(count)
        photo.reserveCapacity(count)
        index.reserveCapacity(count)
        capture.reserveCapacity(count)
        vector.reserveCapacity(count)
        kind.reserveCapacity(count)
        person.reserveCapacity(count)
        likeness.reserveCapacity(count)
    }

    var startIndex: Int {
        0
    }

    var endIndex: Int {
        photo.count
    }

    subscript(position: Int) -> PeopleSnapshot.Face {
        let row = kind[position]
        let id = person[position]
        let assignment: FaceAssignment = switch FaceAssignmentColumn(rawValue: Int(row & ~Self.videoFlag)) {
        case .model: .model(PersonID(rawValue: id))
        case .seed: .seed(PersonID(rawValue: id))
        case .user: .user(PersonID(rawValue: id))
        case .held: .held
        case .open, nil: .open
        }
        let seconds = capture[position]
        let stored = likeness[position]
        return PeopleSnapshot.Face(
            id: FaceID(asset: photos[Int(photo[position])], index: Int(index[position])),
            captureSeconds: seconds.isNaN ? nil : seconds,
            vector: vector[position] == 0 ? nil : vector[position],
            assignment: assignment,
            rejected: rejected[Int32(position)] ?? [],
            isInVideo: row & Self.videoFlag != 0,
            likeness: stored.isNaN ? nil : stored
        )
    }

    /// Appends `face`; the photo of the face before it is not held again.
    mutating func append(_ face: PeopleSnapshot.Face) {
        let asset = face.id.asset
        if photos.last != asset {
            photos.append(asset)
        }
        let place = Int32(photos.count - 1)
        if !face.rejected.isEmpty {
            rejected[Int32(photo.count)] = face.rejected
        }
        photo.append(place)
        index.append(Int32(face.id.index))
        capture.append(face.captureSeconds ?? .nan)
        vector.append(face.vector ?? 0)
        kind.append(UInt8(FaceAssignmentColumn(face.assignment).rawValue) | (face.isInVideo ? Self.videoFlag : 0))
        person.append(face.assignment.person?.rawValue ?? 0)
        likeness.append(face.likeness ?? .nan)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.elementsEqual(rhs)
    }
}

/// Everything assignment reads from the catalog, in one transaction: who the faces are, never
/// their tiles, which the surfaces read by key, nor their vectors, which `FaceVectors` holds,
/// read apart. The snapshot is assignment's alone: nothing a surface paints waits for it.
nonisolated struct PeopleSnapshot: Sendable, Equatable {
    nonisolated struct Person: Sendable, Equatable {
        let id: PersonID
        let name: String?
        let birthday: PersonBirthday?
        var isHidden = false
        var isFavorite = false
    }

    /// One stored face as assignment reads it: where it is, when its photo was taken, the
    /// number of its vector's row (`FaceEmbeddingSQL`), and what the user decided.
    nonisolated struct Face: Sendable, Equatable {
        let id: FaceID
        /// The photo's local capture time (`CaptureLocalTime.seconds`); nil without a date.
        let captureSeconds: Double?
        /// Nil for a person tag, which has none (`FaceID.isTag`).
        let vector: Int64?
        let assignment: FaceAssignment
        /// People the user said this face is not (Remove Name).
        let rejected: Set<PersonID>
        /// The face was read in a frame of a video.
        var isInVideo = false
        /// How like its person the catalog stores the face to be (`FaceAssignmentResult.likeness`).
        var likeness: Float?

        /// The face as assignment compares it, with its vector; nil when the vector is not
        /// held or holds no embedding, and for a person tag, which assignment never compares.
        func fact(with vectors: FaceVectors) -> FaceFact? {
            vector.flatMap(vectors.vector).map {
                FaceFact(id: id, captureSeconds: captureSeconds, vector: $0, assignment: assignment, rejected: rejected)
            }
        }
    }

    /// Every face of a photo still in the catalog and out of the Trash, in reading order;
    /// none the user marked as not a face.
    private(set) var faces: PeopleFaces
    /// The largest vector number in the catalog when the snapshot was read: every vector at or
    /// below it that no face here names is gone; one above it is a newer reading.
    var vectorHorizon: Int64 = 0
    /// The vectors of the faces the catalog holds that People leaves out
    /// (`PeopleFaceColumn.isSetAside`), by photo. Such a face can come back with the same
    /// vector, so the vectors held for People (`heldVectors`) keep these too.
    var setAsideVectors: [MediaAssetID: [Int64]] = [:]
    /// In creation order.
    let people: [Person]
    /// Each person's key photo, where the user chose one.
    var keyPhotos: [PersonID: FaceID] = [:]
    /// The gallery facts the catalog stores for each person (`PersonGalleryFacts`), read in
    /// the same transaction, so a pass writes only the people whose facts it changes.
    var galleryFacts: [PersonID: PersonGalleryFacts] = [:]
    /// Each file that is one of several of a photo mapped to the file that stands for it
    /// (`photos(stackKeys:copies:)`), so a person's photo count counts the photo once. A file
    /// absent from it stands for itself.
    var photoOf: [MediaAssetID: MediaAssetID] = [:]
    /// The present identical copies (ADR 0054) of each photo one of whose files holds a face,
    /// each group in the order copies are shown in (`ranked`).
    var copies: [[MediaAssetID]] = []
    /// Each cataloged root's row ID, as the read found them: the faces' order is by root row,
    /// path and place, as the catalog's own order gives them.
    var rootOrder: [LibraryRootPath: Int64] = [:]

    /// Whether the photo `lhs` comes before `rhs` in the faces' order: by root row, then by
    /// path as SQLite's binary collation compares it (the bytes of its UTF-8), read from the
    /// identity table without a string (`MediaAssetID.relativePathBytesPrecede`).
    static func isBefore(_ lhs: (rootID: Int64, photo: MediaAssetID), _ rhs: (rootID: Int64, photo: MediaAssetID)) -> Bool {
        if lhs.rootID != rhs.rootID {
            return lhs.rootID < rhs.rootID
        }
        return lhs.photo.relativePathBytesPrecede(rhs.photo)
    }

    /// This snapshot with the faces of `photos` replaced by `partial`'s, a read of only those
    /// photos (`CatalogStore.peopleSnapshot(of:)`): their faces, likenesses, copies and the
    /// vectors they set aside; and the people, their stored gallery facts, the key photos and
    /// the vector horizon, which `partial` read whole. The faces stay in the order a whole read
    /// gives them, so the hash of what assignment reads is the one a whole read would give
    /// (`AssignmentInputs`).
    ///
    /// `partial` holds no stacks: a change that moves one is read whole
    /// (`PeopleAssignment.incrementalInputs`), so the stacks held here stand, and the copies it
    /// read stand for a photo through them, as in a whole read. The file that is shown keeps
    /// its stack's entry there (`photos(stackKeys:copies:)`), so this snapshot's `photoOf`
    /// answers for it.
    func replacing(_ photos: Set<MediaAssetID>, with partial: PeopleSnapshot) -> PeopleSnapshot {
        let order = partial.rootOrder
        func before(_ lhs: Face, _ rhs: Face) -> Bool {
            let left = (rootID: order[lhs.id.asset.libraryRootPath] ?? .max, photo: lhs.id.asset)
            let right = (rootID: order[rhs.id.asset.libraryRootPath] ?? .max, photo: rhs.id.asset)
            if left.rootID == right.rootID, !left.photo.relativePathBytesPrecede(right.photo),
               !right.photo.relativePathBytesPrecede(left.photo)
            {
                return lhs.id.index < rhs.id.index
            }
            return Self.isBefore(left, right)
        }
        var merged = PeopleFaces()
        merged.reserveCapacity(faces.count + partial.faces.count)
        var kept = faces.lazy.filter { !photos.contains($0.id.asset) }.makeIterator()
        var read = partial.faces.makeIterator()
        var nextKept = kept.next()
        var nextRead = read.next()
        while nextKept != nil || nextRead != nil {
            if let face = nextKept, nextRead.map({ before(face, $0) }) ?? true {
                merged.append(face)
                nextKept = kept.next()
            } else if let face = nextRead {
                merged.append(face)
                nextRead = read.next()
            }
        }
        var next = PeopleSnapshot(
            faces: merged,
            people: partial.people,
            keyPhotos: partial.keyPhotos,
            galleryFacts: partial.galleryFacts,
            photoOf: Self.photos(stackKeys: photoOf, copies: partial.copies),
            copies: copies.filter { photos.isDisjoint(with: $0) } + partial.copies,
            rootOrder: order
        )
        next.vectorHorizon = partial.vectorHorizon
        next.setAsideVectors = setAsideVectors.filter { !photos.contains($0.key) }
            .merging(partial.setAsideVectors) { _, new in new }
        return next
    }

    /// One present identical copy of a photo with a face, with what ranks it among its copies.
    nonisolated struct Copy: Sendable {
        let asset: MediaAssetID
        let rootID: Int64
        let isAccount: Bool
    }

    /// Each group of copies in the order the shown copy is chosen by (ADR 0054): a library's
    /// before an account's, then by root and path.
    static func ranked(_ copies: [[Copy]]) -> [[MediaAssetID]] {
        copies.map { group in
            group.sorted { lhs, rhs in
                if lhs.isAccount != rhs.isAccount {
                    return !lhs.isAccount
                }
                return (lhs.rootID, lhs.asset.relativePath.rawValue) < (rhs.rootID, rhs.asset.relativePath.rawValue)
            }.map(\.asset)
        }
    }

    /// The file each file with faces stands for, where it is not itself:
    /// - identical copies (ADR 0054) — each group of `copies`, in the order copies are shown
    ///   in (`ranked`) — are one photo, which the first of them stands for;
    /// - the files of a stack (ADR 0052) — a RAW and its JPEG — are one photo, which the
    ///   stack's key stands for, reached through the copy.
    static func photos(stackKeys: [MediaAssetID: MediaAssetID], copies: [[MediaAssetID]]) -> [MediaAssetID: MediaAssetID] {
        var photoOf = stackKeys
        for group in copies where group.count > 1 {
            let photo = stackKeys[group[0]] ?? group[0]
            for copy in group.dropFirst() {
                photoOf[copy] = photo
            }
        }
        return photoOf
    }

    /// Whether the user has said nothing about `person`: no name, birthday, favourite,
    /// hidden mark or key photo. A person Otos found and the user never touched is forgotten
    /// with their last face, and their seeds lapse when their group no longer stands.
    func isBare(_ person: Person) -> Bool {
        person.name == nil && person.birthday == nil && !person.isHidden && !person.isFavorite
            && keyPhotos[person.id] == nil
    }

    /// The people as assignment reads them.
    var personFacts: [PersonFact] {
        people.map { PersonFact(id: $0.id, birthdaySeconds: $0.birthday?.seconds, isBare: isBare($0)) }
    }

    /// The faces as assignment reads them, each with its vector; a face whose vector is not
    /// held, or holds no embedding, is left out, and so is every person tag.
    func facts(with vectors: FaceVectors) -> [FaceFact] {
        faces.compactMap { $0.fact(with: vectors) }
    }

    /// The people tagged in each photo with a tag (ADR 0047, "Person tags"): each is in that
    /// photo, so assignment gives them no other face of it.
    var taggedPeople: [MediaAssetID: Set<PersonID>] {
        var tagged: [MediaAssetID: Set<PersonID>] = [:]
        for face in faces where face.id.isTag {
            if let person = face.assignment.person {
                tagged[face.id.asset, default: []].insert(person)
            }
        }
        return tagged
    }

    /// The vector numbers the faces name.
    var vectors: Set<Int64> {
        Set(faces.compactMap(\.vector))
    }

    /// The vectors People holds for this snapshot: its faces' and the ones it sets aside, every
    /// vector of a face the catalog still stores. Only a vector no stored face names is gone.
    var heldVectors: Set<Int64> {
        vectors.union(setAsideVectors.values.joined())
    }

    /// This snapshot with only the faces among `ids`.
    func keeping(_ ids: Set<FaceID>) -> PeopleSnapshot {
        var kept = self
        kept.faces = PeopleFaces(faces.filter { ids.contains($0.id) })
        return kept
    }

    /// Each person's gallery facts, computed from scratch from this snapshot: every face with
    /// them, whoever gave it; the photos and videos those faces are in, a photo's copies and a
    /// stack's files counted once (`photoOf`); and the newest of the faces, the cover where
    /// the user chose no key photo. A person with no face has no photos and no newest face. What `PeopleAssignment`
    /// writes (`CatalogStore.writePeopleGalleryFacts`), and what the stored facts are tested
    /// against.
    var computedGalleryFacts: [PersonID: PersonGalleryFacts] {
        var items: [PersonID: [MediaAssetID: Bool]] = [:]
        var newest: [PersonID: Face] = [:]
        for face in faces {
            guard let person = face.assignment.person else { continue }
            items[person, default: [:]][photoOf[face.id.asset] ?? face.id.asset] = face.isInVideo
            // A tag counts for its person's photos but is no face to show them by.
            if !face.id.isTag, newest[person].map({ Self.isNewer(face, than: $0) }) ?? true {
                newest[person] = face
            }
        }
        var facts: [PersonID: PersonGalleryFacts] = [:]
        for person in people {
            facts[person.id] = PersonGalleryFacts(
                media: MediaCount(items: (items[person.id] ?? [:]).map { ($0.key, $0.value) }),
                newestFace: newest[person.id]?.id
            )
        }
        return facts
    }

    /// Capture order, newest first; faces with no date last, then by photo and place.
    static func isNewer(_ lhs: Face, than rhs: Face) -> Bool {
        switch (lhs.captureSeconds, rhs.captureSeconds) {
        case let (left?, right?) where left != right:
            left > right
        case (.some, nil):
            true
        case (nil, .some):
            false
        default:
            FaceAssignmentPolicy.pathOrder(lhs.id, rhs.id)
        }
    }
}

/// What the catalog stores of one person for the People gallery (`person_summary`, v73): the
/// photos and videos holding a face of theirs, each photo once, and their newest face, which is
/// the cover unless the user chose a key photo. `PeopleAssignment` computes them from its read
/// and writes the ones that changed, so the gallery paints from a read of the people alone
/// (ADR 0047, "What the People UI reads").
nonisolated struct PersonGalleryFacts: Hashable, Sendable {
    let media: MediaCount
    /// Nil while the face it named is gone (its row was deleted) until the next pass.
    let newestFace: FaceID?
}

/// What assignment reads of a People snapshot, hashed (ADR 0047): equal inputs give an equal
/// assignment, so a catalog whose stored guesses are assignment's output on these inputs owes
/// none. The catalog keeps the hash it settled on (`CatalogStore.recordSettledPeopleAssignment`),
/// so a launch with nothing changed assigns nothing.
///
/// It hashes every fact `FaceAssignmentPolicy.assign` reads, and only those: each face's
/// identity, vector number (a new reading is a new number, so a changed embedding is a
/// changed input), capture time, rejections, the file that stands for its photo and its anchor
/// (the user's word, a seed, held, or Otos's to decide: a guess's person is assignment's
/// output, never its input); each person's id, birthday and whether the user said anything
/// about them; and the policy's constants with `FaceAssignmentPolicy.revision`, so a build that
/// assigns differently assigns again. Names, covers, tiles and stored likenesses are not
/// inputs.
nonisolated struct AssignmentInputs: Equatable, Sendable {
    let digest: Data

    init(digest: Data) {
        self.digest = digest
    }

    /// The digest's first bytes, which a pass logs: passes that assign again and again with
    /// nothing new to give anyone show whether their inputs move or come back.
    var logged: String {
        digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    init(_ read: PeopleSnapshot) {
        var hasher = SHA256()
        func add(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: Int64(value).littleEndian) { hasher.update(bufferPointer: $0) }
        }
        func add(_ value: Double?) {
            withUnsafeBytes(of: (value?.bitPattern ?? UInt64.max).littleEndian) { hasher.update(bufferPointer: $0) }
        }
        func add(_ text: String) {
            let bytes = Data(text.utf8)
            add(bytes.count)
            hasher.update(data: bytes)
        }
        func add(_ asset: MediaAssetID) {
            add(asset.libraryRootPath.rawValue)
            add(asset.relativePath.rawValue)
        }
        add(FaceAssignmentPolicy.revision)
        for constant in FaceAssignmentPolicy.constants {
            add(constant)
        }
        add(read.faces.count)
        for face in read.faces {
            add(face.id.asset)
            add(read.photoOf[face.id.asset] ?? face.id.asset)
            add(face.id.index)
            add(face.vector ?? 0)
            add(face.captureSeconds)
            switch face.assignment {
            case .open, .model: add(0)
            case let .seed(person): add(1)
                add(person.rawValue)
            case let .user(person): add(2)
                add(person.rawValue)
            case .held: add(3)
            }
            add(face.rejected.count)
            for person in face.rejected.sorted() {
                add(person.rawValue)
            }
        }
        let people = read.personFacts
        add(people.count)
        for person in people {
            add(person.id.rawValue)
            add(person.birthdaySeconds)
            add(person.isBare ? 1 : 0)
        }
        digest = Data(hasher.finalize())
    }
}

/// What one assignment changes in the catalog: only what differs from the snapshot it was
/// computed from. The store writes each guess only where the face is still Otos's to decide,
/// so an act the user made meanwhile always wins.
nonisolated struct FaceAssignmentPlan: Sendable, Equatable {
    nonisolated struct Guess: Sendable, Equatable {
        let face: FaceID
        /// Nil takes the face's guess away.
        let person: FaceAssignmentResult.Person?
    }

    var guesses: [Guess] = []
    /// New people, each with its seed faces.
    var newPeople: [[FaceID]] = []
    /// Faces whose stored likeness changes; nil clears it.
    var likeness: [FaceID: Float?] = [:]
    /// People Otos found who had a face and now have none; each is deleted if, when written,
    /// it still has none and the user has said nothing about them.
    var emptied: [PersonID] = []
    /// Seeds whose group no longer stands, with the person each was a seed of: each loses its
    /// person if, when written, it is still that person's seed. Written before the guesses
    /// and new people, which may give it out again.
    var lapsedSeeds: [FaceID: PersonID] = [:]

    var isEmpty: Bool {
        guesses.isEmpty && newPeople.isEmpty && likeness.isEmpty && emptied.isEmpty && lapsedSeeds.isEmpty
    }

    /// The photos whose faces the plan writes.
    var photos: Set<MediaAssetID> {
        var photos = Set(guesses.map(\.face.asset))
        photos.formUnion(newPeople.joined().map(\.asset))
        photos.formUnion(likeness.keys.map(\.asset))
        photos.formUnion(lapsedSeeds.keys.map(\.asset))
        return photos
    }

    /// How far a likeness must move to be a change. Accelerate's matrix product rounds
    /// differently from process to process: on the reference library's 89,474 faces, likenesses read by
    /// the same code in two processes differed by up to 4.8e-7. Writing such a wobble would
    /// make every assignment change the catalog, and the change starts the next assignment,
    /// so People would never settle. Likeness only orders a person's photos.
    static let likenessPrecision: Float = 1e-5

    /// Whether a face's likeness changed: it appeared, went, or moved past
    /// `likenessPrecision`.
    static func likenessMoved(from stored: Float?, to computed: Float?) -> Bool {
        switch (stored, computed) {
        case let (stored?, computed?): abs(stored - computed) > likenessPrecision
        case (nil, nil): false
        default: true
        }
    }

    /// What one assignment of `snapshot`'s faces — `facts`, the same faces with their vectors —
    /// changes: the policy's result, as changes to the snapshot. The one path from a snapshot
    /// to what `CatalogStore.applyAssignment` writes, which People and the accuracy harness
    /// both take.
    /// A face of the snapshot missing from `facts` (its vector not yet read) is left as it is
    /// stored: assignment did not see it, so the plan neither guesses nor clears it.
    /// A person tag is never among `facts`, and is seen as it is stored: it is the user's
    /// word, and keeps its person out of the rest of its photo (`PeopleSnapshot.taggedPeople`).
    static func assignment(of snapshot: PeopleSnapshot, facts: [FaceFact]) -> FaceAssignmentPlan {
        let tags = snapshot.faces.lazy.filter(\.id.isTag).map(\.id)
        let seen = facts.count + tags.count == snapshot.faces.count
            ? snapshot : snapshot.keeping(Set(facts.map(\.id)).union(tags))
        return changes(from: seen, to: FaceAssignmentPolicy.assign(
            faces: facts, people: snapshot.personFacts, photoOf: snapshot.photoOf, tagged: snapshot.taggedPeople
        ))
    }

    /// The changes that take the snapshot to `result`.
    static func changes(from snapshot: PeopleSnapshot, to result: FaceAssignmentResult) -> FaceAssignmentPlan {
        var plan = FaceAssignmentPlan()
        plan.newPeople = result.newPeople
        let seeded = Set(result.newPeople.joined())
        var keeps: Set<PersonID> = []
        for face in snapshot.faces {
            let computed = result.likeness[face.id]
            if Self.likenessMoved(from: face.likeness, to: computed) {
                plan.likeness[face.id] = .some(computed)
            }
            let lapsed = result.lapsedSeeds.contains(face.id)
            if lapsed, let person = face.assignment.person {
                plan.lapsedSeeds[face.id] = person
            }
            guard !seeded.contains(face.id) else { continue }
            let target = result.guesses[face.id]
            let kept: FaceAssignmentResult.Person?
            if lapsed {
                kept = target
                if target != nil {
                    plan.guesses.append(Guess(face: face.id, person: target))
                }
            } else if face.assignment.isGuessable {
                kept = target
                if face.assignment.person.map(FaceAssignmentResult.Person.existing) != target {
                    plan.guesses.append(Guess(face: face.id, person: target))
                }
            } else {
                kept = face.assignment.person.map(FaceAssignmentResult.Person.existing)
            }
            if case let .existing(person) = kept {
                keeps.insert(person)
            }
        }
        let held = Set(snapshot.faces.compactMap(\.assignment.person))
        plan.emptied = snapshot.people.filter { snapshot.isBare($0) && held.contains($0.id) && !keeps.contains($0.id) }.map(\.id)
        return plan
    }
}

/// One face the user gave a person, as the hard rules read it: the photo it is in, whether
/// that is a video, and when it was taken.
nonisolated struct PersonAnchor: Hashable, Sendable {
    let photo: MediaAssetID
    let isInVideo: Bool
    /// The photo's local capture time; nil when it has no date.
    let captureSeconds: Double?
}

/// A person in the People gallery.
nonisolated struct PersonSummary: Hashable, Sendable, Identifiable {
    let id: PersonID
    let name: String?
    let birthday: PersonBirthday?
    let isHidden: Bool
    let isFavorite: Bool
    /// The photos and videos holding a face of this person; a stack counts once.
    let media: MediaCount
    /// The key photo the user chose, else the newest face.
    let cover: FaceTile?
    /// The faces the user gave this person, newest first: the facts the hard rules hold
    /// them to.
    let userFaces: [PersonAnchor]

    /// How many of a person's faces the Person sheet shows, newest first and one per photo
    /// (`CatalogStore.newestFaces(of:limit:)`).
    static let newestFaceCount = 8

    /// The capture time of the oldest face the user gave this person; nil when none has a
    /// date. `userFaces` is newest first with the undated last, so it is the last dated one.
    var oldestUserCapture: Double? {
        userFaces.last { $0.captureSeconds != nil }?.captureSeconds
    }

    /// What the person is called where only text fits; a person without a name is
    /// `Unnamed Person`, which no one is called. Where a control fits, a person without a
    /// name shows `Add Name…` instead (`FaceActTitle.addName`).
    var displayName: String {
        Self.displayName(name)
    }

    static func displayName(_ name: String?) -> String {
        name ?? "Unnamed Person"
    }
}

/// Where a face's outline sits on its photo as shown. A face box is a fraction of the upright
/// photo from its top-left corner; the photo is shown through its saved edit's crop and
/// straighten, so the box is carried through them.
nonisolated enum FaceOutline {
    /// Nil when the photo has an edit but its upright size is unknown: the outline is not
    /// drawn rather than drawn in the wrong place.
    static func onEditedPhoto(_ box: CGRect, recipe: EditRecipe?, upright: CGSize?) -> CGRect? {
        guard let recipe else { return box }
        guard let upright, upright.width > 0, upright.height > 0 else { return nil }
        return EditGeometry(recipe: recipe, developedSize: upright).editedRect(ofDevelopedFraction: box)
    }

    /// The outlines, fractions of `frame` from its top-left corner, as one path of rounded
    /// rectangles in a top-left-origin space.
    static func path(_ outlines: [CGRect], in frame: CGRect) -> CGPath {
        let path = CGMutablePath()
        for rect in outlines {
            let box = CGRect(
                x: frame.minX + rect.minX * frame.width, y: frame.minY + rect.minY * frame.height,
                width: rect.width * frame.width, height: rect.height * frame.height
            )
            path.addRoundedRect(in: box, cornerWidth: 4, cornerHeight: 4)
        }
        return path
    }
}

/// The face acts' words, the same on the photo menus, the Info pane and the undo stack
/// (DES-113, `docs/design/people.md`). An act is a verb phrase, and a list of people sits
/// under the words its items complete (HIG Menus: `Sort by ▸ Date`), so `Change to ▸ Sam`
/// reads as the act it is.
nonisolated enum FaceActTitle {
    /// A named person's faces, given to someone else.
    static let changeTo = "Change to"
    /// Unidentified faces, given a person.
    static let assignTo = "Assign to"
    static let someoneElse = "Someone Else…"
    /// An unnamed person, named as a whole.
    static let nameThisPerson = "Name This Person"
    static let newName = "New Name…"
    static let addName = "Add Name…"
    /// An unnamed person's faces, in that person's own photos, are not theirs.
    static let notTheSamePerson = "Not the Same Person"
    static let notAFace = "This Is Not a Face"
    /// A click on the photo says who is there (ADR 0047, "Person tags").
    static let tagPerson = "Tag Person"
    static let removeTag = "Remove Tag"

    static func tag(_ name: String) -> String {
        "Tag \(name)"
    }

    static func notPerson(_ name: String) -> String {
        "This Is Not \(name)"
    }

    static func makeKeyPhoto(_ name: String) -> String {
        "Make Key Photo for \(name)"
    }

    /// The undo stack's name for giving faces a person, or naming one: `Name 3 Photos`,
    /// `Name 4 Photos & Videos`.
    static func name(_ media: MediaCount) -> String {
        "Name \(media.title)"
    }
}

/// What the People gallery's read gives (`CatalogStore.peopleGallery`, ADR 0047, "What the
/// People UI reads"): every person row with the gallery facts People stored for them and the
/// tile of their cover, the faces that define each person, the unchecked tally, and whether
/// any face is stored. A read of the people and their anchors, never of every face.
nonisolated struct PeopleGalleryRead: Equatable, Sendable {
    nonisolated struct Person: Equatable, Sendable {
        let id: PersonID
        let name: String?
        let birthday: PersonBirthday?
        var isHidden = false
        var isFavorite = false
        /// Nil until People has written this person's facts.
        var facts: PersonGalleryFacts?
        /// The key photo the user chose, while its face still counts (out of the Trash, still
        /// a face).
        var keyPhoto: FaceTile?
        /// The tile of `facts.newestFace`.
        var newest: FaceTile?

        /// Whether the user has said nothing about this person (`PeopleSnapshot.isBare`).
        var isBare: Bool {
            name == nil && birthday == nil && !isHidden && !isFavorite && keyPhoto == nil
        }
    }

    /// One face the user gave a person.
    nonisolated struct UserFace: Equatable, Sendable {
        let person: PersonID
        let face: PersonAnchor
    }

    var people: [Person]
    var userFaces: [UserFace] = []
    var unchecked = MediaCount()
    var hasFaces = false
}

/// What the People gallery shows and every surface reads of the people (ADR 0047): the
/// people in gallery order with everything their surfaces look up already derived — everyone
/// visible and the hidden people in gallery order, the names the sheet suggests, and each
/// person's place by ID, so no surface walks the people to find one — and the tally of photos
/// and videos not yet checked. Built off the main actor from one `PeopleGalleryRead`.
nonisolated struct CatalogPeopleState: Equatable, Sendable {
    /// The gallery's order: favourites first, then most photos, then the name in the locale's
    /// order; the hidden people after everyone else, in the same order.
    let people: [PersonSummary]
    /// Everyone not hidden, in gallery order: the people every surface but the gallery offers.
    let visiblePeople: [PersonSummary]
    /// The hidden people, in gallery order: the gallery's `Hidden` section.
    let hiddenPeople: [PersonSummary]
    /// The visible people's names, in gallery order: what the Person sheet suggests.
    let visibleNames: [String]
    /// Each person's index in `people`.
    private let positions: [PersonID: Int]
    var unchecked: MediaCount
    /// Whether any face is stored that is still a face, out of the Trash.
    let hasFaces: Bool
    /// The People request the read covers: a People act the window holds is shown by every
    /// state that covers the request its write asked for (ADR 0032 rule 2).
    var covers: UInt64

    init(people: [PersonSummary], unchecked: MediaCount, hasFaces: Bool, covers: UInt64 = 0) {
        self.people = people
        visiblePeople = people.filter { !$0.isHidden }
        hiddenPeople = people.filter(\.isHidden)
        visibleNames = visiblePeople.compactMap(\.name)
        positions = Dictionary(uniqueKeysWithValues: people.enumerated().map { ($1.id, $0) })
        self.unchecked = unchecked
        self.hasFaces = hasFaces
        self.covers = covers
    }

    /// The gallery `read` gives: a person People has not yet written facts for is not known
    /// yet and is left out, and so is a person with no face the user said nothing about (a
    /// person Otos found is gone with their last face). The cover is the key photo, else the
    /// newest face.
    init(gallery read: PeopleGalleryRead, covers: UInt64 = 0) {
        var userFaces: [PersonID: [PersonAnchor]] = [:]
        for given in read.userFaces {
            userFaces[given.person, default: []].append(given.face)
        }
        let people = read.people.compactMap { person -> PersonSummary? in
            guard let facts = person.facts, facts.media.total > 0 || !person.isBare else { return nil }
            return PersonSummary(
                id: person.id,
                name: person.name,
                birthday: person.birthday,
                isHidden: person.isHidden,
                isFavorite: person.isFavorite,
                media: facts.media,
                cover: person.keyPhoto ?? person.newest,
                userFaces: (userFaces[person.id] ?? []).sorted(by: Self.newestFirst)
            )
        }.sorted(by: Self.galleryOrder)
        self.init(people: people, unchecked: read.unchecked, hasFaces: read.hasFaces, covers: covers)
    }

    /// The derived lists are functions of `people`, so they are not compared again.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hasFaces == rhs.hasFaces && lhs.unchecked == rhs.unchecked && lhs.people == rhs.people
            && lhs.covers == rhs.covers
    }

    static let empty = CatalogPeopleState(people: [], unchecked: MediaCount(), hasFaces: false)

    static func galleryOrder(_ lhs: PersonSummary, _ rhs: PersonSummary) -> Bool {
        if lhs.isHidden != rhs.isHidden {
            return !lhs.isHidden
        }
        if lhs.isFavorite != rhs.isFavorite {
            return lhs.isFavorite
        }
        // Every named person before every unnamed one, then most photos,
        // then by name.
        if (lhs.name == nil) != (rhs.name == nil) {
            return lhs.name != nil
        }
        if lhs.media.total != rhs.media.total {
            return lhs.media.total > rhs.media.total
        }
        let order = lhs.displayName.localizedStandardCompare(rhs.displayName)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return lhs.id < rhs.id
    }

    /// Capture order, newest first; the undated last, then by photo.
    static func newestFirst(_ lhs: PersonAnchor, _ rhs: PersonAnchor) -> Bool {
        switch (lhs.captureSeconds, rhs.captureSeconds) {
        case let (left?, right?) where left != right:
            left > right
        case (.some, nil):
            true
        case (nil, .some):
            false
        default:
            (lhs.photo.libraryRootPath.rawValue, lhs.photo.relativePath.rawValue)
                < (rhs.photo.libraryRootPath.rawValue, rhs.photo.relativePath.rawValue)
        }
    }

    /// This state with the people edits of `effect` laid over it: the window's People acts
    /// the store has answered or will answer, shown before a read has them
    /// (`PendingPeopleActs`). The people it edits are re-sorted by the gallery order; a
    /// person's photo count, which a face leaving them may change, keeps its read's value
    /// until People writes the new one. Costs the people it edits.
    func overlaying(_ effect: PeopleOverlayEffect) -> CatalogPeopleState {
        guard !effect.people.isEmpty else {
            return self
        }
        let people = people.map { summary in effect.people[summary.id].map(summary.editing) ?? summary }
            .sorted(by: Self.galleryOrder)
        return CatalogPeopleState(people: people, unchecked: unchecked, hasFaces: hasFaces, covers: covers)
    }

    func person(_ id: PersonID) -> PersonSummary? {
        positions[id].map { people[$0] }
    }

    /// The people among `ids`, in gallery order.
    func inGalleryOrder(_ ids: some Sequence<PersonID>) -> [PersonSummary] {
        ids.compactMap { positions[$0] }.sorted().map { people[$0] }
    }

    /// A visible person's name; nil for a hidden or unknown one, which no surface but the
    /// gallery names.
    func visibleName(_ id: PersonID) -> String? {
        person(id).flatMap { $0.isHidden ? nil : $0.displayName }
    }
}

/// The faces of some photos as the photo menus and the Info pane show them, read by key
/// (`CatalogStore.photoFaces(of:)`, ADR 0047): each file's own faces of visible people and
/// unidentified faces, in reading order, and each file's other present copies (ADR 0054), with
/// what the window's held People acts do to single faces laid over them (`overlaying`).
nonisolated struct PhotoFaces: Equatable, Sendable {
    /// The files the read was asked for.
    let photos: [MediaAssetID]
    /// Each file's own faces: the files asked for and their copies.
    private let own: [MediaAssetID: [PhotoFace]]
    /// Each file asked for that is one of a photo's present copies, mapped to its other copies
    /// in the order copies are shown in.
    private let copies: [MediaAssetID: [MediaAssetID]]
    /// What the window's held People acts do to single faces until a read has them.
    private var overrides: [FaceID: PhotoFaceOverride] = [:]
    /// The newest People write the window had answered when the read started
    /// (`PendingPeopleActs.answered`): every write up to it is in the read.
    var landedThrough: UInt64

    init(
        photos: [MediaAssetID],
        own: [MediaAssetID: [PhotoFace]],
        copies: [MediaAssetID: [MediaAssetID]] = [:],
        landedThrough: UInt64 = 0
    ) {
        self.photos = photos
        self.own = own
        self.copies = copies
        self.landedThrough = landedThrough
    }

    static let none = PhotoFaces(photos: [], own: [:])

    /// The faces `photo` shows, with what held acts do to them: its own, in reading order,
    /// then — a named face on any copy being the photo's (ADR 0054) — the
    /// face of each person a present copy holds and this file does not, from the first copy
    /// in shown order that holds one. A face stays on the copy it was read from: its box is
    /// of that copy's pixels, so it is outlined only where that copy shows, and an act on it
    /// acts on that copy's face. Another copy's unidentified faces are not shown: they are
    /// this file's own detections, read from another preview.
    func faces(of photo: MediaAssetID) -> [PhotoFace] {
        let mine = ownFaces(of: photo)
        guard let others = copies[photo] else {
            return mine
        }
        var named = Set(mine.compactMap(\.person))
        var borrowed: [PhotoFace] = []
        for copy in others {
            for face in ownFaces(of: copy) {
                guard let person = face.person, named.insert(person).inserted else { continue }
                borrowed.append(face)
            }
        }
        return mine + borrowed
    }

    /// The faces read from `file` itself, in reading order, with what held acts do to them.
    func ownFaces(of file: MediaAssetID) -> [PhotoFace] {
        let read = own[file] ?? []
        guard !overrides.isEmpty else {
            return read
        }
        return read.compactMap { face in
            switch overrides[face.id] {
            case nil: face
            case .removed: nil
            case let .person(person): PhotoFace(tile: face.tile, person: person)
            }
        }
    }

    /// The other present copies of `file`, in the order copies are shown in.
    func copies(of file: MediaAssetID) -> [MediaAssetID] {
        copies[file] ?? []
    }

    /// The faces of `photos`, in their order, each once: two copies of one photo among them
    /// show the same named face of the copy that holds it.
    func selectionFaces(for photos: [MediaAssetID]) -> SelectionFaces {
        var seen: Set<FaceID> = []
        return SelectionFaces(photos: photos, faces: photos.flatMap(faces(of:)).filter { seen.insert($0.id).inserted })
    }

    /// A face of the read, on the file it was read from.
    func face(_ id: FaceID) -> PhotoFace? {
        ownFaces(of: id.asset).first { $0.id == id }
    }

    /// This read with `faces` laid over it, in place of what was laid before.
    func overlaying(_ faces: [FaceID: PhotoFaceOverride]) -> PhotoFaces {
        guard faces != overrides else { return self }
        var laid = self
        laid.overrides = faces
        return laid
    }
}

nonisolated extension MediaCount {
    /// The photos and videos `faces` are in, each counted once.
    init(faces: some Sequence<PhotoFace>) {
        self.init(tiles: faces.map(\.tile))
    }

    /// The photos and videos `tiles` are in, each counted once.
    init(tiles: some Sequence<FaceTile>) {
        self.init(items: tiles.map { ($0.id.asset, $0.isInVideo) })
    }
}

/// One face of a photo, as the Info pane and the photo menus show it: a face of a visible
/// person or of no person.
nonisolated struct PhotoFace: Hashable, Sendable, Identifiable {
    let tile: FaceTile
    /// Its person; nil for an unidentified face.
    let person: PersonID?

    var id: FaceID {
        tile.id
    }
}

/// One person a face could be, with how like them it is.
nonisolated struct FaceCandidate: Hashable, Sendable {
    let person: PersonID
    let similarity: Float
}

/// The faces of the selected photos (ADR 0047), with the people each could be once
/// `PeopleAssignment` has ranked them: everyone visible the hard rules allow, most likely
/// first, the face's own person left out.
nonisolated struct SelectionFaces: Equatable, Sendable {
    let photos: [MediaAssetID]
    let faces: [PhotoFace]
    /// Missing for a face not ranked yet (or beyond `PeopleAssignment.rankedFaceLimit`).
    var candidates: [FaceID: [FaceCandidate]] = [:]

    static let empty = SelectionFaces(photos: [], faces: [])

    var unidentified: [PhotoFace] {
        faces.filter { $0.person == nil }
    }

    /// The visible people with a face in the selection, in the order their faces come.
    var people: [PersonID] {
        var seen: Set<PersonID> = []
        return faces.compactMap(\.person).filter { seen.insert($0).inserted }
    }

    /// The faces of `person` in the selection.
    func faces(of person: PersonID?) -> [PhotoFace] {
        faces.filter { $0.person == person }
    }

    /// The people most likely to be `faces`, most likely first: each person scored by their
    /// mean best similarity over the photos holding one of the faces.
    func likelyPeople(for faces: [PhotoFace]) -> [PersonID] {
        let byPhoto = Dictionary(exactlyGrouping: faces, by: \.id.asset)
        var total: [PersonID: Float] = [:]
        for photoFaces in byPhoto.values {
            var best: [PersonID: Float] = [:]
            for face in photoFaces {
                for candidate in candidates[face.id] ?? [] {
                    best[candidate.person] = max(best[candidate.person] ?? -2, candidate.similarity)
                }
            }
            for (person, value) in best {
                total[person, default: 0] += value
            }
        }
        let count = Float(max(byPhoto.count, 1))
        return total.map { (person: $0.key, score: $0.value / count) }
            .sorted { ($0.score, $1.person) > ($1.score, $0.person) }
            .map(\.person)
    }

    /// Per photo, the unidentified face most like `person`: the face `Assign to ▸` gives them
    /// in each photo that holds one. A photo whose unidentified faces are not ranked gives its
    /// first one.
    func unidentifiedFacesToName(as person: PersonID) -> [FaceID] {
        Dictionary(exactlyGrouping: unidentified, by: \.id.asset).values.compactMap { faces in
            let ranked = faces.compactMap { face in
                candidates[face.id]?.first { $0.person == person }.map { (face: face.id, similarity: $0.similarity) }
            }
            if let best = ranked.max(by: { ($0.similarity, $1.face.index) < ($1.similarity, $0.face.index) }) {
                return best.face
            }
            return faces.first { candidates[$0.id] == nil }?.id
        }.sorted(by: FaceAssignmentPolicy.pathOrder)
    }
}

/// One act of the user's on faces or people. Each is one store transaction, undone by the
/// `PeopleRestore` the store returns for it.
nonisolated enum PeopleAct: Equatable, Sendable {
    /// The faces become this person's, on the user's word (`Change to ▸`, `Assign to ▸`).
    case move([FaceID], to: PersonID)
    /// The faces become one new person's, with this name and birthday (`Someone Else…`).
    case moveToNewPerson([FaceID], name: String?, birthday: PersonBirthday? = nil)
    /// The faces lose their person and are never given one by Otos again (`This Is Not Sam`,
    /// `Not the Same Person`).
    case removeName([FaceID])
    /// The detections are not faces (This Is Not a Face).
    case notAFace([FaceID])
    /// Rename…, Add Name… and Set Birthday….
    case edit(PersonID, name: String?, birthday: PersonBirthday?)
    /// The first person's faces become the second's; the second keeps its name and birthday.
    case merge(PersonID, into: PersonID)
    case setHidden(PersonID, Bool)
    case setFavorite(PersonID, Bool)
    /// The face is its person's key photo, and theirs on the user's word: choosing a cover is
    /// saying who it shows (ADR 0047).
    case makeKeyPhoto(FaceID, of: PersonID)
    /// The person is in the photo where the box is: a person tag on the user's word (Tag
    /// Person; ADR 0047, "Person tags").
    case tag(MediaAssetID, box: CGRect, to: PersonID)
    /// The same, for one new person with this name and birthday.
    case tagNewPerson(MediaAssetID, box: CGRect, name: String, birthday: PersonBirthday? = nil)
    /// The person tags are gone (Remove Tag).
    case removeTags([FaceID])

    /// The act's name in the log. The undo stack names it in the user's words, decided by
    /// the view model when the act is submitted (`FaceActTitle`).
    var logName: String {
        switch self {
        case .move: "move"
        case .moveToNewPerson: "moveToNewPerson"
        case .removeName: "removeName"
        case .notAFace: "notAFace"
        case .edit: "edit"
        case .merge: "merge"
        case .setHidden: "setHidden"
        case .setFavorite: "setFavorite"
        case .makeKeyPhoto: "makeKeyPhoto"
        case .tag: "tag"
        case .tagNewPerson: "tagNewPerson"
        case .removeTags: "removeTags"
        }
    }

    var faceCount: Int {
        switch self {
        case let .move(faces, _), let .moveToNewPerson(faces, _, _), let .removeName(faces), let .notAFace(faces),
             let .removeTags(faces):
            faces.count
        case .makeKeyPhoto, .tag, .tagNewPerson:
            1
        case .edit, .merge, .setHidden, .setFavorite:
            0
        }
    }
}

/// The state an act changed, as it was before: the people it touched and every face row and
/// rejection it could have changed. Writing it back undoes the act exactly; the guesses that
/// follow from it are rebuilt by assignment.
nonisolated struct PeopleRestore: Equatable, Sendable {
    nonisolated struct FaceRow: Equatable, Sendable {
        let face: FaceID
        let assignment: FaceAssignment
        let isNotFace: Bool
        let isKeyPhoto: Bool
    }

    nonisolated struct Rejection: Hashable, Sendable {
        let face: FaceID
        let person: PersonID
    }

    /// A person tag as it was: where it is and who.
    nonisolated struct Tag: Equatable, Sendable {
        let box: CGRect
        let person: PersonID
    }

    /// People as they were; nil for a person the act created.
    let people: [PersonID: PeopleSnapshot.Person?]
    /// The faces Otos read the act could change, as they were; never a person tag.
    let faces: [FaceRow]
    /// Every rejection naming one of `faces` or one of `people`, as it was.
    let rejections: Set<Rejection>
    /// The person tags the act could make, change or remove, as they were; nil for a tag
    /// that was not there. A tag is a row the act can add or delete, so it is written back
    /// whole, never only its person.
    var tags: [FaceID: Tag?] = [:]
}

/// A person tag's place (ADR 0047, "Person tags"): the user clicks where the person is, and
/// the tag is a square around that point, so its tile and its outline show the place. A video
/// is many frames, so its tag is the whole frame and is never outlined.
nonisolated enum PersonTag {
    /// The square's side, as a fraction of the photo's short side: about a head at a portrait's
    /// distance, enough for the tile to show who is there.
    static let side: CGFloat = 0.2

    /// A video's tag, and a still's whose size is not known.
    static let wholeFrame = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// The square around `point` (a fraction of the upright photo, top-left origin) on a photo
    /// of `size`, kept inside the photo, as fractions of it.
    static func box(around point: CGPoint, uprightSize size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return wholeFrame }
        let edge = side * min(size.width, size.height)
        let width = edge / size.width
        let height = edge / size.height
        let x = min(max(point.x - width / 2, 0), 1 - width)
        let y = min(max(point.y - height / 2, 0), 1 - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Where a person is being tagged: the photo, and the tag's box (`PersonTag`).
nonisolated struct PersonTagPlace: Equatable, Sendable {
    let photo: MediaAssetID
    let box: CGRect
    /// A video, tagged as a whole (`PersonTag.wholeFrame`).
    var isVideo = false
}

/// What `CatalogStore.perform(_:)` did: what undoes it, and the person the faces went to
/// (for New Person, the person the act created; for a merge, the person merged into).
nonisolated struct PeopleActOutcome: Equatable, Sendable {
    let restore: PeopleRestore
    let person: PersonID?
}

/// What the catalog says about one photo's faces (`CatalogStore.facesRead(for:)`): whether
/// they have been read, and how many of the faces stored for it are still faces, of visible
/// and hidden people alike.
nonisolated struct PhotoFacesRead: Equatable, Sendable {
    let photo: MediaAssetID
    let isRead: Bool
    let faceCount: Int

    /// What the Info pane's People section says for `photos` when it lists no face: `Not
    /// Checked Yet` and `No Faces` only for the one photo this read is of, as the catalog
    /// holds them; `—` for several photos, before the read lands, and for a photo with faces
    /// People does not list (not yet published, or a hidden person's), since `No Faces`
    /// there would be a fact no one read.
    static func line(for photos: [MediaAssetID], read: PhotoFacesRead?) -> String {
        guard photos.count == 1, let read, read.photo == photos.first else {
            return PhotoInfo.notApplicable
        }
        if !read.isRead {
            return "Not Checked Yet"
        }
        return read.faceCount == 0 ? "No Faces" : PhotoInfo.notApplicable
    }
}
