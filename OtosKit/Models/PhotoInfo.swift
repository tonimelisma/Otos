import CoreGraphics
import Foundation
import MediaMetadata

/// Photo info guide
///
/// What the inspector's Info pane shows for the current target (APP-041, DES-088): a
/// header (the file name and when it was taken) and sections — a still's Description, People,
/// In This Photo, Location, File, Camera, Exposure or Video — in the Edit pane's layout
/// (DES-092). Description is what Apple's on-device model wrote about the still (ADR 0053);
/// People is the faces of the selected photos, which the pane edits (`SelectionFaces`); In This
/// Photo is what search recognised in it (`Recognized`); the rest are label and value rows.
///
/// Every value is something Otos already holds: the asset row, the metadata record the
/// library reported (ADR 0039), the overlay Otos keeps for the item, and where its original
/// is. Nothing reads the original's bytes for the pane. A fact the catalog does not have
/// reads `Unknown` rather than disappearing (APP-001); with no single item every value reads
/// `—`. Which sections show depends only on the kind, so a row never appears or vanishes
/// between two items of one kind (DES-053).
///
/// The place name is the one value not held: it is looked up from the coordinate when the
/// pane shows a located item (`CatalogWindowViewModel.refreshPhotoInfo`), and reads
/// `Unknown` until it arrives.
nonisolated struct PhotoInfo: Equatable, Sendable {
    static let unknown = "Unknown"
    static let notApplicable = "—"

    nonisolated enum SectionID: String, CaseIterable, Sendable {
        case description
        case camera
        case exposure
        case video
        case people
        case recognized
        case location
        case file

        var title: String {
            switch self {
            case .description: "Description"
            case .camera: "Camera"
            case .exposure: "Exposure"
            case .video: "Video"
            case .people: "People"
            case .recognized: "In This Photo"
            case .location: "Location"
            case .file: "File"
            }
        }

        var symbol: String {
            switch self {
            case .description: "text.quote"
            case .camera: "camera"
            case .exposure: "camera.aperture"
            case .video: "film"
            case .people: "person.2"
            case .recognized: "viewfinder"
            case .location: "mappin.and.ellipse"
            case .file: "doc"
            }
        }

        /// Each section's rows, in order. Location's leading `Place` row is added by
        /// `PhotoInfo.sections`, because it is the one value looked up after the rest.
        var labels: [String] {
            switch self {
            case .camera: ["Camera", "Lens", "Serial Number"]
            case .exposure: [
                    "Shutter Speed", "Aperture", "ISO", "Focal Length", "Compensation",
                    "Program", "Metering", "Flash", "White Balance",
                ]
            case .video: ["Duration", "Frame Rate", "Codec", "Shutter Speed", "Aperture", "ISO", "ND Filter"]
            case .description, .people, .recognized: []
            case .location: ["Coordinates", "Altitude"]
            case .file: [
                    "Kind", "Dimensions", "Dynamic Range", "Size", "Folder", "Original",
                    "Created", "Modified", "Imported", "Companions", "Copies", "Edits", "Stack",
                ]
            }
        }
    }

    nonisolated struct Row: Equatable, Sendable, Identifiable {
        let label: String
        let value: String

        var id: String {
            label
        }
    }

    nonisolated struct Section: Equatable, Sendable, Identifiable {
        let id: SectionID
        let rows: [Row]
    }

    /// What search recognised in the item: the confident scene labels named in the Mac's
    /// language (`SceneLabelNames`), nil while the thumbnail's reading is owed, and the lines of
    /// text Vision is certain of (`SearchTextReading.certain`). Only a still's preview is read
    /// for text, so a movie has no text reading at all.
    nonisolated struct Recognized: Equatable, Sendable {
        /// A scene label as a chip shows it: Vision's identifier, which the chip searches for,
        /// and its name.
        nonisolated struct Label: Equatable, Sendable {
            let identifier: String
            let name: String
        }

        /// The item's text reading.
        nonisolated enum Text: Equatable, Sendable {
            /// A still whose preview has not been read yet.
            case owed
            /// The certain lines, empty when the preview holds none.
            case read([String])
            /// A movie: nothing reads it for text.
            case none

            /// The line count for a log line: a count, `owed` or `none`.
            var diagnosticCount: String {
                switch self {
                case .owed: "owed"
                case let .read(lines): "\(lines.count)"
                case .none: "none"
                }
            }
        }

        var labels: [Label]?
        var text: Text

        init(labels: [Label]?, text: Text) {
            self.labels = labels
            self.text = text
        }

        /// The overlay's readings, its labels already named. `readsText`: whether the item is a
        /// still, whose preview is read for text.
        init(overlay: PhotoInfoOverlay?, labels: [Label]?, readsText: Bool) {
            self.init(labels: labels, text: readsText ? overlay?.textLines.map(Text.read) ?? .owed : .none)
        }

        /// Both readings are made and found nothing: the only time the section says so.
        var foundNothing: Bool {
            labels?.isEmpty == true && (text == .none || text == .read([]))
        }

        var readsText: Bool {
            text != .none
        }

        /// The lines `Text` shows before Show More: a sign or a label in full, while a page of a
        /// letter or a long screenshot (forty lines and more) waits for the click. HIG
        /// (Typography): text in a scrolling region is not cut short unless the rest is one
        /// step away.
        static let collapsedTextLines = 8

        /// The lines `Text` shows: all of them when `expanded` or when they fit, else the first
        /// `collapsedTextLines`; and how many are left for Show More.
        static func shownText(_ lines: [String], expanded: Bool) -> (lines: [String], hidden: Int) {
            guard !expanded, lines.count > collapsedTextLines else {
                return (lines, 0)
            }
            return (Array(lines.prefix(collapsedTextLines)), lines.count - collapsedTextLines)
        }

        /// A label's name as a chip shows it: its first letter capitalised in `locale`.
        static func chipTitle(_ name: String, locale: Locale) -> String {
            guard let first = name.first else { return name }
            return String(first).uppercased(with: locale) + name.dropFirst()
        }
    }

    /// A still's description (ADR 0053): what the model wrote, that it declined, or — while one
    /// is owed — whether one can be written on this Mac.
    nonisolated enum Description: Equatable, Sendable {
        case written(String)
        case declined
        case owed(PhotoDescriptionAvailability)

        init(_ reading: PhotoDescriptionReading?, availability: PhotoDescriptionAvailability) {
            switch reading {
            case let .written(text): self = .written(text)
            case .declined: self = .declined
            case nil: self = .owed(availability)
            }
        }

        /// For a log line: `written`, `declined` or `owed`.
        var diagnosticState: String {
            switch self {
            case .written: "written"
            case .declined: "declined"
            case .owed: "owed"
            }
        }
    }

    /// The asset these facts describe; nil with no single item.
    let id: MediaAssetID?
    /// L1: the file name, `No Selection`, or `3 Items`.
    let title: String
    /// When it was taken, as the clock where it was taken read it, with that clock's offset
    /// from UTC when the file records one.
    let captured: String
    /// The primary location, for the map.
    let coordinate: PlaceCoordinate?
    /// The place name looked up from `coordinate`, once it arrives.
    var placeName: String?
    /// The item's saved edit and its upright size, which place a face's outline on the
    /// edited photo in the loupe.
    var editRecipe: EditRecipe?
    var uprightSize: CGSize?
    /// What search recognised in the item; nil with no single item.
    var recognized: Recognized?
    /// A still's description; nil with no single item and for a movie, which has none.
    var photoDescription: Description?
    /// Where the original was when last read, which the File section's `Original` row shows;
    /// nil with no single item or when it was not read.
    private(set) var locality: OriginalLocality?
    private var sectionRows: [SectionID: [Row]]
    private let sectionOrder: [SectionID]

    var sections: [Section] {
        sectionOrder.map { section in
            let rows = sectionRows[section] ?? []
            guard section == .location else {
                return Section(id: section, rows: rows)
            }
            let place = id == nil ? Self.notApplicable : placeName ?? Self.unknown
            return Section(id: section, rows: [Row(label: "Place", value: place)] + rows)
        }
    }

    // MARK: - No single item

    /// `No Selection`, or a count of the items selected, every value `—`.
    static func none(itemCount: Int) -> PhotoInfo {
        let order = sectionOrder(kind: nil)
        var rows: [SectionID: [Row]] = [:]
        for section in order {
            rows[section] = section.labels.map { Row(label: $0, value: notApplicable) }
        }
        return PhotoInfo(
            id: nil,
            title: itemCount > 1 ? "\(itemCount.formatted()) Items" : "No Selection",
            captured: notApplicable,
            coordinate: nil,
            placeName: nil,
            sectionRows: rows,
            sectionOrder: order
        )
    }

    /// A still's Description first, what the user reads; then People, In
    /// This Photo, Location and File, the facts the user acts on and looks for; then the
    /// capture's own: Camera, then Exposure for a still or Video for a movie. A movie has no
    /// description.
    static func sectionOrder(kind: MediaKind?) -> [SectionID] {
        kind == .video
            ? [.people, .recognized, .location, .file, .camera, .video]
            : [.description, .people, .recognized, .location, .file, .camera, .exposure]
    }

    // MARK: - One item

    /// Everything Otos holds for one item: each piece nil when the catalog has none.
    nonisolated struct Source: Sendable {
        var id: MediaAssetID
        var asset: MediaAsset?
        var metadata: AssetMetadata?
        var overlay: PhotoInfoOverlay?
        /// The tile detail's kind, which knows the bytes; else the asset row's.
        var kind: MediaKind?
        /// The upright size the catalog's metadata reports.
        var nativePixelSize: CGSize?
        /// The name the sidebar shows for the item's library.
        var libraryName: String?
        /// The name the sidebar shows for each library and account, for the Copies row.
        var rootNames: [LibraryRootPath: String] = [:]
        var locality: OriginalLocality?
        /// Whether the still shows with a motion movie, by the catalog's Live Photo rule (APP-059).
        var isLivePhoto = false
        var editRecipe: EditRecipe?
        /// The overlay's confident scene labels, named in the Mac's language.
        var labelNames: [Recognized.Label]?
        /// Whether a description can be written on this Mac, for a still owed one.
        var descriptionAvailability: PhotoDescriptionAvailability = .available
    }

    /// Everything Otos holds for one item, as the pane shows it.
    static func make(_ source: Source, calendar: Calendar = .current) -> PhotoInfo {
        let id = source.id, asset = source.asset, metadata = source.metadata
        let resolvedKind = source.kind ?? asset?.bestKind
        let order = sectionOrder(kind: resolvedKind)
        let location = metadata?.locations.first
        var rows: [SectionID: [Row]] = [:]
        rows[.camera] = cameraRows(metadata)
        rows[.exposure] = exposureRows(metadata?.exposure?.exposure)
        rows[.video] = videoRows(metadata, asset: asset)
        rows[.description] = []
        rows[.people] = []
        rows[.recognized] = []
        rows[.location] = locationRows(location)
        rows[.file] = fileRows(source, kind: resolvedKind, calendar: calendar)
        return PhotoInfo(
            id: id,
            title: asset?.name ?? id.relativePath.fileName,
            captured: capturedValue(asset: asset, metadata: metadata, calendar: calendar),
            coordinate: location.map { PlaceCoordinate(latitude: $0.latitude, longitude: $0.longitude) },
            placeName: nil,
            editRecipe: source.editRecipe,
            uprightSize: source.nativePixelSize,
            recognized: Recognized(overlay: source.overlay, labels: source.labelNames, readsText: resolvedKind != .video),
            photoDescription: resolvedKind == .video
                ? nil
                : Description(source.overlay?.photoDescription, availability: source.descriptionAvailability),
            locality: source.locality,
            sectionRows: rows,
            sectionOrder: order
        )
    }

    /// Written as the clock where it was taken read it, whatever zone this Mac is in, with
    /// that clock's offset from UTC when the file records it.
    private static func capturedValue(asset: MediaAsset?, metadata: AssetMetadata?, calendar: Calendar) -> String {
        guard let local = asset?.captureLocalTime else {
            return unknown
        }
        let date = local.formatted(Date.FormatStyle(date: .complete, time: .shortened, calendar: calendar))
        let offset = metadata.flatMap { CaptureTimestamps(records: $0.timestamps).captureWallClock?.time.utcOffsetSeconds }
        guard let offset else {
            return date
        }
        return "\(date) \(utcOffset(offset))"
    }

    static func utcOffset(_ seconds: Int) -> String {
        let minutes = abs(seconds) / 60
        return "UTC\(seconds < 0 ? "−" : "+")\(String(format: "%02d:%02d", minutes / 60, minutes % 60))"
    }

    private static func cameraRows(_ metadata: AssetMetadata?) -> [Row] {
        [
            Row(label: "Camera", value: cameraName(make: metadata?.cameraMake, model: metadata?.cameraModel) ?? unknown),
            Row(label: "Lens", value: metadata?.lensModel ?? unknown),
            Row(label: "Serial Number", value: metadata?.serialNumber ?? unknown),
        ]
    }

    /// The make and model as one name, without repeating a make the model already starts
    /// with ("Canon" + "Canon EOS R5").
    static func cameraName(make: String?, model: String?) -> String? {
        switch (make, model) {
        case let (make?, model?):
            model.lowercased().hasPrefix(make.lowercased()) ? model : "\(make) \(model)"
        case let (make?, nil):
            make
        case let (nil, model?):
            model
        case (nil, nil):
            nil
        }
    }

    private static func exposureRows(_ exposure: Exposure?) -> [Row] {
        let focal: String = if let millimeters = exposure?.focalLengthMillimeters {
            if let equivalent = exposure?.focalLengthIn35mmFilmMillimeters {
                "\(number(millimeters)) mm (\(equivalent) mm in 35 mm)"
            } else {
                "\(number(millimeters)) mm"
            }
        } else {
            unknown
        }
        return [
            Row(label: "Shutter Speed", value: exposure?.exposureTime.map(shutterSpeed) ?? unknown),
            Row(label: "Aperture", value: exposure?.fNumber.map { "ƒ/\(number($0))" } ?? unknown),
            Row(label: "ISO", value: exposure?.isoSensitivity.map { $0.formatted() } ?? unknown),
            Row(label: "Focal Length", value: focal),
            Row(label: "Compensation", value: exposure?.exposureBiasEV.map(exposureBias) ?? unknown),
            Row(label: "Program", value: exposure?.program.map(programName) ?? unknown),
            Row(label: "Metering", value: exposure?.meteringMode.map(meteringName) ?? unknown),
            Row(label: "Flash", value: exposure?.flash.map(flashDescription) ?? unknown),
            Row(label: "White Balance", value: exposure?.whiteBalance.map { $0 == .auto ? "Auto" : "Manual" } ?? unknown),
        ]
    }

    /// A shutter time as photographers write it: `1/250 s` below a second, `2.5 s` from one.
    static func shutterSpeed(_ time: ExposureTime) -> String {
        let seconds = time.seconds
        if seconds >= 1 {
            return "\(number(seconds)) s"
        }
        if time.numerator == 1 {
            return "1/\(time.denominator) s"
        }
        return "1/\(Int((1 / seconds).rounded())) s"
    }

    /// Exposure compensation to a tenth of a stop, signed, `0 EV` when none.
    static func exposureBias(_ ev: Double) -> String {
        let rounded = (ev * 10).rounded() / 10
        guard rounded != 0 else {
            return "0 EV"
        }
        return "\(rounded > 0 ? "+" : "−")\(number(abs(rounded))) EV"
    }

    private static func programName(_ program: ExposureProgram) -> String {
        switch program {
        case .manual: "Manual"
        case .normal: "Program"
        case .aperturePriority: "Aperture Priority"
        case .shutterPriority: "Shutter Priority"
        case .creative: "Creative"
        case .action: "Action"
        case .portrait: "Portrait"
        case .landscape: "Landscape"
        }
    }

    private static func meteringName(_ mode: MeteringMode) -> String {
        switch mode {
        case .average: "Average"
        case .centerWeightedAverage: "Center-Weighted"
        case .spot: "Spot"
        case .multiSpot: "Multi-Spot"
        case .pattern: "Evaluative"
        case .partial: "Partial"
        case .other: "Other"
        }
    }

    static func flashDescription(_ flash: Flash) -> String {
        guard flash.hasFlashFunction else {
            return "No Flash"
        }
        var parts = [flash.fired ? "Fired" : "Did Not Fire"]
        switch flash.mode {
        case .auto: parts.append("Auto")
        case .on: parts.append("On")
        case .off: parts.append("Off")
        case nil: break
        }
        if flash.redEyeReduction {
            parts.append("Red-Eye Reduction")
        }
        return parts.joined(separator: ", ")
    }

    private static func videoRows(_ metadata: AssetMetadata?, asset: MediaAsset?) -> [Row] {
        let duration = metadata?.durationSeconds ?? asset?.durationSeconds
        return [
            Row(label: "Duration", value: duration.map(durationText) ?? unknown),
            Row(label: "Frame Rate", value: metadata?.frameRate.map { "\(number($0, digits: 2)) fps" } ?? unknown),
            Row(label: "Codec", value: metadata?.videoCodec.map(codecName) ?? unknown),
        ] + videoExposureRows(metadata?.videoExposure)
    }

    /// How the camera exposed a movie: the medians over the frames its file records
    /// (ENR-039). A camera that records gain in place of an exposure index shows it as the ISO.
    private static func videoExposureRows(_ exposure: VideoExposureRecord?) -> [Row] {
        let sensitivity: String? = if let iso = exposure?.isoSensitivity, iso > 0 {
            Int(iso.rounded()).formatted()
        } else {
            exposure?.masterGainDecibels.map { "\(number($0)) dB Gain" }
        }
        let filter = exposure?.neutralDensityFactor.map { $0 > 1 ? "ND\(number($0))" : "Clear" }
        return [
            Row(label: "Shutter Speed", value: exposure?.shutterSeconds.flatMap(shutterSpeed(seconds:)) ?? unknown),
            Row(label: "Aperture", value: exposure?.fNumber.map { "ƒ/\(number($0))" } ?? unknown),
            Row(label: "ISO", value: sensitivity ?? unknown),
            Row(label: "ND Filter", value: filter ?? unknown),
        ]
    }

    /// A shutter time a file records in seconds, written as `shutterSpeed(_:)` writes one.
    static func shutterSpeed(seconds: Double) -> String? {
        guard seconds > 0, seconds.isFinite else {
            return nil
        }
        return seconds >= 1 ? "\(number(seconds)) s" : "1/\(Int((1 / seconds).rounded())) s"
    }

    /// What the file records its dynamic range as (ENR-042): a log recording by its maker's
    /// name, as the Edit pane's Source names it; Dolby Vision with the encoding it rides on;
    /// HDR with the way the file holds it; SDR. A RAW's file records none, and a file nobody
    /// read for it is unknown.
    static func dynamicRangeText(_ metadata: AssetMetadata?, kind: MediaKind?) -> String {
        guard kind != .raw else {
            return notApplicable
        }
        if kind == .video, let log = metadata?.logEncoding?.logEncoding {
            return VideoSourcePresentation.name(log)
        }
        let encoding: String? = switch metadata?.dynamicRange {
        case .hlg: "HLG"
        case .pq: "PQ"
        case .gainMap: "Gain Map"
        case .sdr, nil: nil
        }
        if kind == .video, metadata?.dolbyVisionProfile != nil {
            return encoding.map { "Dolby Vision (\($0))" } ?? "Dolby Vision"
        }
        if let encoding {
            return "HDR (\(encoding))"
        }
        return metadata?.dynamicRange == .sdr ? "SDR" : unknown
    }

    static func durationText(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    /// The library's codec as people name it; a code the library does not know is shown as
    /// its four-character code, and an identifier this build cannot read as stored.
    static func codecName(_ identifier: String) -> String {
        guard let codec = VideoCodec(identifier: identifier) else {
            return identifier
        }
        return switch codec {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .proRes: "ProRes"
        case .av1: "AV1"
        case .vp9: "VP9"
        case .motionJPEG: "Motion JPEG"
        case let .other(fourCC): fourCC
        }
    }

    private static func locationRows(_ location: GeoRecord?) -> [Row] {
        [
            Row(label: "Coordinates", value: location.map(coordinates) ?? unknown),
            Row(label: "Altitude", value: location?.altitudeMeters.map { "\(Int($0.rounded()).formatted()) m" } ?? unknown),
        ]
    }

    static func coordinates(_ location: GeoRecord) -> String {
        func degrees(_ value: Double, positive: String, negative: String) -> String {
            "\(String(format: "%.5f", abs(value)))° \(value < 0 ? negative : positive)"
        }
        let latitude = degrees(location.latitude, positive: "N", negative: "S")
        return "\(latitude), \(degrees(location.longitude, positive: "E", negative: "W"))"
    }

    private static func fileRows(_ source: Source, kind: MediaKind?, calendar: Calendar) -> [Row] {
        let id = source.id, asset = source.asset, overlay = source.overlay
        let fileDate = Date.FormatStyle(date: .abbreviated, time: .shortened, calendar: calendar)
        let folders = id.relativePath.folder.split(separator: "/").map(String.init)
        let folder = ([source.libraryName ?? id.libraryRootPath.displayName] + folders).joined(separator: " ▸ ")
        let companions: String = if let overlay {
            overlay.companionFileNames.isEmpty ? "None" : overlay.companionFileNames.formatted(.list(type: .and))
        } else {
            unknown
        }
        let imported: String = if let overlay {
            overlay.importedAt.map { $0.formatted(fileDate) } ?? "Not Imported by Otos"
        } else {
            unknown
        }
        let edits: String = if let overlay {
            overlay.isEdited ? "Edited" : "None"
        } else {
            unknown
        }
        let copies = overlay.map { copiesText($0.otherCopyRoots, names: source.rootNames) } ?? unknown
        return [
            Row(label: "Kind", value: kindText(source, kind: kind)),
            Row(label: "Dimensions", value: dimensions(source.nativePixelSize)),
            Row(label: "Dynamic Range", value: dynamicRangeText(source.metadata, kind: kind)),
            Row(label: "Size", value: asset?.byteSize.map { ImportBarByteFormat.string(bytes: $0) } ?? unknown),
            Row(label: "Folder", value: folder),
            Row(label: originalLabel, value: source.locality.map(localityText) ?? unknown),
            Row(label: "Created", value: asset?.createdAt?.formatted(fileDate) ?? unknown),
            Row(label: "Modified", value: asset?.contentModifiedAt?.formatted(fileDate) ?? unknown),
            Row(label: "Imported", value: imported),
            Row(label: "Companions", value: companions),
            Row(label: "Copies", value: copies),
            Row(label: "Edits", value: edits),
            Row(label: "Stack", value: notApplicable),
        ]
    }

    /// Where the item's other identical copies are (ADR 0054): each library or account by the
    /// name the sidebar shows, in the order the copies are shown in, with how many it holds
    /// when more than one. `Not Checked Yet` while the item's digest is owed, so a copy not
    /// yet found is never reported as none.
    static func copiesText(_ roots: [LibraryRootPath]?, names: [LibraryRootPath: String]) -> String {
        guard let roots else {
            return "Not Checked Yet"
        }
        guard !roots.isEmpty else {
            return "None"
        }
        var order: [LibraryRootPath] = []
        var counts: [LibraryRootPath: Int] = [:]
        for root in roots {
            if counts[root] == nil {
                order.append(root)
            }
            counts[root, default: 0] += 1
        }
        return order.map { root in
            let name = names[root] ?? root.displayName
            let count = counts[root] ?? 1
            return count > 1 ? "\(name) (\(count) copies)" : name
        }.formatted(.list(type: .and))
    }

    /// The same facts, with the File section's `Stack` row naming the stack this photo is in
    /// (ADR 0052): a pair's files, `DSC01234.ARW, DSC01234.JPG`, or a burst's size,
    /// `Burst · 8 photos`. The stack is the
    /// projection's fact, not the file's, so the window adds it to what the Store read.
    func withStack(_ stack: PhotoStack?) -> PhotoInfo {
        guard let stack, var rows = sectionRows[.file],
              let index = rows.firstIndex(where: { $0.label == "Stack" })
        else {
            return self
        }
        let value = switch stack.id.kind {
        case .pair, .capture: stack.members.map(\.relativePath.fileName).joined(separator: ", ")
        case .burst: "Burst · \(stack.photos.count) photos"
        }
        rows[index] = Row(label: "Stack", value: value)
        var info = self
        info.sectionRows[.file] = rows
        return info
    }

    /// What the item is and its format: a still that shows with its motion is a Live Photo,
    /// and one Otos converted from a RAW says so (ADR 0089).
    private static func kindText(_ source: Source, kind: MediaKind?) -> String {
        let id = source.id
        let label: String? = switch kind {
        case .image where source.isLivePhoto: "Live Photo"
        case .image where source.metadata?.isRawConversion == true: "Image Converted from RAW"
        case .image: "Image"
        case .raw: "RAW image"
        case .video: "Video"
        case .none: nil
        }
        let format = id.relativePath.fileExtension.uppercased()
        return switch (label, format.isEmpty) {
        case let (label?, false): "\(label) · \(format)"
        case let (label?, true): label
        case (nil, false): format
        case (nil, true): unknown
        }
    }

    /// Pixel size and, from a million pixels, its megapixels.
    private static func dimensions(_ size: CGSize?) -> String {
        guard let size, size.width > 0, size.height > 0 else {
            return unknown
        }
        let width = Int(size.width), height = Int(size.height)
        let megapixels = Double(width * height) / 1_000_000
        let pixels = "\(width) × \(height)"
        return megapixels >= 1 ? "\(pixels) (\(number(megapixels, digits: 1)) MP)" : pixels
    }

    private static let originalLabel = "Original"

    /// Shows where the original is now, read again after it may have moved: a download made
    /// it local. Changes nothing with no single item.
    mutating func update(locality: OriginalLocality) {
        guard id != nil, let rows = sectionRows[.file] else { return }
        self.locality = locality
        sectionRows[.file] = rows.map { row in
            row.label == Self.originalLabel ? Row(label: row.label, value: Self.localityText(locality)) : row
        }
    }

    private static func localityText(_ locality: OriginalLocality) -> String {
        switch locality {
        case .local: "On This Mac"
        case .fetchable, .fetchableForUserWork: "Not Downloaded"
        case .unreachable: "Unavailable"
        }
    }

    /// A decimal with at most `digits` fraction digits and no trailing zeros.
    static func number(_ value: Double, digits: Int = 1) -> String {
        value.formatted(.number.precision(.fractionLength(0 ... digits)))
    }
}

/// The overlay Otos holds for one asset that the Info pane shows: companion files, the
/// import it arrived in, whether it is edited, and what search recognised in it — Vision's
/// confident scene labels with their confidences, and the lines of its text a person reads as
/// the photo's text (`SearchTextReading.shown`), each nil while that reading is owed.
nonisolated struct PhotoInfoOverlay: Equatable, Sendable {
    var companionFileNames: [String]
    var importedAt: Date?
    var isEdited: Bool
    /// The library or account of each other present copy with the item's digest (ADR 0054),
    /// in the order copies are shown in; nil while the item's digest is owed.
    var otherCopyRoots: [LibraryRootPath]?
    var sceneLabels: [SceneLabel]?
    var textLines: [String]?
    /// The still's current description; nil while one is owed.
    var photoDescription: PhotoDescriptionReading?
}

/// One of Vision's confident scene labels for a photo, with the confidence Vision gave it; nil
/// when the photo's loose reading does not hold it.
nonisolated struct SceneLabel: Equatable, Sendable {
    let identifier: String
    let confidence: Float?
}
