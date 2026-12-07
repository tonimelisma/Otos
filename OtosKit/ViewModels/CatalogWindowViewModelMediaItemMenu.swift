import AppKit
import Foundation
import OSLog

/// Media context menu intents guide
///
/// The context menu on a tile or pane is the menu bar's File and Photo acts for the
/// item under the cursor. This file answers two questions at the moment the menu
/// opens: what the menu contains (`mediaItemMenuModel()`) and what each item does
/// (`performMediaItemCommand(_:)`), which maps every command onto the intent the
/// corresponding menu-bar item already calls.
///
/// The model is built synchronously because the menu is opening now. A right-click
/// on an unselected tile has just changed the selection, so the `@concurrent` Open With
/// build may not have landed; in that case the LaunchServices query runs here, on the
/// MainActor, once, under a signpost — a context-menu open is a one-off user action,
/// not layout, and Finder pays the same cost on every right-click.
extension CatalogWindowViewModel {
    func mediaItemMenuModel() -> MediaItemMenuModel {
        let targets = resolveCurrentTargetFileURLs()
        guard !targets.isEmpty else { return .empty }
        let openWith: OpenWithMenuModel
        if currentTargetFileURLs == targets, openWithMenuTask == nil {
            openWith = openWithMenu
        } else {
            let span = OtosSignpost.ui.beginInterval("OpenWithMenuSync")
            openWith = OpenWithMenuModel.make(targets: targets, workspace: workspace)
            OtosSignpost.ui.endInterval("OpenWithMenuSync", span)
            openWithMenuTask?.cancel()
            openWithMenuTask = nil
            currentTargetFileURLs = targets
            applyOpenWithMenu(openWith)
            OtosLog.ui.notice("op=ui.contextMenu.openWithSync count=\(targets.count, privacy: .public)")
        }
        var model = MediaItemMenuModel(
            openWith: openWith,
            shareItems: targets,
            canReveal: !targets.isEmpty,
            canTrash: canMoveTargetedMediaToTrash
        )
        model.faces = targetFaceMenu
        model.canTagPerson = canTagPerson
        return model
    }

    /// The targets' faces as the photo menus and the Info pane offer them (DES-113): each
    /// visible person's in the order their faces come, then the unidentified ones — one
    /// group per face in one photo, and across several photos one group only when no photo
    /// holds more than one, so every act means the faces it names. A lone group sits at the
    /// top level (`FaceMenu.isFlat`). Built by `refreshTargetFaces` into `targetFaceMenu`.
    func faceMenu(for selection: SelectionFaces) -> FaceMenu? {
        guard !selection.faces.isEmpty else { return nil }
        let shown = shownPerson?.id
        let severalPhotos = selection.photos.count > 1
        var groups = selection.people.map { person in
            personGroup(person, faces: selection.faces(of: person), in: selection, severalPhotos: severalPhotos, ownPhotos: shown == person)
        }
        let unidentified = selection.unidentified
        if !severalPhotos {
            groups += unidentified.map { unidentifiedGroup([$0], in: selection, media: nil) }
        } else if !unidentified.isEmpty, Set(unidentified.map(\.id.asset)).count == unidentified.count {
            groups.append(unidentifiedGroup(unidentified, in: selection, media: MediaCount(faces: unidentified)))
        }
        return FaceMenu(groups: groups)
    }

    private func personGroup(
        _ person: PersonID,
        faces: [PhotoFace],
        in selection: SelectionFaces,
        severalPhotos: Bool,
        ownPhotos: Bool
    ) -> FaceMenu.Group {
        let ids = faces.map(\.id)
        // A person tag only says the person is there: it is no face to correct, only to
        // remove (ADR 0047, "Person tags").
        let readIDs = ids.filter { !$0.isTag }
        let tagIDs = ids.filter(\.isTag)
        let notAFace = readIDs.isEmpty ? [] : [FaceMenu.Action(title: FaceActTitle.notAFace, command: .notAFace(readIDs), faces: readIDs)]
        let removeTag = tagIDs.isEmpty ? [] : [FaceMenu.Action(title: FaceActTitle.removeTag, command: .removeTags(tagIDs), faces: tagIDs)]
        let people = peopleState
        guard let name = people.givenName(person) else {
            // An unnamed person is named as a whole: the list merges them into the person
            // chosen, and the count is every photo of them.
            let list = likelyPeople(for: faces, in: selection) { people.mergeRefusal(person, into: $0) == nil }
                .map { FaceMenu.Action(title: $0.displayName, command: .nameAs(person, $0.id), faces: ids) }
            var corrections = notAFace + removeTag
            if ownPhotos, !readIDs.isEmpty {
                corrections.insert(FaceMenu.Action(title: FaceActTitle.notTheSamePerson, command: .notPerson(readIDs), faces: readIDs), at: 0)
            }
            return FaceMenu.Group(
                kind: .unnamed, person: person, faces: ids, tile: faces.first?.tile,
                media: people.person(person)?.media ?? MediaCount(faces: faces),
                listTitle: FaceActTitle.nameThisPerson,
                list: list + [FaceMenu.Action(title: FaceActTitle.newName, command: .addName(person), faces: ids)],
                corrections: corrections
            )
        }
        let list = likelyPeople(for: faces, in: selection) { $0 != person && people.moveRefusal(faces, to: $0) == nil }
            .map { FaceMenu.Action(title: $0.displayName, command: .giveTo(ids, $0.id), faces: ids) }
        var corrections = readIDs.isEmpty ? [] : [FaceMenu.Action(title: FaceActTitle.notPerson(name), command: .notPerson(readIDs), faces: readIDs)]
        corrections += notAFace + removeTag
        // A video's face is no key photo: its tile is one frame of many (ADR 0047). Nor is a
        // tag, which is no face.
        if !severalPhotos, let face = faces.first, !face.tile.isInVideo, !face.id.isTag {
            corrections.append(FaceMenu.Action(title: FaceActTitle.makeKeyPhoto(name), command: .makeKeyPhoto(face.id, person), faces: [face.id]))
        }
        return FaceMenu.Group(
            kind: .named(name), person: person, faces: ids, tile: faces.first?.tile,
            media: severalPhotos ? MediaCount(faces: faces) : nil,
            listTitle: FaceActTitle.changeTo,
            list: list + [FaceMenu.Action(title: FaceActTitle.someoneElse, command: .someoneElse(ids), faces: ids)],
            corrections: corrections
        )
    }

    /// Unidentified faces, at most one per photo: `Assign to` gives each person, in each
    /// photo, the face most like them.
    private func unidentifiedGroup(_ faces: [PhotoFace], in selection: SelectionFaces, media: MediaCount?) -> FaceMenu.Group {
        let ids = faces.map(\.id)
        let people = peopleState
        let allowed = { (person: PersonID) in people.moveRefusal(faces, to: person) == nil }
        let assign = { (person: PersonSummary) in
            let given = faces.count == 1 ? ids : selection.unidentifiedFacesToName(as: person.id)
            return FaceMenu.Action(title: person.displayName, command: .giveTo(given, person.id), faces: given)
        }
        return FaceMenu.Group(
            kind: .unidentified, person: nil, faces: ids, tile: faces.first?.tile,
            media: media,
            listTitle: FaceActTitle.assignTo,
            list: likelyPeople(for: faces, in: selection, allowed: allowed).map(assign)
                + [FaceMenu.Action(title: FaceActTitle.someoneElse, command: .someoneElse(ids), faces: ids)],
            corrections: [FaceMenu.Action(title: FaceActTitle.notAFace, command: .notAFace(ids), faces: ids)],
            suggestions: rankedPeople(for: faces, in: selection, allowed: allowed)?.map(assign)
        )
    }

    /// The `NSMenu` for the current targets; grid, filmstrip, loupe and compare all
    /// call this and nothing else.
    func makeMediaItemContextMenu() -> NSMenu? {
        let model = mediaItemMenuModel()
        guard !model.shareItems.isEmpty else { return nil }
        let mode = viewMode.rawValue
        OtosLog.ui.notice("op=ui.contextMenu.open count=\(model.shareItems.count, privacy: .public) mode=\(mode, privacy: .public)")
        return MediaItemContextMenu.make(
            model: model,
            icons: openWithApplicationIcons,
            perform: { [weak self] command in self?.performMediaItemCommand(command) },
            outline: { [weak self] faces in self?.outlineFaces(faces) }
        )
    }

    /// The context menu's and the Info pane's photo acts. The Info pane can still hold the
    /// faces of the scope the user left until the new one publishes, so its acts do nothing
    /// meanwhile (APP-080), as the target acts already resolve to no photo.
    func performMediaItemCommand(_ command: MediaItemCommand) {
        guard showsSelectedScope else {
            OtosLog.ui.notice("op=mediaItemCommand phase=refused reason=scopeLeft")
            return
        }
        switch command {
        case .open:
            openTargetsInDefaultApplication()
        case let .openWith(application):
            openTargets(with: application)
        case .openWithOther:
            openTargetsWithChosenApplication()
        case .copy:
            copyCurrentTargets()
        case .share:
            shareCurrentTargets(origin: .contextMenu)
        case .revealInFinder:
            revealCurrentTargetsInFinder()
        case let .choice(choice):
            submitMediaChoice(choice, origin: .contextMenu)
        case .moveToTrash:
            moveTargetedMediaToTrash()
        case let .giveTo(faces, person):
            nameFaces(faces, as: person)
        case let .someoneElse(faces):
            beginNamingFaces(faces)
        case let .nameAs(person, named):
            askMerge(person, into: named)
        case let .addName(person):
            beginEditingPerson(person)
        case let .notPerson(faces):
            removeNames(faces)
        case let .notAFace(faces):
            markNotFaces(faces)
        case let .makeKeyPhoto(face, person):
            makeKeyPhoto(face, of: person)
        case let .removeTags(tags):
            removeTags(tags)
        case .tagPerson:
            beginTaggingPerson()
        }
    }
}
