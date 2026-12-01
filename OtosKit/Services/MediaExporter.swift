import CoreGraphics
import Foundation

/// Export guide
///
/// File ▸ Export… writes new files into a folder the person chose (ADR 0038). This is the
/// one owner of exporting one item; `CatalogWindowViewModelExport` runs a job of them in
/// order. For each item:
/// 1. A cloud-only original is downloaded first, unless that would take its volume below
///    the 5 GB floor (`FreeSpaceFloor`), which stops the job.
/// 2. The file is written into a scratch folder the system keeps on the destination's
///    volume (`itemReplacementDirectory`), never into the destination itself, so a crash
///    leaves nothing half-written or hidden in the person's folder:
///    - a photo as JPEG or HEIC: rendered as Otos shows it — its edit, and a RAW's default
///      look (ADR 0073) — scaled down to the long edge when one is set, through
///      `MediaFileWriter` (the same writer a hand-off uses);
///    - a photo as Original, or a video as Original: the original's bytes;
///    - a video through `MediaFileWriter.writeVideo` (ADR 0069): an edited one re-encoded
///      in the source's own format, a trimmed one or one whose location is removed cut from
///      its samples, each in the source's container rewritten so its other tracks and boxes
///      survive, and an HLG one with Dolby Vision 8.4 (`DolbyVisionExport`); an unedited
///      video Dolby Vision does not apply to is the original's bytes.
///    Each write first checks the floor on the destination's volume — a re-encode for its
///    estimate, then every file for its exact size — and re-checks that the original is
///    still local right before reading it.
/// 3. It is published under the original's name with the new extension. A name already
///    taken gets `_001`, `_002`… (`ImportNaming.suffixToken`, as import names them), and
///    `ExclusivePublication` makes the move, so an existing file is never overwritten.
///
/// Stateless: every function takes its inputs as values, and the blocking work runs in
/// `@concurrent` functions off any actor. Cancelling the calling task stops the item where
/// it is; its scratch folder goes with it, so nothing partial reaches the folder.
nonisolated enum ExportOutcome: Equatable, Sendable {
    case exported(URL)
    case failed
    /// The next write would take a volume below the free-space floor; the job stops.
    case belowFloor
    /// The destination folder is gone (deleted, or its disk ejected); the job stops.
    case folderUnavailable
    /// A write was refused because its volume is out of space; the job stops, because
    /// every later write would be refused too.
    case outOfSpace
    /// The task was cancelled while the item was written; nothing was published.
    case cancelled
}

/// How far an item that takes long work has come, for the status bar: the seconds of a
/// video encoded, or Dolby Vision metadata has been generated for.
nonisolated struct ExportItemProgress: Equatable, Sendable {
    enum Work: Equatable, Sendable {
        /// An edited video's re-encode (`VideoEncoder`).
        case encoding
        /// Dolby Vision metadata generated for a video's samples (`DolbyVisionExport`).
        case addingDolbyVision
    }

    let work: Work
    let processedSeconds: Double
    let durationSeconds: Double

    /// The status bar's L3 line: `Encoding video: 0:12 of 0:45` (DES-094).
    var detail: String {
        let name = switch work {
        case .encoding: "Encoding video"
        case .addingDolbyVision: "Adding Dolby Vision"
        }
        return "\(name): \(PhotoInfo.durationText(processedSeconds)) of \(PhotoInfo.durationText(durationSeconds))"
    }

    /// The share of the item done, 0…1.
    var fraction: Double {
        durationSeconds > 0 ? min(max(processedSeconds / durationSeconds, 0), 1) : 0
    }
}

nonisolated enum MediaExporter {
    enum ExportError: Error {
        case originalUnavailable
        case belowFloor
        case folderUnavailable
        case namesExhausted
        case publishFailed(String)
    }

    /// The suffixes tried before a name counts as exhausted: `_001` through `_999`.
    private static let suffixes = 0 ..< 1000

    /// Whether `folder` exists as a folder now.
    @concurrent
    static func isAvailableFolder(_ folder: URL) async -> Bool {
        isDirectory(folder)
    }

    @concurrent
    static func export(
        _ item: EditedMediaItem,
        settings: ExportSettings,
        to folder: URL,
        materialization: any MaterializationRequesting,
        volumeCapacity: @escaping VolumeCapacityReader,
        progress: @escaping @Sendable (ExportItemProgress) -> Void = { _ in }
    ) async -> ExportOutcome {
        let start = ContinuousClock.now
        let original = item.id.fileURL
        do {
            guard isDirectory(folder) else {
                throw ExportError.folderUnavailable
            }
            if await materialization.locality(of: item.id).isFetchable(at: .interactive) {
                try requireRoom(item.sourceSize ?? fileSize(original), onVolumeOf: item.id.libraryRootPath.url, volumeCapacity)
            }
            guard await materialization.ensureLocal(.init(
                id: item.id, sourceSize: item.sourceSize, isVideo: item.isVideo, priority: .interactive
            )).isLocal else {
                throw ExportError.originalUnavailable
            }
            let scratch = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true
            )
            defer { removeScratch(scratch) }
            let (staged, fileExtension) = try await write(
                item, settings: settings, into: scratch, folder: folder, volumeCapacity: volumeCapacity, progress: progress
            )
            try Task.checkCancellation()
            let published = try publish(
                staged, stem: original.deletingPathExtension().lastPathComponent, fileExtension: fileExtension, in: folder
            )
            OtosLog.mediaIO.noticeOperation("export.item", phase: "finish", fields: [
                "id": item.id.relativePath.rawValue,
                "format": settings.format.rawValue,
                "name": published.lastPathComponent,
                "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .exported(published)
        } catch is CancellationError {
            OtosLog.mediaIO.noticeOperation("export.item", phase: "cancelled", fields: [
                "id": item.id.relativePath.rawValue,
                "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return .cancelled
        } catch ExportError.belowFloor {
            OtosLog.mediaIO.noticeOperation("export.item", phase: "belowFloor", fields: [
                "id": item.id.relativePath.rawValue,
            ])
            return .belowFloor
        } catch ExportError.folderUnavailable {
            OtosLog.mediaIO.noticeOperation("export.item", phase: "folderUnavailable", fields: [
                "folder": folder.path(percentEncoded: false),
            ])
            return .folderUnavailable
        } catch where MediaFileWriter.refusedForSpace(error) {
            OtosLog.mediaIO.errorOperation("export.item", phase: "outOfSpace", fields: [
                "id": item.id.relativePath.rawValue, "error": String(describing: error),
            ])
            return .outOfSpace
        } catch {
            OtosLog.mediaIO.errorOperation("export.item", phase: "failed", fields: [
                "id": item.id.relativePath.rawValue, "error": String(describing: error),
            ])
            return .failed
        }
    }

    /// Writes the item's file into `scratch` and returns it with the extension it is
    /// published under.
    private static func write(
        _ item: EditedMediaItem,
        settings: ExportSettings,
        into scratch: URL,
        folder: URL,
        volumeCapacity: @escaping VolumeCapacityReader,
        progress: @escaping @Sendable (ExportItemProgress) -> Void
    ) async throws -> (URL, String) {
        let original = item.id.fileURL
        guard FileMaterialization.status(of: original) != .dataless else {
            throw ExportError.originalUnavailable
        }
        if item.isVideo {
            if settings.shapesRenderedFile {
                let fileExtension = MediaFileWriter.videoFileExtension(for: original)
                let staged = scratch.appending(path: "export.\(fileExtension)")
                let written = try await MediaFileWriter.writeVideo(
                    original,
                    recipe: item.recipe,
                    defaultLook: item.defaultLook,
                    removingLocation: settings.removesLocation,
                    addingDolbyVision: true,
                    to: staged,
                    requireRoom: { try requireRoom($0, onVolumeOf: folder, volumeCapacity) },
                    progress: progress
                )
                if written == .written {
                    return (staged, fileExtension)
                }
            }
        } else if let rendered = settings.format.renderedType {
            let image = try await ImageRenderer.background.render(
                original, longEdge: settings.outputLongEdge, recipe: item.recipe, defaultLook: item.defaultLook
            ).image
            // The uncompressed size bounds the encoded file from above.
            try requireRoom(Int64(image.width) * Int64(image.height) * 3, onVolumeOf: folder, volumeCapacity)
            let staged = scratch.appending(path: "export.\(rendered.fileExtension)")
            try await MediaFileWriter.writeImage(
                image,
                as: rendered.type,
                quality: settings.quality,
                metadataOf: original,
                removingLocation: settings.removesLocation,
                to: staged
            )
            return (staged, rendered.fileExtension)
        }
        try requireRoom(item.sourceSize ?? fileSize(original), onVolumeOf: folder, volumeCapacity)
        let staged = scratch.appending(path: "export")
        try FileManager.default.copyItem(at: original, to: staged)
        return (staged, original.pathExtension)
    }

    private static func publish(_ staged: URL, stem: String, fileExtension: String, in folder: URL) throws -> URL {
        for suffix in suffixes {
            let name = stem + ImportNaming.suffixToken(suffix) + (fileExtension.isEmpty ? "" : ".\(fileExtension)")
            let target = folder.appending(path: name)
            switch ExclusivePublication.publish(staging: staged, final: target) {
            case .published:
                return target
            case .destinationExists:
                continue
            case let .failed(failure):
                if failure.outOfSpace {
                    throw MediaFileWriter.WriteError.outOfSpace
                }
                throw ExportError.publishFailed(failure.detail)
            }
        }
        throw ExportError.namesExhausted
    }

    /// `volumeCapacity` reads a volume's free space (`VolumeCapacityReader`).
    private static func requireRoom(
        _ bytes: Int64, onVolumeOf url: URL, _ volumeCapacity: (URL) -> Int64?
    ) throws {
        guard FreeSpaceFloor.admits(bytes, available: volumeCapacity(url)) else {
            throw ExportError.belowFloor
        }
    }

    /// The file's logical size, which a cloud-only file reports without downloading.
    private static func fileSize(_ url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        guard let size = attributes[.size] as? NSNumber else {
            throw ExportError.originalUnavailable
        }
        return size.int64Value
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private static func removeScratch(_ scratch: URL) {
        do {
            try FileManager.default.removeItem(at: scratch)
        } catch {
            // The system clears its item-replacement folders itself; this says one was left.
            OtosLog.mediaIO.errorOperation("export.item", phase: "scratchNotRemoved", fields: [
                "path": scratch.path(percentEncoded: false), "error": String(describing: error),
            ])
        }
    }
}
