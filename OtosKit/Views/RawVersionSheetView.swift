import SwiftUI

/// Photo ▸ Manage RAW Versions…'s sheet (ADR 0089). The L1 fact is its title, whose versions it
/// is about; the rows are L2 controls, the same ones Settings ▸ RAW Photos has, and the sentence
/// under them, which says what the button will do, is L3. The lines for the look of what is
/// converted and for what the choices cost keep their room when there are none, so the sheet has
/// one height (DES-053). Passive.
struct RawVersionSheetView: View {
    let sheet: RawVersionSheet
    /// The Auto unedited RAWs get, which their conversions show; nil for none.
    let look: AutoKind?
    let setSheet: @MainActor (RawVersionSheet) -> Void
    let confirm: @MainActor () -> Void
    let cancel: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(sheet.title)
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 20)
            Form {
                Section {
                    RawVersionControls(choice: Binding(
                        get: { sheet.choice },
                        set: { value in
                            var changed = sheet
                            changed.choice = value
                            setSheet(changed)
                        }
                    ))
                } footer: {
                    let notes = sheet.notes(look: look)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(sheet.summary.sentence)
                        // An empty text reserves no lines; a space does.
                        Text(notes.isEmpty ? " " : notes.joined(separator: "\n"))
                            .lineLimit(2, reservesSpace: true)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(sheet.actionTitle, action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(sheet.changed.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The two choices about RAWs, as Settings ▸ RAW Photos and the sheet both offer them: whether
/// they are converted and to what, and which files go to the Trash, in words that follow the
/// first (`RawVersionChoice.trashTitle`). Neither changes the other.
struct RawVersionControls: View {
    @Binding var choice: RawVersionChoice

    var body: some View {
        Picker("Convert to", selection: $choice.converts) {
            Text("Don’t convert").tag(RAWHandOffFormat?.none)
            Divider()
            Text(RAWHandOffFormat.heif.title).tag(RAWHandOffFormat?.some(.heif))
            Text(RAWHandOffFormat.jpeg.title).tag(RAWHandOffFormat?.some(.jpeg))
        }
        Picker(choice.trashQuestion, selection: $choice.keeps) {
            ForEach(KeptVersions.allCases, id: \.self) { kept in
                Text(choice.trashTitle(kept)).tag(kept)
            }
        }
        .pickerStyle(.radioGroup)
    }
}
