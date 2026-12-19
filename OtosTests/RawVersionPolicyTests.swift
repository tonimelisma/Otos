import Foundation
@testable import OtosKit
import Testing

@Suite(.testScope)
struct RawVersionPolicyTests {
    private let root = LibraryRootPath(rawValue: "/lib")

    private func id(_ path: String) -> MediaAssetID {
        MediaAssetID(libraryRootPath: root, relativePath: MediaRelativePath(rawValue: path))
    }

    private var raw: MediaAssetID {
        id("a/1.ARW")
    }

    private var jpeg: MediaAssetID {
        id("a/1.JPG")
    }

    private var heif: MediaAssetID {
        id("a/1.HIF")
    }

    private var converted: MediaAssetID {
        id("a/1 (Otos).heic")
    }

    /// What is left of a shot under a choice, converting it when the choice says so.
    private func left(_ shot: RawShot, _ choice: RawVersionChoice) -> Set<MediaAssetID> {
        let made = RawVersionPolicy.converts(shot, choice) ? converted : nil
        let files = Set([shot.raw] + shot.camera + shot.conversions + [made].compactMap(\.self))
        return files.subtracting(RawVersionPolicy.letGo(shot, choice, converted: made))
    }

    // Validates: MED-007
    /// Every combination of the two choices, for a shot the camera also wrote a JPEG of.
    @Test func aShotWithACameraFileKeepsWhatWasChosen() {
        let shot = RawShot(raw: raw, camera: [jpeg])
        #expect(left(shot, .init(converts: nil, keeps: .all)) == [raw, jpeg])
        #expect(left(shot, .init(converts: nil, keeps: .raw)) == [raw])
        #expect(left(shot, .init(converts: nil, keeps: .processed)) == [jpeg])
        #expect(left(shot, .init(converts: .heif, keeps: .all)) == [raw, jpeg, converted])
        #expect(left(shot, .init(converts: .heif, keeps: .raw)) == [raw, converted])
        #expect(left(shot, .init(converts: .heif, keeps: .processed)) == [converted])
    }

    // Validates: MED-007
    /// A RAW alone is only ever let go once a conversion stands in for it.
    @Test func aRawThatIsTheOnlyVersionStays() {
        let shot = RawShot(raw: raw)
        for keeps in KeptVersions.allCases {
            #expect(left(shot, .init(converts: nil, keeps: keeps)) == [raw])
        }
        #expect(left(shot, .init(converts: .jpeg, keeps: .all)) == [raw, converted])
        #expect(left(shot, .init(converts: .jpeg, keeps: .raw)) == [raw, converted])
        #expect(left(shot, .init(converts: .jpeg, keeps: .processed)) == [converted])
    }

    // Validates: MED-007
    /// A conversion that failed lets go of nothing, whatever else the photo has.
    @Test func withoutTheConversionEveryVersionStays() {
        for keeps in KeptVersions.allCases {
            let choice = RawVersionChoice(converts: .heif, keeps: keeps)
            for camera in [[], [jpeg]] {
                #expect(RawVersionPolicy.letGo(RawShot(raw: raw, camera: camera), choice, converted: nil).isEmpty)
            }
        }
    }

    // Validates: MED-007
    /// The camera's JPEG and HEIF count together as the camera's.
    @Test func bothCameraFilesGoTogether() {
        let shot = RawShot(raw: raw, camera: [jpeg, heif])
        #expect(left(shot, .init(converts: nil, keeps: .raw)) == [raw])
        #expect(left(shot, .init(converts: nil, keeps: .processed)) == [jpeg, heif])
    }

    // Validates: MED-007
    /// A photo already converted is converted again only once its RAW was edited, and the new
    /// conversion takes the old one's place.
    @Test func aConversionIsMadeAgainOnlyAfterAnEdit() {
        var shot = RawShot(raw: raw, conversions: [id("a/1 (Otos 0).heic")])
        let choice = RawVersionChoice(converts: .heif, keeps: .all)
        #expect(!RawVersionPolicy.converts(shot, choice))
        #expect(left(shot, .init(converts: .heif, keeps: .processed)) == Set(shot.conversions))
        shot.editedSinceConversion = true
        #expect(RawVersionPolicy.converts(shot, choice))
        #expect(left(shot, choice) == [raw, converted])
    }

    // Validates: MED-007
    /// Whatever the photo has and whatever is chosen, a version of it is left.
    @Test func somethingIsAlwaysLeft() {
        for camera in [[], [jpeg], [jpeg, heif]] {
            for conversions in [[], [id("a/1 (Otos 0).heic")]] {
                for edited in [false, true] {
                    let shot = RawShot(raw: raw, camera: camera, conversions: conversions, editedSinceConversion: edited)
                    for converts in [nil, RAWHandOffFormat.heif] {
                        for keeps in KeptVersions.allCases {
                            let choice = RawVersionChoice(converts: converts, keeps: keeps)
                            #expect(!left(shot, choice).isEmpty)
                            // Nor when the conversion could not be made.
                            let files = Set([raw] + camera + conversions)
                            #expect(!files.subtracting(RawVersionPolicy.letGo(shot, choice, converted: nil)).isEmpty)
                        }
                    }
                }
            }
        }
    }

    // Validates: APP-117
    /// The sentence shown before anything is done counts photos and files.
    @Test func theSummarySaysWhatWillHappen() {
        let shots = [RawShot(raw: raw, camera: [jpeg]), RawShot(raw: id("a/2.ARW"))]
        let all = RawVersionPolicy.summary(of: shots, .init(converts: .heif, keeps: .processed))
        #expect(all.sentence == "Convert 2 photos. Move 2 RAWs and 1 camera file to the Trash.")
        #expect(RawVersionPolicy.summary(of: shots, .init(converts: .heif, keeps: .all)).sentence == "Convert 2 photos.")
        #expect(RawVersionPolicy.summary(of: shots, .init(converts: nil, keeps: .processed)).sentence == "Move 1 RAW to the Trash.")
        #expect(RawVersionPolicy.summary(of: shots, .none).sentence == "Nothing to change.")
    }

    // Validates: APP-118
    /// The controls name the files that go to the Trash. Each name is checked against what the
    /// policy lets go of a RAW with a camera JPEG, so the words and the act cannot drift apart.
    @Test(arguments: [
        (nil, KeptVersions.all, "Nothing"),
        (nil, .raw, "JPEG or HEIF"),
        (nil, .processed, "RAW"),
        (RAWHandOffFormat.heif, .all, "Nothing"),
        (.heif, .raw, "Camera’s JPEG or HEIF"),
        (.heif, .processed, "RAW and camera’s JPEG or HEIF"),
    ])
    func theChoicesNameWhatGoesToTheTrash(converts: RAWHandOffFormat?, keeps: KeptVersions, title: String) {
        let choice = RawVersionChoice(converts: converts, keeps: keeps)
        #expect(choice.trashTitle(keeps) == title)
        let gone = RawVersionPolicy.letGo(RawShot(raw: raw, camera: [jpeg]), choice, converted: converts == nil ? nil : converted)
        #expect(gone.contains(raw) == title.contains("RAW"))
        #expect(gone.contains(jpeg) == title.contains("JPEG"))
        #expect(choice.trashQuestion == (converts == nil
                ? "For RAW + JPEG or HEIF pairs, move to Trash:" : "After converting, move to Trash:"))
    }
}
