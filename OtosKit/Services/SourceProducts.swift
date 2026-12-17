import CoreGraphics
import Foundation

/// A source's own image of an asset, drawn into Otos's two products as source-provisional
/// products (ADR 0035, ADR 0046 §7, ADR 0064): a still gets the preview at the image's size and
/// the 256 px grid thumbnail drawn from it; a video gets only the thumbnail, because videos have
/// no stored preview. Stamped with the `(size, mtime)` they were made for and replaced only by
/// Otos's own rendering of the original. The sources that hand Otos images rather than
/// originals share it: an Immich server's preview, and a cloud folder's provider's image.
nonisolated enum SourceProducts {
    /// Stages the products of `image` for the asset `id` under `directory`. Throws when an
    /// image cannot be encoded or written; nothing is promoted until the Store applies the
    /// result.
    static func stage(
        _ image: CGImage,
        for id: MediaAssetID,
        kind: MediaKind?,
        byteSize: Int64?,
        contentModifiedAtSeconds: Int?,
        in directory: URL
    ) async throws -> EnrichmentResult {
        let (preview, thumbnail) = try await ThumbnailStore.offThePool {
            let preview = kind == .video ? nil : try ThumbnailStore.stagePreview(
                image, gain: nil, finalRelativeName: ThumbnailStore.previewRelativeName(for: id), in: directory
            )
            let thumbnail = try ThumbnailStore.stage(
                ThumbnailStore.scaled(image, toLongEdge: ThumbnailStore.maxPixelSize),
                finalRelativeName: ThumbnailStore.relativeName(for: id),
                in: directory
            )
            return (preview, thumbnail)
        }
        return EnrichmentResult(
            id: id,
            metadata: nil,
            rendering: EnrichedRendering(generatedThumbnail: thumbnail, generatedPreview: preview, origin: .source),
            sourceSize: byteSize,
            sourceMTimeSeconds: contentModifiedAtSeconds,
            contentHash: nil
        )
    }
}
