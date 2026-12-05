import AppKit
import Foundation
@testable import OtosKit
import Testing

/// Controller-level grid zoom (APP-006): a presentation update never installs a column
/// count itself; only the zoom path through `MediaGridMutationGate` does. The controller is
/// driven off-window (`makeController` forces `loadView` but never adds the view to a
/// window), so `receiveColumnCount` takes the gate's pre-window path, installing the layout
/// directly and completing synchronously, which keeps the test free of AppKit animation
/// timing. The gate's arbitration against an apply in flight is `MediaGridBridgeTests`'.
@MainActor
struct MediaGridZoomTests {
    @Test func presentationUpdateDoesNotPreemptAnimatedGridZoomPath() {
        let controller = makeController(itemCount: 4)
        let originalLayout = controller.collectionView.collectionViewLayout

        controller.applyPresentation(.grid(columnCount: 3))

        #expect(controller.collectionView.collectionViewLayout === originalLayout)
        #expect(controller.mutationGate.installedColumnCount == GridColumnCount.defaultValue)

        controller.receiveColumnCount(3)

        #expect(controller.collectionView.collectionViewLayout !== originalLayout)
        #expect(controller.mutationGate.installedColumnCount == 3)
    }
}

@MainActor
private func makeController(itemCount: Int) -> MediaGridViewController {
    let controller = MediaGridViewController()
    _ = controller.view // forces loadView(), which installs the collection view and data source

    let assetIDs = (0 ..< itemCount).map { makeAssetID(path: "asset-\($0).jpg") }
    controller.show(MediaGridStructure(orderedIDs: assetIDs))

    let grid = CatalogMediaGridState(scope: .allMedia, orderedAssetIDs: assetIDs)
    _ = controller.mutationGate.receive(grid)
    _ = controller.mutationGate.completeStructuralApply(applied: grid)

    return controller
}

@MainActor
private func makeAssetID(path: String) -> MediaAssetID {
    MediaAssetID(
        libraryRootPath: LibraryRootPath(rawValue: "/Pictures"),
        relativePath: MediaRelativePath(rawValue: path)
    )
}
