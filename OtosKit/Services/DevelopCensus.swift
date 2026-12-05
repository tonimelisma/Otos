import Foundation
import Synchronization

/// Develop census guide
///
/// Which RAW develops run now, by where they run: what a develop's log line says ran beside it
/// (`op=render.still … beside=`). Four places develop a photo on the GPU, each one at a time:
/// the render lanes' RAW queues (`interactive` for the photo on screen and for Copy, Share and
/// Open; `background` for enrichment's renderings and export), the edit pane's renderer
/// (`edit`) and enrichment's default Auto reader (`defaultAuto`). Side by side they share the
/// GPU (`docs/research/2026-12-04-raw-develop-contention.md`), and before this count a slow
/// develop's neighbours could be found only by lining up several kinds of log line by time.
///
/// It is instrumentation only: nothing waits on it or is decided by it.
nonisolated enum DevelopCensus {
    enum Kind: String, CaseIterable, Sendable {
        case interactive
        case background
        case edit
        case defaultAuto
    }

    private static let counts = Mutex<[Kind: Int]>([:])

    /// The develops running now, by kind; a kind with none is absent.
    static var snapshot: [Kind: Int] {
        counts.withLock { $0 }
    }

    /// Runs `body`, a develop of `kind`, counted while it runs.
    static func during<T>(_ kind: Kind, _ body: () throws -> T) rethrows -> T {
        counts.withLock { $0[kind, default: 0] += 1 }
        defer {
            counts.withLock { counts in
                let left = counts[kind, default: 1] - 1
                counts[kind] = left > 0 ? left : nil
            }
        }
        return try body()
    }

    /// The develops in `counts` other than one of `kind`, as a log field: `edit:1,interactive:1`
    /// by name, or `none`.
    static func beside(_ kind: Kind, in counts: [Kind: Int] = snapshot) -> String {
        var others = counts
        if let own = others[kind] {
            others[kind] = own > 1 ? own - 1 : nil
        }
        let fields = others.filter { $0.value > 0 }.map { "\($0.key.rawValue):\($0.value)" }.sorted()
        return fields.isEmpty ? "none" : fields.joined(separator: ",")
    }
}
