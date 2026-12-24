import SwiftUI

/// The shown-file switch (ADR 0052, DES-117): which file of a RAW+JPEG pair or of a shutter
/// press the loupe and the edit panel show and edit. One view for both surfaces, calling one
/// intent (`CatalogWindowViewModel.showPhotoFile`). A pair's processed file comes first, as
/// it is the pair's default; each segment is named by its file's own type (`JPG`, `HEIC`,
/// `RAW`), or by who made it in a photo Otos converted (`Otos`, `Camera`, `RAW`), numbered
/// where files share a name (`HEIC 1`, `HEIC 2`).
struct ShownFileSwitch: View {
    let photo: PhotoStack
    let shown: MediaAssetID
    let onSelect: (MediaAssetID) -> Void

    private var members: [MediaAssetID] {
        photo.members.filter { !photo.isRaw($0) } + photo.members.filter(photo.isRaw)
    }

    var body: some View {
        Picker("Shown File", selection: Binding(get: { shown }, set: onSelect)) {
            ForEach(members, id: \.self) { member in
                Text(photo.label(of: member))
                    .tag(member)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help(photo.id.kind == .pair && photo.conversions.isEmpty
            ? "Choose which file of this RAW+JPEG pair is shown and edited"
            : "Choose which of this photo’s files is shown and edited")
        .accessibilityLabel("Shown file")
    }
}
