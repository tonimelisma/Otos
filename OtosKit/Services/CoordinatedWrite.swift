import Foundation

/// Holds a file while it is written, so a cloud provider leaves it alone until it is whole.
///
/// A file written slowly into a File Provider folder is uploaded as it stands after a few
/// seconds, and the provider then puts a new file in its place: the writer's descriptor is left
/// on the old one, evicted, where every further write fails at once with `ETIMEDOUT` and goes on
/// failing (`docs/research/2026-12-24-writing-into-a-cloud-folder.md`). A provider waits for a
/// coordinated write to end. Outside such a folder the hold changes nothing.
///
/// The hold is not reentrant: a write inside one never coordinates the same file again.
nonisolated enum CoordinatedWrite {
    /// The hold was refused, with the coordinator's own error.
    struct Refusal: Error {
        let error: NSError?
    }

    /// The queue asynchronous holds wait on: each keeps its thread until its write ends, so
    /// never the cooperative pool's.
    private static let queue = DispatchQueue(
        label: "net.melisma.Otos.coordinatedWrite",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Runs `write`, which blocks until the file is whole, under the hold. The coordinator's
    /// own URL is ignored: the import's journal names the staging file, and nothing moves it.
    static func holding<Result>(_ url: URL, _ write: () -> Result) throws(Refusal) -> Result {
        var error: NSError?
        var result: Result?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url,
            options: .forReplacing,
            error: &error
        ) { _ in
            result = write()
        }
        guard let result else {
            OtosLog.mediaIO.errorOperation("coordinatedWrite", phase: "refused", fields: [
                "path": url.path(percentEncoded: false),
                "error": error.map { String(describing: $0) } ?? "none",
            ])
            throw Refusal(error: error)
        }
        return result
    }

    /// Runs an asynchronous write under the hold, for a file something else writes: a
    /// camera's download.
    static func hold<Result: Sendable>(
        _ url: URL,
        isolation _: isolated (any Actor)? = #isolation,
        _ write: () async throws -> Result
    ) async throws -> Result {
        let ended = DispatchSemaphore(value: 0)
        try await withCheckedThrowingContinuation { (granted: CheckedContinuation<Void, any Error>) in
            queue.async {
                do {
                    try holding(url) {
                        granted.resume()
                        ended.wait()
                    }
                } catch {
                    granted.resume(throwing: error)
                }
            }
        }
        defer { ended.signal() }
        return try await write()
    }
}
