import AVFoundation
import CoreGraphics
import Foundation
import MediaMetadata
import OSLog
import QuickLookThumbnailing
import Synchronization
import UniformTypeIdentifiers

/// Media enricher guide
///
/// Produces the products its `EnrichmentScope` names for one already-materialized media
/// file, each from the one read (ADR 0009): the digest, parsed metadata (the
/// `MediaMetadata` library, byte-reading, synchronous), and a rendering — for a still, one
/// `ImageRenderer` development that becomes the stored 2560 px preview and the 256 px
/// thumbnail drawn from it (ADR 0035); for a video, or a still the renderer cannot read,
/// QuickLook's thumbnail and no preview. A card's metadata pass makes a provisional QuickLook
/// thumbnail instead of a rendering. A still's faces are not an enrichment product: they are
/// read from the stored preview this rendering makes (`PreviewFaceReader`, ADR 0047). A
/// library video, which has no preview, is read for its faces here, from its frames, in the
/// same read as its other products (`VideoFaceReader`). It is a small `Sendable` value with one
/// injectable closure, mirroring `CatalogScanner`, so the coordinator, the import and tests
/// can substitute a fake.
///
/// It runs entirely off the main actor in a task-group child of the coordinator's worker
/// pass (`EnrichmentCoordinator`). The first
/// thing it does is re-check materialization immediately before any byte read (ADR 0008):
/// the coordinator routed this id as materialized, but a provider can evict between the
/// routing check and this read, so the safety gate lives here, right before the read.
///
/// Outcomes drive the store's stamp-vs-retry. A definitive metadata read (`parsed` or
/// `unsupported`) yields `.complete` and is stamped, so it is not retried until the file
/// changes — even when QuickLook cannot produce a real thumbnail (icon fallback is
/// rejected; the grid shows a broken-media placeholder instead). Thumbnail bytes are
/// staged, not published to their final deterministic filename, so Store remains the
/// owner that decides whether a derived product matches current catalog truth. A
/// transient read failure yields `.transient` (retry); a regressed-to-dataless file
/// yields `.notMaterialized` (route back to download). A video whose faces could not be read
/// yields `.facesUnread` with every other product: those are written, and only the faces stay
/// owed, paced by the coordinator. A video AVFoundation says it cannot decode is no failed
/// read: it yields `.complete`, its faces stamped with none and the decoder that said so.
nonisolated struct MediaEnricher {
    var enrich: @Sendable (
        _ id: MediaAssetID,
        _ access: EnrichmentByteAccess,
        _ sourceSize: Int64?,
        _ sourceMTimeSeconds: Int?,
        _ scope: EnrichmentScope,
        _ edit: RenderingEdit
    ) async -> EnrichmentOutcome

    /// The production enricher. `thumbnailDirectory` is captured so the per-asset
    /// signature stays small; the coordinator supplies the catalog's thumbnail
    /// directory. `contentHasher` is injectable so tests can prove a
    /// `.removableVolume` source performs no full-file read — the digest read is the
    /// only byte source that reads a whole file. `analyzeFaces` reads a video's frames for
    /// faces; the app shares its one analyzer, and a test stands in for the model.
    /// `readDefaultAuto` reads Auto for an unedited RAW or video while Apply Auto is on (ADR 0075,
    /// ADR 0076): the Edit pane's own reading, a RAW's on a renderer of its own.
    static func live(
        thumbnailDirectory: URL,
        readinessChecker: any EnrichmentReadinessChecking = LiveEnrichmentReadinessChecker(),
        contentHasher: @escaping @Sendable (URL) -> ContentHasher.Outcome = { url in
            ContentHasher().hashMaterializedFile(at: url)
        },
        analyzeFaces: @escaping FaceAnalysisReader = FaceAnalyzer.bundledAnalysis(),
        readDefaultAuto: @escaping DefaultAutoReader = { url in
            ImageRenderer.isRAW(url)
                ? try await LiveEditRenderer.defaultAuto.defaultAutoReading(url)
                : try await VideoAutoAdjustment.defaultAutoReading(url)
        }
    ) -> MediaEnricher {
        MediaEnricher { id, access, sourceSize, sourceMTimeSeconds, scope, edit in
            // A camera row has no local file, so the readiness checker — which asks the
            // filesystem — cannot speak for it. It is routed here precisely because its
            // bytes are reachable another way, and answering `.notMaterialized` would send
            // it back to be downloaded, which is the cost this path exists to avoid.
            if case let .remoteRanges(reader, relativePath) = access {
                return await Self.enrichFromRemoteRanges(
                    RemoteRead(
                        id: id, reader: reader, relativePath: relativePath,
                        sourceSize: sourceSize, sourceMTimeSeconds: sourceMTimeSeconds, scope: scope
                    ),
                    analyzeFaces: analyzeFaces,
                    thumbnailDirectory: thumbnailDirectory
                )
            }
            guard case let .localFile(url) = access else {
                return await Self.enrichFromRanges(
                    id: id,
                    access: access,
                    sourceSize: sourceSize,
                    sourceMTimeSeconds: sourceMTimeSeconds,
                    thumbnailDirectory: thumbnailDirectory
                )
            }
            guard readinessChecker.status(of: url) == .materialized else {
                return .notMaterialized
            }
            var contentHash: ContentDigest?
            if scope.contains(.hash) {
                let hashStart = ContinuousClock.now
                let hashSignpost = OtosSignpost.mediaIO.beginInterval("ContentHash")
                let hashOutcome = contentHasher(url)
                OtosSignpost.mediaIO.endInterval("ContentHash", hashSignpost)
                switch hashOutcome {
                case let .complete(digest):
                    let hashMs = DiagnosticsTiming.milliseconds(since: hashStart)
                    OtosLog.mediaIO.noticeOperation(
                        "contentHash",
                        phase: "finish",
                        fields: [
                            "owner": "enrichment",
                            "rootPath": id.libraryRootPath.rawValue,
                            "relativePath": id.relativePath.rawValue,
                            "bytes": "\(max(sourceSize ?? 0, 0))",
                            "elapsedMs": "\(hashMs)",
                            "mbps": throughputMBps(bytes: max(sourceSize ?? 0, 0), elapsedMs: hashMs),
                        ]
                    )
                    guard readinessChecker.status(of: url) == .materialized else {
                        return .notMaterialized
                    }
                    // Every other product is current: the digest is all this claim was
                    // for, so nothing is parsed or rendered.
                    if scope == .hash {
                        return .hashed(ContentHashResult(
                            id: id,
                            contentHash: digest,
                            sourceSize: sourceSize,
                            sourceMTimeSeconds: sourceMTimeSeconds
                        ))
                    }
                    contentHash = digest
                case .cancelled:
                    OtosLog.mediaIO.noticeOperation(
                        "contentHash",
                        phase: "cancelled",
                        fields: [
                            "owner": "enrichment",
                            "rootPath": id.libraryRootPath.rawValue,
                            "relativePath": id.relativePath.rawValue,
                        ]
                    )
                    return .transient
                case let .failed(category):
                    OtosLog.mediaIO.errorOperation(
                        "contentHash",
                        phase: "failed",
                        fields: [
                            "owner": "enrichment",
                            "rootPath": id.libraryRootPath.rawValue,
                            "relativePath": id.relativePath.rawValue,
                            "category": category.rawValue,
                        ]
                    )
                    return .transient
                }
            }
            return await Self.produce(
                LocalRead(
                    id: id, url: url, sourceSize: sourceSize, sourceMTimeSeconds: sourceMTimeSeconds,
                    scope: scope, edit: edit
                ),
                contentHash: contentHash,
                thumbnailDirectory: thumbnailDirectory,
                readinessChecker: readinessChecker,
                analyzeFaces: analyzeFaces,
                readDefaultAuto: readDefaultAuto
            )
        }
    }

    /// One account row's ranged enrichment: which row, its reader, and the products the
    /// claim covers.
    private struct RemoteRead {
        let id: MediaAssetID
        let reader: RemoteRangeReader
        let relativePath: MediaRelativePath
        let sourceSize: Int64?
        let sourceMTimeSeconds: Int?
        let scope: EnrichmentScope
    }

    /// Enriches an Immich account's row in byte ranges of its original while its server
    /// answers (ADR 0046 §5): its metadata, and a video's faces, whose frames AVFoundation
    /// reads range by range (`RemoteVideoAsset`, ADR 0047). Nothing is downloaded whole. A
    /// read the server does not answer is `.unanswered`, so the row is paced and read again,
    /// never stamped with what the server failed to send.
    private static func enrichFromRemoteRanges(
        _ read: RemoteRead,
        analyzeFaces: @escaping FaceAnalysisReader,
        thumbnailDirectory: URL
    ) async -> EnrichmentOutcome {
        let (id, reader, relativePath) = (read.id, read.reader, read.relativePath)
        var metadata: EnrichedMetadata?
        if read.scope.contains(.metadata) {
            let started = ContinuousClock.now
            let result = await RemoteMetadataReader.read(reader, filenameHint: relativePath.rawValue)
            guard !result.outcome.shouldRetry else {
                OtosLog.metadata.noticeOperation("remote.rangedRead", phase: "unanswered", fields: [
                    "rootPath": id.libraryRootPath.rawValue, "relativePath": relativePath.rawValue,
                ])
                return .unanswered
            }
            OtosLog.metadata.noticeOperation("remote.rangedRead", phase: "finish", fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": relativePath.rawValue,
                "transportReads": "\(result.readCost.transportReadCount)",
                "uniqueBytes": "\(result.readCost.uniqueBytesRead)",
                "fileBytes": "\(reader.size)",
                "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: started))",
            ])
            Self.logVideoExposure(result, id: id, path: .remote)
            metadata = EnrichedMetadata(
                metadata: Self.map(result),
                kind: Self.normalizedKind(result.format),
                format: MediaFormatToken.normalize(result.format)
            )
        }
        var videoFaces: EnrichedVideoFaces?
        var facesVerdict: DecodeVerdict?
        var facesUnread: VideoFacesUnread?
        if read.scope.contains(.videoFaces) {
            let started = ContinuousClock.now
            let remote = RemoteVideoAsset(reader: reader, filename: relativePath.rawValue)
            let faces: EnrichedVideoFaces?
            let readError: String?
            var syncFrames = "none"
            // A frame the server did not send is neither an unreadable nor an undecodable
            // video: `remote.failed` below makes it `.unanswered`, whatever AVFoundation said.
            // The read has one outcome line, `videoFaces.remote`, carrying what AVFoundation said.
            switch await Self.readVideoFaces(
                remote.asset, id: id, analyzeFaces: analyzeFaces, directory: thumbnailDirectory,
                bytesUnanswered: { remote.failed }
            ) {
            case let .success(read):
                faces = read.faces
                facesVerdict = read.verdict
                readError = read.undecodableError
                syncFrames = read.syncFramesField
            case let .failure(failure):
                faces = nil
                facesUnread = failure.unread
                readError = failure.error
            }
            let cost = remote.cost
            guard !remote.failed else {
                // A frame the server did not send is not a frame without a face.
                if let frames = faces?.frames {
                    ThumbnailStore.discard(frames, in: thumbnailDirectory)
                }
                OtosLog.metadata.noticeOperation("videoFaces.remote", phase: "unanswered", fields: [
                    "rootPath": id.libraryRootPath.rawValue, "relativePath": relativePath.rawValue,
                    "bytes": "\(cost.bytes)", "error": readError ?? "none",
                ])
                return .unanswered
            }
            let phase = switch (faces, facesVerdict) {
            case (nil, _): "unread"
            case (_, .undecodable?): "undecodable"
            default: "finish"
            }
            OtosLog.metadata.noticeOperation("videoFaces.remote", phase: phase, fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": relativePath.rawValue,
                "faces": faces.map { "\($0.faces.count)" } ?? "unread",
                "unread": facesUnread.map { "\($0)" } ?? "none",
                "error": readError ?? "none",
                "syncFrames": syncFrames,
                "reads": "\(cost.reads)",
                "bytes": "\(cost.bytes)",
                "fileBytes": "\(reader.size)",
                "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: started))",
            ])
            videoFaces = faces
        }
        let result = EnrichmentResult(
            id: id,
            metadata: metadata,
            rendering: nil,
            sourceSize: read.sourceSize ?? -1,
            sourceMTimeSeconds: read.sourceMTimeSeconds ?? -1,
            contentHash: nil,
            decodeVerdict: facesVerdict,
            videoFaces: videoFaces
        )
        return facesUnread.map { .facesUnread(result, $0) } ?? .complete(result)
    }

    /// Enriches a row whose bytes are ranges on an attached camera.
    ///
    /// Deliberately narrower than the local path, and each omission is a decision rather
    /// than a gap:
    ///
    /// - **No content hash.** Hashing needs every byte, which is the transfer this path
    ///   exists to avoid. A device row receives its digest after import, from the
    ///   destination's local bytes — exactly what ADR 0018 already prescribes for a
    ///   removable volume.
    /// - **No QuickLook thumbnail.** QuickLook needs a file. The camera's own provisional
    ///   thumbnail is already on disk from enumeration and is not disturbed; a full-quality
    ///   one comes from the container's embedded preview, which the package reports the
    ///   location of.
    /// - **No readiness re-check.** There is no local file whose materialization could have
    ///   regressed underneath us.
    ///
    /// A `.readFailure` returns `.transient`, never `.complete`. That is the whole reason
    /// the byte source throws rather than returning nil on a transport fault: a definitive
    /// outcome here would stamp "this file has no capture date", and ARC-057 would then name
    /// it from its filesystem mtime — a name that is also the dedupe key, so a detached
    /// camera would produce duplicate imports rather than a retry.
    private static func enrichFromRanges(
        id: MediaAssetID,
        access: EnrichmentByteAccess,
        sourceSize: Int64?,
        sourceMTimeSeconds: Int?,
        thumbnailDirectory: URL
    ) async -> EnrichmentOutcome {
        guard case let .cameraRanges(session, relativePath, size) = access else {
            return .notMaterialized
        }
        let started = ContinuousClock.now
        let parsed = await CameraMetadataReader.read(
            session: session,
            relativePath: relativePath,
            size: size
        )
        let result = parsed.result
        guard !result.outcome.shouldRetry else {
            OtosLog.metadata.noticeOperation("camera.rangedRead", phase: "transient", fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": relativePath.rawValue,
            ])
            return .transient
        }
        // What the read actually cost, per asset. The package counts it, and it is the only
        // way to see a vendor whose containers need ten times the reads, or a chunk cache
        // that has stopped working — both of which look like "import is slow" from outside.
        OtosLog.metadata.noticeOperation("camera.rangedRead", phase: "finish", fields: [
            "rootPath": id.libraryRootPath.rawValue,
            "relativePath": relativePath.rawValue,
            // What the camera was actually asked to do, after the package's internal
            // buffering and Otos's chunk cache. This is the number that costs ~40 ms each
            // over MTP, and the gap between it and `parserReads` is the only direct evidence
            // that the caching is working — a ratio near 1 means a parse is paying a round
            // trip per field, which reads from outside as "import is slow".
            "transportReads": "\(result.readCost.transportReadCount)",
            "uniqueBytes": "\(result.readCost.uniqueBytesRead)",
            "fileBytes": "\(size)",
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: started))",
            // Splits "the camera is slow" from "everything around the camera is slow". A
            // parse whose elapsed time greatly exceeds its transport wait is not
            // transport-bound, and tuning chunk sizes cannot help it.
            "transportWaitMs": "\(parsed.transportWaitMilliseconds)",
            // What the container declares, so a preview that is found but rejected is
            // distinguishable from one that was never there. The thumbnail path silently
            // produced nothing on real ARW files and neither case could be told apart.
            "previews": "\(result.previews.count)",
            "previewSizes": result.previews
                .map { "\($0.pixelWidth ?? -1)x\($0.pixelHeight ?? -1)@\($0.sourcePath)" }
                .joined(separator: ","),
        ])
        Self.logVideoExposure(result, id: id, path: .camera)
        // The container's own preview, when it declares one big enough to be an improvement.
        // This is the only chance to give this tile a real thumbnail: the row is about to be
        // stamped, and a stamped row is never re-claimed, so "generate it later" means never
        // for as long as the card is attached.
        let generatedThumbnail = await Self.stagedPreviewThumbnail(
            id: id,
            session: session,
            relativePath: relativePath,
            size: size,
            previews: result.previews,
            thumbnailDirectory: thumbnailDirectory
        )
        return .complete(
            EnrichmentResult(
                id: id,
                metadata: EnrichedMetadata(
                    metadata: Self.map(result),
                    kind: Self.normalizedKind(result.format),
                    format: MediaFormatToken.normalize(result.format)
                ),
                // A camera row is never rendered in place (`claimsEveryProductTogether`):
                // its rendering is made at import, from the staged copy. The embedded
                // preview is a provisional thumbnail, and when there is none the result
                // carries no thumbnail at all, so the camera's own thumbnail written at
                // enumeration stays on the row (APP-015).
                rendering: nil,
                provisionalThumbnail: generatedThumbnail,
                sourceSize: sourceSize ?? -1,
                sourceMTimeSeconds: sourceMTimeSeconds ?? -1,
                contentHash: nil
            )
        )
    }

    /// Stages a grid thumbnail from a container's embedded preview, or nil when there is
    /// none worth using.
    ///
    /// Nil is a safe answer, not a failure: the camera's provisional thumbnail is already on
    /// disk under the same deterministic name and is left alone, so a tile that gets no
    /// preview keeps showing what it shows today rather than falling back to a placeholder.
    private static func stagedPreviewThumbnail(
        id: MediaAssetID,
        session: DeviceCameraSession,
        relativePath: MediaRelativePath,
        size: UInt64,
        previews: [EmbeddedPreview],
        thumbnailDirectory: URL
    ) async -> StagedDerivedImage? {
        guard !previews.isEmpty else {
            return nil
        }
        guard let image = await CameraMetadataReader.loadPreviewImage(
            session: session,
            relativePath: relativePath,
            size: size,
            previews: previews
        ) else {
            return nil
        }
        do {
            return try await ThumbnailStore.offThePool {
                try ThumbnailStore.stage(image, finalRelativeName: ThumbnailStore.relativeName(for: id), in: thumbnailDirectory)
            }
        } catch {
            OtosLog.thumbnails.errorOperation("camera.previewThumbnail", phase: "stageFailed", fields: [
                "relativePath": relativePath.rawValue,
                "error": String(describing: error),
            ])
            return nil
        }
    }

    /// One local file's enrichment: which row, which file at which facts, the products the
    /// claim covers, and the edit its rendering shows, with Settings' Apply Auto.
    private struct LocalRead {
        let id: MediaAssetID
        let url: URL
        let sourceSize: Int64?
        let sourceMTimeSeconds: Int?
        let scope: EnrichmentScope
        let edit: RenderingEdit
    }

    /// Makes the scope's products other than the digest from a local file whose bytes are
    /// already read for it: metadata, then a rendering or a provisional thumbnail, and a
    /// video's faces. Each is present in the result only when the scope covered it (ADR 0009).
    private static func produce(
        _ read: LocalRead,
        contentHash: ContentDigest?,
        thumbnailDirectory: URL,
        readinessChecker: any EnrichmentReadinessChecking,
        analyzeFaces: @escaping FaceAnalysisReader,
        readDefaultAuto: @escaping DefaultAutoReader
    ) async -> EnrichmentOutcome {
        let (id, url, scope, edit) = (read.id, read.url, read.scope, read.edit)
        var metadata: EnrichedMetadata?
        var metadataMs = 0
        if scope.contains(.metadata) {
            let metadataStart = ContinuousClock.now
            let parsed = MediaMetadataReader.read(url: url)
            metadataMs = DiagnosticsTiming.milliseconds(since: metadataStart)
            guard !parsed.outcome.shouldRetry else {
                return .transient
            }
            Self.logVideoExposure(parsed, id: id, path: .local)
            metadata = EnrichedMetadata(
                metadata: Self.map(parsed),
                kind: Self.normalizedKind(parsed.format),
                format: MediaFormatToken.normalize(parsed.format)
            )
        }
        guard readinessChecker.status(of: url) == .materialized else {
            return .notMaterialized
        }
        let productsStart = ContinuousClock.now
        var products: [String] = []
        var videoFaces: EnrichedVideoFaces?
        var facesVerdict: DecodeVerdict?
        var facesUnread: VideoFacesUnread?
        // A failed face read is its own outcome: the other products are made and written, and
        // only the faces stay owed (`EnrichmentOutcome.facesUnread`).
        if scope.contains(.videoFaces) {
            let read = await Self.readVideoFaces(AVURLAsset(url: url), id: id, analyzeFaces: analyzeFaces, directory: thumbnailDirectory)
            Self.logLocalVideoFacesRead(read, id: id)
            switch read {
            case let .success(read):
                videoFaces = read.faces
                facesVerdict = read.verdict
                products.append(read.verdict == .decoded ? "videoFaces=\(read.faces.faces.count)" : "videoFacesUndecodable")
                if !read.syncFrames.isEmpty {
                    products.append("videoFacesSyncFrames=\(read.syncFramesField)")
                }
            case let .failure(failure):
                facesUnread = failure.unread
                products.append("videoFacesUnread=\(failure.unread)")
            }
        }
        var rendering: EnrichedRendering?
        var provisionalThumbnail: StagedDerivedImage?
        var verdict: DecodeVerdict?
        var defaultAutoRecipe: EditRecipe?
        if scope.contains(.rendering) {
            let still: StillRendering
            do {
                still = try await Self.renderStill(
                    id: id, url: url, edit: edit, directory: thumbnailDirectory, readDefaultAuto: readDefaultAuto
                )
            } catch {
                switch error {
                case .unreadable: return .transient
                case .rawResourcesUnavailable: return .rawResourcesUnavailable
                }
            }
            verdict = still.verdict
            if case .undecodable = still.verdict {
                products.append("undecodable")
            }
            if let rendered = still.rendering {
                rendering = EnrichedRendering(
                    generatedThumbnail: rendered.thumbnail, generatedPreview: rendered.preview, owesHDR: still.owesHDR
                )
                defaultAutoRecipe = still.defaultAutoRecipe
                products.append(still.defaultAutoRecipe == nil ? "rendered" : "rendered+defaultAuto")
            } else {
                rendering = await EnrichedRendering(
                    generatedThumbnail: Self.generateThumbnail(id: id, url: url, directory: thumbnailDirectory)
                )
                products.append("quickLook")
            }
        } else if scope.contains(.provisionalThumbnail), edit.recipe.isNeutral {
            // An edited photo's thumbnail must show the edit, which only a rendering does;
            // its current thumbnail stays until that rendering lands.
            provisionalThumbnail = await Self.generateThumbnail(id: id, url: url, directory: thumbnailDirectory)
            products.append("provisional")
        }
        // The item's costs apart: the metadata read is what an import's naming waits on,
        // the products (a development, QuickLook's thumbnail) what the grid waits on.
        OtosLog.metadata.noticeOperation("enrichment.item", phase: "finish", fields: [
            "rootPath": id.libraryRootPath.rawValue,
            "relativePath": id.relativePath.rawValue,
            "scope": "\(scope)",
            "metadataMs": "\(metadataMs)",
            "products": products.isEmpty ? "none" : products.joined(separator: "+"),
            "productsMs": "\(DiagnosticsTiming.milliseconds(since: productsStart))",
        ])
        let result = EnrichmentResult(
            id: id,
            metadata: metadata,
            rendering: rendering,
            provisionalThumbnail: provisionalThumbnail,
            sourceSize: read.sourceSize ?? -1,
            sourceMTimeSeconds: read.sourceMTimeSeconds ?? -1,
            contentHash: contentHash,
            editRevision: edit.revision,
            defaultAuto: rendering == nil ? nil : edit.decidingSetting(for: url),
            defaultAutoRecipe: defaultAutoRecipe,
            // A still's verdict is its renderer's and a video's its frame reader's; no file
            // has both.
            decodeVerdict: verdict ?? facesVerdict,
            videoFaces: videoFaces
        )
        return facesUnread.map { .facesUnread(result, $0) } ?? .complete(result)
    }

    /// A video's faces as read, with what its frame reader said about the video, the error
    /// it said it with when it cannot decode the video, and the samples read at a sync frame
    /// because the frame at their time failed to decode (`VideoFaceReader.frame(at:)`).
    private struct VideoFacesRead {
        let faces: EnrichedVideoFaces
        let verdict: DecodeVerdict
        var undecodableError: String?
        var syncFrames: [Int] = []

        /// The samples read at a sync frame, for an outcome line.
        var syncFramesField: String {
            syncFrames.isEmpty ? "none" : syncFrames.map(String.init).joined(separator: ",")
        }
    }

    /// Why a video's faces could not be read, with the error that said so.
    private struct VideoFacesFailure: Error {
        let unread: VideoFacesUnread
        let error: String
    }

    /// A video's faces, or why they could not be read: the model (no video can be read until
    /// it loads) or this video (its frames or their analysis). A video AVFoundation says it
    /// cannot decode (`VideoFaceReader.isUndecodable`) is read as holding no face, with the
    /// decoder that said so: its faces are stamped, so it is not read again until its file or
    /// that decoder changes, the rule a still no decoder reads follows (ADR 0009). Logs
    /// nothing: what a read comes to is its caller's to say, once — a remote read the server
    /// did not answer is `.unanswered`, whatever AVFoundation said.
    private static func readVideoFaces(
        _ asset: AVURLAsset,
        id: MediaAssetID,
        analyzeFaces: @escaping FaceAnalysisReader,
        directory: URL,
        bytesUnanswered: @escaping @Sendable () -> Bool = { false }
    ) async -> Result<VideoFacesRead, VideoFacesFailure> {
        let syncFrames = Mutex<[Int]>([])
        do {
            let faces = try await VideoFaceReader.read(
                asset, analyzeFaces: analyzeFaces,
                framesRelativeName: ThumbnailStore.faceFramesRelativeName(for: id), in: directory,
                bytesUnanswered: bytesUnanswered,
                atSyncFrame: { sample in syncFrames.withLock { $0.append(sample) } }
            )
            return .success(VideoFacesRead(faces: faces, verdict: .decoded, syncFrames: syncFrames.withLock { $0 }))
        } catch where VideoFaceReader.isUndecodable(error) {
            return .success(VideoFacesRead(
                faces: .noneFound,
                verdict: .undecodable(decoder: VideoFaceReader.decoderIdentity),
                undecodableError: String(describing: error)
            ))
        } catch {
            let unread: VideoFacesUnread = if case FaceAnalysisError.modelUnavailable = error {
                .model
            } else {
                .video
            }
            return .failure(VideoFacesFailure(unread: unread, error: String(describing: error)))
        }
    }

    /// A local video's face read, said once: a video its decoder cannot decode, or one whose
    /// faces could not be read. A read that found its faces says so in `enrichment.item`.
    private static func logLocalVideoFacesRead(_ read: Result<VideoFacesRead, VideoFacesFailure>, id: MediaAssetID) {
        switch read {
        case let .success(read):
            guard let error = read.undecodableError else {
                return
            }
            OtosLog.metadata.noticeOperation("videoFaces.read", phase: "undecodable", fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": id.relativePath.rawValue,
                "decoder": VideoFaceReader.decoderIdentity,
                "error": error,
            ])
        case let .failure(failure):
            OtosLog.metadata.errorOperation("videoFaces.read", phase: "failed", fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": id.relativePath.rawValue,
                "unread": "\(failure.unread)",
                "error": failure.error,
            ])
        }
    }

    /// Why a still was not rendered, when nothing is known about it: its bytes could not be
    /// read, or Apple's support for a RAW's camera could not be fetched.
    enum StillNotRendered: Error {
        case unreadable
        case rawResourcesUnavailable
    }

    /// What one rendering of a still made: its staged rendering, when the renderer could make
    /// one, and whether the renderer could decode it at all.
    struct StillRendering {
        let rendering: (thumbnail: StagedDerivedImage, preview: StagedDerivedImage)?
        /// nil when the file was not handed to the renderer (a video).
        let verdict: DecodeVerdict?
        /// Auto's values the rendering was drawn with, when it applied Auto by default.
        var defaultAutoRecipe: EditRecipe?
        /// Whether the preview is without the HDR its photo may have (ENR-041).
        var owesHDR = false
    }

    /// Renders a still once (ADR 0009) as its loupe preview and the grid thumbnail drawn from
    /// it, both staged (ADR 0035); an edited video's, and a log clip's, from its composed
    /// poster frame (a log clip converted, ADR 0066), any other video not at all. When the
    /// renderer cannot
    /// decode the file, the caller takes the thumbnail from QuickLook. It throws when nothing
    /// is known about the still, so nothing is stamped and the row is tried again, rather than
    /// stamped with no preview and so no faces (ADR 0047): the file's bytes could not be read,
    /// or Apple's support for a RAW's camera could not be fetched.
    private static func renderStill(
        id: MediaAssetID,
        url: URL,
        edit: RenderingEdit,
        directory: URL,
        readDefaultAuto: @escaping DefaultAutoReader
    ) async throws(StillNotRendered) -> StillRendering {
        var recipe = edit.recipe
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .movie) == true {
            // A composed video's products are its poster frame (`VideoEditComposition`): an
            // edited one's, or a log clip's, converted. Any other's come from QuickLook. An
            // unedited camera HDR or log clip gets Auto first while Settings says so (ADR 0076).
            var defaultAuto: EditRecipe?
            if edit.appliesAuto(to: url) {
                defaultAuto = try await Self.readDefaultAuto(id: id, url: url, read: readDefaultAuto)
                recipe = defaultAuto?.framed(edit.framing) ?? recipe
            }
            do {
                guard let poster = try await VideoEditComposition.poster(
                    of: url, recipe: recipe, longEdge: ThumbnailStore.previewMaxPixelSize
                ) else {
                    return StillRendering(rendering: nil, verdict: nil)
                }
                let staged = try await ThumbnailStore.offThePool {
                    Self.stage(poster, gain: nil, decoder: "videoComposition", id: id, directory: directory)
                }
                return StillRendering(rendering: staged, verdict: nil, defaultAutoRecipe: staged == nil ? nil : defaultAuto)
            } catch {
                // An unedited video whose track AVFoundation cannot read is QuickLook's, as
                // before it was read here; for an edited one the edit is lost, so it is an error.
                let fields = [
                    "rootPath": id.libraryRootPath.rawValue,
                    "relativePath": id.relativePath.rawValue,
                    "error": String(describing: error),
                ]
                if recipe.editsPixels {
                    OtosLog.rendering.errorOperation("render.videoPoster", phase: "failed", fields: fields)
                } else {
                    OtosLog.rendering.noticeOperation("render.videoPoster", phase: "unread", fields: fields)
                }
                return StillRendering(rendering: nil, verdict: nil)
            }
        }
        guard type?.conforms(to: .image) == true else {
            return StillRendering(rendering: nil, verdict: nil)
        }
        let defaultAuto: EditRecipe?
        if edit.appliesAuto(to: url), edit.defaultAuto.raw == .vivid {
            // Vivid's values are the same for every RAW, so there is nothing to read (ADR 0088).
            defaultAuto = EditRecipe.neutral.vivid
            recipe = EditRecipe.neutral.vivid.framed(edit.framing)
        } else if edit.appliesAuto(to: url) {
            defaultAuto = try await Self.readDefaultAuto(id: id, url: url, read: readDefaultAuto)
            recipe = defaultAuto?.framed(edit.framing) ?? recipe
        } else {
            defaultAuto = nil
        }
        // Staged on the lane while its pixels are held: the encodes are bounded with the decodes.
        let staged: StagedRendering
        do {
            staged = try await ImageRenderer.background.render(
                url, longEdge: ThumbnailStore.previewMaxPixelSize, recipe: recipe
            ) { rendered in
                StagedRendering(Self.stage(
                    rendered.image, gain: rendered.hdr.shown, decoder: rendered.decoder.rawValue, id: id, directory: directory
                ), owesHDR: rendered.hdr.isOwed)
            }
        } catch is ImageRenderer.RenderError {
            // The decoder's verdict, not the photo's: it is stored with the decoder that
            // gave it, and a later decoder tries again (ENR-029).
            return StillRendering(rendering: nil, verdict: .undecodable(decoder: ImageRenderer.decoderIdentity))
        } catch is ImageRenderer.RAWResourcesUnavailable {
            // Logged where the fetch failed (`render.rawResources`).
            throw .rawResourcesUnavailable
        } catch {
            OtosLog.rendering.errorOperation("render.still", phase: "unreadable", fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": id.relativePath.rawValue,
                "error": String(describing: error),
            ])
            throw .unreadable
        }
        return StillRendering(
            rendering: staged.value, verdict: .decoded, defaultAutoRecipe: staged.value == nil ? nil : defaultAuto, owesHDR: staged.owesHDR
        )
    }

    /// Auto for an unedited RAW or video while Apply Auto is on (ADR 0075, ADR 0076), read as the
    /// Edit pane reads it. Nil for a video Auto is not applied to by default (a phone's HDR, SDR),
    /// and when it cannot be read from an item the renderer may still draw: the item is then drawn
    /// as recorded and keeps no recipe, and the failure is logged. Apple's support for the camera
    /// not on the Mac throws, as for the rendering, so the row is paced and tried again.
    private static func readDefaultAuto(
        id: MediaAssetID,
        url: URL,
        read: DefaultAutoReader
    ) async throws(StillNotRendered) -> EditRecipe? {
        do {
            guard let reading = try await read(url) else {
                OtosLog.rendering.debugOperation("enrichment.defaultAuto", phase: "notApplied", fields: [
                    "rootPath": id.libraryRootPath.rawValue,
                    "relativePath": id.relativePath.rawValue,
                ])
                return nil
            }
            OtosLog.rendering.noticeOperation("enrichment.defaultAuto", phase: "read", fields: reading.logFields.merging([
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": id.relativePath.rawValue,
            ]) { $1 })
            return reading.recipe
        } catch is ImageRenderer.RAWResourcesUnavailable {
            throw .rawResourcesUnavailable
        } catch {
            OtosLog.rendering.errorOperation("enrichment.defaultAuto", phase: "failed", fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": id.relativePath.rawValue,
                "error": String(describing: error),
            ])
            return nil
        }
    }

    /// A staged rendering as the render lane hands it back (a tuple is not `Sendable`).
    private struct StagedRendering: Sendable {
        let value: (thumbnail: StagedDerivedImage, preview: StagedDerivedImage)?
        let owesHDR: Bool

        init(_ value: (thumbnail: StagedDerivedImage, preview: StagedDerivedImage)?, owesHDR: Bool) {
            self.value = value
            self.owesHDR = owesHDR
        }
    }

    /// Stages a rendering as the loupe preview and the grid thumbnail drawn from it; nil
    /// when either cannot be written, with nothing left staged.
    static func stage(
        _ image: CGImage,
        gain: GainMap?,
        decoder: String,
        id: MediaAssetID,
        directory: URL
    ) -> (thumbnail: StagedDerivedImage, preview: StagedDerivedImage)? {
        var preview: StagedDerivedImage?
        do {
            let stagedPreview = try ThumbnailStore.stagePreview(
                image,
                gain: gain,
                finalRelativeName: ThumbnailStore.previewRelativeName(for: id),
                in: directory
            )
            preview = stagedPreview
            let thumbnail = try ThumbnailStore.stage(
                ThumbnailStore.scaled(image, toLongEdge: ThumbnailStore.maxPixelSize),
                finalRelativeName: ThumbnailStore.relativeName(for: id),
                in: directory
            )
            return (thumbnail, stagedPreview)
        } catch {
            if let preview {
                ThumbnailStore.discard(preview, in: directory)
            }
            OtosLog.thumbnails.errorOperation("thumbnail.render", phase: "stageFailed", fields: [
                "rootPath": id.libraryRootPath.rawValue,
                "relativePath": id.relativePath.rawValue,
                "decoder": decoder,
                "error": String(describing: error),
            ])
            return nil
        }
    }

    /// Generates a 256 px thumbnail and stages it, returning the staged/final names.
    /// Requests only real imagery (`.thumbnail` / `.lowQualityThumbnail`) — never
    /// QuickLook's generic `.icon` fallback. A generation failure returns `nil` and is
    /// a definitive "no thumbnail available" outcome; enrichment still stamps metadata
    /// so the asset is not retried until the file changes, and the grid shows a
    /// broken-media placeholder.
    static func generateThumbnail(id: MediaAssetID, url: URL, directory: URL) async -> StagedDerivedImage? {
        let generationStart = ContinuousClock.now
        let signpost = OtosSignpost.thumbnails.beginInterval("ThumbnailGenerate")
        defer {
            OtosSignpost.thumbnails.endInterval("ThumbnailGenerate", signpost)
        }

        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: ThumbnailStore.maxPixelSize, height: ThumbnailStore.maxPixelSize),
            scale: 1,
            representationTypes: [.thumbnail, .lowQualityThumbnail]
        )
        do {
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            let image = representation.cgImage
            let thumbnail = try await ThumbnailStore.offThePool {
                try ThumbnailStore.stage(image, finalRelativeName: ThumbnailStore.relativeName(for: id), in: directory)
            }
            let generationMs = DiagnosticsTiming.milliseconds(since: generationStart)
            OtosLog.thumbnails.info(
                """
                Thumbnail generation finished path=\(url.path(percentEncoded: false), privacy: .public) \
                thumbnailPath=\(thumbnail.finalRelativePath, privacy: .public) \
                representation=\(String(describing: representation.type), privacy: .public) \
                generationMs=\(generationMs, privacy: .public)
                """
            )
            return thumbnail
        } catch {
            OtosLog.thumbnails.errorOperation(
                "catalog.thumbnails.generate",
                phase: "unavailable",
                fields: [
                    "path": url.path(percentEncoded: false),
                    "error": String(describing: error),
                ]
            )
            return nil
        }
    }

    /// The catalog kind for what was read, as MediaMetadata decides it (ADR 0039): the type
    /// the bytes settled, camera RAW included; else the kind the bytes showed; else the type
    /// the extension names. What is neither a still nor a movie is not a catalog kind.
    static func normalizedKind(_ format: MediaFormat) -> MediaKind? {
        func kind(_ type: MediaFileType) -> MediaKind? {
            type.isCameraRaw ? .raw : kind(type.kind)
        }
        func kind(_ kind: MediaFormat.Kind) -> MediaKind? {
            switch kind {
            case .image: .image
            case .video: .video
            case .unknown: nil
            }
        }
        if let type = format.fileType {
            return kind(type)
        }
        if format.kind != .unknown {
            return kind(format.kind)
        }
        return MediaFileType(fileExtension: format.fileExtension).flatMap(kind)
    }

    /// Where a metadata read came from, for `metadata.videoExposure`.
    enum ReadPath: String {
        case local, remote, camera, refresh
    }

    /// One line per video read: the exposure its camera recorded, which video Auto meters from
    /// (issue #37), and the timed-metadata samples it cost; `phase=none` for a video that
    /// records none the library reads, so a maker whose clips never report one is visible.
    static func logVideoExposure(_ result: MediaMetadataResult, id: MediaAssetID, path: ReadPath) {
        guard let line = videoExposureLogLine(result, id: id, path: path) else { return }
        OtosLog.metadata.noticeOperation("metadata.videoExposure", phase: line.phase, fields: line.fields)
    }

    /// `logVideoExposure`'s phase and fields, or nil for anything but a video. A still can carry
    /// the library's video facts — an image sequence's movie header has a duration — so the
    /// kind decides, not their presence.
    static func videoExposureLogLine(
        _ result: MediaMetadataResult, id: MediaAssetID, path: ReadPath
    ) -> (phase: String, fields: [String: String])? {
        guard normalizedKind(result.format) == .video else { return nil }
        var fields = [
            "rootPath": id.libraryRootPath.rawValue,
            "relativePath": id.relativePath.rawValue,
            "path": path.rawValue,
            // What the file's colour tags say, beside the exposure a conversion meters from.
            "dynamicRange": DynamicRange(format: result.format, video: result.video, stillHDR: nil)?.rawValue ?? "-",
            "dolbyVision": result.video?.dolbyVisionProfile.map { "\($0)" } ?? "-",
        ]
        guard let exposure = result.video?.exposure else {
            return ("none", fields)
        }
        func value(_ number: Double?) -> String {
            number.map { String(format: "%.4g", $0) } ?? "-"
        }
        fields["samples"] = "\(exposure.samplesRead)"
        fields["fNumber"] = value(exposure.fNumber)
        fields["shutterSeconds"] = value(exposure.shutterSeconds)
        fields["iso"] = value(exposure.isoSensitivity)
        fields["gainDb"] = value(exposure.masterGainDecibels)
        fields["nd"] = value(exposure.neutralDensityFactor)
        fields["ev100"] = value(exposure.exposureValue100)
        fields["lux"] = value(exposure.sceneIlluminanceLux)
        fields["transportReads"] = "\(result.readCost.transportReadCount)"
        return ("read", fields)
    }

    /// What a local file's own bytes say, as enrichment stores it; nil when they could not be read.
    @concurrent
    static func localMetadata(_ url: URL) async -> EnrichedMetadata? {
        let parsed = MediaMetadataReader.read(url: url)
        guard !parsed.outcome.shouldRetry else { return nil }
        return EnrichedMetadata(
            metadata: map(parsed), kind: normalizedKind(parsed.format), format: MediaFormatToken.normalize(parsed.format)
        )
    }

    /// Maps the full library result into Otos's owned metadata record — every field, as the
    /// library reports it (ADR 0039): Otos re-derives nothing the library already says.
    static func map(_ result: MediaMetadataResult) -> AssetMetadata {
        AssetMetadata(
            family: result.format.family.rawValue,
            fileExtension: result.format.fileExtension,
            brand: result.format.brand,
            timestamps: result.timestamps.entries.map { CaptureTimestampRecord(role: $0.role, time: $0.time) },
            locations: result.locations.entries.map {
                GeoRecord(
                    source: $0.source.rawValue,
                    latitude: $0.location.latitude,
                    longitude: $0.location.longitude,
                    altitudeMeters: $0.location.altitudeMeters
                )
            },
            cameraMake: result.camera?.make,
            cameraModel: result.camera?.model,
            lensModel: result.camera?.lensModel,
            serialNumber: result.camera?.serialNumber,
            orientation: result.geometry?.orientation?.rawValue,
            pixelWidth: result.geometry?.pixelWidth,
            pixelHeight: result.geometry?.pixelHeight,
            durationSeconds: result.video?.durationSeconds,
            frameRate: result.video?.frameRate,
            videoCodec: result.video?.codec?.identifier,
            contentIdentifier: result.contentIdentifier,
            burstIdentifier: result.burstIdentifier,
            captureRequestIdentifier: result.captureRequestIdentifier,
            isRawConversion: result.isRawConversion ? true : nil,
            continuousShootingFrame: result.continuousShootingFrame,
            exposure: result.exposure.map(ExposureRecord.init),
            logEncoding: result.video?.logEncoding.map(LogEncodingRecord.init),
            videoExposure: result.video?.exposure.map(VideoExposureRecord.init),
            dynamicRange: DynamicRange(format: result.format, video: result.video, stillHDR: result.stillHDR),
            dolbyVisionProfile: result.video?.dolbyVisionProfile,
            extractionRevision: MediaMetadataReader.extractionRevision(for: result.format.family)
        )
    }
}

/// The result of enriching one asset. The coordinator collects `.complete` results into
/// a batch for `CatalogStore.applyEnrichmentBatch` and hands `.hashed` digests to
/// `CatalogStore.applyContentHash`; `.transient`/`.notMaterialized` are re-queued and
/// `.unanswered`/`.rawResourcesUnavailable` paced (the asset stays `needsEnrichment`).
nonisolated enum EnrichmentOutcome {
    case complete(EnrichmentResult)
    /// A digest-only claim's digest (`EnrichmentScope.hash`).
    case hashed(ContentHashResult)
    case transient
    case notMaterialized
    /// A server that serves the bytes in ranges did not answer this read. The row is
    /// paced rather than claimed again at once, so an outage is never a storm of claims.
    case unanswered
    /// Apple's support for a RAW's camera could not be fetched, so the still was not
    /// developed (`ImageRenderer.RAWResourcesUnavailable`). Nothing is stamped and the source
    /// is not unreadable: the row is paced and developed again.
    case rawResourcesUnavailable
    /// Every product the scope covered but a video's faces, which could not be read: the
    /// products are written, and the faces stay owed, paced (ADR 0047).
    case facesUnread(EnrichmentResult, VideoFacesUnread)
}

/// Why a video's faces could not be read, which says what waits: this video, or every video
/// while the model cannot be loaded.
nonisolated enum VideoFacesUnread: Error, Equatable, Sendable, CustomStringConvertible {
    /// This video's frames could not be read or analysed.
    case video
    /// The embedding model could not be loaded (`FaceAnalysisError.modelUnavailable`).
    case model

    var description: String {
        switch self {
        case .video: "video"
        case .model: "model"
        }
    }
}
