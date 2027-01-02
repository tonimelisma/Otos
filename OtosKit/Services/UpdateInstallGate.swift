import Foundation
import OSLog

/// Update install gate guide
///
/// A downloaded update replaces the running app: Sparkle quits Otos, swaps the bundle and
/// opens it again (ADR 0059). That never interrupts work (ADR 0030): while an import, a
/// reorganization, an eject or an export is in flight the install is held, and it runs once
/// none is (`OperationalWork`). Nothing here waits on time: each job's owner reports when it
/// starts and ends. The install asks once more as it runs, so a job that began since the
/// answer holds it again.
///
/// One gate per app. Sparkle hands it the install each time it has a downloaded update; the
/// newest install replaces a held one. One task waits on the answers and ends with the
/// install, or when the gate goes away.
///
/// The install quits the app, and quitting can wait on a reply that arrives as a main-queue
/// job (`applicationShouldTerminate`'s `.terminateLater`). So the install never runs inside a
/// main-queue job, where that reply could not be delivered: it runs from the main run loop's
/// own callback (`RunLoop.main.perform`).
@MainActor
@Observable
final class UpdateInstallGate {
    @ObservationIgnored private let work: OperationalWork
    /// The install Sparkle handed over last, until it runs.
    @ObservationIgnored private var install: (() -> Void)?
    /// The version the held install installs, as the user knows it; nil while none is held.
    /// App ▸ Check for Updates… says it (`AppUpdater.CheckAnswer`).
    private(set) var heldVersion: String?
    @ObservationIgnored private var waiting: Task<Void, Never>?

    init(work: OperationalWork) {
        self.work = work
    }

    /// Holds `install` until no work is in flight, then runs it once.
    func hold(_ install: @escaping () -> Void, version: String) {
        self.install = install
        heldVersion = version
        logHeld()
        waitForWork()
    }

    private func logHeld() {
        OtosLog.app.noticeOperation("update.install", phase: "held", fields: [
            "version": heldVersion ?? "",
            "work": work.summary,
        ])
    }

    private func waitForWork() {
        guard waiting == nil else { return }
        let answers = work.changes()
        waiting = Task { [weak self] in
            for await inFlight in answers where !inFlight {
                guard let self else { return }
                self.waiting = nil
                RunLoop.main.perform { [weak self] in
                    MainActor.assumeIsolated { self?.runHeldInstall() }
                }
                return
            }
        }
    }

    /// Whether an install is held now.
    var isHolding: Bool {
        install != nil
    }

    private func runHeldInstall() {
        guard let install else { return }
        guard !work.isInFlight else {
            logHeld()
            waitForWork()
            return
        }
        self.install = nil
        OtosLog.app.noticeOperation("update.install", phase: "installing", fields: ["version": heldVersion ?? ""])
        heldVersion = nil
        install()
    }

    isolated deinit {
        waiting?.cancel()
    }
}
