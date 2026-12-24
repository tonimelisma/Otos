import AppKit
@testable import OtosKit
import SwiftUI
import Testing

extension AppKitWindowTests {
    /// The pointer over a crop handle is a window's resize pointer. SwiftUI leaves the last
    /// pointer style it set when the view that carried it goes from under the pointer, so the
    /// crop tool closed by a key kept that pointer over the whole app.
    @MainActor
    struct CropPointerTests {
        @Observable final class Crop {
            var isOn = true
        }

        private struct Loupe: View {
            let crop: Crop

            var body: some View {
                LoupeView(
                    grid: .empty,
                    focusedAssetID: nil,
                    focusedAssetKind: nil,
                    panePreview: nil,
                    loupeVideo: nil,
                    isDownloading: false,
                    stripTileEdge: 96,
                    setStripTileEdge: { _ in },
                    cropEditor: crop.isOn ? CropEditorInput(
                        image: .fixture(width: 64), crop: .whole, fractionRatio: nil, setCrop: { _, _ in },
                        isDrawingLine: false, straighten: { _, _ in }
                    ) : nil
                )
                .frame(width: 600, height: 500)
            }
        }

        // Validates: APP-048
        @Test func closingTheCropToolUnderThePointerGivesTheArrowBack() async throws {
            let crop = Crop()
            let host = NSHostingView(rootView: Loupe(crop: crop))
            let window = orderedInTestWindow(width: 600, height: 500, contentView: host)
            defer {
                window.close()
                NSCursor.arrow.set()
            }
            NSCursor.arrow.set()
            // Across the pane until a handle answers: where the frame is fitted is the editor's.
            var handle: CGPoint?
            for x in stride(from: 10.0, through: 300, by: 8) where handle == nil {
                let point = CGPoint(x: x, y: 310)
                try await move(to: point, in: host)
                handle = NSCursor.current == .arrow || NSCursor.current == .openHand ? nil : point
            }
            let over = try #require(handle, "no handle under the pointer")

            crop.isOn = false
            await settle(host)
            #expect(NSCursor.current == .arrow)

            try await move(to: CGPoint(x: over.x + 1, y: over.y), in: host)
            #expect(NSCursor.current == .arrow)
        }

        /// Puts the pointer at `point` as the window server does for a real one: the move goes to
        /// the hosting view's tracking area, and the cursor update after it to the view, which
        /// sets the pointer the move before found. So each is sent twice.
        private func move(to point: CGPoint, in host: NSView) async throws {
            let window = try #require(host.window)
            let time = ProcessInfo.processInfo.systemUptime
            let event = try #require(NSEvent.mouseEvent(
                with: .mouseMoved, location: point, modifierFlags: [], timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            ))
            let update = try #require(NSEvent.enterExitEvent(
                with: .cursorUpdate, location: point, modifierFlags: [], timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
            ))
            let moved = #selector(NSResponder.mouseMoved(with:))
            for _ in 0 ..< 2 {
                for case let owner as NSObject in host.trackingAreas.map(\.owner) where owner.responds(to: moved) {
                    owner.perform(moved, with: event)
                }
                host.cursorUpdate(with: update)
                await settle(host)
            }
        }

        /// Lays the views out and lets the main run loop go round, which is all SwiftUI needs to
        /// apply a change and answer a move; without the fix the pointer then still is the handle's.
        private func settle(_ host: NSView) async {
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                RunLoop.main.perform { continuation.resume() }
            }
        }
    }
}
