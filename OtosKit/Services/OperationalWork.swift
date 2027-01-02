import Foundation
import OSLog
import Synchronization

/// Operational work guide
///
/// The jobs a restart must not interrupt, because a relaunch does not finish them as the
/// user asked: an import, a reorganization, an eject, an export. An update replaces the
/// running app, so it waits until none is in flight (`UpdateInstallGate`, ADR 0059). Work
/// that resumes by itself at the next launch (Move to Trash, RAW versions, enrichment) is
/// not listed here.
///
/// Each kind has one owner, which reports only its own kind, as a fact it already holds:
/// - `.journal`: the Store, from each journal write's own transaction
///   (`CatalogStoreOperationalWork.swift`). The journals hold one row per file or component,
///   so they say what a crash would leave half done, not that a job has ended.
/// - `.importRun`: `MediaOperationCoordinator`, from when it is queued until the run has settled
///   and its card is handed to the eject.
/// - `.reorganizationRun`, `.eject`, `.export`: `CatalogWindowViewModel`, from the user's
///   request to its outcome.
///
/// A job that leads to another reports the second before the first ends, so the answer never
/// reads "none" between them. Reports are synchronous, under one lock, so a user's request
/// counts from the moment it is made, and every subscriber hears the changes in order.
final nonisolated class OperationalWork: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case journal, importRun, reorganizationRun, eject, export
    }

    private struct State {
        /// The kinds in flight, as their owners last reported.
        var inFlight: Set<Kind> = []
        /// Whether the Store has read its journals: until it has, "none" is not known.
        var hasReadJournals = false
        var continuations: [UUID: AsyncStream<Bool>.Continuation] = [:]

        /// Whether any kind is in flight; nil while that is not known.
        var answer: Bool? {
            if !inFlight.isEmpty {
                return true
            }
            return hasReadJournals ? false : nil
        }
    }

    private let state = Mutex(State())

    /// Records what `kind`'s owner knows about it now. `cause` names the write or event.
    func report(_ kind: Kind, inFlight: Bool, cause: String = #function) {
        state.withLock { state in
            let before = state.answer
            let changed = state.inFlight.contains(kind) != inFlight
            if inFlight {
                state.inFlight.insert(kind)
            } else {
                state.inFlight.remove(kind)
            }
            if kind == .journal {
                state.hasReadJournals = true
            }
            let answer = state.answer
            if changed || answer != before {
                OtosLog.catalog.noticeOperation("catalog.operationalWork", phase: inFlight ? "inFlight" : "none", fields: [
                    "work": kind.rawValue,
                    "cause": cause,
                    "remaining": Self.names(state.inFlight),
                ])
            }
            guard let answer, answer != before else { return }
            for continuation in state.continuations.values {
                continuation.yield(answer)
            }
        }
    }

    /// Whether any work is in flight now. True until the journals have been read: an
    /// unknown answer never lets an update through.
    var isInFlight: Bool {
        state.withLock { $0.answer ?? true }
    }

    /// What is in flight, for a log line: `importRun,journal`, or `none`.
    var summary: String {
        state.withLock { Self.names($0.inFlight) }
    }

    /// The current answer at once, when it is known, then each change, newest wins.
    func changes() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.continuations.removeValue(forKey: id) }
        }
        state.withLock { state in
            state.continuations[id] = continuation
            if let answer = state.answer {
                continuation.yield(answer)
            }
        }
        return stream
    }

    private static func names(_ kinds: Set<Kind>) -> String {
        kinds.isEmpty ? "none" : kinds.map(\.rawValue).sorted().joined(separator: ",")
    }
}
