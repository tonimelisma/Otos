import CoreGraphics
import CoreServices
import Foundation
import GRDB
@testable import OtosKit
import Synchronization
import Testing

/// Who each face is, as the catalog stores it (ADR 0047): the user's acts and the hard rules
/// they are held to, what undoing each writes back, what a new reading of a photo keeps,
/// how assignment's guesses are written without ever overwriting the user's word, and the
/// People filter and likeness order the browser reads.
@Suite(.testScope)
struct PeopleStoreTests {
    // Validates: ENR-024
    @Test func theUsersActsAreReadBackAsFacts() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.6)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let a0 = FaceID(asset: library.id("a.jpg"), index: 0)
        let a1 = FaceID(asset: library.id("a.jpg"), index: 1)
        let b0 = FaceID(asset: library.id("b.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([a0], name: "Sam")).person)
        let ian = try #require(try await library.store.perform(.moveToNewPerson([a1], name: "Ian")).person)
        _ = try await library.store.perform(.edit(ian, name: "Ian", birthday: PersonBirthday("2015-06-01")))
        _ = try await library.store.perform(.removeName([a1]))
        _ = try await library.store.perform(.notAFace([b0]))
        _ = try await library.store.perform(.setFavorite(sam, true))
        _ = try await library.store.perform(.setHidden(ian, true))

        let facts = try await library.store.backgroundReads.peopleSnapshot()
        let byID = Dictionary(uniqueKeysWithValues: facts.faces.map { ($0.id, $0) })
        #expect(byID[a0]?.assignment == .user(sam))
        #expect(byID[a1]?.assignment == .held)
        #expect(byID[a1]?.rejected == [ian])
        // A face the user marked as not a face is no face to assignment or People.
        #expect(byID[b0] == nil)
        #expect(facts.people.map(\.id) == [sam, ian])
        #expect(facts.people.map(\.name) == ["Sam", "Ian"])
        #expect(facts.people.map(\.isFavorite) == [true, false])
        #expect(facts.people.map(\.isHidden) == [false, true])
        #expect(facts.people.last?.birthday?.seconds == PersonBirthday("2015-06-01")?.seconds)
        let photoFaces = try await library.store.windowReads.photoFaces(of: [library.id("a.jpg")], landedThrough: 0)
        // Ian is hidden: the photo's faces show the faces of people not hidden, and the
        // unidentified one.
        #expect(photoFaces.ownFaces(of: library.id("a.jpg")).map(\.id) == [a0, a1])
        #expect(photoFaces.face(a1)?.tile.box == Self.face(x: 0.6).box)
        #expect(try await library.store.windowReads.namedPeople().map(\.id) == [sam])
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// One photo holds a person once. The user's face is the fact: giving them another face
    /// of the photo is refused; Otos's guess in the photo makes way.
    @Test func aPersonIsInAPhotoOnce() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.6)]),
        ])
        let faces = [0, 1].map { FaceID(asset: library.id("a.jpg"), index: $0) }
        let sam = try #require(try await library.store.perform(.moveToNewPerson([], name: "Sam")).person)

        await #expect(throws: PeopleRuleViolation.twoFacesOfOnePhoto) {
            _ = try await library.store.perform(.move(faces, to: sam))
        }
        try await library.store.applyAssignment(FaceAssignmentPlan(guesses: [.init(face: faces[0], person: .existing(sam))]))
        _ = try await library.store.perform(.move([faces[1]], to: sam))
        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.faces.map(\.assignment) == [.open, .user(sam)])
        await #expect(throws: PeopleRuleViolation.personAlreadyInPhoto) {
            _ = try await library.store.perform(.move([faces[0]], to: sam))
        }
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// A name is one person's: renaming to it or naming a new person with it is refused —
    /// merging is the act.
    @Test func aNameIsOnePersons() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg"])
        _ = try await library.store.perform(.moveToNewPerson([], name: "Sam"))
        let other = try #require(try await library.store.perform(.moveToNewPerson([], name: nil)).person)
        await #expect(throws: PeopleRuleViolation.nameTaken) {
            _ = try await library.store.perform(.edit(other, name: "Sam", birthday: nil))
        }
        await #expect(throws: PeopleRuleViolation.nameTaken) {
            _ = try await library.store.perform(.moveToNewPerson([], name: "Sam"))
        }
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// A birthday is a full date or only a year, which counts from 1 January. One after a
    /// photo the user gave the person is refused; Otos's guesses from before it lose them.
    @Test func aBirthdayHoldsTheUsersFacesAndDropsEarlierGuesses() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let a = FaceID(asset: library.id("a.jpg"), index: 0)
        let b = FaceID(asset: library.id("b.jpg"), index: 0)
        let tyler = try #require(try await library.store.perform(.moveToNewPerson([a], name: "Tyler")).person)
        try await library.store.applyAssignment(FaceAssignmentPlan(guesses: [.init(face: b, person: .existing(tyler))]))
        // The scanned files carry no capture date, so no face predates any birthday yet.
        _ = try await library.store.perform(.edit(tyler, name: "Tyler", birthday: PersonBirthday("2025")))
        #expect(try await library.store.backgroundReads.peopleSnapshot().people.first?.birthday?.seconds == PersonBirthday("2025-01-01")?.seconds)
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// Reading a photo again keeps the user's word: their face and its rejections, the seed,
    /// the removed name and the key photo move to the new face that overlaps the old;
    /// Otos's guess does not. A key photo the user chose on a face Otos had guessed is the
    /// user's word too: choosing it confirmed the face, so a re-read keeps both.
    @Test func aNewReadingKeepsTheUsersWord() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.4), Self.face(x: 0.7)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let old = [0, 1, 2].map { FaceID(asset: library.id("a.jpg"), index: $0) }
        let guessed = FaceID(asset: library.id("b.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([old[0]], name: "Sam")).person)
        let ian = try #require(try await library.store.perform(.moveToNewPerson([old[1]], name: "Ian")).person)
        _ = try await library.store.perform(.removeName([old[1]]))
        _ = try await library.store.perform(.makeKeyPhoto(old[0], of: sam))
        try await library.store.applyAssignment(FaceAssignmentPlan(guesses: [
            .init(face: old[2], person: .existing(ian)), .init(face: guessed, person: .existing(ian)),
        ]))
        _ = try await library.store.perform(.makeKeyPhoto(guessed, of: ian))
        #expect(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id == guessed }?.assignment == .user(ian))

        // The new reading finds the faces in another order, shifted a little.
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.71), Self.face(x: 0.41), Self.face(x: 0.11)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.31)]),
        ])

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        let byIndex = Dictionary(uniqueKeysWithValues: snapshot.faces.filter { $0.id.asset == library.id("a.jpg") }.map { ($0.id.index, $0) })
        #expect(byIndex[2]?.assignment == .user(sam))
        #expect(byIndex[1]?.assignment == .held)
        #expect(byIndex[1]?.rejected == [ian])
        #expect(byIndex[0]?.assignment == .open)
        #expect(snapshot.keyPhotos[sam]?.index == 2)
        #expect(snapshot.faces.first { $0.id == guessed }?.assignment == .user(ian))
        #expect(snapshot.keyPhotos[ian] == guessed)
        await library.store.shutdown()
    }

    // Validates: ENR-023
    /// The faces stamp a migration clears owes a re-read, but says nothing of the source the
    /// faces came from: a re-read of the same source keeps "not a face" and a named face it
    /// does not find, and a re-read after the file changed reads it afresh.
    @Test func aClearedStampStillKnowsTheSourceTheFacesCameFrom() async throws {
        let directory = try makeTestDirectory()
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(
            in: directory, files: ["a.jpg", "b.jpg"], database: directory.appending(path: "db/catalog.sqlite")
        )
        for name in ["a.jpg", "b.jpg"] {
            try await library.readFaces([library.result(for: name, faces: [Self.face(x: 0.1), Self.face(x: 0.6)])])
            _ = try await library.store.perform(.notAFace([FaceID(asset: library.id(name), index: 0)]))
            _ = try await library.store.perform(.moveToNewPerson([FaceID(asset: library.id(name), index: 1)], name: "Sam \(name)"))
        }
        let database = try makeTestDatabaseQueue(path: #require(library.databaseURL).path(percentEncoded: false))
        try await database.write { db in
            // A migration owes every re-read; b's file changed before its re-read.
            try db.execute(sql: "UPDATE media_asset SET faces_source_size = NULL, faces_source_mtime = NULL")
            try db.execute(sql: "UPDATE media_asset SET byte_size = byte_size + 1 WHERE relative_path = 'b.jpg'")
        }
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.1)]),
        ])

        let rows = try await database.read { db in
            try Row.fetchAll(db, sql: "SELECT relative_path, is_not_face, person_id FROM face ORDER BY relative_path, face_index")
                .map { "\($0["relative_path"] as String) notFace=\($0["is_not_face"] as Int) named=\(($0["person_id"] as Int64?) != nil)" }
        }
        #expect(rows == ["a.jpg notFace=1 named=false", "a.jpg notFace=0 named=true", "b.jpg notFace=0 named=false"])
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// A face row no reading writes fails only its own photo. One with no vector row: the
    /// People read leaves that photo out. One whose vector holds no embedding: People finds it
    /// as it reads the vectors and leaves the face out of assignment. Either way the photo's
    /// faces are owed again, and a new reading replaces the row.
    @Test func aMalformedFaceRowIsLeftOutAndReadAgain() async throws {
        let directory = try makeTestDirectory()
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(
            in: directory, files: ["a.jpg", "b.jpg"], database: directory.appending(path: "db/catalog.sqlite")
        )
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.6)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let database = try makeTestDatabaseQueue(path: #require(library.databaseURL).path(percentEncoded: false))
        try await database.write { db in
            try db.execute(sql: "DELETE FROM face_embedding WHERE relative_path = 'a.jpg' AND face_index = 1")
        }

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.faces.map(\.id.asset) == [library.id("b.jpg")])
        #expect(try await library.store.backgroundReads.previewFaceCandidates(limit: 10).candidates.map(\.id) == [library.id("a.jpg")])

        try await library.readFaces([library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.6)])])
        #expect(try await library.store.backgroundReads.peopleSnapshot().faces.count == 3)

        try await database.write { db in
            try db.execute(sql: "UPDATE face_embedding SET embedding = x'00' WHERE relative_path = 'b.jpg'")
        }
        let state = try await PeopleAssignment.settle(store: library.store, libraries: #require(await library.store.loadedLibraries()))
        #expect(state.hasFaces, "the gallery shows what is stored")
        #expect(try await library.store.backgroundReads.previewFaceCandidates(limit: 10).candidates.map(\.id) == [library.id("b.jpg")])
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// A merged person's birthday holds both people's faces: Otos's guesses and seeds of
    /// either from before it lose their person, as Set Birthday's do, and the user's are
    /// refused.
    @Test func aMergeHoldsBothPeopleToTheMergedBirthday() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)], captured: Date(timeIntervalSince1970: 1_262_304_000)),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)], captured: Date(timeIntervalSince1970: 1_577_836_800)),
        ])
        let early = FaceID(asset: library.id("a.jpg"), index: 0)
        let late = FaceID(asset: library.id("b.jpg"), index: 0)
        try await library.store.applyAssignment(FaceAssignmentPlan(newPeople: [[early]]))
        let found = try #require(try await library.store.backgroundReads.peopleSnapshot().people.first?.id)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([late], name: "Sam")).person)
        _ = try await library.store.perform(.edit(sam, name: "Sam", birthday: PersonBirthday("2015")))

        _ = try await library.store.perform(.merge(found, into: sam))

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.faces.first { $0.id == early }?.assignment == .open)
        #expect(snapshot.faces.first { $0.id == late }?.assignment == .user(sam))
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// Merging gives the first person's faces to the second, which keeps its name and takes
    /// the first's when it has none, and is a favourite if either was. Otos's guess of one in
    /// the other's photo is dropped. A person is never merged into themself: the store refuses
    /// it and changes nothing, so their seeds never outlive them unowned.
    @Test func mergingPeople() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.6)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let a0 = FaceID(asset: library.id("a.jpg"), index: 0)
        let a1 = FaceID(asset: library.id("a.jpg"), index: 1)
        let b0 = FaceID(asset: library.id("b.jpg"), index: 0)
        let named = try #require(try await library.store.perform(.moveToNewPerson([a0], name: "Sam")).person)
        let found = try #require(try await library.store.perform(.moveToNewPerson([b0], name: nil)).person)
        _ = try await library.store.perform(.setFavorite(named, true))
        try await library.store.applyAssignment(FaceAssignmentPlan(guesses: [.init(face: a1, person: .existing(found))]))

        let beforeSelfMerge = try await library.store.backgroundReads.peopleSnapshot()
        await #expect(throws: PeopleRuleViolation.mergeIntoSelf) {
            try await library.store.perform(.merge(named, into: named))
        }
        #expect(try await library.store.backgroundReads.peopleSnapshot() == beforeSelfMerge)

        _ = try await library.store.perform(.merge(named, into: found))

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.people.map(\.id) == [found])
        #expect(snapshot.people.first?.name == "Sam")
        #expect(snapshot.people.first?.isFavorite == true)
        #expect(snapshot.faces.map(\.assignment) == [.user(found), .open, .user(found)])

        // A face the merged person was said not to be is not the merged person either.
        _ = try await library.store.perform(.removeName([b0]))
        #expect(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id == b0 }?.rejected == [found])

        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// Merging says two people are one, so a photo the user gave both a face of never refuses it: the
    /// face there most like the merged person's other faces stays theirs, and the other is held,
    /// whichever person it was: it was vouched for as the merged person, whom the photo holds once.
    /// When the two faces of one photo are equally like the merged person, the face of the person
    /// merged into stays.
    @Test func aMergeKeepsTheFaceMostLikeTheMergedPersonAndThePersonMergedIntoOnATie() async throws {
        do {
            let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg", "c.jpg"])
            try await library.readFaces([
                library.result(for: "a.jpg", faces: [Self.face(x: 0.1, toward: [0: 1]), Self.face(x: 0.6, toward: [1: 1])]),
                library.result(for: "b.jpg", faces: [Self.face(x: 0.3, toward: [0: 1, 2: 0.2])]),
                library.result(for: "c.jpg", faces: [Self.face(x: 0.3, toward: [0: 1, 3: 0.2])]),
            ])
            let like = FaceID(asset: library.id("a.jpg"), index: 0)
            let unlike = FaceID(asset: library.id("a.jpg"), index: 1)
            let sam = try #require(try await library.store.perform(
                .moveToNewPerson([like, FaceID(asset: library.id("b.jpg"), index: 0)], name: "Sam")
            ).person)
            let ian = try #require(try await library.store.perform(
                .moveToNewPerson([unlike, FaceID(asset: library.id("c.jpg"), index: 0)], name: "Ian")
            ).person)

            _ = try await library.store.perform(.merge(sam, into: ian))

            let faces = try await library.store.backgroundReads.peopleSnapshot().faces
            #expect(faces.first { $0.id == like }?.assignment == .user(ian), "the face like the merged person stays, though it was Sam's")
            #expect(faces.first { $0.id == unlike }?.assignment == .held)
            #expect(faces.filter { $0.assignment == .user(ian) }.count == 3)
            await library.store.shutdown()
        }

        do {
            let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
            try await library.readFaces([
                library.result(for: "a.jpg", faces: [Self.face(x: 0.1, toward: [0: 1]), Self.face(x: 0.6, toward: [0: 1])]),
                library.result(for: "b.jpg", faces: [Self.face(x: 0.3, toward: [0: 1, 2: 1])]),
            ])
            let first = FaceID(asset: library.id("a.jpg"), index: 0)
            let second = FaceID(asset: library.id("a.jpg"), index: 1)
            let sam = try #require(try await library.store.perform(
                .moveToNewPerson([first, FaceID(asset: library.id("b.jpg"), index: 0)], name: "Sam")
            ).person)
            let ian = try #require(try await library.store.perform(.moveToNewPerson([second], name: "Ian")).person)

            _ = try await library.store.perform(.merge(sam, into: ian))

            let faces = try await library.store.backgroundReads.peopleSnapshot().faces
            #expect(faces.first { $0.id == second }?.assignment == .user(ian))
            #expect(faces.first { $0.id == first }?.assignment == .held)
            await library.store.shutdown()
        }
    }

    // Validates: ENR-024
    /// A merge stays merged (as seen on the reference catalog): an unnamed person whose only seeds
    /// are in photos the person merged into is already in keeps its faces with them through
    /// the next assignment. Its guesses become the merged person's seeds, so assignment never
    /// groups them into a new person again, and its seeds there are held, never regrouped.
    @Test func aMergedPersonStaysMergedThroughAssignment() async throws {
        let shared = ["p1.jpg", "p2.jpg"]
        let guessed = ["g1.jpg", "g2.jpg", "g3.jpg"]
        let own = ["t1.jpg", "t2.jpg"]
        let files = shared + guessed + own
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: files)
        /// Each photo on a day of its own, so a group of them spans the days a new person needs.
        func day(_ name: String) -> Date {
            Date(timeIntervalSince1970: 1_577_836_800 + Double(files.firstIndex(of: name)!) * 86400)
        }
        func lookalike(_ x: Double, _ nudge: Int) -> DetectedFace {
            Self.face(x: x, toward: [1: 1, 10 + nudge: 0.1])
        }
        try await library.readFaces(
            shared.enumerated().map { index, name in
                library.result(for: name, faces: [Self.face(x: 0.1, toward: [0: 1]), lookalike(0.6, index)], captured: day(name))
            }
                + guessed.enumerated().map { index, name in
                    library.result(for: name, faces: [lookalike(0.3, 2 + index)], captured: day(name))
                }
                + own.map { library.result(for: $0, faces: [Self.face(x: 0.3, toward: [0: 1])], captured: day($0)) }
        )
        let taylorFaces = shared.map { FaceID(asset: library.id($0), index: 0) } + own.map { FaceID(asset: library.id($0), index: 0) }
        let seeds = shared.map { FaceID(asset: library.id($0), index: 1) }
        let guesses = guessed.map { FaceID(asset: library.id($0), index: 0) }
        let taylor = try #require(try await library.store.perform(.moveToNewPerson(taylorFaces, name: "Taylor")).person)
        try await library.store.applyAssignment(FaceAssignmentPlan(newPeople: [seeds]))
        let found = try #require(try await library.store.backgroundReads.peopleSnapshot().people.first { $0.id != taylor }?.id)
        try await library.store.applyAssignment(FaceAssignmentPlan(guesses: guesses.map { .init(face: $0, person: .existing(found)) }))

        _ = try await library.store.perform(.merge(found, into: taylor))
        try await PeopleAssignment(store: library.store, vectorSpace: .ample).settle()

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        let byID = Dictionary(uniqueKeysWithValues: snapshot.faces.map { ($0.id, $0.assignment) })
        #expect(snapshot.people.map(\.id) == [taylor], "no new person is found among the merged faces")
        #expect(guesses.map { byID[$0] } == guesses.map { _ in .seed(taylor) })
        #expect(seeds.map { byID[$0] } == [.held, .held])
        #expect(taylorFaces.map { byID[$0] } == taylorFaces.map { _ in .user(taylor) })
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// The merged birthday still refuses a merge: a face the user gave either person from
    /// before it.
    @Test func aMergeIsRefusedForAFaceTheUserGaveFromBeforeTheMergedBirthday() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)], captured: Date(timeIntervalSince1970: 1_262_304_000)),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)], captured: Date(timeIntervalSince1970: 1_577_836_800)),
        ])
        let early = try #require(try await library.store.perform(
            .moveToNewPerson([FaceID(asset: library.id("a.jpg"), index: 0)], name: nil)
        ).person)
        let sam = try #require(try await library.store.perform(
            .moveToNewPerson([FaceID(asset: library.id("b.jpg"), index: 0)], name: "Sam", birthday: PersonBirthday("2015"))
        ).person)

        await #expect(throws: PeopleRuleViolation.confirmedBeforeBirthday(MediaCount(photos: 1))) {
            _ = try await library.store.perform(.merge(early, into: sam))
        }
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// A person has one key photo; a face that leaves them takes it along.
    @Test func aKeyPhotoIsOneFaceOfThePerson() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let a = FaceID(asset: library.id("a.jpg"), index: 0)
        let b = FaceID(asset: library.id("b.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([a], name: "Sam")).person)
        _ = try await library.store.perform(.move([b], to: sam))
        _ = try await library.store.perform(.makeKeyPhoto(a, of: sam))
        _ = try await library.store.perform(.makeKeyPhoto(b, of: sam))
        #expect(try await library.store.backgroundReads.peopleSnapshot().keyPhotos == [sam: b])

        _ = try await library.store.perform(.removeName([b]))
        #expect(try await library.store.backgroundReads.peopleSnapshot().keyPhotos.isEmpty)
        await #expect(throws: PeopleRuleViolation.unknownFace) {
            _ = try await library.store.perform(.makeKeyPhoto(b, of: sam))
        }
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// Undo writes back exactly what each act changed, and redo is the act again.
    @Test func undoRestoresEveryAct() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.6)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let a0 = FaceID(asset: library.id("a.jpg"), index: 0)
        let a1 = FaceID(asset: library.id("a.jpg"), index: 1)
        let b0 = FaceID(asset: library.id("b.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([a0], name: "Sam")).person)
        let ian = try #require(try await library.store.perform(.moveToNewPerson([b0], name: "Ian")).person)
        try await library.store.applyAssignment(FaceAssignmentPlan(guesses: [.init(face: a1, person: .existing(ian))]))
        _ = try await library.store.perform(.makeKeyPhoto(b0, of: ian))

        func state() async throws -> PeopleSnapshot {
            let snapshot = try await library.store.backgroundReads.peopleSnapshot()
            return PeopleSnapshot(faces: snapshot.faces, people: snapshot.people, keyPhotos: snapshot.keyPhotos)
        }
        let before = try await state()
        for act: PeopleAct in [
            .move([a1], to: ian), .moveToNewPerson([a1], name: "Tyler"), .removeName([a0]), .notAFace([b0]),
            .edit(sam, name: "Sam M", birthday: PersonBirthday("1990")), .merge(ian, into: sam),
            .setHidden(ian, true), .setFavorite(sam, true), .makeKeyPhoto(a0, of: sam),
        ] {
            let outcome = try await library.store.perform(act)
            let after = try await state()
            #expect(after != before, "\(act.logName) changed nothing")
            let redo = try await library.store.restore(outcome.restore)
            #expect(try await state() == before, "undoing \(act.logName)")
            try await library.store.restore(redo)
            #expect(try await state() == after, "redoing \(act.logName)")
            try await library.store.restore(outcome.restore)
        }
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// A merge carries what the user said a face is not to the merged person and leaves no face
    /// rejected for its own person: merging Sam into Ian, a held face that is not Sam
    /// becomes not Ian, while a face the user said is not one of them and then gave the other
    /// is Ian's, rejected for no one.
    @Test func aMergeCarriesNoRejectionOntoTheMergedPersonsOwnFace() async throws {
        let names = ["a.jpg", "b.jpg", "c.jpg", "d.jpg"]
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: names)
        try await library.readFaces(names.enumerated().map { index, name in
            library.result(for: name, faces: [Self.face(x: 0.1 + 0.2 * Double(index))])
        })
        let (a, b, c, d) = (
            FaceID(asset: library.id("a.jpg"), index: 0), FaceID(asset: library.id("b.jpg"), index: 0),
            FaceID(asset: library.id("c.jpg"), index: 0), FaceID(asset: library.id("d.jpg"), index: 0)
        )
        let sam = try #require(try await library.store.perform(.moveToNewPerson([a, b], name: "Sam")).person)
        let ian = try #require(try await library.store.perform(.moveToNewPerson([c, d], name: "Ian")).person)
        _ = try await library.store.perform(.removeName([a, b, d]))
        _ = try await library.store.perform(.move([a], to: ian))
        _ = try await library.store.perform(.move([d], to: sam))

        _ = try await library.store.perform(.merge(sam, into: ian))

        let faces = try await Dictionary(uniqueKeysWithValues: library.store.backgroundReads.peopleSnapshot().faces.map { ($0.id, $0) })
        // Not Sam, then Ian's: Ian's, and no longer "not" anyone.
        #expect(faces[a]?.assignment == .user(ian))
        #expect(faces[a]?.rejected == [])
        // Not Sam and held: not Ian.
        #expect(faces[b]?.assignment == .held)
        #expect(faces[b]?.rejected == [ian])
        // Not Ian, then Sam's: the merged person's, and not rejected for them.
        #expect(faces[d]?.assignment == .user(ian))
        #expect(faces[d]?.rejected == [])
        await library.store.shutdown()
    }

    // Validates: ENR-025
    /// A face People leaves out and that comes back with its vector — This Is Not a Face
    /// undone — is compared again: its vector was held while it was set aside, so the pass
    /// after Undo assigns it and settles. Dropped with the face, the vector was never read
    /// again (a high-water mark reads only newer ones), and every pass found it missing,
    /// never settled, and left the face unassigned until the next launch.
    @Test func aFaceThatComesBackIsComparedAgain() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg", "c.jpg"])
        for (index, name) in ["a.jpg", "b.jpg", "c.jpg"].enumerated() {
            try await library.readFaces([library.result(
                for: name, faces: [Self.face(x: 0.1, toward: [0: 1, 300 + index: 0.15])],
                captured: Date(timeIntervalSince1970: 1_600_000_000 + Double(index) * 86400)
            )])
        }
        let c = FaceID(asset: library.id("c.jpg"), index: 0)
        let owner = PeopleAssignment(store: library.store, vectorSpace: .ample)
        try await owner.settle()
        let person = try #require(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id == c }?.assignment.person)

        let outcome = try await library.store.perform(.notAFace([c]))
        await owner.request()
        try await owner.settle()
        try await library.store.restore(outcome.restore)
        await owner.request()
        try await owner.settle()

        #expect(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id == c }?.assignment.person == person)
        #expect(await owner.heldRead?.setAsideVectors.isEmpty == true)
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// Assignment writes a guess only where the face is still Otos's to decide: a face the
    /// user gave someone while the pass ran keeps their word. A person Otos found is deleted
    /// once they have no face left and the user said nothing about them.
    @Test func assignmentNeverOverwritesTheUsersWord() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let a = FaceID(asset: library.id("a.jpg"), index: 0)
        let b = FaceID(asset: library.id("b.jpg"), index: 0)
        let ian = try #require(try await library.store.perform(.moveToNewPerson([], name: "Ian")).person)
        var plan = FaceAssignmentPlan()
        plan.newPeople = [[a, b]]
        plan.likeness = [a: 0.75]
        // The new person, its two seeds and the likeness.
        #expect(try await library.store.applyAssignment(plan) == 4)
        let found = try #require(try await library.store.backgroundReads.peopleSnapshot().people.last?.id)
        _ = try await library.store.perform(.move([a, b], to: ian))

        // Planned before the move: neither guess lands, and Otos's person, with no face left
        // and nothing the user said, is gone.
        #expect(try await library.store.applyAssignment(FaceAssignmentPlan(guesses: [
            .init(face: a, person: .existing(found)), .init(face: b, person: nil),
        ], emptied: [found])) == 1)

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.faces.map(\.assignment) == [.user(ian), .user(ian)])
        #expect(snapshot.storedLikeness == [a: 0.75])
        #expect(snapshot.people.map(\.id) == [ian])
        #expect(try await library.store.applyAssignment(FaceAssignmentPlan()) == 0)
        await library.store.shutdown()
    }

    // Validates: ENR-025
    /// A lapsed seed loses its person only while it is still that person's seed, and the
    /// person Otos found is gone once no face is theirs; a seed the user moved meanwhile
    /// keeps the user's word.
    @Test func aLapsedSeedIsReleasedOnlyWhileStillASeed() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
        ])
        let a = FaceID(asset: library.id("a.jpg"), index: 0)
        let b = FaceID(asset: library.id("b.jpg"), index: 0)
        var seeding = FaceAssignmentPlan()
        seeding.newPeople = [[a, b]]
        try await library.store.applyAssignment(seeding)
        let found = try #require(try await library.store.backgroundReads.peopleSnapshot().people.last?.id)
        let ian = try #require(try await library.store.perform(.moveToNewPerson([b], name: "Ian")).person)

        // Planned before the move: a is released, b keeps the user's word, and the person
        // Otos found has no face left.
        #expect(try await library.store.applyAssignment(FaceAssignmentPlan(
            emptied: [found], lapsedSeeds: [a: found, b: found]
        )) == 2)

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.faces.map(\.assignment) == [.open, .user(ian)])
        #expect(snapshot.people.map(\.id) == [ian])
        await library.store.shutdown()
    }

    /// A person Otos found is not created when none of its seeds can still be written (the
    /// user named them since the snapshot), and a guess of that person waits for the next
    /// assignment instead of writing anything.
    @Test func aNewPersonWithNoSeedLeftIsNotCreated() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg", "c.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
            library.result(for: "c.jpg", faces: [Self.face(x: 0.5)]),
        ])
        let a = FaceID(asset: library.id("a.jpg"), index: 0)
        let b = FaceID(asset: library.id("b.jpg"), index: 0)
        let c = FaceID(asset: library.id("c.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([a, b], name: "Sam")).person)
        var plan = FaceAssignmentPlan()
        plan.newPeople = [[a, b]]
        plan.guesses = [FaceAssignmentPlan.Guess(face: c, person: .new(0))]

        #expect(try await library.store.applyAssignment(plan) == 0)

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.people.map(\.id) == [sam])
        #expect(snapshot.faces.map(\.assignment) == [.user(sam), .user(sam), .open])
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// The assignment rules SQL reads come from `FaceAssignment`, and a stored row no
    /// assignment can hold is an error, never an open face.
    @Test func aStoredAssignmentIsReadByTheAssignmentRules() throws {
        #expect(FaceAssignmentColumn.sqlList { $0.isGuessable } == "(0, 1)")
        #expect(FaceAssignmentColumn.sqlList { $0.isAnchor } == "(2, 3)")
        let person = PersonID(rawValue: 7)
        #expect(try FaceAssignmentColumn.assignment(column: FaceAssignmentColumn.seed.rawValue, person: 7) == .seed(person))
        #expect(throws: FaceAssignmentColumn.Malformed(column: FaceAssignmentColumn.user.rawValue, person: nil)) {
            try FaceAssignmentColumn.assignment(column: FaceAssignmentColumn.user.rawValue, person: nil)
        }
        #expect(try FaceAssignmentColumn.assignment(column: FaceAssignmentColumn.held.rawValue, person: nil) == .held)
        #expect(throws: FaceAssignmentColumn.Malformed(column: 9, person: nil)) {
            try FaceAssignmentColumn.assignment(column: 9, person: nil)
        }
        #expect(throws: FaceAssignmentColumn.Malformed(column: FaceAssignmentColumn.open.rawValue, person: 7)) {
            try FaceAssignmentColumn.assignment(column: FaceAssignmentColumn.open.rawValue, person: 7)
        }
    }

    // Validates: APP-013
    /// A person's photos and the People filter: several people are photos of them together,
    /// `Unidentified` a face with no person; in a person's photos the likeness order puts the
    /// face least like them first.
    @Test func thePeopleFilterAndTheLikenessOrder() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg", "c.jpg", "d.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [Self.face(x: 0.1), Self.face(x: 0.6)]),
            library.result(for: "b.jpg", faces: [Self.face(x: 0.3)]),
            library.result(for: "c.jpg", faces: [Self.face(x: 0.5)]),
            library.result(for: "d.jpg", faces: []),
        ])
        let a0 = FaceID(asset: library.id("a.jpg"), index: 0)
        let a1 = FaceID(asset: library.id("a.jpg"), index: 1)
        let b0 = FaceID(asset: library.id("b.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([a0], name: "Sam")).person)
        let ian = try #require(try await library.store.perform(.moveToNewPerson([a1], name: "Ian")).person)
        try await library.store.applyAssignment(FaceAssignmentPlan(
            guesses: [.init(face: b0, person: .existing(sam))],
            likeness: [a0: 0.9, b0: 0.5]
        ))
        func photos(
            _ filter: MediaFilter = .all, in scope: SidebarSelection? = nil, sort: MediaSortOrder = .filenameAscending
        ) async throws -> [String] {
            try await library.store.windowReads.orderedAssetIDs(
                for: CatalogQueryDescriptor(scope: scope ?? .library(library.rootPath), filter: filter, sort: sort),
                availableLibraryPaths: [library.rootPath]
            ).ids.map(\.relativePath.rawValue)
        }
        #expect(try await photos(in: .person(sam)) == ["a.jpg", "b.jpg"])
        #expect(try await photos(in: .person(sam), sort: .likenessLeast) == ["b.jpg", "a.jpg"])
        #expect(try await photos(in: .person(sam), sort: .likenessMost) == ["a.jpg", "b.jpg"])
        #expect(try await photos(MediaFilter(people: [ian]), in: .person(sam)) == ["a.jpg"])
        var filter = MediaFilter(people: [sam])
        #expect(try await photos(filter) == ["a.jpg", "b.jpg"])
        // Several people are photos of them together.
        filter.people.insert(ian)
        #expect(try await photos(filter) == ["a.jpg"])
        #expect(try await photos(MediaFilter(unassignedFaces: true)) == ["c.jpg"])
        await library.store.shutdown()
    }

    // Validates: ENR-024
    /// People acts and assignments that wrote reach the window: each is a catalog change.
    @Test func anActOrAnAssignmentIsACatalogChange() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg"])
        try await library.readFaces([library.result(for: "a.jpg", faces: [Self.face(x: 0.1)])])
        var changes = await library.store.changeNotifications().makeAsyncIterator()
        let sam = try #require(try await library.store.perform(.moveToNewPerson([], name: "Sam")).person)
        #expect(await changes.next() == .changed(.faces))
        try await library.store.applyAssignment(FaceAssignmentPlan(guesses: [
            .init(face: FaceID(asset: library.id("a.jpg"), index: 0), person: .existing(sam)),
        ]))
        // An assignment names the photos it wrote, so People reads only those again.
        #expect(await changes.next() == .changed(.faces, rows: .rows([library.id("a.jpg")])))
        await library.store.shutdown()
    }

    // Validates: APP-072
    /// A People pass writes in pages: on a library whose every face is owed a guess and a
    /// likeness, no transaction of the pass changes more than `backgroundWritePage` rows, so a
    /// write the user is waiting on never queues behind all of it. The guard over every People
    /// write: a pass writing in one transaction again fails it. One face more than a page is
    /// the fewest that a pass writing in one transaction would put in one transaction too many.
    @Test func noPeopleWriteTransactionChangesMoreThanAPage() async throws {
        let count = CatalogStore.backgroundWritePage + 1
        let (library, databaseURL) = try await Self.lookalikes(count, in: makeTestDirectory())
        await library.store.shutdown()
        // A store opened on the catalog afresh counts only the pass's transactions.
        let store = makeTestStore(location: .databaseFile(databaseURL))
        try await store.start(scansSavedLibraries: false)
        let libraries = try #require(await store.loadedLibraries())
        let state = try await PeopleAssignment.settle(store: store, libraries: libraries)
        #expect(state.people.first?.media.total == count)
        let writes = store.use().connections.holds.filter { $0.role == "main.writer" }
        #expect(writes.contains { $0.operation == "applyAssignment" && $0.count >= 2 }, "\(writes)")
        for write in writes {
            #expect(write.mostRows <= CatalogStore.backgroundWritePage, "\(write.operation): \(write.mostRows) rows")
        }
        await store.shutdown()
    }

    // Validates: APP-072
    /// People paints from what the catalog stores and assigns only when what assignment reads
    /// moved: a pass on a catalog whose assignment settled — a launch with nothing changed —
    /// publishes the stored guesses and reads no vector; ranking a photo's faces reads the
    /// vectors then; a new face is assigned, and only the vectors above the ones held are read.
    @Test func peoplePaintsWhatIsStoredAndAssignsOnlyWhenItsInputsMove() async throws {
        let (library, databaseURL) = try await Self.lookalikes(4, in: makeTestDirectory(), extraFiles: ["new.jpg"])
        let first = try await PeopleAssignment.settle(store: library.store, libraries: #require(await library.store.loadedLibraries()))
        let sam = try #require(first.people.first?.id)
        #expect(first.person(sam)?.media.total == 4)
        await library.store.shutdown()

        let store = makeTestStore(location: .databaseFile(databaseURL))
        try await store.start(scansSavedLibraries: false)
        let libraries = try #require(await store.loadedLibraries())
        /// A read is counted as its transaction ends, which can be after its caller resumed
        /// (`readFreeingConnection` frees the caller first), so a count is waited for.
        func vectorReads() -> Int {
            store.use().connections.holds.filter { $0.operation == "faceEmbeddings" }.reduce(0) { $0 + $1.count }
        }
        func vectorReads(reaching count: Int) async throws -> Int {
            try await waitUntil { vectorReads() >= count }
            return vectorReads()
        }
        let people = PeopleAssignment(store: store, vectorSpace: .ample)
        try await people.settle()
        #expect(try await store.gallery(libraries: libraries).person(sam)?.media.total == 4)

        let candidates = await people.candidates(for: [library.id("0.jpg")])
        #expect(candidates?.count == 1)
        // The ranking's one page, and none before it: the settled pass read no vector.
        let afterRanking = try await vectorReads(reaching: 1)
        #expect(afterRanking == 1)

        let reopened = FaceEnrichmentTests.ScannedLibrary(
            store: store, root: library.root, rootPath: library.rootPath, emit: library.emit, databaseURL: databaseURL
        )
        try await reopened.readFaces([reopened.result(for: "new.jpg", faces: [Self.lookalike(4)])])
        // The reading's change names its photo, as the projection hands it on.
        await people.request(rows: .rows([library.id("new.jpg")]))
        try await people.settle()
        #expect(try await store.gallery(libraries: libraries).person(sam)?.media.total == 5)
        #expect(try await vectorReads(reaching: afterRanking + 1) == afterRanking + 1, "one page above the vectors held")
        await store.shutdown()
    }

    // Validates: ENR-025
    /// At the free-space floor People holds "no room for the vectors": its pass writes the
    /// gallery facts it read and assigns nothing, says so once, and arms one backoff wake; a
    /// change while it holds is read and moves the gallery facts — the hold gates only the
    /// vectors and assignment — and reads no vector; a face whose vector is not held is not
    /// ranked (no entry), never offered an empty list. When the wake finds room, one pass assigns.
    @Test func atTheFloorPeopleHoldsUntilTheWakeFindsRoom() async throws {
        let (library, _) = try await Self.lookalikes(4, in: makeTestDirectory())
        let libraries = try #require(await library.store.loadedLibraries())
        let room = ReportedCapacity(FreeSpaceFloor.bytes)
        let owner = PeopleAssignment(
            store: library.store,
            vectorSpace: FaceVectorFile.Space(directory: FileManager.default.temporaryDirectory, availableBytes: room.read),
            spaceBackoff: (.seconds(86400), .seconds(86400))
        )
        func operations(_ name: String) -> Int {
            library.store.use().connections.holds.filter { $0.operation == name }.reduce(0) { $0 + $1.count }
        }
        await owner.start()
        defer { owner.stop() }
        await owner.request()
        let held = try await owner.untilQuiescent()
        #expect(await owner.isHeldForSpace)
        #expect(held.wake?.kind == .backoff, "quiet until the wake that looks for room")
        let sam = try #require(try await library.store.gallery(libraries: libraries).people.first)
        #expect(sam.media.total == 1, "the named face stands; nothing assigned, nothing emptied")
        let vectorReads = operations("faceEmbeddings")

        // A change while held is read and its gallery facts written: the user names a second
        // face, and the count follows without a vector.
        let named = FaceID(asset: library.id("1.jpg"), index: 0)
        _ = try await library.store.perform(.move([named], to: sam.id))
        await owner.request()
        let rung = try await owner.untilQuiescent()
        #expect((rung.work - held.work).reads == 1, "\(rung.work - held.work)")
        #expect(try await library.store.gallery(libraries: libraries).person(sam.id)?.media.total == 2)
        #expect(operations("faceEmbeddings") == vectorReads, "no vector is read while held")
        #expect(operations("applyAssignment") == 0, "nothing is assigned while held")

        // No vector is held: the faces are not ranked, which is no entry, not an empty list.
        let unranked = try #require(await owner.candidates(for: [library.id("2.jpg")]))
        #expect(unranked[FaceID(asset: library.id("2.jpg"), index: 0)] == nil, "\(unranked)")

        // The wake with the volume still at the floor reads nothing and arms again.
        await owner.spaceRetryFired()
        #expect(await owner.isHeldForSpace)
        #expect(try await owner.untilQuiescent().work.reads == rung.work.reads)

        room.set(1 << 40)
        await owner.spaceRetryFired()
        #expect(await !owner.isHeldForSpace)
        let assigned = try await owner.untilQuiescent()
        #expect(assigned.wake == nil && assigned.work.reads > rung.work.reads)
        try await owner.settle()
        #expect(try await library.store.gallery(libraries: libraries).person(sam.id)?.media.total == 4)
        await library.store.shutdown()
    }

    /// Teardown ends the wake that looks for room with the loop: after `stop()` no wake is
    /// armed, and a wake delivered late neither arms another nor owes a pass.
    @Test func stopEndsTheWakeThatLooksForRoom() async throws {
        let (library, _) = try await Self.lookalikes(2, in: makeTestDirectory())
        let room = ReportedCapacity(FreeSpaceFloor.bytes)
        let owner = PeopleAssignment(
            store: library.store,
            vectorSpace: FaceVectorFile.Space(directory: FileManager.default.temporaryDirectory, availableBytes: room.read),
            spaceBackoff: (.seconds(86400), .seconds(86400))
        )
        await owner.start()
        await owner.request()
        #expect(try await owner.untilQuiescent().wake?.kind == .backoff)
        owner.stop()
        try await waitUntil { await owner.quiescence.map { $0.wake == nil } ?? false }

        await owner.spaceRetryFired()
        let late = try #require(await owner.quiescence)
        #expect(late.wake == nil, "a late wake at the floor arms none")
        room.set(1 << 40)
        await owner.spaceRetryFired()
        #expect(await owner.quiescence != nil, "a late wake with room owes no pass")
        await library.store.shutdown()
    }

    // Weekly (ADR 0078): pull requests leave it out of the build.
    #if !OTOS_SKIP_WEEKLY_TESTS
        /// What People costs at the reference scale, on a generated catalog of the reference shape whose faces
        /// carry real unit vectors, one direction per person: the first gallery's read, a first
        /// pass that assigns, a settled pass after it, and the footprint the process reached
        /// while they ran. On demand (`OTOS_SCALE_TEST=1`), since it writes a 2.3 GB file; a
        /// measurement written to `build/people-cost/reference.txt`, not a benchmark.
        @Test(.enabled(if: StallReproductionTests.referenceSize))
        func peopleCostsOnTheReferenceShape() async throws {
            let directory = try makeTestDirectory()
            let catalog = try ReferenceShapedCatalog.make(in: directory, scale: 1)
            let queue = try makeTestDatabaseQueue(path: catalog.databaseURL.path(percentEncoded: false))
            try await queue.write { db in
                let ids = try Row.fetchAll(db, sql: """
                SELECT e.id, f.person_id FROM face_embedding e
                JOIN face f USING (library_root_id, relative_path, face_index)
                """)
                let update = try db.makeStatement(sql: "UPDATE face_embedding SET embedding = ? WHERE id = ?")
                var generator = SplitMix64(seed: 5)
                for row in ids {
                    let person = Int((row[1] as Int64?) ?? 0)
                    var values = [Float](repeating: 0, count: FaceEmbeddingModel.dimensions)
                    values[person % values.count] = 1
                    values[(person / values.count + 7 * person) % values.count] += 0.5
                    for _ in 0 ..< 6 {
                        values[Int(generator.next() % UInt64(values.count))] += 0.12
                    }
                    try update.execute(arguments: [FaceStorage.embeddingData(FaceEmbedding(normalizing: values)!), row[0] as Int64])
                }
            }
            try queue.close()
            let store = makeTestStore(location: .databaseFile(catalog.databaseURL))
            try await store.start(scansSavedLibraries: false)
            let libraries = try #require(await store.loadedLibraries())
            let mb = { (bytes: UInt64) in bytes / 1_048_576 }
            let peak = Mutex<UInt64>(0)
            let sampler = Task.detached {
                while !Task.isCancelled {
                    let footprint = ProcessResourceSample.current().footprintBytes
                    peak.withLock { $0 = max($0, footprint) }
                    // time: measurement — samples the footprint while the passes run; nothing waits on it.
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            defer { sampler.cancel() }
            var fields: [String] = []
            var footprints: [String: (before: UInt64, after: UInt64)] = [:]
            /// Runs `body`, recording the footprint before and after it and the highest between.
            func phase<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
                let before = ProcessResourceSample.current().footprintBytes
                peak.withLock { $0 = before }
                let start = ContinuousClock.now
                let value = try await body()
                let after = ProcessResourceSample.current().footprintBytes
                footprints[name] = (before, after)
                fields.append(
                    "\(name)Ms=\(DiagnosticsTiming.milliseconds(since: start)) \(name)BeforeMB=\(mb(before)) "
                        + "\(name)PeakMB=\(mb(peak.withLock { max($0, after) })) \(name)AfterMB=\(mb(after))"
                )
                return value
            }
            let paths = CatalogWindowPolicy.availablePaths(from: libraries)
            // The parts of one pass, each alone, kept alive as a pass keeps them.
            let snapshot = try await phase("snapshot") { try await store.backgroundReads.peopleSnapshot() }
            let galleryFacts = await phase("galleryFacts") { snapshot.computedGalleryFacts }
            let vectors = try await phase("vectors") {
                var vectorStore = FaceVectorStore(space: .ample)
                while true {
                    let page = try await store.backgroundReads.faceEmbeddings(after: vectorStore.vectors.owed, limit: FaceVectorStore.pageSize)
                    try vectorStore.add(page)
                    if page.count < FaceVectorStore.pageSize {
                        break
                    }
                }
                return vectorStore.vectors
            }
            // The guard: every vector is held in the mapped file, so reading them all adds only
            // their numbers to the footprint (ADR 0047). On the heap they added 113 MB.
            let (vectorsBefore, vectorsAfter) = try #require(footprints["vectors"])
            #expect(mb(vectorsAfter) <= mb(vectorsBefore) + Self.vectorsFootprintBoundMB, "vectors: \(mb(vectorsBefore)) MB → \(mb(vectorsAfter)) MB")
            let facts = await phase("facts") { snapshot.facts(with: vectors) }
            let plan = await phase("kernel") { FaceAssignmentPlan.assignment(of: snapshot, facts: facts) }
            // The two steps whose working sets were the largest the pass freed: every face's links
            // to the faces like it, and the ranker's runs of each person's faces. What each holds
            // live at its most is what it can leave in the footprint.
            let livePeak = Mutex(0)
            let heapSampler = Task.detached {
                while !Task.isCancelled {
                    let live = liveHeapBytes()
                    livePeak.withLock { $0 = max($0, live) }
                    // time: measurement — samples the live heap while a step runs; nothing waits on it.
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }
            defer { heapSampler.cancel() }
            func liveGrowthMB(_ body: () -> Void) -> Int {
                let before = liveHeapBytes()
                livePeak.withLock { $0 = before }
                body()
                return (livePeak.withLock { max($0, liveHeapBytes()) } - before) / 1_048_576
            }
            let groupsMB = liveGrowthMB { _ = FaceAssignmentPolicy.unnamedGroups(facts) }
            let offered = Set(snapshot.people.filter { !$0.isHidden }.map(\.id))
            let rankerMB = liveGrowthMB { _ = FaceRanker(faces: facts, people: snapshot.personFacts, offered: offered) }
            fields.append("groupsLiveMB=\(groupsMB) rankerLiveMB=\(rankerMB)")
            #expect(groupsMB <= Self.groupsLiveBoundMB, "grouping held \(groupsMB) MB live")
            #expect(rankerMB <= Self.rankerLiveBoundMB, "the ranker held \(rankerMB) MB live")
            fields.append("faces=\(snapshot.faces.count) people=\(galleryFacts.count) guesses=\(plan.guesses.count)")
            // The three passes the owner meets, each on a fresh owner.
            _ = try await phase("firstAssignment") { try await PeopleAssignment.settle(store: store, libraries: libraries) }
            _ = try await phase("settledLaunch") { try await PeopleAssignment.settle(store: store, libraries: libraries) }
            // The gallery's own read, as the window makes it on a visit.
            _ = try await phase("galleryRead") { try await store.windowReads.peopleGallery(availableLibraryPaths: paths) }
            // Its parts, each alone: the people with their covers, the anchors, the unchecked tally.
            let reader = try makeTestDatabaseQueue(path: catalog.databaseURL.path(percentEncoded: false))
            _ = try await phase("galleryPeople") { try await reader.read { try Row.fetchAll($0, sql: PeopleGallerySQL.people).count } }
            _ = try await phase("galleryUserFaces") { try await reader.read { try Row.fetchAll($0, sql: PeopleGallerySQL.userFaces).count } }
            _ = try await phase("galleryHasFaces") { try await reader.read { try Bool.fetchOne($0, sql: PeopleGallerySQL.hasFaces) } }
            _ = try await phase("galleryUnchecked") { try await store.backgroundReads.uncheckedForFaces(availableLibraryPaths: paths) }
            try reader.close()
            // One face read again: a new vector row for it, as a new reading writes.
            let writer = try makeTestDatabaseQueue(path: catalog.databaseURL.path(percentEncoded: false))
            /// A new reading of a face `offset` readings from the newest; returns its photo.
            @discardableResult
            func readAgain(_ offset: Int = 0) async throws -> MediaAssetID {
                try await writer.write { db in
                    let row = try #require(try Row.fetchOne(db, sql: "SELECT * FROM face_embedding ORDER BY id DESC LIMIT 1 OFFSET ?", arguments: [offset]))
                    try db.execute(sql: "DELETE FROM face_embedding WHERE id = ?", arguments: [row["id"] as Int64])
                    try db.execute(sql: FaceEmbeddingSQL.insertSQL, arguments: [
                        row["library_root_id"] as Int64, row["relative_path"] as String, row["face_index"] as Int, row["embedding"] as Data,
                    ])
                    let rootID: Int64 = row["library_root_id"]
                    let root = try #require(try String.fetchOne(db, sql: "SELECT path FROM library_root WHERE id = ?", arguments: [rootID]))
                    return MediaAssetID(libraryRootPath: LibraryRootPath(rawValue: root), relativePath: MediaRelativePath(rawValue: row["relative_path"]))
                }
            }
            try await readAgain()
            // An owner holding every vector, as the app's does after its first pass: what each
            // later pass leaves behind is what it strands.
            let owner = PeopleAssignment(store: store, vectorSpace: .ample)
            try await owner.settle()
            // Writes from outside the Store name no rows: each pass after one reads every face.
            await owner.request()
            try await phase("heldSettledPass") { try await owner.settle() }
            try await readAgain()
            await owner.request()
            try await phase("oneNewFace") { try await owner.settle() }
            // A birthday before every face moves an input and decides nothing: assignment runs whole.
            try await writer.write { db in
                try db.execute(sql: "UPDATE person SET birthday = '1900' WHERE id = (SELECT min(id) FROM person)")
            }
            await owner.request()
            try await phase("fullAssignment") { try await owner.settle() }
            // Five keyed passes, as a session's readings ring them: each a new reading of one photo,
            // named, read by key and assigned whole. Repeated passes reuse what the one before freed.
            for pass in 1 ... 5 {
                let photo = try await readAgain(pass * 37)
                await owner.request(rows: .rows([photo]))
                try await phase("keyedPass\(pass)") { try await owner.settle() }
            }
            let line = "op=peopleCost " + fields.joined(separator: " ")
            let url = SourceTree.root.appending(path: "build/people-cost/reference.txt")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(line.utf8).write(to: url)
            // The guard: a pass over held vectors leaves the footprint within the margin of where it
            // found it, so nothing it allocated for the pass stays counted (ADR 0047).
            for name in ["heldSettledPass", "oneNewFace", "fullAssignment"] {
                let (before, after) = try #require(footprints[name])
                #expect(mb(after) <= mb(before) + Self.strandedMarginMB, "\(name): \(mb(before)) MB → \(mb(after)) MB")
            }
            // The guard against a ratchet: five keyed passes end within a stated bound of where the
            // first found the footprint.
            let (firstBefore, _) = try #require(footprints["keyedPass1"])
            let (_, lastAfter) = try #require(footprints["keyedPass5"])
            #expect(mb(lastAfter) <= mb(firstBefore) + Self.keyedRatchetBoundMB, "five keyed passes: \(mb(firstBefore)) MB → \(mb(lastAfter)) MB")
            try writer.close()
            await store.shutdown()
        }
    #endif

    // Validates: APP-072
    /// A pass costs what changed: once People holds a whole read, faces written for a few
    /// photos — a change that names them — are read by key, those photos only, and the read
    /// it holds then equals a whole read of the catalog. The guard: N photos' readings cost N
    /// keyed reads and no whole read, whatever the library holds.
    @Test func aPassForNamedPhotosReadsOnlyThosePhotos() async throws {
        let names = (0 ..< 12).map { "\($0).jpg" }
        let directory = try makeTestDirectory()
        let databaseURL = directory.appending(path: "db/catalog.sqlite")
        let scanned = try await FaceEnrichmentTests.ScannedLibrary.make(in: directory, files: names, database: databaseURL)
        try await scanned.readFaces(names.prefix(8).enumerated().map { scanned.result(for: $1, faces: [Self.lookalike($0)]) })
        await scanned.store.shutdown()
        // A store opened on the catalog afresh, which counts its reads by operation.
        let store = makeTestStore(location: .databaseFile(databaseURL))
        try await store.start(scansSavedLibraries: false)
        let library = FaceEnrichmentTests.ScannedLibrary(
            store: store, root: scanned.root, rootPath: scanned.rootPath, emit: scanned.emit, databaseURL: databaseURL
        )
        let owner = PeopleAssignment(store: library.store, vectorSpace: .ample)
        try await owner.settle()
        func reads(_ operation: String) -> Int {
            library.store.use().connections.holds.filter { $0.operation == operation }.reduce(0) { $0 + $1.count }
        }
        let whole = reads("peopleSnapshot")
        let keyed = reads("peopleFaces")

        let read = Array(names.suffix(4))
        try await library.readFaces(read.enumerated().map { library.result(for: $1, faces: [Self.lookalike(8 + $0)]) })
        await owner.request(rows: .rows(Set(read.map(library.id))))
        try await owner.settle()

        // Every pass after the readings read by key; a reading's change names its photos.
        #expect(reads("peopleSnapshot") == whole, "no whole read")
        // A read is counted as its transaction ends, which can be after its caller resumed.
        try await waitUntil { reads("peopleFaces") > keyed }
        let held = try #require(await owner.heldRead)
        let truth = try await library.store.backgroundReads.peopleSnapshot()
        #expect(held.faces == truth.faces)
        #expect(held.photoOf == truth.photoOf)
        #expect(held.people == truth.people)
        #expect(held.storedLikeness == truth.storedLikeness)
        #expect(AssignmentInputs(held) == AssignmentInputs(truth))
        await library.store.shutdown()
    }

    // Validates: APP-072
    /// A read by key laid over the whole read gives what a whole read would, whichever photos it
    /// names: the hash of assignment's inputs, the file each face's photo stands for, and each
    /// person's photos. The photos are the shapes that cross: a RAW and its HEIC with an
    /// identical copy of each, all read for faces, and three copies whose first has no face.
    /// When one photo's read moved what another stood for, every pass found its inputs moved,
    /// assigned every face and wrote likenesses, which named photos for the next pass: People
    /// never settled, and held the turn the photo descriptions wait for.
    @Test func aReadByKeyGivesWhatAWholeReadGives() async throws {
        let names = ["a/1.dng", "a/1.heic", "b/1.dng", "b/1.heic", "c/1.jpg", "c/2.jpg", "c/3.jpg"]
        let directory = try makeTestDirectory()
        for folder in ["a", "b", "c"] {
            try FileManager.default.createDirectory(at: directory.appending(path: "Pictures/\(folder)"), withIntermediateDirectories: true)
        }
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: directory, files: names)
        let store = library.store
        try await library.readFaces(names.enumerated().map { index, name in
            library.result(for: name, faces: name == "c/1.jpg" ? [] : [Self.lookalike(index)])
        })
        for (byte, copies) in [(UInt8(1), ["a/1.dng", "b/1.dng"]), (2, ["a/1.heic", "b/1.heic"]), (3, ["c/1.jpg", "c/2.jpg", "c/3.jpg"])] {
            let digest = try #require(ContentDigest(bytes: Array(repeating: byte, count: ContentDigest.byteCount)))
            for (id, asset) in try await store.windowReads.mediaAssets(for: copies.map(library.id)) {
                _ = try await store.applyContentHash(ContentHashResult(
                    id: id, contentHash: digest, sourceSize: asset.byteSize,
                    sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt)
                ))
            }
        }
        let person = try #require(try await store.perform(.moveToNewPerson(
            names.filter { $0 != "c/1.jpg" }.map { FaceID(asset: library.id($0), index: 0) }, name: "Sam"
        )).person)

        let whole = try await store.backgroundReads.peopleSnapshot()
        let facts = whole.computedGalleryFacts
        #expect(facts[person]?.media == MediaCount(photos: 2), "the pair and its copies are one photo, the three copies another")
        func photos(_ read: PeopleSnapshot) -> [MediaAssetID] {
            read.faces.map { read.photoOf[$0.id.asset] ?? $0.id.asset }
        }
        for chosen in 1 ..< (1 << names.count) {
            let asked = Set(names.indices.filter { chosen & (1 << $0) != 0 }.map { library.id(names[$0]) })
            let keyed = try await whole.replacing(asked, with: store.backgroundReads.peopleSnapshot(of: asked))
            let named = asked.map(\.relativePath.rawValue).sorted()
            #expect(keyed.faces == whole.faces, "\(named)")
            #expect(photos(keyed) == photos(whole), "\(named)")
            #expect(AssignmentInputs(keyed) == AssignmentInputs(whole), "\(named)")
            #expect(keyed.computedGalleryFacts == facts, "\(named)")
        }
        await store.shutdown()
    }

    // Validates: APP-072
    /// A burst of changes costs one pass after the one in flight (ADR 0032 rule 2): a request
    /// adds to a revision, and the pass that starts next covers every request made before it.
    /// On the reference library a run of content hashes, each finding a copy, rang People once a
    /// second while each pass took six; the guard is that N changes delivered while a pass
    /// runs cost at most two passes, whatever N is.
    @Test func aBurstOfChangesDuringAPassCostsOneMorePass() async throws {
        let names = (0 ..< 6).map { "\($0).jpg" }
        let directory = try makeTestDirectory()
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: directory, files: names, database: directory.appending(path: "db/catalog.sqlite"))
        try await library.readFaces(names.enumerated().map { library.result(for: $1, faces: [Self.lookalike($0)]) })
        // The pass is held at its admission, inside the pass, until the burst has been delivered.
        let admission = LoadAdmission(isOpen: false)
        let owner = PeopleAssignment(store: library.store, vectorSpace: .ample, admission: admission)
        await owner.start()
        await owner.request()
        try await waitUntil { admission.snapshot.waiting.contains { $0.load == .people } }
        for name in names {
            await owner.request(rows: .rows([library.id(name)]))
        }
        await owner.request()
        admission.open()
        let fact = try await owner.untilQuiescent()
        #expect(fact.work.passes == 2, "\(fact.work.passes) passes for one pass and a burst of \(names.count + 1) changes")
        owner.stop()
        await library.store.shutdown()
    }

    // Validates: ARC-065
    /// The user's People act is a load they wait on (ADR 0055, 0057): with the background room
    /// held at memory warning, a pass owed only to a catalog change keeps waiting, and the
    /// user's act grants it at once, so their act's twins and neighbours are assigned while
    /// the room still holds.
    @Test func aUsersActRunsTheWaitingPassWhileTheRoomHolds() async throws {
        let names = ["0.jpg", "1.jpg"]
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: names)
        try await library.readFaces(names.enumerated().map { library.result(for: $1, faces: [Self.lookalike($0)]) })
        let room = BackgroundRoom(conditions: BackgroundRoomTests.warning)
        let admission = LoadAdmission(isOpen: true, room: room)
        let owner = PeopleAssignment(store: library.store, vectorSpace: .ample, admission: admission)
        await owner.start()
        await owner.request()
        try await waitUntil { admission.snapshot.waiting.contains { $0.load == .people } }
        #expect(admission.snapshot.granted[.people] == nil, "a background pass waits while the room holds")

        await owner.requestForUser()
        let fact = try await owner.untilQuiescent()
        #expect(admission.snapshot.granted[.people] == nil, "the user's passes are never the turn's")
        #expect(fact.work.passes >= 1)
        #expect(try await library.store.backgroundReads.settledPeopleAssignment() != nil, "the pass assigned")
        #expect(admission.snapshot.waiting.isEmpty)
        owner.stop()
        await library.store.shutdown()
    }

    // Validates: ARC-065
    /// With nothing waiting, the user's act starts a pass of its own as theirs: granted under
    /// the held room, while a later request owed only to a catalog change waits again.
    @Test func aUsersActStartsItsOwnPassAndALaterChangeWaits() async throws {
        let names = ["0.jpg", "1.jpg"]
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: names)
        try await library.readFaces(names.enumerated().map { library.result(for: $1, faces: [Self.lookalike($0)]) })
        let room = BackgroundRoom(conditions: BackgroundRoomTests.warning)
        let admission = LoadAdmission(isOpen: true, room: room)
        let owner = PeopleAssignment(store: library.store, vectorSpace: .ample, admission: admission)
        await owner.start()
        await owner.requestForUser()
        _ = try await owner.untilQuiescent()
        #expect(try await library.store.backgroundReads.settledPeopleAssignment() != nil, "the pass assigned")

        await owner.request()
        try await waitUntil { admission.snapshot.waiting.contains { $0.load == .people } }
        #expect(admission.snapshot.runningForUser.isEmpty)
        room.deliver(.roomy)
        _ = try await owner.untilQuiescent()
        #expect(admission.snapshot.granted[.people] == 1)
        owner.stop()
        await library.store.shutdown()
    }

    /// How far a People pass over held vectors may leave the footprint above where it found it,
    /// at the reference scale: the allocator's own reuse slack, nothing a pass holds.
    static let strandedMarginMB: UInt64 = 48

    /// What reading every one of 103k vectors may add to the footprint: their numbers and the
    /// read's own pages, never the vectors, which are the mapped file's.
    static let vectorsFootprintBoundMB: UInt64 = 16

    /// What five keyed passes over 103k faces may add to the footprint together: the
    /// allocator's reuse slack. Measured in a fresh process on the same shape: +4 MB, with the
    /// vectors on the heap +17 MB.
    static let keyedRatchetBoundMB: UInt64 = 24

    /// What grouping 103k faces may hold live on the heap at once: its links are in a mapped
    /// region (`ScratchBuffer`), so this is the groups' own sets. With the links on the heap,
    /// an array of them and its sorted copy, it held 86 MB.
    static let groupsLiveBoundMB = 48
    /// What building the ranker over 103k faces may hold live beyond the runs it keeps: each
    /// person's faces are ordered by position, never copied with their times. Ordered as
    /// copies, it held 30 MB.
    static let rankerLiveBoundMB = 24

    /// A vector written after a snapshot was read is a newer reading of some face, which the next
    /// snapshot names: forgetting the vectors a snapshot does not name keeps every vector above
    /// what that snapshot could see, so the newer reading is never dropped and never re-read.
    @Test func aVectorWrittenAfterTheSnapshotIsKept() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([library.result(for: "a.jpg", faces: [Self.face(x: 0.1)])])
        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.vectorHorizon == snapshot.faces.first?.vector)
        // A reading lands between the snapshot's read and the vectors' read.
        try await library.readFaces([library.result(for: "b.jpg", faces: [Self.face(x: 0.3)])])
        var vectorStore = FaceVectorStore(space: .ample)
        try await vectorStore.add(library.store.backgroundReads.faceEmbeddings(after: 0, limit: FaceVectorStore.pageSize))
        #expect(vectorStore.vectors.count == 2)
        try vectorStore.keep(snapshot.vectors, through: snapshot.vectorHorizon)
        #expect(vectorStore.vectors.count == 2, "the newer reading stays")
        let next = try await library.store.backgroundReads.peopleSnapshot()
        let held = vectorStore.vectors
        #expect(next.faces.allSatisfy { $0.vector.flatMap(held.vector) != nil })
        await library.store.shutdown()
    }

    // Validates: APP-072
    /// What a metadata write wakes: a date or render of a photo that holds no face wakes no
    /// People pass, however many arrive; one of a photo that holds a face wakes one. The guard
    /// over People's wake (`PeopleAssignment.inputs`, `.faceTiles`).
    @Test func onlyAFacedPhotosDateOrImageWakesPeople() async throws {
        let names = (0 ..< 6).map { "\($0).jpg" }
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: names)
        try await library.readFaces([library.result(for: "0.jpg", faces: [Self.face(x: 0.1)])])
        var changes = await library.store.changeNotifications().makeAsyncIterator()
        func date(_ name: String, _ seconds: Double) async throws {
            let asset = try #require(try await library.store.windowReads.mediaAssets(for: [library.id(name)])[library.id(name)])
            _ = await library.store.applyEnrichmentBatch([EnrichmentResult(
                id: library.id(name),
                metadata: AssetMetadata(timestamps: [.absolute(instant: Date(timeIntervalSince1970: seconds))]),
                thumbnailPath: "thumb-again-\(name).jpg",
                sourceSize: asset.byteSize,
                sourceMTimeSeconds: MediaAsset.mtimeSeconds(asset.contentModifiedAt),
                contentHash: .empty,
                previewPath: "preview-again-\(name).heic"
            )])
        }
        for (index, name) in names.dropFirst().enumerated() {
            try await date(name, 1_500_000_000 + Double(index) * 86400)
            let change = try #require(await changes.next())
            #expect(change.facts.contains(.captureDate), "\(name): \(change.facts.diagnosticDescription)")
            #expect(!change.touches(PeopleAssignment.inputs), "\(name) holds no face: \(change.facts.diagnosticDescription)")
        }
        try await date("0.jpg", 1_400_000_000)
        let faced = try #require(await changes.next())
        #expect(faced.touches(PeopleAssignment.inputs), "\(faced.facts.diagnosticDescription)")
        await library.store.shutdown()
    }

    // Validates: APP-072
    /// `count` photos each holding one face like the others, the first on the user's word
    /// Sam's, the rest not yet assigned, in a catalog file.
    /// The People gallery paints from facts the catalog stores (`person_summary`): after any
    /// run of acts, readings, assignments and a deleted photo, once People has run, every
    /// person's stored photo count and newest face are what a computation from scratch over
    /// every stored face gives (`PeopleSnapshot.computedGalleryFacts`), and the gallery's read
    /// shows them with the key photo as the cover where one counts.
    // swiftlint:disable:next cyclomatic_complexity
    @Test func theGallerysStoredFactsEqualAComputationFromScratch() async throws {
        let names = (0 ..< 8).map { "\($0).jpg" }
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: names)
        var random = SplitMix64(seed: 116)
        func pick<T>(_ values: [T]) -> T? {
            values.isEmpty ? nil : values[Int(random.next() % UInt64(values.count))]
        }
        func read(_ name: String) async throws {
            let count = 1 + Int(random.next() % 3)
            let faces = (0 ..< count).map { Self.lookalike(Int(random.next() % 3) * 50 + $0) }.enumerated().map { index, face in
                DetectedFace(
                    box: CGRect(x: 0.05 + 0.3 * Double(index), y: 0.3, width: 0.2, height: 0.25),
                    landmarks: face.landmarks, quality: face.quality, embedding: face.embedding
                )
            }
            let day = Date(timeIntervalSince1970: 1_600_000_000 + Double(random.next() % 40) * 86400)
            // A reading of the preview as stored: one of other bytes is rejected whole
            // (`aReadingOfOtherBytesStoresNoFaces`).
            #expect(try await library.readFaces([library.result(for: name, faces: faces, captured: day)]) == 1)
        }
        for name in names {
            try await read(name)
        }
        let owner = PeopleAssignment(store: library.store, vectorSpace: .ample)
        let libraries = try #require(await library.store.loadedLibraries())
        var present = names
        var mostPeople = 0
        for step in 0 ..< 40 {
            let snapshot = try await library.store.backgroundReads.peopleSnapshot()
            let faces = snapshot.faces.map(\.id)
            let people = snapshot.people.map(\.id)
            switch random.next() % 9 {
            case 0: if let face = pick(faces), let person = pick(people) {
                    _ = try? await library.store.perform(.move([face], to: person))
                }
            case 1: if let face = pick(faces) {
                    _ = try? await library.store.perform(.moveToNewPerson([face], name: "P\(step)"))
                }
            case 2: if let face = pick(faces) {
                    _ = try? await library.store.perform(.removeName([face]))
                }
            case 3: if let face = pick(faces) {
                    _ = try? await library.store.perform(.notAFace([face]))
                }
            case 4:
                if let face = pick(snapshot.faces.filter { $0.assignment.person != nil }), let person = face.assignment.person {
                    _ = try? await library.store.perform(.makeKeyPhoto(face.id, of: person))
                }
            case 5: if let person = pick(people) {
                    _ = try? await library.store.perform(.setHidden(person, random.next() % 2 == 0))
                }
            case 6: if let from = pick(people), let into = pick(people) {
                    _ = try? await library.store.perform(.merge(from, into: into))
                }
            case 7: if let name = pick(present) {
                    try await read(name)
                }
            default:
                guard present.count > 4, let name = pick(present) else { break }
                let file = library.root.appending(path: name)
                try FileManager.default.removeItem(at: file)
                library.emit(FilesystemEvent(path: file.path, flags: UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile)))
                present.removeAll { $0 == name }
                let left = Set(present)
                _ = try await waitForCatalogStoreState(library.store) { !$0.isScanning && Set($0.testAssets.map(\.relativePath.rawValue)) == left }
            }
            // An act names no rows: the pass after it reads every face.
            await owner.request()
            try await owner.settle()
            let truth = try await library.store.backgroundReads.peopleSnapshot()
            mostPeople = max(mostPeople, truth.people.count)
            let gallery = try #require(try await library.store.windowReads.peopleGallery(availableLibraryPaths: [library.rootPath]))
            let computed = truth.computedGalleryFacts
            #expect(gallery.people.allSatisfy { $0.facts != nil }, "step \(step)")
            #expect(Dictionary(uniqueKeysWithValues: gallery.people.compactMap { person in person.facts.map { (person.id, $0) } }) == computed, "step \(step)")
            #expect(truth.galleryFacts == computed, "step \(step)")
            let state = try await library.store.gallery(libraries: libraries)
            for person in state.people {
                let cover = truth.keyPhotos[person.id] ?? computed[person.id]?.newestFace
                #expect(person.cover?.id == cover, "step \(step): \(person.id)")
            }
        }
        // The walk compared people, not an empty gallery.
        #expect(mostPeople > 1)
        await library.store.shutdown()
    }

    // Validates: APP-072
    /// The gallery's read seeks every face and photo row it reads by key: the people are the
    /// one table it walks, and the faces that define them come from their partial index, so
    /// its cost is the people's, never the faces' (7.5–7.9 s cold on the reference catalog when
    /// every face was joined to its photo).
    @Test func theGallerysReadSeeksEveryFaceAndPhotoByKey() async throws {
        let directory = try makeTestDirectory()
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(
            in: directory, files: ["a.jpg"], database: directory.appending(path: "db/catalog.sqlite")
        )
        try await library.readFaces([library.result(for: "a.jpg", faces: [Self.face(x: 0.1)])])
        _ = try await library.store.perform(.moveToNewPerson([FaceID(asset: library.id("a.jpg"), index: 0)], name: "Sam"))
        let database = try makeTestDatabaseQueue(path: #require(library.databaseURL).path(percentEncoded: false))
        let plans = try await database.read { db in
            try [PeopleGallerySQL.people, PeopleGallerySQL.userFaces].map { sql in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String }
            }
        }
        let (people, userFaces) = (plans[0], plans[1])
        #expect(people.contains { $0.hasPrefix("SCAN p") }, "\(people)")
        for alias in ["s", "k", "km", "c", "cm"] {
            #expect(people.contains { $0.hasPrefix("SEARCH \(alias) USING") }, "\(alias): \(people)")
        }
        #expect(people.contains { $0.contains("idx_face_key_photo") }, "\(people)")
        #expect(userFaces.first?.contains("COVERING INDEX idx_face_anchor") == true, "\(userFaces)")
        #expect(userFaces.contains { $0.hasPrefix("SEARCH m USING") }, "\(userFaces)")
        for plan in [people, userFaces] {
            #expect(!plan.contains { $0.hasPrefix("SCAN") && !$0.hasPrefix("SCAN p") && !$0.contains("idx_face_anchor") && !$0.contains("member") }, "\(plan)")
        }
        try await database.close()
        await library.store.shutdown()
    }

    private static func lookalikes(
        _ count: Int,
        in directory: URL,
        extraFiles: [String] = []
    ) async throws -> (FaceEnrichmentTests.ScannedLibrary, URL) {
        let databaseURL = directory.appending(path: "db/catalog.sqlite")
        let names = (0 ..< count).map { "\($0).jpg" }
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: directory, files: names + extraFiles, database: databaseURL)
        try await library.readFaces(names.enumerated().map { library.result(for: $1, faces: [Self.lookalike($0)]) })
        _ = try await library.store.perform(.moveToNewPerson([FaceID(asset: library.id("0.jpg"), index: 0)], name: "Sam"))
        return (library, databaseURL)
    }

    /// Plan 0117 step 6: an undo whose record names a face and a rejection in a library no
    /// longer cataloged writes back the rest, and counts and logs what it skipped, with the
    /// library, as assignment counts its skips.
    @Test func anUndoCountsTheFacesOfAGoneLibraryItSkips() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg"])
        try await library.readFaces([library.result(for: "a.jpg", faces: [Self.face(x: 0.1)])])
        let face = FaceID(asset: library.id("a.jpg"), index: 0)
        let before = try await library.store.backgroundReads.peopleSnapshot()
        let outcome = try await library.store.perform(.moveToNewPerson([face], name: "Sam"))
        let person = try #require(outcome.person)
        let row = try #require(outcome.restore.faces.first)
        let goneRoot = LibraryRootPath(rawValue: "/Volumes/Gone-\(UUID().uuidString)")
        let gone = FaceID(asset: MediaAssetID(libraryRootPath: goneRoot, relativePath: MediaRelativePath(rawValue: "b.jpg")), index: 0)
        let record = PeopleRestore(
            people: outcome.restore.people,
            faces: outcome.restore.faces + [PeopleRestore.FaceRow(
                face: gone, assignment: row.assignment, isNotFace: row.isNotFace, isKeyPhoto: false
            )],
            rejections: outcome.restore.rejections.union([PeopleRestore.Rejection(face: gone, person: person)])
        )
        let since = Date()

        try await library.store.restore(record)

        let after = try await library.store.backgroundReads.peopleSnapshot()
        #expect(after.faces == before.faces)
        let lines = try LoggedLines.read(.catalog, since: since, prefix: "op=people.restore phase=applied", naming: goneRoot.rawValue)
        #expect(lines.count == 1)
        let fields = try LoggedLines.fields(of: #require(lines.first))
        #expect(fields["skippedFaces"] == "1")
        #expect(fields["skippedRejections"] == "1")
        #expect(fields["faces"] == "\(outcome.restore.faces.count)")
        await library.store.shutdown()
    }

    /// A face like every other `lookalike`: one direction, nudged a little per face.
    private static func lookalike(_ index: Int) -> DetectedFace {
        let base = FaceEnrichmentTests.face(seed: 3)
        var values = Array(base.embedding.values)
        values[index % values.count] += 0.02
        return DetectedFace(
            box: base.box, landmarks: base.landmarks, quality: base.quality, embedding: FaceEmbedding(normalizing: values)!
        )
    }

    static func face(x: Double) -> DetectedFace {
        face(x: x, embedding: FaceEnrichmentTests.face(seed: Int(x * 100)).embedding)
    }

    /// A face whose embedding points along `weights`' axes, so a test sets how alike two are.
    static func face(x: Double, toward weights: [Int: Float]) -> DetectedFace {
        var vector = [Float](repeating: 0, count: FaceEmbeddingModel.dimensions)
        for (axis, weight) in weights {
            vector[axis] = weight
        }
        return face(x: x, embedding: FaceEmbedding(normalizing: vector)!)
    }

    private static func face(x: Double, embedding: FaceEmbedding) -> DetectedFace {
        DetectedFace(
            box: CGRect(x: x, y: 0.3, width: 0.2, height: 0.25),
            landmarks: FaceAlignment.Landmarks(
                leftEye: CGPoint(x: x, y: 0.375), rightEye: CGPoint(x: x + 1 / 64, y: 0.375),
                nose: CGPoint(x: x + 2 / 64, y: 0.375), leftMouth: CGPoint(x: x + 3 / 64, y: 0.375),
                rightMouth: CGPoint(x: x + 4 / 64, y: 0.375)
            ),
            quality: 0.5,
            embedding: embedding
        )
    }
}
