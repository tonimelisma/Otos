import SwiftUI

/// Photo ▸ Manage RAW Versions…'s sheet (ADR 0089). The L1 fact is its title, whose versions it
/// is about; the rows are L2 controls, the same ones Settings ▸ Import has, and the sentence
/// under them, which says what the button will do, is L3. The lines for what the choices cost
/// keep their room when there are none, so the sheet has one height (DES-053). Passive.
struct RawVersionSheetView: View {
    let sheet: RawVersionSheet
    let setSheet: @MainActor (RawVersionSheet) -> Void
    let confirm: @MainActor () -> Void
    let cancel: @MainActor () -> Void

    private func binding<Value>(_ keyPath: WritableKeyPath<RawVersionSheet, Value>) -> Binding<Value> {
        Binding(
            get: { sheet[keyPath: keyPath] },
            set: { value in
                var changed = sheet
                changed[keyPath: keyPath] = value
                setSheet(changed)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(sheet.title)
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 20)
            Form {
                Section {
                    RawVersionControls(
                        converts: binding(\.converts), format: binding(\.format), keeps: binding(\.keeps)
                    )
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(sheet.summary.sentence)
                        Text(sheet.warnings.joined(separator: "\n"))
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

/// The two choices about RAWs, as Settings ▸ Import and the sheet both offer them: whether they
/// are converted, and which versions a photo with more than one keeps. Neither changes the
/// other; only the format waits for Convert.
struct RawVersionControls: View {
    @Binding var converts: Bool
    @Binding var format: RAWHandOffFormat
    @Binding var keeps: KeptVersions

    var body: some View {
        Toggle("Convert RAW photos", isOn: $converts)
        Picker("Format", selection: $format) {
            Text(RAWHandOffFormat.heif.title).tag(RAWHandOffFormat.heif)
            Text(RAWHandOffFormat.jpeg.title).tag(RAWHandOffFormat.jpeg)
        }
        .disabled(!converts)
        Picker("When a photo has more than one version, keep:", selection: $keeps) {
            ForEach(KeptVersions.allCases, id: \.self) { kept in
                Text(kept.title).tag(kept)
            }
        }
        .pickerStyle(.radioGroup)
    }
}
