import CoreGraphics
import Foundation
import GRDB
@testable import OtosKit
import Testing

/// A person tagged by hand where they are in a photo (ADR 0047, "Person tags"): a face row
/// with no vector that Otos never reads, compares or guesses, kept through new readings,
/// held to the same hard rules as a face the user named, and undone exactly.
@Suite(.testScope)
struct PersonTagTests {
    // Validates: ENR-040
    /// A tag puts a person in a photo that holds no face Otos found: it is the user's word for
    /// the person, has no vector, counts for their photos, and leaves the photo checked.
    @Test func aTagPutsAPersonInAPhotoWithNoFace() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg"])
        try await library.readFaces([library.result(for: "a.jpg", faces: [])])
        let box = PersonTag.box(around: CGPoint(x: 0.5, y: 0.4), uprightSize: CGSize(width: 3000, height: 2000))
        let outcome = try await library.store.perform(.tagNewPerson(library.id("a.jpg"), box: box, name: "Sam"))
        let sam = try #require(outcome.person)

        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        let tag = try #require(snapshot.faces.first)
        #expect(snapshot.faces.count == 1)
        #expect(tag.id.isTag)
        #expect(tag.id.asset == library.id("a.jpg"))
        #expect(tag.assignment == .user(sam))
        #expect(tag.vector == nil)
        let photoFaces = try await library.store.windowReads.photoFaces(of: [library.id("a.jpg")], landedThrough: 0)
        #expect(photoFaces.ownFaces(of: library.id("a.jpg")).map(\.id) == [tag.id])
        #expect(photoFaces.face(tag.id)?.tile.box == box)
        #expect(photoFaces.face(tag.id)?.person == sam)

        let state = try await PeopleAssignment.settle(store: library.store, libraries: #require(await library.store.loadedLibraries()))
        #expect(state.person(sam)?.media.photos == 1)
        // A tag is no face Otos read: the photo is not owed a reading for it.
        #expect(try await library.store.backgroundReads.previewFaceCandidates(limit: 10).candidates.isEmpty)
        await library.store.shutdown()
    }

    // Validates: ENR-040
    /// The box a tag is placed with: a square around the point, a fifth of the photo's short
    /// side, kept inside the photo.
    @Test func aTagsBoxIsASquareAroundThePointInsideThePhoto() {
        let wide = CGSize(width: 3000, height: 2000)
        let middle = PersonTag.box(around: CGPoint(x: 0.5, y: 0.5), uprightSize: wide)
        #expect(abs(middle.width * wide.width - 400) < 0.001)
        #expect(abs(middle.height * wide.height - 400) < 0.001)
        #expect(abs(middle.midX - 0.5) < 0.001 && abs(middle.midY - 0.5) < 0.001)
        let corner = PersonTag.box(around: CGPoint(x: 0.01, y: 0.99), uprightSize: wide)
        #expect(corner.minX == 0)
        #expect(abs(corner.maxY - 1) < 0.001)
        #expect(PersonTag.box(around: CGPoint(x: 0.5, y: 0.5), uprightSize: .zero) == PersonTag.wholeFrame)
    }

    // Validates: ENR-040
    /// A tag is held to a named face's rules: one person once in a photo, never before their
    /// birthday, a new person's name no one else's. The face acts that make sense only of a
    /// face Otos found refuse a tag; Change to moves it to someone else.
    @Test func aTagIsHeldToTheHardRules() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [PeopleStoreTests.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: [], captured: Date(timeIntervalSince1970: 1_262_304_000)),
        ])
        let face = FaceID(asset: library.id("a.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([face], name: "Sam")).person)
        let box = CGRect(x: 0.6, y: 0.3, width: 0.2, height: 0.2)
        await #expect(throws: PeopleRuleViolation.personAlreadyInPhoto) {
            _ = try await library.store.perform(.tag(library.id("a.jpg"), box: box, to: sam))
        }
        await #expect(throws: PeopleRuleViolation.nameTaken) {
            _ = try await library.store.perform(.tagNewPerson(library.id("b.jpg"), box: box, name: "Sam"))
        }
        let ian = try #require(try await library.store.perform(.tagNewPerson(library.id("b.jpg"), box: box, name: "Ian")).person)
        await #expect(throws: PeopleRuleViolation.personAlreadyInPhoto) {
            _ = try await library.store.perform(.tag(library.id("b.jpg"), box: box, to: ian))
        }
        _ = try await library.store.perform(.edit(sam, name: "Sam", birthday: PersonBirthday("2015")))
        await #expect(throws: PeopleRuleViolation.beforeBirthday) {
            _ = try await library.store.perform(.tag(library.id("b.jpg"), box: box, to: sam))
        }
        let tag = try #require(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id.isTag })
        for act: PeopleAct in [.removeName([tag.id]), .notAFace([tag.id]), .makeKeyPhoto(tag.id, of: ian)] {
            await #expect(throws: PeopleRuleViolation.unknownFace, "\(act.logName)") {
                _ = try await library.store.perform(act)
            }
        }
        let kai = try #require(try await library.store.perform(.moveToNewPerson([], name: "Kai")).person)
        _ = try await library.store.perform(.move([tag.id], to: kai))
        #expect(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id == tag.id }?.assignment == .user(kai))
        await library.store.shutdown()
    }

    // Validates: ENR-040, ENR-025
    /// A tag keeps its person out of the rest of its photo: assignment never guesses them for
    /// another face there, however like them it is, and the tag places no one elsewhere.
    @Test func assignmentNeverGivesTheTaggedPersonAnotherFaceOfThePhoto() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [PeopleStoreTests.face(x: 0.1, toward: [0: 1])]),
            library.result(for: "b.jpg", faces: [PeopleStoreTests.face(x: 0.3, toward: [0: 1, 2: 0.1])]),
        ])
        let hers = FaceID(asset: library.id("a.jpg"), index: 0)
        let like = FaceID(asset: library.id("b.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([hers], name: "Sam")).person)
        let libraries = try #require(await library.store.loadedLibraries())
        _ = try await PeopleAssignment.settle(store: library.store, libraries: libraries)
        #expect(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id == like }?.assignment == .model(sam))

        // Sam is tagged at the back of the photo: the face like hers there is someone else.
        _ = try await library.store.perform(.tag(library.id("b.jpg"), box: CGRect(x: 0.7, y: 0.2, width: 0.2, height: 0.2), to: sam))
        let state = try await PeopleAssignment.settle(store: library.store, libraries: libraries)
        let snapshot = try await library.store.backgroundReads.peopleSnapshot()
        #expect(snapshot.faces.first { $0.id == like }?.assignment.person != sam)
        #expect(state.person(sam)?.media.photos == 2)
        await library.store.shutdown()
    }

    // Validates: ENR-040
    /// A new reading of the photo keeps the tag, which no reading finds; a face the reading
    /// finds around the tag's point is that person, and takes the tag's place.
    @Test func aNewReadingKeepsTheTagAndAFaceAroundItsPointTakesIt() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg"])
        try await library.readFaces([library.result(for: "a.jpg", faces: [PeopleStoreTests.face(x: 0.1)])])
        let box = CGRect(x: 0.55, y: 0.3, width: 0.1, height: 0.15)
        let sam = try #require(try await library.store.perform(.tagNewPerson(library.id("a.jpg"), box: box, name: "Sam")).person)

        try await library.readFaces([library.result(for: "a.jpg", faces: [PeopleStoreTests.face(x: 0.11)])])
        var faces = try await library.store.backgroundReads.peopleSnapshot().faces
        // A tag comes before the faces a reading found: its place is below theirs.
        #expect(faces.map(\.id.isTag) == [true, false])
        #expect(faces.first?.assignment == .user(sam))

        // The face now found holds the tag's centre (0.6, 0.375).
        try await library.readFaces([library.result(for: "a.jpg", faces: [PeopleStoreTests.face(x: 0.11), PeopleStoreTests.face(x: 0.5)])])
        faces = try await library.store.backgroundReads.peopleSnapshot().faces
        #expect(faces.map(\.id.isTag) == [false, false])
        #expect(faces.map(\.assignment) == [.open, .user(sam)])
        await library.store.shutdown()
    }

    // Validates: ENR-040
    /// Undoing a tag removes it, and a new person it made; redoing brings both back. Removing
    /// a tag is undone the same way.
    @Test func undoingATagAndRemovingOneRestoreExactly() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg", "b.jpg"])
        try await library.readFaces([
            library.result(for: "a.jpg", faces: [PeopleStoreTests.face(x: 0.1)]),
            library.result(for: "b.jpg", faces: []),
        ])
        let sam = try #require(try await library.store.perform(.moveToNewPerson([], name: "Sam")).person)
        let kai = try #require(try await library.store.perform(.moveToNewPerson([], name: "Kai")).person)
        let box = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2)
        _ = try await library.store.perform(.tag(library.id("a.jpg"), box: box, to: sam))
        let tag = try #require(try await library.store.backgroundReads.peopleSnapshot().faces.first { $0.id.isTag }?.id)

        func state() async throws -> PeopleSnapshot {
            let snapshot = try await library.store.backgroundReads.peopleSnapshot()
            return PeopleSnapshot(faces: snapshot.faces, people: snapshot.people, keyPhotos: snapshot.keyPhotos)
        }
        let before = try await state()
        for act: PeopleAct in [
            .tag(library.id("b.jpg"), box: box, to: sam), .tagNewPerson(library.id("b.jpg"), box: box, name: "Tyler"),
            .removeTags([tag]), .move([tag], to: kai),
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

    // Validates: ENR-040, ENR-024
    /// A merge of two people tagged in one photo keeps one tag there, the person merged
    /// into's, since the photo holds the merged person once; undoing the merge brings the other
    /// back.
    @Test func aMergeKeepsOneTagOfAPhoto() async throws {
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(in: makeTestDirectory(), files: ["a.jpg"])
        try await library.readFaces([library.result(for: "a.jpg", faces: [])])
        let photo = library.id("a.jpg")
        let sam = try #require(try await library.store.perform(.tagNewPerson(photo, box: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), name: "Sam")).person)
        let ian = try #require(try await library.store.perform(.tagNewPerson(photo, box: CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.2), name: "Ian")).person)
        let tags = try await library.store.backgroundReads.peopleSnapshot().faces
        let samsTag = try #require(tags.first { $0.assignment == .user(sam) }?.id)

        let outcome = try await library.store.perform(.merge(ian, into: sam))
        let merged = try await library.store.backgroundReads.peopleSnapshot()
        #expect(merged.faces.map(\.id) == [samsTag])
        #expect(merged.faces.map(\.assignment) == [.user(sam)])
        try await library.store.restore(outcome.restore)
        let undone = try await library.store.backgroundReads.peopleSnapshot()
        #expect(Set(undone.faces.map(\.id)) == Set(tags.map(\.id)))
        #expect(Set(undone.faces.map(\.assignment)) == [.user(sam), .user(ian)])
        await library.store.shutdown()
    }

    // Validates: ENR-040
    /// Deleting a person deletes their tags in the same statement (v92), whatever deletes
    /// them, so no tag names no one.
    @Test func deletingAPersonDeletesTheirTags() async throws {
        let directory = try makeTestDirectory()
        let library = try await FaceEnrichmentTests.ScannedLibrary.make(
            in: directory, files: ["a.jpg"], database: directory.appending(path: "db/catalog.sqlite")
        )
        try await library.readFaces([library.result(for: "a.jpg", faces: [PeopleStoreTests.face(x: 0.1)])])
        let face = FaceID(asset: library.id("a.jpg"), index: 0)
        let sam = try #require(try await library.store.perform(.moveToNewPerson([face], name: "Sam")).person)
        let ian = try #require(try await library.store.perform(
            .tagNewPerson(library.id("a.jpg"), box: CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.2), name: "Ian")
        ).person)
        let database = try makeTestDatabaseQueue(path: #require(library.databaseURL).path(percentEncoded: false))
        try await database.write { db in
            try db.execute(sql: "DELETE FROM person WHERE id IN (?, ?)", arguments: [sam.rawValue, ian.rawValue])
        }
        let rows = try await database.read { db in
            try Row.fetchAll(db, sql: "SELECT face_index, person_id, assignment FROM face ORDER BY face_index").map { row in
                (index: row["face_index"] as Int, person: row["person_id"] as Int64?, assignment: row["assignment"] as Int)
            }
        }
        #expect(rows.map(\.index) == [0])
        #expect(rows.first?.person == nil)
        #expect(rows.first?.assignment == FaceAssignmentColumn.open.rawValue)
        await library.store.shutdown()
    }
}

/// Tag Person in the window (`docs/design/people.md`, "Tag Person"): a click on a still names
/// a face Otos found under it, or tags the person there; a video is tagged as a whole; the
/// photo menus offer a tag's own acts; and the act is undone through the one undo stack.
@Suite(.testScope)
@MainActor
struct PersonTagViewModelTests {
    typealias Fixture = PeopleViewModelTests.Fixture

    // Validates: APP-112
    /// A click names the face Otos found under it, as `Someone Else…` does; anywhere else it
    /// tags the person there, and Save gives the tag to the person with the name typed, a new
    /// one when no one has it. Undo takes it away.
    @Test func aClickNamesTheFaceUnderItOrTagsThePersonThere() async throws {
        let fixture = try await Fixture.make(in: makeTestDirectory())
        try await fixture.show(fixture.people(), scope: .allMedia)
        let photo = fixture.stranger.asset
        try await fixture.select([photo])
        let upright = CGSize(width: 3000, height: 2000)

        // The stranger's box is (0.65, 0.3, 0.2, 0.25).
        fixture.model.placeTag(on: photo, atUprightFraction: CGPoint(x: 0.7, y: 0.4), uprightSize: upright)
        #expect(fixture.model.peopleSession.sheet?.subject == .faces([fixture.stranger]))
        fixture.model.cancelPersonSheet()

        let point = CGPoint(x: 0.5, y: 0.85)
        fixture.model.placeTag(on: photo, atUprightFraction: point, uprightSize: upright)
        let place = PersonTagPlace(photo: photo, box: PersonTag.box(around: point, uprightSize: upright))
        #expect(fixture.model.peopleSession.sheet?.subject == .tag(place))
        let sheet = try #require(fixture.model.peopleSession.sheet)
        #expect(fixture.model.personSheetContext(sheet).title == "Tag Person")
        #expect(fixture.model.personSheetRefusal(.tag(place), name: "Sam", birthday: nil) == nil)
        fixture.model.savePersonSheet(.tag(place), name: "Kai", birthday: nil)
        try await PeopleViewModelTests.waitForStore(fixture.store) {
            try await fixture.store.backgroundReads.peopleSnapshot().people.contains { $0.name == "Kai" }
        }
        let snapshot = try await fixture.store.backgroundReads.peopleSnapshot()
        let kai = try #require(snapshot.people.first { $0.name == "Kai" }?.id)
        let tag = try #require(snapshot.faces.first { $0.id.isTag })
        #expect(tag.assignment == .user(kai))
        try await PeopleViewModelTests.waitForUndo(fixture.model, title: "Undo Tag Kai")

        fixture.model.undoLastChange()
        try await PeopleViewModelTests.waitForStore(fixture.store) {
            try await !fixture.store.backgroundReads.peopleSnapshot().faces.contains { $0.id.isTag }
        }
        #expect(try await !fixture.store.backgroundReads.peopleSnapshot().people.contains { $0.name == "Kai" })
        await fixture.store.shutdown()
    }

    // Validates: APP-112
    /// The sheet refuses a person already in the photo and a hidden person's name, with the
    /// reason (DES-038).
    @Test func theTagSheetRefusesAPersonAlreadyInThePhoto() async throws {
        let fixture = try await Fixture.make(in: makeTestDirectory())
        try await fixture.show(fixture.people(), scope: .allMedia)
        let photo = fixture.hers.asset
        try await fixture.select([photo])
        let place = PersonTagPlace(photo: photo, box: CGRect(x: 0.6, y: 0.6, width: 0.2, height: 0.2))
        #expect(fixture.model.personSheetRefusal(.tag(place), name: "Sam", birthday: nil) == "Sam is already in this photo")
        #expect(fixture.model.personSheetRefusal(.tag(place), name: " ", birthday: nil) == "Enter a name")
        await fixture.store.shutdown()
    }

    // Validates: APP-112
    /// A tag's entry in the photo menus offers who it is and Remove Tag: it is no face Otos
    /// found, so This Is Not Sam, This Is Not a Face and Make Key Photo are not offered.
    @Test func aTagsMenuEntryOffersChangeToAndRemoveTag() async throws {
        let fixture = try await Fixture.make(in: makeTestDirectory())
        let photo = fixture.stranger.asset
        _ = try await fixture.store.perform(.tag(photo, box: CGRect(x: 0.4, y: 0.7, width: 0.1, height: 0.1), to: fixture.sam))
        try await fixture.show(fixture.people(), scope: .allMedia)
        try await fixture.select([photo])
        let menu = try #require(fixture.model.targetFaceMenu)
        let group = try #require(menu.groups.first { $0.person == fixture.sam })
        let tag = try #require(group.faces.first)
        #expect(tag.isTag)
        #expect(group.listTitle == "Change to")
        #expect(group.list.last?.title == "Someone Else…")
        #expect(group.corrections.map(\.title) == ["Remove Tag"])
        #expect(group.corrections.first?.command == .removeTags([tag]))

        fixture.model.performMediaItemCommand(.removeTags([tag]))
        try await PeopleViewModelTests.waitForStore(fixture.store) {
            try await !fixture.store.backgroundReads.peopleSnapshot().faces.contains { $0.id.isTag }
        }
        try await PeopleViewModelTests.waitForUndo(fixture.model, title: "Undo Remove Tag")
        await fixture.store.shutdown()
    }
}
