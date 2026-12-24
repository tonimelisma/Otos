import Foundation
@testable import OtosKit
import Testing

/// The stack rule and the collapse pass (ADR 0052): pure values, no Store.
struct PhotoStackTests {
    private let root = LibraryRootPath(rawValue: "/Library")

    private func id(_ path: String) -> MediaAssetID {
        MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: path))
    }

    /// A candidate as the Store reads it from a case-insensitive volume's row.
    private func candidate(_ path: String, _ kind: MediaKind, chosenAt: Int64? = nil) -> PhotoStackCandidate {
        let relativePath = MediaRelativePath(rawValue: path)
        return PhotoStackCandidate(
            relativePath: relativePath,
            kind: kind,
            nameKey: FilesystemNamespaceSemantics.nameKey(relativePath: relativePath, capabilities: .caseInsensitive),
            keyChosenAtUnixMs: chosenAt
        )
    }

    private func stacks(_ candidates: [PhotoStackCandidate]) -> [PhotoStack] {
        PhotoStackRule.stacks(candidates: candidates, libraryRootPath: root, pairing: .paired)
    }

    /// Cutting a stored name key gives the key of the cut path, so the rule reads stems from
    /// the keys the catalog stores: accents in either Unicode form, case on either kind of
    /// volume, a leading dot and a folder with a dot in it.
    @Test(arguments: [
        "a/Ca\u{301}fe\u{301}.JPG", "a/Café.ARW", "ΣΑΣ.JPG", "b.c/IMG_1", ".hidden", "x/.hidden", "IMG_1.tar.gz", "IMG_1.\u{301}JPG",
    ])
    func aStoredKeysStemIsTheStemsKey(path: String) {
        for capabilities in [VolumeNamespaceCapabilities.caseInsensitive, .caseSensitive] {
            let relativePath = MediaRelativePath(rawValue: path)
            let folder = relativePath.folder
            let stemPath = MediaRelativePath(rawValue: folder.isEmpty ? relativePath.stem : folder + "/" + relativePath.stem)
            let cut = FilesystemNamespaceSemantics.stemKey(
                of: FilesystemNamespaceSemantics.nameKey(relativePath: relativePath, capabilities: capabilities)
            )
            #expect(cut == FilesystemNamespaceSemantics.nameKey(relativePath: stemPath, capabilities: capabilities))
        }
    }

    // Validates: ARC-062
    @Test func aRawAndItsJPEGArePairedAndTheJPEGIsTheKey() throws {
        let pair = try #require(stacks([candidate("a/DSC1.ARW", .raw), candidate("a/dsc1.jpg", .image)]).first)
        #expect(pair.id.kind == .pair)
        #expect(Set(pair.members) == [id("a/DSC1.ARW"), id("a/dsc1.jpg")])
        #expect(pair.key == id("a/dsc1.jpg"))
        #expect(pair.rawMembers == [id("a/DSC1.ARW")])
        #expect(pair.label(of: id("a/dsc1.jpg")) == "JPG")
        #expect(pair.label(of: id("a/DSC1.ARW")) == "RAW")
    }

    // Validates: ARC-062
    @Test func anyOtherCountPairsNothing() {
        #expect(stacks([candidate("DSC1.ARW", .raw)]).isEmpty)
        #expect(stacks([candidate("DSC1.JPG", .image), candidate("DSC1.HEIC", .image)]).isEmpty)
        let threeStills = [candidate("DSC1.ARW", .raw), candidate("DSC1.JPG", .image), candidate("DSC1.HEIC", .image)]
        #expect(stacks(threeStills).isEmpty)
        #expect(stacks([candidate("a/DSC1.ARW", .raw), candidate("b/DSC1.JPG", .image)]).isEmpty)
        // A Live Photo's movie never makes or breaks a pair.
        let withMovie = [candidate("DSC1.ARW", .raw), candidate("DSC1.JPG", .image), candidate("DSC1.MOV", .video)]
        #expect(stacks(withMovie).count == 1)
    }

    // Validates: ARC-062
    @Test func theLatestChoiceIsTheKey() throws {
        let pair = try #require(stacks([
            candidate("DSC1.ARW", .raw, chosenAt: 20),
            candidate("DSC1.JPG", .image, chosenAt: 10),
        ]).first)
        #expect(pair.key == id("DSC1.ARW"))
    }

    // Validates: APP-075
    @Test func aCollapsedPairShowsItsKeyInItsKeysPlace() throws {
        let pair = try #require(stacks([candidate("DSC1.ARW", .raw), candidate("DSC1.JPG", .image)]).first)
        let all = CatalogStacks([pair])
        let ids = [id("DSC0.JPG"), id("DSC1.ARW"), id("DSC1.JPG"), id("DSC2.JPG")]
        let result = PhotoStackCollapse.collapse(
            ids: ids, dayBuckets: [nil, nil, nil, nil], coordinates: [], stacks: all, expanded: []
        )
        #expect(result.ids == [id("DSC0.JPG"), id("DSC1.JPG"), id("DSC2.JPG")])
        #expect(result.dayBuckets.count == 3)
        #expect(result.grid.collapsed(shownBy: id("DSC1.JPG")) == pair)
        #expect(result.grid.files(reachedThrough: id("DSC1.JPG")) == pair.members)
        #expect(result.grid.shownForHiddenMember[id("DSC1.ARW")] == id("DSC1.JPG"))
    }

    // Validates: APP-075
    @Test func anExpandedPairShowsEveryMemberAsItsOwnPhoto() throws {
        let pair = try #require(stacks([candidate("DSC1.ARW", .raw), candidate("DSC1.JPG", .image)]).first)
        let ids = [id("DSC1.ARW"), id("DSC1.JPG")]
        let result = PhotoStackCollapse.collapse(
            ids: ids, dayBuckets: [], coordinates: [], stacks: CatalogStacks([pair]), expanded: [pair.id]
        )
        #expect(result.ids == ids)
        #expect(ids.allSatisfy { result.grid.expanded(shownBy: $0) == pair })
        #expect(result.grid.files(reachedThrough: id("DSC1.ARW")) == [id("DSC1.ARW")])
    }

    // Validates: APP-076
    /// A collapsed pair is one photo and is not marked; expanded, each file
    /// shows its own type.
    @Test func theTileShowsTheStacksBadge() throws {
        let pair = try #require(stacks([candidate("DSC1.ARW", .raw), candidate("DSC1.JPG", .image)]).first)
        let ids = [id("DSC1.ARW"), id("DSC1.JPG")]
        let collapsed = collapse(ids, [pair]).grid
        let shown = TileStackPresentation.of(pair.key, in: collapsed)
        #expect(shown.badgeLabel == nil && shown.standsForSeveralFiles && !shown.onBand)
        let expanded = collapse(ids, [pair], expanded: [pair.id]).grid
        let raw = TileStackPresentation.of(id("DSC1.ARW"), in: expanded)
        let jpeg = TileStackPresentation.of(id("DSC1.JPG"), in: expanded)
        #expect(raw.badgeLabel == "RAW" && raw.onBand && !raw.isKey)
        #expect(jpeg.badgeLabel == "JPG" && jpeg.onBand && jpeg.isKey)
    }

    // MARK: Conversions

    private func conversion(_ path: String, chosenAt: Int64? = nil) -> PhotoStackCandidate {
        var still = candidate(path, .image, chosenAt: chosenAt)
        still.isRawConversion = true
        return still
    }

    // Validates: ARC-073
    @Test func aRawItsCameraFilesAndItsConversionAreOnePhotoShownByTheConversion() throws {
        let camera = candidate("a/DSC1.HIF", .image)
        let found = stacks([candidate("a/DSC1.ARW", .raw), camera, candidate("a/DSC1.JPG", .image), conversion("a/dsc1 (Otos).heic")])
        let photo = try #require(found.first)
        #expect(found.count == 1)
        #expect(photo.id.kind == .pair)
        #expect(photo.members.count == 4)
        #expect(photo.key == id("a/dsc1 (Otos).heic"))
        #expect(photo.conversions == [id("a/dsc1 (Otos).heic")])
        #expect(photo.photos == [photo.key])
        #expect(photo.label(of: photo.key) == "Otos")
        #expect(photo.label(of: id("a/DSC1.HIF")) == "Camera 1")
        #expect(photo.label(of: id("a/DSC1.JPG")) == "Camera 2")
        #expect(photo.label(of: id("a/DSC1.ARW")) == "RAW")
        let one = try #require(stacks([candidate("a/DSC1.ARW", .raw), camera, conversion("a/dsc1 (Otos).heic")]).first)
        #expect(one.label(of: id("a/DSC1.HIF")) == "Camera")
    }

    // Validates: ARC-073
    @Test func aConversionStaysWithWhateverVersionsAreLeft() throws {
        let raw = candidate("DSC1.ARW", .raw)
        let camera = candidate("DSC1.JPG", .image)
        let converted = conversion("DSC1 (Otos 2).jpeg")
        #expect(try #require(stacks([raw, converted]).first).key == id("DSC1 (Otos 2).jpeg"))
        let withoutRaw = try #require(stacks([camera, converted]).first)
        #expect(withoutRaw.key == id("DSC1 (Otos 2).jpeg"))
        #expect(withoutRaw.rawMembers.isEmpty)
        #expect(stacks([converted]).isEmpty)
    }

    // Validates: ARC-073
    @Test func aRawEditedSinceItsConversionIsShownUnlessTheUserChose() throws {
        var raw = candidate("DSC1.ARW", .raw)
        raw.editedSinceConversion = true
        let camera = candidate("DSC1.JPG", .image)
        #expect(try #require(stacks([raw, camera, conversion("DSC1 (Otos).heic")]).first).key == id("DSC1.ARW"))
        let chosen = try #require(stacks([raw, candidate("DSC1.JPG", .image, chosenAt: 5), conversion("DSC1 (Otos).heic")]).first)
        #expect(chosen.key == id("DSC1.JPG"))
    }

    // Validates: ARC-073
    /// The name alone makes nothing a conversion, and one in another folder is another photo's.
    @Test func aFileThatOnlyLooksLikeAConversionPairsNothing() {
        #expect(stacks([candidate("DSC1.ARW", .raw), candidate("DSC1 (Otos).heic", .image)]).isEmpty)
        #expect(stacks([candidate("a/DSC1.ARW", .raw), conversion("b/DSC1 (Otos).heic")]).isEmpty)
        let separate = PhotoStackRule.stacks(
            candidates: [candidate("DSC1.ARW", .raw), conversion("DSC1 (Otos).heic")], libraryRootPath: root, pairing: .separate
        )
        #expect(separate.isEmpty)
    }

    // Validates: ARC-073
    @Test(arguments: [
        ("DSC1 (Otos)", "DSC1"), ("DSC1 (otos 12)", "DSC1"), ("DSC1", "DSC1"), ("(Otos)", "(Otos)"),
        ("DSC1 (Otos) (Otos)", "DSC1 (Otos)"), ("DSC1 (Otos x)", "DSC1 (Otos x)"),
    ])
    func aConversionsNameGivesItsRawsStem(stem: String, raw: String) {
        #expect(RawConversionName.rawStem(of: stem) == raw)
    }

    // MARK: Shutter presses

    private func press(
        _ path: String, _ kind: MediaKind = .image, request: String? = "R1", burst: String? = nil, at capture: Double? = 1,
        chosenAt: Int64? = nil
    ) -> PhotoStackCandidate {
        var still = candidate(path, kind, chosenAt: chosenAt)
        still.captureRequestIdentifier = request
        still.burstIdentifier = burst
        still.captureLocal = capture
        return still
    }

    // Validates: ARC-062
    /// The files one shutter press made — an iPhone original and the copy Photos rendered
    /// from it, each in its own folder as an Immich account stages them — are one photo:
    /// one stack, unbadged, its key the first in name order, the user's latest choice winning.
    @Test func theFilesOfOneShutterPressAreOnePhoto() throws {
        let found = stacks([
            press("b/20240101_120000000_iOS.heic"), press("a/20240101_120000000_iOS 1.heic"),
            press("c/IMG_9.HEIC", request: "R9"),
        ])
        let photo = try #require(found.first)
        #expect(found.count == 1)
        #expect(photo.id.kind == .capture)
        #expect(photo.members == [id("a/20240101_120000000_iOS 1.heic"), id("b/20240101_120000000_iOS.heic")])
        #expect(photo.key == id("a/20240101_120000000_iOS 1.heic"))
        #expect(photo.photos == [photo.key])
        #expect(photo.rawMembers.isEmpty)
        #expect(photo.label(of: id("a/20240101_120000000_iOS 1.heic")) == "HEIC 1")
        #expect(photo.label(of: id("b/20240101_120000000_iOS.heic")) == "HEIC 2")
        let chosen = try #require(stacks([press("a/IMG_1.HEIC"), press("b/IMG_1.JPG", chosenAt: 7)]).first)
        #expect(chosen.key == id("b/IMG_1.JPG"))
        #expect(chosen.label(of: id("b/IMG_1.JPG")) == "JPG")
        #expect(stacks([press("IMG_1.HEIC"), press("IMG_2.HEIC", request: "R2")]).isEmpty)
    }

    // Validates: ARC-062
    /// A RAW+JPEG pair keeps its files when they also carry a request: a file is in one
    /// photo, and the pair is decided first.
    @Test func aPairOutranksAShutterPress() {
        let found = stacks([press("a/IMG_1.DNG", .raw), press("a/IMG_1.JPG"), press("b/IMG_1 1.JPG")])
        #expect(found.map(\.id.kind) == [.pair])
    }

    // Validates: ARC-062
    /// A shutter press is one frame of a burst, shown as its key, both its files the burst's.
    @Test func aShutterPressIsOneFrameOfABurst() throws {
        let found = stacks([
            press("a/IMG_1.HEIC", burst: "B1", at: 1), press("b/IMG_1 1.HEIC", burst: "B1", at: 1),
            press("a/IMG_2.HEIC", request: "R2", burst: "B1", at: 2),
        ])
        let photo = try #require(found.first { $0.id.kind == .capture })
        let burst = try burst(in: found)
        #expect(burst.photos == [photo.key, id("a/IMG_2.HEIC")])
        #expect(Set(burst.members) == [id("a/IMG_1.HEIC"), id("b/IMG_1 1.HEIC"), id("a/IMG_2.HEIC")])
        #expect(CatalogStacks(found).stack(containing: id("b/IMG_1 1.HEIC"))?.id == burst.id)
    }

    // MARK: Bursts

    private func frame(
        _ path: String, _ kind: MediaKind = .image, burst: String? = "B1", at capture: Double?,
        liked: Bool = false, chosenAt: Int64? = nil
    ) -> PhotoStackCandidate {
        var still = candidate(path, kind)
        still.burstIdentifier = burst
        still.captureLocal = capture
        still.choice = liked ? .liked : .notRated
        still.burstKeyChosenAtUnixMs = chosenAt
        return still
    }

    private func collapse(
        _ ids: [MediaAssetID], _ stacks: [PhotoStack], expanded: Set<PhotoStackID> = []
    ) -> PhotoStackCollapse.Result {
        PhotoStackCollapse.collapse(
            ids: ids, dayBuckets: [], coordinates: [], stacks: CatalogStacks(stacks), expanded: expanded
        )
    }

    private func burst(in stacks: [PhotoStack]) throws -> PhotoStack {
        try #require(stacks.first { $0.id.kind == .burst })
    }

    // Validates: ARC-062
    /// Stills sharing a burst identifier are one burst, its frames in capture order, its key
    /// the first frame; one carrier alone, or carriers of different bursts, make none.
    @Test func stillsSharingABurstIdentifierAreOneBurst() throws {
        let found = try burst(in: stacks([
            frame("IMG_3.HEIC", at: 3), frame("IMG_1.HEIC", at: 1), frame("IMG_2.HEIC", at: 2),
            candidate("IMG_9.HEIC", .image),
        ]))
        #expect(found.photos == [id("IMG_1.HEIC"), id("IMG_2.HEIC"), id("IMG_3.HEIC")])
        #expect(found.key == id("IMG_1.HEIC"))
        #expect(found.label == "3")
        #expect(stacks([frame("IMG_1.HEIC", at: 1)]).isEmpty)
        #expect(stacks([frame("IMG_1.HEIC", burst: "B1", at: 1), frame("IMG_2.HEIC", burst: "B2", at: 2)]).isEmpty)
    }

    // Validates: ARC-062
    /// The default key is the first Liked frame; the user's latest choice wins over it.
    @Test func aBurstsKeyIsItsChosenThenItsFirstLikedFrame() throws {
        let liked = try burst(in: stacks([
            frame("IMG_1.HEIC", at: 1), frame("IMG_2.HEIC", at: 2, liked: true), frame("IMG_3.HEIC", at: 3, liked: true),
        ]))
        #expect(liked.key == id("IMG_2.HEIC"))
        let chosen = try burst(in: stacks([
            frame("IMG_1.HEIC", at: 1, chosenAt: 5), frame("IMG_2.HEIC", at: 2, liked: true),
            frame("IMG_3.HEIC", at: 3, chosenAt: 9),
        ]))
        #expect(chosen.key == id("IMG_3.HEIC"))
    }

    // Validates: ARC-062
    /// A pair whose file carries the identifier is one frame, shown as the pair's key, and
    /// both its files are the burst's.
    @Test func aPairIsOneFrameOfABurst() throws {
        let found = stacks([
            frame("IMG_1.DNG", .raw, burst: nil, at: 1), frame("IMG_1.JPG", at: 1), frame("IMG_2.JPG", at: 2),
        ])
        let pair = try #require(found.first { $0.id.kind == .pair })
        let burst = try burst(in: found)
        #expect(burst.photos == [pair.key, id("IMG_2.JPG")])
        #expect(Set(burst.members) == [id("IMG_1.DNG"), id("IMG_1.JPG"), id("IMG_2.JPG")])
        #expect(burst.isRaw(id("IMG_1.DNG")))
    }

    // Validates: APP-075
    /// A collapsed burst is its key frame's one tile; Move to Trash on it reaches every file
    /// of every frame; a file it hides goes to that tile, through its pair.
    @Test func aCollapsedBurstIsOneTileReachingEveryFile() throws {
        let found = stacks([
            frame("IMG_1.DNG", .raw, burst: nil, at: 1), frame("IMG_1.JPG", at: 1), frame("IMG_2.JPG", at: 2),
            candidate("IMG_9.JPG", .image),
        ])
        let burst = try burst(in: found)
        let ids = [id("IMG_1.DNG"), id("IMG_1.JPG"), id("IMG_2.JPG"), id("IMG_9.JPG")]
        let result = collapse(ids, found)
        #expect(result.ids == [id("IMG_1.JPG"), id("IMG_9.JPG")])
        #expect(result.grid.collapsed(shownBy: id("IMG_1.JPG")) == burst)
        #expect(Set(result.grid.files(reachedThrough: id("IMG_1.JPG"))) == Set(burst.members))
        #expect(result.grid.shownForHiddenMember[id("IMG_1.DNG")] == id("IMG_1.JPG"))
        #expect(result.grid.shownForHiddenMember[id("IMG_2.JPG")] == id("IMG_1.JPG"))
        #expect(TileStackPresentation.of(id("IMG_1.JPG"), in: result.grid).badgeLabel == "2")
    }

    // Validates: APP-094
    /// Shown separately (Settings), a RAW and its processed file pair nothing: each is its own
    /// photo, and a burst's frames are the stills that carry its identifier.
    @Test func separatelyARawAndItsProcessedFileAreTwoPhotos() throws {
        let files = [
            frame("IMG_1.DNG", .raw, burst: nil, at: 1), frame("IMG_1.JPG", at: 1), frame("IMG_2.JPG", at: 2),
            candidate("DSC1.ARW", .raw), candidate("DSC1.JPG", .image),
        ]
        let separate = PhotoStackRule.stacks(candidates: files, libraryRootPath: root, pairing: .separate)
        #expect(!separate.contains { $0.id.kind == .pair })
        let burst = try burst(in: separate)
        #expect(burst.photos == [id("IMG_1.JPG"), id("IMG_2.JPG")])
        #expect(!burst.members.contains(id("IMG_1.DNG")))
        #expect(stacks(files).contains { $0.id.kind == .pair }, "paired, the same files make pairs")
    }

    // Validates: APP-076
    /// An expanded burst shows every frame on its band, a pair frame still collapsed with its
    /// own badge; expanding that pair too shows both its files, and each is its own photo.
    @Test func anExpandedBurstShowsItsFramesAndTheirPairs() throws {
        let found = stacks([
            frame("IMG_1.DNG", .raw, burst: nil, at: 1), frame("IMG_1.JPG", at: 1), frame("IMG_2.JPG", at: 2),
        ])
        let pair = try #require(found.first { $0.id.kind == .pair })
        let burst = try burst(in: found)
        let ids = [id("IMG_1.DNG"), id("IMG_1.JPG"), id("IMG_2.JPG")]

        let framesShown = collapse(ids, found, expanded: [burst.id])
        #expect(framesShown.ids == [id("IMG_1.JPG"), id("IMG_2.JPG")])
        let pairFrame = TileStackPresentation.of(id("IMG_1.JPG"), in: framesShown.grid)
        #expect(pairFrame.badgeLabel == nil && pairFrame.onBand)
        #expect(framesShown.grid.collapsed(shownBy: id("IMG_1.JPG")) == pair)
        #expect(framesShown.grid.expanded(shownBy: id("IMG_2.JPG")) == burst)
        #expect(framesShown.grid.files(reachedThrough: id("IMG_2.JPG")) == [id("IMG_2.JPG")])

        let filesShown = collapse(ids, found, expanded: [burst.id, pair.id])
        #expect(filesShown.ids == ids)
        #expect(filesShown.grid.expanded(shownBy: id("IMG_1.DNG")) == pair)
        #expect(filesShown.grid.photo(shownBy: id("IMG_1.DNG")) == pair)
    }

    // Validates: APP-075
    /// A stack with one member present is no stack here. A filter that leaves one member of a
    /// pair shows it as an ordinary photo. A burst with one frame present is no burst, even
    /// when that frame is an expanded pair whose two files are both present: the pair is one
    /// frame, so the burst neither collapses its files to one tile nor carries Move to Trash to
    /// frames the scope hides.
    @Test func aStackWithOneMemberPresentIsNotOneHere() throws {
        let lone = try #require(stacks([candidate("DSC1.ARW", .raw), candidate("DSC1.JPG", .image)]).first)
        let alone = PhotoStackCollapse.collapse(
            ids: [id("DSC1.ARW")], dayBuckets: [], coordinates: [], stacks: CatalogStacks([lone]), expanded: []
        )
        #expect(alone.ids == [id("DSC1.ARW")])
        #expect(alone.grid == .empty)

        let found = stacks([
            frame("IMG_1.DNG", .raw, burst: nil, at: 1), frame("IMG_1.JPG", at: 1), frame("IMG_2.JPG", at: 2),
            frame("IMG_3.JPG", at: 3),
        ])
        let pair = try #require(found.first { $0.id.kind == .pair })
        let ids = [id("IMG_1.DNG"), id("IMG_1.JPG")]
        let result = collapse(ids, found, expanded: [pair.id])
        #expect(result.ids == ids)
        #expect(result.grid.collapsed(shownBy: id("IMG_1.JPG")) == nil)
        #expect(result.grid.expanded(shownBy: id("IMG_1.DNG")) == pair)
        #expect(result.grid.files(reachedThrough: id("IMG_1.JPG")) == [id("IMG_1.JPG")])
        #expect(result.grid.shownForHiddenMember.isEmpty)
    }

    // Validates: APP-075
    /// A choice on a collapsed stack is its key's: the stack carries the key's choice, a
    /// pair's from the file it shows and a burst's from its key frame's shown file.
    @Test func aStackCarriesItsKeysChoice() throws {
        var jpeg = candidate("DSC1.JPG", .image)
        jpeg.choice = .disliked
        var raw = candidate("DSC1.ARW", .raw, chosenAt: 5)
        raw.choice = .liked
        #expect(try #require(stacks([candidate("DSC1.ARW", .raw), jpeg]).first).keyChoice == .disliked)
        #expect(try #require(stacks([raw, jpeg]).first).keyChoice == .liked)

        var first = frame("IMG_1.HEIC", at: 1)
        first.choice = .disliked
        #expect(try burst(in: stacks([first, frame("IMG_2.HEIC", at: 2)])).keyChoice == .disliked)
        #expect(try burst(in: stacks([first, frame("IMG_2.HEIC", at: 2, liked: true)])).keyChoice == .liked)
    }
}

/// A change of expansion collapses again only the stacks it reaches
/// (`PhotoStackCollapse.changingExpansion`): its result is the full collapse's, and its edit
/// turns the collapsed order it started from into the new one.
struct PhotoStackExpansionChangeTests {
    private let root = LibraryRootPath(rawValue: "/Library")

    private func id(_ index: Int) -> MediaAssetID {
        MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: "IMG_\(index).JPG"))
    }

    /// Forty files: some adjacent pairs, some runs of frames (a frame a file or a pair) as
    /// bursts, keyed at a random member.
    private func library(using generator: inout SplitMix) -> [PhotoStack] {
        var stacks: [PhotoStack] = []
        var index = 0
        var burstFrames: [[MediaAssetID]] = []
        func closeBurst() {
            if burstFrames.count >= 2 {
                let members = burstFrames.flatMap(\.self)
                stacks.append(PhotoStack(
                    id: PhotoStackID(kind: .burst, libraryRootPath: root, key: "b\(stacks.count)"),
                    members: members,
                    key: burstFrames.randomElement(using: &generator)![0],
                    keyChoice: .notRated,
                    rawMembers: [],
                    photos: burstFrames.map { $0[0] }
                ))
            }
            burstFrames = []
        }
        while index < 40 {
            let isPair = index < 39 && Int.random(in: 0 ..< 3, using: &generator) == 0
            let frame = isPair ? [id(index), id(index + 1)] : [id(index)]
            if isPair {
                stacks.append(PhotoStack(
                    id: PhotoStackID(kind: .pair, libraryRootPath: root, key: "p\(index)"),
                    members: frame,
                    key: frame[Int.random(in: 0 ... 1, using: &generator)],
                    keyChoice: .notRated,
                    rawMembers: [frame[1]],
                    photos: [frame[0]]
                ))
            }
            index += frame.count
            if Int.random(in: 0 ..< 3, using: &generator) == 0 {
                closeBurst()
            } else {
                burstFrames.append(frame)
            }
        }
        closeBurst()
        return stacks
    }

    // Validates: APP-088
    @Test func aChangedExpansionIsTheFullCollapse() {
        var generator = SplitMix(seed: 52)
        var changedOrders = 0
        for _ in 0 ..< 300 {
            let found = library(using: &generator)
            let stacks = CatalogStacks(found)
            // Some files filtered out, as a scope or filter leaves a stack partly present.
            let ids = (0 ..< 40).filter { _ in Int.random(in: 0 ..< 6, using: &generator) != 0 }.map(id)
            let dayBuckets = ids.indices.map { Optional(Date(timeIntervalSince1970: Double($0 / 7) * 86400)) }
            let coordinates = ids.indices.map { PlaceCoordinate(latitude: Double($0), longitude: 0) }
            let stackIDs = found.map(\.id)
            func drawn() -> Set<PhotoStackID> {
                Set(stackIDs.filter { _ in Bool.random(using: &generator) })
            }
            let before = drawn()
            let after = drawn()
            let held = PhotoStackCollapse.collapse(
                ids: ids, dayBuckets: dayBuckets, coordinates: coordinates, stacks: stacks, expanded: before
            )
            let full = PhotoStackCollapse.collapse(
                ids: ids, dayBuckets: dayBuckets, coordinates: coordinates, stacks: stacks, expanded: after
            )
            let changed = PhotoStackCollapse.changingExpansion(
                of: held, ids: ids, dayBuckets: dayBuckets, coordinates: coordinates,
                stacks: stacks, from: before, to: after
            )
            #expect(changed.result == full)
            let edited = held.ids.editing(
                removing: changed.edit.removed,
                inserting: changed.edit.inserted.map { (position: $0, element: full.ids[$0]) }
            )
            #expect(edited == full.ids)
            let removed = Set(changed.edit.removed.map { held.ids[$0] })
            #expect(removed.isDisjoint(with: full.ids))
            changedOrders += changed.edit.isEmpty ? 0 : 1
        }
        #expect(changedOrders > 100)
    }
}
