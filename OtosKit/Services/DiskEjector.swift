import DiskArbitration
import Foundation
import OSLog

/// Ejects a removable volume through DiskArbitration: unmount every volume on its whole
/// disk, then eject the media — what Finder's Eject does.
///
/// DiskArbitration reports a refusal as a dissenter with a typed status, so the outcome
/// is read from that status and never from an error message. Measured on macOS 27.0.1
/// against a held file on a scratch ExFAT volume
/// (`docs/research/2026-10-23-diskarbitration-eject-status.md`): a busy volume refuses
/// with `unix_err(EBUSY)` (`0xC010`) and no status string. Another DiskArbitration client
/// asked to approve the unmount can dissent with `kDAReturnBusy`, and that is `.busy` too: a
/// holder outside Otos, which the caller asks again after its backoff
/// (`docs/research/2026-11-15-a-released-card-refused-by-another-client.md`).
nonisolated enum DiskEjector {
    enum Outcome: Equatable, Sendable {
        case ejected
        /// A file on the volume is open. Something holds it; retrying may succeed.
        case busy
        /// Any other refusal, with DiskArbitration's status.
        case refused(status: DAReturn)
        /// The volume is not a disk DiskArbitration knows, or no session could be made.
        case diskUnavailable
    }

    /// The attempts of one Eject of the volume at `url`, for a caller that asks again after a
    /// busy refusal (`Ejection`).
    static func attempts(ofVolumeAt url: URL) -> @Sendable () async -> Outcome {
        let ejection = Ejection(volumeAt: url)
        return { await ejection.attempt() }
    }

    /// One Eject of the whole disk under a volume, which can take several attempts: a file
    /// held open refuses the unmount, and another DiskArbitration client asked to approve
    /// the unmount or the eject can dissent (`kDAReturnBusy`). The caller asks again after
    /// its backoff.
    ///
    /// The disk is resolved from the volume's path once, by the first attempt, and an
    /// attempt after an unmount that succeeded asks only for the eject. An unmount takes the
    /// volume's path away, so resolving the path again after a refused eject finds no disk:
    /// on GitHub's 3-core runner a retry did, and a card left unmounted but not ejected read
    /// as `.diskUnavailable` (`docs/research/2026-11-25-eject-retry-after-a-refused-eject.md`).
    ///
    /// Attempts are made one after another; the actor keeps what the last one reached.
    actor Ejection {
        private let url: URL
        private var target: Target?
        private var unmounted = false

        /// The whole disk and the session it was made in, scheduled on a queue of its own: a
        /// DADisk's requests report through the session that made it, so they live together.
        private struct Target {
            let session: DASession
            let whole: DADisk
        }

        init(volumeAt url: URL) {
            self.url = url
        }

        /// On the actor: the target is its state, and the session stops reporting with it.
        isolated deinit {
            if let target {
                DASessionSetDispatchQueue(target.session, nil)
            }
        }

        func attempt() async -> Outcome {
            let target: Target
            if let resolved = self.target {
                target = resolved
            } else {
                switch Self.resolve(url) {
                case let .success(resolved):
                    self.target = resolved
                    target = resolved
                case let .failure(missing):
                    return DiskEjector.unavailable(step: missing.step, url: url)
                }
            }
            if !unmounted {
                if let refusal = await DiskEjector.request({ context in
                    DADiskUnmount(target.whole, DADiskUnmountOptions(kDADiskUnmountOptionWhole), requestFinished, context)
                }) {
                    return DiskEjector.refused(refusal, step: "unmount", whole: target.whole, url: url)
                }
                unmounted = true
            }
            if let refusal = await DiskEjector.request({ context in
                DADiskEject(target.whole, DADiskEjectOptions(kDADiskEjectOptionDefault), requestFinished, context)
            }) {
                return DiskEjector.refused(refusal, step: "eject", whole: target.whole, url: url)
            }
            return .ejected
        }

        private struct Missing: Error {
            let step: String
        }

        private static func resolve(_ url: URL) -> Result<Target, Missing> {
            guard let session = DASessionCreate(kCFAllocatorDefault) else {
                return .failure(Missing(step: "session"))
            }
            DASessionSetDispatchQueue(session, DispatchQueue(label: "net.melisma.Otos.disk-eject"))
            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else {
                DASessionSetDispatchQueue(session, nil)
                return .failure(Missing(step: "volumeDisk"))
            }
            guard let whole = DADiskCopyWholeDisk(disk) else {
                DASessionSetDispatchQueue(session, nil)
                return .failure(Missing(step: "wholeDisk"))
            }
            return .success(Target(session: session, whole: whole))
        }
    }

    /// A refusal's outcome, logged with the step that was refused, DiskArbitration's status and
    /// string, and whether the disk is still there, so a refusal can be told apart from another
    /// after the fact.
    ///
    /// A disk DiskArbitration no longer lists is ejected: nothing is left to eject.
    /// DiskArbitration answers a request about such a disk with `kDAReturnBadArgument`
    /// (diskarbitrationd's `_DAServerSessionQueueRequest`: `DADiskListGetDisk` finds no disk),
    /// which is how a retry learns that the disk left after an earlier attempt — detached,
    /// pulled, or ejected by a request a client had dissented from (#6). Whether it is listed
    /// is asked of DiskArbitration itself (`DADiskCopyDescription`), never read from the status.
    private static func refused(_ refusal: Refusal, step: String, whole: DADisk, url: URL) -> Outcome {
        let listed = DADiskCopyDescription(whole) != nil
        let outcome = listed ? outcome(refusal: refusal.status) : .ejected
        OtosLog.fileAccess.noticeOperation("disk.eject", phase: listed ? "refused" : "gone", fields: [
            "step": step,
            "status": "0x" + String(UInt32(bitPattern: refusal.status), radix: 16),
            "statusString": refusal.string ?? "none",
            "disk": DADiskGetBSDName(whole).map { String(cString: $0) } ?? "unknown",
            "listed": "\(listed)",
            "outcome": "\(outcome)",
            "volume": url.path(percentEncoded: false),
        ])
        return outcome
    }

    /// A dissenter's status and, when it gave one, its string.
    struct Refusal: Sendable {
        let status: DAReturn
        let string: String?
    }

    /// No disk to eject, logged with the step that found none.
    private static func unavailable(step: String, url: URL) -> Outcome {
        OtosLog.fileAccess.noticeOperation("disk.eject", phase: "unavailable", fields: [
            "step": step,
            "volume": url.path(percentEncoded: false),
        ])
        return .diskUnavailable
    }

    /// `unix_err(errno)` from `<mach/error.h>`: `err_kern | err_sub(3) | errno`, the
    /// encoding DiskArbitration uses for a BSD error.
    static func unixError(_ code: Int32) -> DAReturn {
        DAReturn(3 << 14) | DAReturn(code)
    }

    /// The BSD error a status encodes, if it encodes one.
    static func bsdError(in status: DAReturn) -> Int32? {
        status & ~DAReturn(0x3FFF) == DAReturn(3 << 14) ? Int32(status & 0x3FFF) : nil
    }

    static func outcome(refusal status: DAReturn) -> Outcome {
        if status == unixError(EBUSY) || status == DAReturn(truncatingIfNeeded: kDAReturnBusy) {
            return .busy
        }
        return .refused(status: status)
    }

    /// Starts one DiskArbitration request and waits for its completion. The refusal is
    /// `nil` when the request succeeded.
    private static func request(_ start: (UnsafeMutableRawPointer) -> Void) async -> Refusal? {
        await withCheckedContinuation { continuation in
            start(Unmanaged.passRetained(RequestCompletion(continuation)).toOpaque())
        }
    }
}

private final nonisolated class RequestCompletion {
    let continuation: CheckedContinuation<DiskEjector.Refusal?, Never>

    init(_ continuation: CheckedContinuation<DiskEjector.Refusal?, Never>) {
        self.continuation = continuation
    }
}

/// DiskArbitration calls this exactly once per request, on the session's queue.
private nonisolated func requestFinished(_: DADisk, _ dissenter: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    guard let context else {
        return
    }
    let completion = Unmanaged<RequestCompletion>.fromOpaque(context).takeRetainedValue()
    completion.continuation.resume(returning: dissenter.map { dissenter in
        DiskEjector.Refusal(
            status: DADissenterGetStatus(dissenter),
            string: DADissenterGetStatusString(dissenter).map { $0 as String }
        )
    })
}
