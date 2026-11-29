import CoreGraphics
import Foundation
import QuickLookThumbnailing

/// What a cloud folder's provider answered when asked for its own image of a file.
nonisolated enum ProviderImageAnswer: Sendable {
    /// The provider's image, at most `ProviderImaging.longEdge` pixels on its long edge.
    case image(CGImage)
    /// The provider has no image of this file (`QLThumbnailError.noCloudThumbnail`): a video over
    /// about 250 MB on OneDrive, or a kind it does not draw (research 2026-11-28).
    case none
    /// The request failed for another reason, which says nothing about the file.
    case failed(String)
}

/// The platform boundary that asks a cloud folder's provider for its own image of a file
/// (ADR 0064). For a dataless file Quick Look asks the provider (`NSFileProviderThumbnailing`)
/// and answers `noCloudThumbnail` when it has none; it does not read the file
/// (research 2026-11-28: no file of about 3,600 asked was downloaded).
nonisolated protocol ProviderImaging: Sendable {
    func image(of url: URL) async -> ProviderImageAnswer
}

nonisolated extension ProviderImaging {
    /// The long edge asked for, the stored preview's (ENR-016). The provider sends a large
    /// image whatever size is asked (a 128 pt request took as long as a 1,280 pt one), so
    /// asking for the preview's size costs nothing more and serves both products.
    static var longEdge: Int {
        ThumbnailStore.previewMaxPixelSize
    }
}

/// `ProviderImaging` through Quick Look, asking for `.thumbnail` only: a request that allows
/// an icon would answer one for a file the provider draws nothing of.
nonisolated struct QuickLookProviderImaging: ProviderImaging {
    func image(of url: URL) async -> ProviderImageAnswer {
        let points = CGFloat(Self.longEdge) / 2
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: points, height: points), scale: 2, representationTypes: .thumbnail
        )
        do {
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            return .image(representation.cgImage)
        } catch let error as QLThumbnailError where error.code == .noCloudThumbnail {
            return .none
        } catch {
            return .failed(String(describing: error))
        }
    }
}

/// Which folder libraries' providers hand Otos their own images of dataless files without
/// downloading them (ADR 0064). Measured, not assumed: OneDrive's (research 2026-11-28). A
/// macOS cloud folder lives at `~/Library/CloudStorage/<Provider>-<Account>`; iCloud Drive,
/// whose Quick Look reads small files whole, lives elsewhere and is never one.
nonisolated enum ProviderImageSources {
    /// The providers measured to serve images without downloading, by the folder name's prefix.
    static let measuredProviders = ["OneDrive-"]

    static func serves(_ root: LibraryRootPath, cloudStorage: URL = defaultCloudStorage) -> Bool {
        let path = (root.rawValue as NSString).standardizingPath.split(separator: "/").map(String.init)
        let base = (cloudStorage.path(percentEncoded: false) as NSString).standardizingPath.split(separator: "/").map(String.init)
        guard path.count > base.count, Array(path.prefix(base.count)) == base else {
            return false
        }
        let folder = path[base.count]
        return measuredProviders.contains { folder.hasPrefix($0) }
    }

    static var defaultCloudStorage: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/CloudStorage", directoryHint: .isDirectory)
    }
}
