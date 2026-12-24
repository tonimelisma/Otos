import SwiftUI

/// The trailing edit panel (ADR 0036, `docs/design/edit-panel.md`). Passive: it renders
/// the draft recipe and the open photo's facts it is given, and reports each control's
/// movement and drag state to the view model, which owns saving, rendering and undo.
///
/// The controls stay in place and disabled while there is no single photo to edit, while it
/// is still being opened, or while its original can't be read (DES-053); their tooltip says
/// which (DES-038), and an original being downloaded, or one that can't be read, is also said
/// in the histogram's well (DES-100), where its picture would be.
///
/// Each section folds under its heading's disclosure triangle (`hig-validation.md` F-16).
/// Which sections are folded is the person's own arrangement of the panel, kept across
/// launches by the window's view model (`toggleEditSectionFold`); the crop tool's section is
/// shown while the tool is on.
///
/// Under the photo's name sit the histogram (DES-100) and the edit as a whole: Show
/// Original, Auto and Revert to Original. The adjustment the keyboard moves (, . = -) is marked
/// and scrolled into view; double-clicking a control's name resets it.
struct EditPanelView: View {
    let photoName: String?
    let facts: EditPhotoFacts?
    /// How opening the photo's original stands: what the well and the disabled controls say.
    /// One that could not be read opens again when the file or its library changes.
    let original: EditOriginalState
    let recipe: EditRecipe
    let histogram: EditHistogram?
    let header: EditPanelHeaderState
    let selectedControl: EditControl?
    let isPickingNeutral: Bool
    let canPickNeutral: Bool
    let crop: EditPanelCropState
    let setValue: @MainActor (Double, EditControl) -> Void
    let setDragging: @MainActor (Bool, EditControl) -> Void
    let resetSection: @MainActor (EditSection) -> Void
    let toggleNeutralPicker: @MainActor () -> Void
    let cropActions: EditPanelCropActions
    let setLensCorrection: @MainActor (Bool) -> Void
    let resetControl: @MainActor (EditControl) -> Void
    let headerActions: EditPanelHeaderActions
    /// The photo of several files being edited, for the shown-file switch under the name
    /// (DES-117); nil for any other photo.
    var fileSwitch: ShownFileSwitchTarget?
    var showPhotoFile: @MainActor (MediaAssetID) -> Void = { _ in }
    /// The sections the person folded, and the intent that folds or opens one.
    let folded: Set<EditSection>
    let toggleFold: @MainActor (EditSection) -> Void
    /// The edited sections turned off in the loupe, and the intent that turns one off or on.
    var sectionsOff: Set<EditSection> = []
    var toggleSection: @MainActor (EditSection) -> Void = { _ in }
    /// A video's Trim section: whether its trim UI can be shown now, and the intent that
    /// shows it (Photo ▸ Trim Video…, ⌘T).
    var canTrim = false
    var trim: @MainActor () -> Void = {}
    /// A video's Source line: what its recording is (ADR 0071). Nil is Automatic.
    var setSource: @MainActor (VideoSourceChoice?) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The color whose sliders the Color Mixer shows; nil is every color at once.
    @State private var mixerColor: ColorMixer.Color?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(photoName ?? "No Selection")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityAddTraits(.isHeader)
                        if let fileSwitch {
                            ShownFileSwitch(photo: fileSwitch.photo, shown: fileSwitch.shown, onSelect: showPhotoFile)
                        }
                        EditHistogramView(histogram: histogram, original: original)
                        headerRow
                        if facts?.isVideo == true {
                            sourceRow
                        }
                    }
                    // A section the photo has nothing to adjust in is left out (ADR 0036): Optics
                    // without a lens profile, the RAW8-only Detail controls on other photos.
                    ForEach(EditSection.allCases.filter { $0.isAvailable(facts ?? .still) }) { section in
                        // Photos' Adjust list: a hairline above each section, so where one
                        // ends and the next begins reads without counting whitespace.
                        Divider()
                        sectionView(section)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: selectedControl) { _, control in
                if let control {
                    switch control {
                    case let .mixer(color, _): mixerColor = color
                    case .allColors: mixerColor = nil
                    default: break
                    }
                    proxy.scrollTo(control.id)
                }
            }
        }
    }

    /// The edit as a whole: Show Original, a toggle drawn pressed while the loupe shows the
    /// unedited photo (DES-097's idiom), Auto, and Revert to Original.
    private var headerRow: some View {
        HStack(spacing: 8) {
            Toggle(
                isOn: Binding(get: { header.isShowingOriginal }, set: { _ in headerActions.toggleShowOriginal() })
            ) {
                Image(systemName: "square.split.2x1")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .disabled(unavailableHelp != nil || !(header.canShowOriginal || header.isShowingOriginal))
            .help(showOriginalHelp)
            .accessibilityLabel("Show Original")
            // iPhone Photos' and Lightroom's Auto: every adjustment but straighten and crop,
            // read from the picture (ADR 0068).
            autoButton
                .controlSize(.small)
                .disabled(unavailableHelp != nil || !header.canAuto)
                .help(autoHelp)
            Spacer()
            Button("Revert to Original", action: headerActions.revert)
                .controlSize(.small)
                .disabled(unavailableHelp != nil || !header.canRevert)
                .help(unavailableHelp ?? "Remove every edit from this photo")
        }
    }

    /// A RAW's Auto has a menu of its two kinds beside it, the one the photo's values came from
    /// checked; a click on Auto itself uses the one Settings names (ADR 0088). Any other photo has
    /// one Auto, so no menu.
    @ViewBuilder
    private var autoButton: some View {
        if header.namedAutos.isEmpty {
            Button("Auto") { headerActions.auto(nil) }
        } else {
            Menu("Auto") {
                ForEach(header.namedAutos) { kind in
                    Toggle(kind.title, isOn: Binding(get: { recipe.auto == kind }, set: { _ in headerActions.auto(kind) }))
                }
            } primaryAction: {
                headerActions.auto(nil)
            }
            .fixedSize()
        }
    }

    /// A video's Source line (DES-054): `Source`, then a pop-up of what the recording is —
    /// Automatic (what the source stage detected), each log encoding by maker, Neutral HLG or
    /// Finished — titled with the source in use (ADR 0071). It sits with the edit as a whole
    /// because the source is below every adjustment, not one of them.
    private var sourceRow: some View {
        HStack(spacing: 7) {
            Text("Source")
                .font(.body)
            Spacer(minLength: 0)
            Picker(
                "Source",
                selection: Binding(
                    get: { VideoSourceMenuSelection(recipe.source) },
                    set: { setSource($0.choice) }
                )
            ) {
                Section("Automatic") {
                    Text(VideoSourcePresentation.automaticName(detected: facts?.videoSource))
                        .tag(VideoSourceMenuSelection.automatic)
                }
                ForEach(VideoSourcePresentation.makers) { maker in
                    Section(maker.name) {
                        ForEach(maker.encodings, id: \.self) { encoding in
                            Text(VideoSourcePresentation.name(encoding)).tag(VideoSourceMenuSelection.log(encoding))
                        }
                    }
                }
                Divider()
                Text(VideoSourcePresentation.name(.neutral)).tag(VideoSourceMenuSelection.neutral)
                Text(VideoSourcePresentation.name(.finished)).tag(VideoSourceMenuSelection.finished)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(unavailableHelp != nil)
            .help(unavailableHelp ?? "What the recording is: log is converted to HDR, and Auto keeps a finished video’s tones")
        }
    }

    private var autoHelp: String {
        if let unavailableHelp {
            return unavailableHelp
        }
        return header.isReadingAuto ? "Reading the picture for Auto" : "Set the light and color from the picture"
    }

    private var showOriginalHelp: String {
        if let unavailableHelp {
            return unavailableHelp
        }
        if header.isShowingOriginal {
            return "Show Edited"
        }
        return header.canShowOriginal ? "Show Original" : "Open an edited photo in the loupe to show its original"
    }

    /// Why the controls are disabled, or nil when they act.
    private var unavailableHelp: String? {
        if photoName == nil {
            return "Select one photo or video to edit"
        }
        return EditHistogramView.title(original) ?? (facts == nil ? "Preparing to edit" : nil)
    }

    private func isOpen(_ section: EditSection) -> Bool {
        (section == .crop && crop.isCropping) || !folded.contains(section)
    }

    private func fold(_ section: EditSection) {
        // The crop tool's section stays open while the tool is on. Its heading is not
        // disabled for that: the section in use must not read as unavailable.
        guard !(section == .crop && crop.isCropping) else { return }
        // DES-070 for content appearing; DES-075 under Reduce Motion. The content fades
        // in place either way, so nothing translates.
        withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.25)) {
            toggleFold(section)
        }
    }

    private func sectionView(_ section: EditSection) -> some View {
        let open = isOpen(section)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                // A disclosure triangle: pointing in from the leading edge while folded,
                // down while open (Disclosure controls). Photos' section heading: the
                // triangle, the section's symbol and its name, larger than a control's.
                Button {
                    fold(section)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .foregroundStyle(.secondary)
                            .frame(width: Self.disclosureWidth)
                        Image(systemName: section.symbol)
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                        Text(section.title)
                            .font(.title3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.title)
                .accessibilityValue(open ? "expanded" : "collapsed")
                .accessibilityAddTraits(.isHeader)
                .help(open ? "Hide \(section.title)" : "Show \(section.title)")
                // A section with changes says so beside its name, as Photos' adjustments and
                // Lightroom's panels do: a checkmark in the accent, which turns the section's
                // changes off in the loupe to compare, and on again (DES-122).
                if unavailableHelp == nil, !section.isNeutral(in: recipe) {
                    let off = sectionsOff.contains(section)
                    Button {
                        toggleSection(section)
                    } label: {
                        Image(systemName: off ? "circle" : "checkmark.circle.fill")
                            .foregroundStyle(off ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                    .help(off ? "Show the photo with its \(section.title) changes" : "Show the photo without its \(section.title) changes")
                    .accessibilityLabel("\(section.title) changes")
                    .accessibilityValue(off ? "off" : "on")
                }
                Spacer()
                // Quiet beside the heading: a text button, so a column of section headings
                // does not read as a column of push buttons.
                let resetDisabled = unavailableHelp != nil || section.isNeutral(in: recipe)
                Button("Reset") { resetSection(section) }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    // A forced color would hide the disabled state, so it steps down a
                    // level of its own when there is nothing to reset.
                    .foregroundStyle(resetDisabled ? .tertiary : .primary)
                    .disabled(resetDisabled)
                    .help(unavailableHelp ?? section.resetActionName)
            }
            if open {
                sectionControls(section)
                    // Indented under the heading, as Photos' controls sit under theirs, so
                    // the headings form one edge the eye runs down.
                    .padding(.leading, Self.contentIndent)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func sectionControls(_ section: EditSection) -> some View {
        if section == .trim {
            trimControls
        } else if section == .crop {
            cropControls
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if section == .color {
                    whiteBalancePicker
                }
                if section == .optics {
                    lensCorrectionToggle
                }
                if section == .colorMixer {
                    mixerColors
                }
                ForEach(section.controls.filter { $0.isAvailable(facts ?? .still) && isShown($0) }) { control in
                    sliderRow(control)
                }
            }
        }
    }

    /// The Color Mixer shows the sliders of one color, or of all, at a time.
    private func isShown(_ control: EditControl) -> Bool {
        switch control {
        case .allColors: mixerColor == nil
        case let .mixer(color, _): mixerColor == color
        default: true
        }
    }

    /// Lightroom desktop's row of color dots: All, then the eight colors. The one whose sliders
    /// are shown is ringed, and its name is said at the row's start, never by color alone (DES-029).
    private var mixerColors: some View {
        HStack(spacing: 6) {
            Text(mixerColor?.title ?? "All")
                .font(.body)
                .lineLimit(1)
            Spacer(minLength: 0)
            mixerDot(nil)
            ForEach(ColorMixer.Color.allCases, id: \.self) { mixerDot($0) }
        }
    }

    private func mixerDot(_ color: ColorMixer.Color?) -> some View {
        let title = color?.title ?? "All Colors"
        return Button {
            mixerColor = color
        } label: {
            Circle()
                .fill(color.map { AnyShapeStyle($0.swatch) } ?? AnyShapeStyle(
                    AngularGradient(colors: ColorMixer.Color.allCases.map(\.swatch) + [ColorMixer.Color.red.swatch], center: .center)
                ))
                .frame(width: 12, height: 12)
                .padding(2)
                .overlay {
                    if mixerColor == color {
                        Circle().strokeBorder(.primary, lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(mixerColor == color ? .isSelected : [])
    }

    /// Crop is one tool with three jobs, so its rows stand in three groups a step apart —
    /// straightening, turning, framing — inside the one section, as Lightroom Classic's
    /// Crop & Straighten panel groups Aspect and Angle (DES-092). The row labels name the
    /// groups; no sub-headings.
    private var cropControls: some View {
        // A video is turned, flipped and cropped but never straightened, levelled or given
        // a suggested crop (issue #7): those rows are a still's, as Detail's are a RAW's.
        let isVideo = facts?.isVideo == true
        return VStack(alignment: .leading, spacing: Self.cropGroupSpacing) {
            cropTool
            if !isVideo {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(EditSection.crop.controls.filter { $0.isAvailable(facts ?? .still) }) { control in
                        sliderRow(control)
                    }
                    levelRow
                }
            }
            orientationButtons
            VStack(alignment: .leading, spacing: 4) {
                aspectRow
                if !isVideo {
                    suggestionsRow
                }
            }
        }
    }

    /// A video's trimmed range, start and end on one line each as the other controls read
    /// (DES-017), and the button that shows the player's trim UI.
    private var trimControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            trimRow("Start", value: recipe.trimStart.map(Self.formattedTime) ?? "Beginning")
            trimRow("End", value: recipe.trimEnd.map(Self.formattedTime) ?? "End")
            HStack {
                Spacer()
                Button("Trim…", action: trim)
                    .controlSize(.small)
                    .disabled(unavailableHelp != nil || !canTrim)
                    .help(unavailableHelp ?? (canTrim ? "Trim the video" : "Open the video in the loupe to trim it"))
            }
        }
    }

    private func trimRow(_ title: String, value: String) -> some View {
        let untouched = recipe.trimStart == nil && recipe.trimEnd == nil
        return HStack {
            Text(title)
            Spacer()
            Text(value)
                .monospacedDigit()
        }
        .foregroundStyle(untouched ? .secondary : .primary)
        .accessibilityElement(children: .combine)
    }

    /// Seconds as minutes, seconds and tenths: `0:07.4`, `12:03.0`.
    static func formattedTime(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }

    private func sliderRow(_ control: EditControl) -> some View {
        EditSliderRow(
            title: control.title,
            formattedValue: facts.map { control.formatted(recipe, facts: $0) } ?? EditSliderRow.noValue,
            value: control.sliderValue(in: recipe, facts: facts ?? .still),
            neutral: control.sliderValue(in: control.reset(recipe), facts: facts ?? .still),
            range: control.sliderRange(facts ?? .still),
            scaleLabels: control.scaleLabels(facts ?? .still),
            isSelected: selectedControl == control,
            reset: { resetControl(control) },
            setValue: { setValue($0, control) },
            setDragging: { setDragging($0, control) },
            enter: { text in
                guard let facts, let position = control.position(fromEntered: text, facts: facts) else {
                    return false
                }
                setValue(position, control)
                return true
            }
        )
        .disabled(unavailableHelp != nil)
        .help(unavailableHelp ?? "")
        .id(control.id)
    }

    /// The disclosure triangle's column, and the indent that puts a section's controls
    /// under its symbol (DES-050 steps).
    static let disclosureWidth: CGFloat = 12
    static let contentIndent: CGFloat = 16
    /// The gap between Crop's groups: wider than a row's, narrower than a section's hairline
    /// and heading, so the groups read as parts of one section (DES-050 steps).
    static let cropGroupSpacing: CGFloat = 12

    /// The crop tool's switch: Done while it is on, which Return answers.
    private var cropTool: some View {
        Button {
            cropActions.toggleTool()
        } label: {
            Label(crop.isCropping ? "Done" : "Crop", systemImage: "crop")
        }
        .controlSize(.small)
        .keyboardShortcut(crop.isCropping ? .defaultAction : nil)
        .disabled(unavailableHelp != nil || !(crop.canCrop || crop.isCropping))
        .help(cropToolHelp)
    }

    /// The aspect choice, introduced by its label so its options read without opening it
    /// (Pop-up buttons; `hig-validation.md` F-14), and Rotate Aspect.
    private var aspectRow: some View {
        HStack(spacing: 8) {
            Text("Aspect")
                .font(.body)
                .foregroundStyle(crop.isCropping ? .primary : .secondary)
            Spacer()
            Picker("Aspect", selection: Binding(get: { crop.aspect }, set: { cropActions.setAspect($0) })) {
                ForEach(CropAspect.allCases) { aspect in
                    Text(aspect.title).tag(aspect)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .disabled(!crop.isCropping)
            .help(crop.isCropping ? "Aspect" : "Start cropping to choose an aspect")
            Button {
                cropActions.rotateAspect()
            } label: {
                Image(systemName: crop.isLandscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate")
            }
            .controlSize(.small)
            .disabled(!crop.isCropping || crop.aspect == .free)
            .help("Rotate Aspect")
            .accessibilityLabel("Rotate Aspect")
        }
    }

    /// The two ways to level the photo: Auto, by its level reading (the camera's gravity
    /// reading, else GeoCalib's), and a line drawn on it. Auto is unavailable while the photo is
    /// read and when no reading is trusted, its tooltip saying which (DES-038). The label-left
    /// row is Suggested's (DES-017).
    private var levelRow: some View {
        HStack(spacing: 4) {
            Text("Level")
                .font(.body)
                .fixedSize()
                .foregroundStyle(unavailableHelp == nil ? .primary : .secondary)
            Spacer()
            Button("Auto", action: cropActions.autoStraighten)
                .controlSize(.small)
                .disabled(unavailableHelp != nil || !crop.autoStraighten.isAvailable)
                .help(unavailableHelp ?? crop.autoStraighten.help(
                    available: crop.autoStraighten.source == .gravity
                        ? "Straighten by the camera’s level reading"
                        : "Straighten by the level read from the photo",
                    reading: "Reading the photo’s level",
                    none: "No reliable level for this photo"
                ))
            straightenLineTool
        }
    }

    /// Lightroom Classic's Angle tool: armed, the next drag on the canvas draws a line the
    /// photo is leveled along, turning the crop tool on if it is off. Drawn pressed while
    /// armed (DES-097's idiom); ⌘-drag on the canvas does the same without arming it.
    private var straightenLineTool: some View {
        Toggle(isOn: Binding(get: { crop.isDrawingLine }, set: { _ in cropActions.toggleLine() })) {
            Image(systemName: "ruler")
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .disabled(unavailableHelp != nil || !(crop.canCrop || crop.isCropping))
        .help(unavailableHelp ?? "Draw along a line that should be level (or ⌘-drag on the photo while cropping)")
        .accessibilityLabel("Level Along a Line")
    }

    /// The crop FocalNet suggests for the frame as saved, one step; unavailable while the
    /// frame is read and when FocalNet keeps it whole, its tooltip saying which (DES-038).
    private var suggestionsRow: some View {
        HStack(spacing: 4) {
            Text("Suggested")
                .font(.body)
                .foregroundStyle(unavailableHelp == nil ? .primary : .secondary)
                .fixedSize()
            Spacer()
            Button("Crop", action: cropActions.autoCrop)
                .controlSize(.small)
                .disabled(unavailableHelp != nil || !crop.autoCrop.isAvailable)
                .help(unavailableHelp ?? crop.autoCrop.help(
                    available: "Apply the suggested crop",
                    reading: "Reading the photo for a crop",
                    none: "No crop to suggest for this photo"
                ))
        }
    }

    private var cropToolHelp: String {
        if let unavailableHelp {
            return unavailableHelp
        }
        if crop.isCropping {
            return "Finish cropping"
        }
        return crop.canCrop ? "Crop the photo" : "Open the photo in the loupe to crop it"
    }

    /// Quarter turns and flips, as icons in Lightroom's order.
    private var orientationButtons: some View {
        HStack(spacing: 4) {
            // Lightroom's group name: a label-left row like Aspect's (DES-017).
            Text("Rotate & Flip")
                .font(.body)
                .fixedSize()
                .foregroundStyle(unavailableHelp == nil ? .primary : .secondary)
            Spacer()
            orientationButton("Rotate Left", systemImage: "rotate.left") { cropActions.turn(false) }
            orientationButton("Rotate Right", systemImage: "rotate.right") { cropActions.turn(true) }
            orientationButton(
                "Flip Horizontal",
                systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right"
            ) { cropActions.flip(true) }
            orientationButton(
                "Flip Vertical",
                systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down"
            ) { cropActions.flip(false) }
        }
    }

    private func orientationButton(
        _ title: String,
        systemImage: String,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        // Lightroom's plain icons: four bordered buttons would crowd the label off its line.
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 20, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(unavailableHelp != nil)
        .help(unavailableHelp ?? title)
        .accessibilityLabel(title)
    }

    /// The RAW decoder's lens profile correction, on by default where the photo has one.
    private var lensCorrectionToggle: some View {
        Toggle(
            "Lens Correction",
            isOn: Binding(
                get: { recipe.lensCorrection ?? facts?.lensCorrectionDefault ?? false },
                set: { setLensCorrection($0) }
            )
        )
        .toggleStyle(.checkbox)
        .font(.body)
        .disabled(unavailableHelp != nil)
        .help(unavailableHelp ?? "Correct the lens’s distortion and vignetting")
    }

    /// Lightroom's white balance selector: armed, the next click on the loupe image makes
    /// that point neutral. The filled glyph, not color alone, shows it armed (DES-029).
    private var whiteBalancePicker: some View {
        HStack {
            Text("White Balance")
                .foregroundStyle(unavailableHelp == nil ? .primary : .secondary)
            Spacer()
            Button(action: toggleNeutralPicker) {
                Image(systemName: isPickingNeutral ? "eyedropper.full" : "eyedropper")
            }
            .controlSize(.small)
            .disabled(unavailableHelp != nil || !(canPickNeutral || isPickingNeutral))
            .help(pickerHelp)
            .accessibilityLabel("Pick a Neutral Point")
            .accessibilityValue(isPickingNeutral ? "on" : "off")
        }
        .font(.body)
    }

    private var pickerHelp: String {
        if let unavailableHelp {
            return unavailableHelp
        }
        if isPickingNeutral {
            return "Click a neutral point in the photo; Escape cancels"
        }
        return canPickNeutral
            ? "Pick a neutral point in the photo"
            : "Open the photo in the loupe to pick a neutral point"
    }
}

/// One control: its name and value on a line, the slider under them — the label-left,
/// value-right relationship of DES-017 with the slider at full panel width.
///
/// The value is a field (`hig-validation.md` F-15): it reads like the value, and clicking
/// or tabbing into it lets the exact number be typed. Return or leaving the field enters it
/// through `enter`, which saves it as one step; text that is not a number is put back,
/// and Escape puts back the shown value.
private struct EditSliderRow: View {
    /// What the value field shows while no photo is open: nothing to state, and never the
    /// control's name, which a field shows as its placeholder when its text is empty.
    static let noValue = "—"

    /// The slider's track starts and ends this far inside its frame, where the knob's
    /// center can reach (measured in the panel 2026-10-25: a 3364 K knob centered where
    /// this inset places it).
    static let trackInset: CGFloat = 10

    let title: String
    let formattedValue: String
    let value: Double
    /// Where the control is neutral. A control at its neutral value draws its name and
    /// value in secondary color, as Lightroom dims an untouched slider.
    let neutral: Double
    let range: ClosedRange<Double>
    /// Labels under a slider whose scale is not linear, at fractions of its travel.
    let scaleLabels: [(position: Double, text: String)]
    /// The adjustment the keyboard moves (Select Next Adjustment).
    let isSelected: Bool
    let reset: @MainActor () -> Void
    let setValue: @MainActor (Double) -> Void
    let setDragging: @MainActor (Bool) -> Void
    /// Enters typed text; false when it is not a value.
    let enter: @MainActor (String) -> Bool

    @State private var entry = ""
    @FocusState private var isEntering: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                // Lightroom's gesture: double-clicking a control's name resets it.
                Text(title)
                    .fontWeight(isSelected ? .semibold : nil)
                    .foregroundStyle(isNeutral ? .secondary : .primary)
                    .onTapGesture(count: 2, perform: reset)
                    .accessibilityHidden(true)
                Spacer()
                // Shows the value whenever it is not being typed, so it is never stale.
                TextField("", text: Binding(get: { isEntering ? entry : formattedValue }, set: { entry = $0 }))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .foregroundStyle(isNeutral ? .secondary : .primary)
                    .frame(width: 72)
                    .focused($isEntering)
                    .onSubmit {
                        commitEntry()
                        isEntering = false
                    }
                    .onExitCommand {
                        entry = formattedValue
                        isEntering = false
                    }
                    .onChange(of: isEntering) { _, entering in
                        if entering {
                            entry = formattedValue
                        } else {
                            commitEntry()
                        }
                    }
                    .accessibilityLabel("\(title) value")
            }
            .font(.body)
            Slider(
                value: Binding(get: { value }, set: { setValue($0) }),
                in: range,
                label: { Text(title) },
                onEditingChanged: { setDragging($0) }
            )
            .labelsHidden()
            // Lightroom's thin track and small knob: the controls pack closely enough that
            // a section reads as one group.
            .controlSize(.small)
            // A value, not a selection: the accent stays for what is selected or acted on
            // (DES-024), and a fill from the left edge would read as an amount on a slider
            // whose neutral point is its middle.
            .tint(Color.secondary)
            .accessibilityValue(formattedValue)
            .accessibilityAction(named: "Reset", reset)
            if !scaleLabels.isEmpty {
                scale
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        // The selected adjustment is marked like a selected row (DES-024): the accent, as a
        // tint behind it, with its name in semibold so it reads without color (DES-029).
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .padding(.horizontal, -6)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Periodic labels under the slider (Sliders: label a non-linear scale), centered on
    /// the knob position each names.
    private var scale: some View {
        GeometryReader { geometry in
            let travel = geometry.size.width - 2 * Self.trackInset
            ForEach(scaleLabels, id: \.text) { label in
                Text(label.text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
                    .position(x: Self.trackInset + travel * label.position, y: geometry.size.height / 2)
            }
        }
        .frame(height: 12)
        .accessibilityHidden(true)
    }

    private var isNeutral: Bool {
        value == neutral
    }

    private func commitEntry() {
        guard entry != formattedValue else { return }
        if !enter(entry) {
            entry = formattedValue
        }
    }
}

private extension ColorMixer.Color {
    /// The dot that stands for the color.
    var swatch: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .aqua: .cyan
        case .blue: .blue
        case .purple: .purple
        // The system's pink is all but its red at this size.
        case .magenta: Color(hue: 0.89, saturation: 0.65, brightness: 0.95)
        }
    }
}

/// Show Original, Auto and Revert to Original as the panel shows them.
struct EditPanelHeaderState {
    let isShowingOriginal: Bool
    let canShowOriginal: Bool
    let canRevert: Bool
    var canAuto = false
    /// Auto is being read; its button waits.
    var isReadingAuto = false
    /// The Autos the button's menu offers by name: a RAW's two (ADR 0088).
    var namedAutos: [AutoKind] = []
}

struct EditPanelHeaderActions {
    let toggleShowOriginal: @MainActor () -> Void
    let revert: @MainActor () -> Void
    /// Auto of the kind named, or the one Settings names.
    var auto: @MainActor (AutoKind?) -> Void = { _ in }
}

/// The crop tool's state as the panel shows it.
struct EditPanelCropState {
    let isCropping: Bool
    let canCrop: Bool
    let aspect: CropAspect
    let isLandscape: Bool
    /// The straighten line is armed.
    var isDrawingLine = false
    var autoStraighten = EditAutoState.reading
    var autoCrop = EditAutoState.reading
}

/// An Auto button as the panel shows it: still reading the photo, available, or not
/// available because no reading is trusted.
enum EditAutoState: Equatable {
    case reading
    /// Available; for Auto straighten, what the level was read from.
    case available(AutoLevelSource?)
    case none

    var isAvailable: Bool {
        if case .available = self {
            true
        } else {
            false
        }
    }

    var source: AutoLevelSource? {
        if case let .available(source) = self {
            source
        } else {
            nil
        }
    }

    func help(available: String, reading: String, none: String) -> String {
        switch self {
        case .available: available
        case .reading: reading
        case .none: none
        }
    }
}

/// The crop tool's intents, as the panel calls them.
struct EditPanelCropActions {
    let toggleTool: @MainActor () -> Void
    let setAspect: @MainActor (CropAspect) -> Void
    let rotateAspect: @MainActor () -> Void
    /// Clockwise when true.
    let turn: @MainActor (Bool) -> Void
    /// Horizontally when true.
    let flip: @MainActor (Bool) -> Void
    /// Level ▸ Auto.
    let autoStraighten: @MainActor () -> Void
    /// Arms or disarms the straighten line.
    let toggleLine: @MainActor () -> Void
    /// Suggested ▸ Crop.
    let autoCrop: @MainActor () -> Void
}
