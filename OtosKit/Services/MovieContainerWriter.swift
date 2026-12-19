import Foundation

/// Movie container writer guide
///
/// Writes a new movie from an original one, keeping everything a rewrite does not have to
/// change (ADR 0067, ADR 0069). A `Rewrite` says what changes:
/// - **Tracks** kept, in the original's order; a track left out is dropped. A kept track is
///   the original's, or a replacement: a track of another movie (a re-encoded video) that
///   takes the original track's place, track ID and metadata boxes.
/// - **Suffixes**: bytes appended after each sample of a track (a Dolby Vision RPU), and
///   boxes appended to its one sample entry (`dvvC`).
/// - **Window**: the movie time kept (a trim). Every track keeps the samples its edit list
///   shows in the window — a video from the sync sample before it, a sound track one sample
///   early for its decoder's priming — and gets an edit list that shows exactly the window,
///   so the tracks stay in step to the tick. With no window every edit list is kept as it is.
/// - **Metadata**: kept, or dropped for a location removal: every box that can carry a place
///   (`meta`, `udta` and `uuid` at any level, every track but video and sound, and every
///   top-level box but `ftyp`, `wide`, `moov` and `mdat`).
///
/// Everything else is the original's, byte for byte: `ftyp`, `uuid`, `free`, a camera's XML
/// `meta`, `mvhd`, each track's boxes and sample entries, and each sample. What moves is
/// rewritten: the samples are laid out in one new `mdat`, chunk by chunk as the original
/// grouped them (a replacement track keeps its own chunks), interleaved by time; every track's
/// chunk offsets, a changed track's sample sizes and `stsd`, a cut track's time, sync,
/// dependency and sample-group tables, and the durations a window changes. A table the
/// writer does not know how to cut is refused (`unslicedSampleTable`), never guessed.
///
/// Two steps, so a caller can check free space and nothing is written for a refusal: `plan`
/// works out every box, the file's layout and its exact size; `write` streams it into a new
/// file, checking for cancellation as it goes. The original's bytes are memory-mapped, so a
/// plan holds ranges of them, not copies.
nonisolated enum MovieContainerWriter {
    struct Rewrite: Sendable {
        var tracks: [Track]
        /// The original's movie time kept; nil keeps all of it, with every edit list.
        var window: MovieWindow?
        /// False drops every box that can carry a place.
        var keepsMetadata = true
        /// Whole boxes that take the place of the original's, by the original's offset: a
        /// top-level box, or a child of the movie box.
        var replacedBoxes: [Int: Data] = [:]
    }

    struct Track: Sendable {
        var source: Source
        /// The bytes to append after each sample written, in decode order; empty for none.
        var sampleSuffixes: [Data] = []
        /// Whole boxes to add inside the track's one sample entry, after its last child box.
        var sampleEntryBoxes = Data()
    }

    enum Source: Sendable {
        /// The original's track at `index` in `MovieContainer.tracks`.
        case original(index: Int)
        /// Track `index` of `movie` stands in for the original's track `replacing`: its
        /// samples, sample entry and media, under the original's track ID and with the
        /// original track's metadata boxes. Its first frame shows at `firstFrame`, in the
        /// original's movie time.
        case replacement(MovieContainer, index: Int, replacing: Int, firstFrame: Int)
    }

    /// A rewrite worked out in full: what goes where, and how big the file will be.
    struct Plan: Sendable {
        fileprivate let sources: [Data]
        fileprivate let segments: [Segment]
        /// The new file's size in bytes.
        let outputSize: Int
        /// The samples each written track holds, in the rewrite's track order.
        let sampleCounts: [Int]
    }

    fileprivate enum Segment: Sendable {
        /// A range of `Plan.sources[source]`, copied as it is.
        case source(Int, Range<Int>)
        case bytes(Data)

        var count: Int {
            switch self {
            case let .source(_, range): range.count
            case let .bytes(data): data.count
            }
        }
    }

    /// The sample-table boxes a window can cut. Any other in a cut track is refused.
    private static let cuttableTables: Set<MovieBoxType> = [
        .sampleDescription, .timeToSample, .compositionOffsets, .compositionShift, .syncSamples, .partialSyncSamples,
        .sampleDependencies, .sampleGroupDescription, .sampleToGroup, .compactSampleToGroup, .sampleToChunk,
        .sampleSizes, .chunkOffsets, .chunkOffsets64,
    ]
    /// The boxes a location removal drops wherever they are.
    private static let placeBearing: Set<MovieBoxType> = [.meta, .userData, .uuid]
    /// The tracks a location removal keeps.
    private static let pictureAndSound: Set<MovieBoxType> = [.videoHandler, .soundHandler]
    /// The top-level boxes a location removal keeps.
    private static let bareTopLevel: Set<MovieBoxType> = [.fileType, .wide, .movie, .mediaData]

    // MARK: - Selection

    /// What `window` keeps of `track`: the samples, in decode order, and the edit list that
    /// shows exactly the window, its media times counted from the first sample kept. Nil
    /// when the track shows nothing in the window.
    static func selection(of track: MovieTrack, in container: MovieContainer, window: MovieWindow) throws -> MovieTrackSelection? {
        let movieScale = container.movieTimescale
        let mediaScale = track.mediaTimescale
        let edits = track.edits ?? [MovieEdit(
            duration: track.mediaDuration * movieScale / max(mediaScale, 1), mediaTime: 0, rate: MovieEdit.normalRate
        )]
        var kept: [MovieEdit] = []
        var mediaRanges: [Range<Int>] = []
        var editStart = 0
        for edit in edits {
            let from = max(editStart, window.start)
            let to = min(editStart + edit.duration, window.end)
            if from < to {
                if edit.isEmpty {
                    kept.append(MovieEdit(duration: to - from, mediaTime: -1, rate: edit.rate))
                } else {
                    guard edit.isNormalRate else {
                        throw MovieContainerRefusal.unsupportedEditList
                    }
                    let start = edit.mediaTime + (from - editStart) * mediaScale / movieScale
                    let length = ((to - from) * mediaScale + movieScale - 1) / movieScale
                    kept.append(MovieEdit(duration: to - from, mediaTime: start, rate: edit.rate))
                    mediaRanges.append(start ..< start + length)
                }
            }
            editStart += edit.duration
        }
        while kept.last?.isEmpty == true {
            kept.removeLast()
        }
        guard let low = mediaRanges.map(\.lowerBound).min(), let high = mediaRanges.map(\.upperBound).max(),
              track.sampleCount > 0
        else {
            return nil
        }
        var samples = try keptSamples(of: track, showing: low ..< high)
        if track.handler == .soundHandler, samples.lowerBound > 0 {
            // AAC and its kin decode each packet with the one before it; it is kept and the
            // edit list hides it.
            samples = samples.lowerBound - 1 ..< samples.upperBound
        }
        let origin = decodeTime(ofSample: samples.lowerBound, in: track.timeToSample)
        let rebased = try kept.map { edit -> MovieEdit in
            guard !edit.isEmpty else { return edit }
            guard edit.mediaTime >= origin else {
                throw MovieContainerRefusal.unsupportedEditList
            }
            return MovieEdit(duration: edit.duration, mediaTime: edit.mediaTime - origin, rate: edit.rate)
        }
        return MovieTrackSelection(samples: samples, edits: rebased)
    }

    /// The decode-order samples a track needs to show media times `shown`: those it presents
    /// there, from the sync sample before them; for a track that reorders its frames, every
    /// sample presented within the span of those, so the samples kept are exactly the frames
    /// a decoder presents over a span of time.
    private static func keptSamples(of track: MovieTrack, showing shown: Range<Int>) throws -> Range<Int> {
        func syncAtOrBefore(_ index: Int) -> Int {
            guard let sync = track.syncSamples else { return index }
            return sync.last { $0 <= index } ?? 0
        }
        guard track.compositionOffsets != nil else {
            let first = sampleIndex(atDecodeTime: shown.lowerBound, in: track.timeToSample, count: track.sampleCount)
            let last = sampleIndex(atDecodeTime: shown.upperBound - 1, in: track.timeToSample, count: track.sampleCount)
            return syncAtOrBefore(first) ..< last + 1
        }
        let timing = track.timing()
        let times = timing.presentationTimes
        let overlapping = times.indices.filter { times[$0] < shown.upperBound && times[$0] + timing.durations[$0] > shown.lowerBound }
        guard var first = overlapping.first, var last = overlapping.last else {
            throw MovieContainerRefusal.unsupportedEditList
        }
        first = syncAtOrBefore(first)
        while true {
            let span = (first ... last).map { times[$0] }
            let spanStart = span.min() ?? 0
            let spanEnd = (first ... last).map { times[$0] + timing.durations[$0] }.max() ?? 0
            let inSpan = times.indices.filter { times[$0] >= spanStart && times[$0] < spanEnd }
            let newLast = max(last, inSpan.last ?? last)
            let earlier = inSpan.first.map { $0 < first } ?? false
            if !earlier, newLast == last {
                return first ..< last + 1
            }
            if earlier {
                guard first > 0 else {
                    throw MovieContainerRefusal.unsupportedEditList
                }
                first = syncAtOrBefore(first - 1)
            }
            last = newLast
        }
    }

    /// The sample whose decode interval holds `time`; the last sample for a time past the end.
    private static func sampleIndex(atDecodeTime time: Int, in runs: [MovieRun], count: Int) -> Int {
        var start = 0
        var index = 0
        for run in runs {
            let end = start + run.count * run.value
            if time < end, run.value > 0 {
                return min(count - 1, index + max(0, time - start) / run.value)
            }
            start = end
            index += run.count
        }
        return max(0, count - 1)
    }

    private static func decodeTime(ofSample sample: Int, in runs: [MovieRun]) -> Int {
        var time = 0
        var remaining = sample
        for run in runs {
            let counted = min(run.count, remaining)
            time += counted * run.value
            remaining -= counted
            if remaining == 0 {
                break
            }
        }
        return time
    }

    // MARK: - Plan

    /// One written track, resolved: where its samples come from and what its tables become.
    private struct TrackPlan {
        let source: Int
        let container: MovieContainer
        let track: MovieTrack
        /// The original track it is, or stands in for.
        let original: MovieTrack
        let samples: Range<Int>
        /// The new edit list; nil keeps the track's own.
        let edits: [MovieEdit]?
        let suffixes: [Data]
        let entryBoxes: Data
        let isReplacement: Bool

        var isCut: Bool {
            samples != 0 ..< track.sampleCount
        }
    }

    /// One chunk of the new `mdat`: samples of one track that sit together.
    private struct OutputChunk {
        let track: Int
        let samples: Range<Int>
        let descriptionIndex: Int
        let time: Double
        let order: Int
    }

    static func plan(_ container: MovieContainer, _ rewrite: Rewrite) throws -> Plan {
        var sources = [container.bytes]
        var tracks: [TrackPlan] = []
        for track in rewrite.tracks {
            guard let resolved = try resolve(track, of: container, window: rewrite.window, sources: &sources) else {
                continue
            }
            tracks.append(resolved)
        }
        if !rewrite.keepsMetadata {
            // Places ride in tracks of many handlers (timed metadata, a 360 camera's `camm`, a
            // dashcam's subtitles): only the picture and the sound are kept.
            tracks.removeAll { !pictureAndSound.contains($0.original.handler) }
        }
        let chunks = outputChunks(of: tracks)
        let media = mediaPayload(tracks, chunks: chunks)
        // Laid out in the original's offset widths, and again in 64-bit offsets only if a
        // chunk lands past what 32 bits hold.
        for wide in [false, true] {
            let builder = Builder(
                container: container, tracks: tracks, chunks: chunks, keptIDs: Set(tracks.map(\.original.trackID)),
                rewrite: rewrite, wideOffsets: wide
            )
            if let segments = try layout(container, builder: builder, media: media, allowsOverflow: wide) {
                return Plan(
                    sources: sources,
                    segments: segments,
                    outputSize: segments.reduce(0) { $0 + $1.count },
                    sampleCounts: tracks.map(\.samples.count)
                )
            }
        }
        throw MovieContainerRefusal.chunkOffsetOverflow
    }

    /// The chunks of the new `mdat`: each track's kept samples, grouped as its chunks group
    /// them, interleaved by decode time from each track's first sample kept.
    private static func outputChunks(of tracks: [TrackPlan]) -> [OutputChunk] {
        var chunks: [OutputChunk] = []
        for (index, plan) in tracks.enumerated() {
            let origin = decodeTime(ofSample: plan.samples.lowerBound, in: plan.track.timeToSample)
            var walker = DecodeTimeWalker(runs: plan.track.timeToSample)
            for chunk in plan.track.chunks {
                let time = walker.time(ofSample: chunk.firstSample)
                let kept = chunk.samples.clamped(to: plan.samples)
                guard !kept.isEmpty else { continue }
                chunks.append(OutputChunk(
                    track: index, samples: kept, descriptionIndex: chunk.descriptionIndex,
                    time: Double(time - origin) / Double(max(plan.track.mediaTimescale, 1)), order: chunks.count
                ))
            }
        }
        return chunks.sorted { ($0.time, $0.order) < ($1.time, $1.order) }
    }

    /// The new `mdat`'s payload, chunk by chunk, and where each chunk starts in it.
    private struct MediaPayload {
        var segments: [Segment] = []
        var chunkPositions: [Int] = []
        var size = 0

        var headerSize: Int {
            8 + size > Int(UInt32.max) ? 16 : 8
        }

        var header: Data {
            var header = Data()
            if headerSize == 16 {
                header.appendBigEndian(UInt32(1))
                header.appendBigEndian(MovieBoxType.mediaData.rawValue)
                header.appendBigEndian(UInt64(16 + size))
            } else {
                header.appendBigEndian(UInt32(8 + size))
                header.appendBigEndian(MovieBoxType.mediaData.rawValue)
            }
            return header
        }

        mutating func append(_ segment: Segment) {
            segments.append(segment)
            size += segment.count
        }
    }

    private static func mediaPayload(_ tracks: [TrackPlan], chunks: [OutputChunk]) -> MediaPayload {
        var media = MediaPayload()
        for chunk in chunks {
            let plan = tracks[chunk.track]
            media.chunkPositions.append(media.size)
            guard !plan.suffixes.isEmpty else {
                let start = plan.track.byteRange(ofSample: chunk.samples.lowerBound).lowerBound
                media.append(.source(plan.source, start ..< start + plan.track.byteCount(ofSamples: chunk.samples)))
                continue
            }
            for sample in chunk.samples {
                media.append(.source(plan.source, plan.track.byteRange(ofSample: sample)))
                let suffix = plan.suffixes[sample - plan.samples.lowerBound]
                if !suffix.isEmpty {
                    media.append(.bytes(suffix))
                }
            }
        }
        return media
    }

    /// The file's segments in one layout: the original's top-level boxes kept, the new movie
    /// box in place of its own, the new `mdat` in place of the first (at the end when it had
    /// none); nil when a chunk lands past 32 bits and `allowsOverflow` is false.
    private static func layout(
        _ container: MovieContainer, builder: Builder, media: MediaPayload, allowsOverflow: Bool
    ) throws -> [Segment]? {
        let kept = container.topLevel.filter(builder.keepsTopLevel)
        // Offsets do not change the movie box's size, so it is built once with zero offsets
        // to place the media, then again with them.
        let movieSize = try builder.movie(mediaStart: 0, chunkPositions: media.chunkPositions).count
        let firstMedia = kept.firstIndex { $0.type == .mediaData }
        let replaced = builder.rewrite.replacedBoxes
        let before = kept.prefix(firstMedia ?? kept.count).reduce(0) {
            $0 + ($1.type == .movie ? movieSize : replaced[$1.offset]?.count ?? $1.size)
        }
        let dataStart = before + media.headerSize
        guard allowsOverflow || dataStart + media.size <= Int(UInt32.max) else {
            return nil
        }
        let movie = try builder.movie(mediaStart: dataStart, chunkPositions: media.chunkPositions)
        var segments: [Segment] = []
        for (index, box) in kept.enumerated() {
            if box.type == .movie {
                segments.append(.bytes(movie))
            } else if index == firstMedia {
                segments.append(.bytes(media.header))
                segments.append(contentsOf: media.segments)
            } else if let replacement = replaced[box.offset] {
                segments.append(.bytes(replacement))
            } else if box.type != .mediaData {
                segments.append(.source(0, box.offset ..< box.end))
            }
        }
        if firstMedia == nil {
            segments.append(.bytes(media.header))
            segments.append(contentsOf: media.segments)
        }
        return segments
    }

    /// Decode times of samples asked for in increasing order, walked through `stts`'s runs.
    private struct DecodeTimeWalker {
        let runs: [MovieRun]
        private var time = 0
        private var sample = 0
        private var run = 0
        private var inRun = 0

        init(runs: [MovieRun]) {
            self.runs = runs
        }

        mutating func time(ofSample target: Int) -> Int {
            while sample < target, run < runs.count {
                let step = min(runs[run].count - inRun, target - sample)
                time += step * runs[run].value
                sample += step
                inRun += step
                if inRun == runs[run].count {
                    run += 1
                    inRun = 0
                }
            }
            return time
        }
    }

    private static func resolve(
        _ track: Track, of container: MovieContainer, window: MovieWindow?, sources: inout [Data]
    ) throws -> TrackPlan? {
        switch track.source {
        case let .original(index):
            let original = container.tracks[index]
            var samples = 0 ..< original.sampleCount
            var edits: [MovieEdit]?
            if let window {
                guard let selection = try selection(of: original, in: container, window: window) else {
                    return nil
                }
                samples = selection.samples
                edits = selection.edits
            }
            guard track.sampleSuffixes.isEmpty || track.sampleSuffixes.count == samples.count else {
                throw MovieContainerRefusal.additionCountMismatch(samples: samples.count, additions: track.sampleSuffixes.count)
            }
            return TrackPlan(
                source: 0, container: container, track: original, original: original, samples: samples, edits: edits,
                suffixes: track.sampleSuffixes, entryBoxes: track.sampleEntryBoxes, isReplacement: false
            )
        case let .replacement(movie, index, replacing, firstFrame):
            let replacement = movie.tracks[index]
            guard track.sampleSuffixes.isEmpty || track.sampleSuffixes.count == replacement.sampleCount else {
                throw MovieContainerRefusal.additionCountMismatch(
                    samples: replacement.sampleCount, additions: track.sampleSuffixes.count
                )
            }
            let timing = replacement.timing()
            let first = timing.presentationTimes.min() ?? 0
            let end = zip(timing.presentationTimes, timing.durations).map { $0 + $1 }.max() ?? first
            let origin = window?.start ?? 0
            let span = (end - first) * container.movieTimescale / max(replacement.mediaTimescale, 1)
            let shown = window.map { min(span, $0.end - firstFrame) } ?? span
            var edits: [MovieEdit] = []
            if firstFrame > origin {
                edits.append(MovieEdit(duration: firstFrame - origin, mediaTime: -1, rate: MovieEdit.normalRate))
            }
            edits.append(MovieEdit(duration: shown, mediaTime: first, rate: MovieEdit.normalRate))
            sources.append(movie.bytes)
            return TrackPlan(
                source: sources.count - 1, container: movie, track: replacement, original: container.tracks[replacing],
                samples: 0 ..< replacement.sampleCount, edits: edits, suffixes: track.sampleSuffixes,
                entryBoxes: track.sampleEntryBoxes, isReplacement: true
            )
        }
    }

    /// The label of the queue a plan is written on.
    static let writeQueueLabel = "net.melisma.Otos.movie.write"

    /// Writes `plan` into a new file at `url`, on a queue of its own: the copy blocks its thread
    /// for as long as gigabytes take to write, which no cooperative-pool thread may (docs/lessons.md).
    /// Throws `CancellationError` when the task is cancelled, leaving the partial file for the
    /// caller's scratch folder to remove.
    @concurrent
    static func write(_ plan: Plan, to url: URL) async throws {
        try await withTaskExecutorPreference(DispatchQueue(label: writeQueueLabel, qos: .utility)) {
            try writeBlocking(plan, to: url)
        }
    }

    private static func writeBlocking(_ plan: Plan, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path(percentEncoded: false)])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer {
            do {
                try handle.close()
            } catch {
                // The writes and `synchronize` already reported any failure that matters;
                // this says the descriptor did not close cleanly.
                OtosLog.mediaIO.errorOperation("movieContainer.write", phase: "closeFailed", fields: [
                    "path": url.path(percentEncoded: false), "error": String(describing: error),
                ])
            }
        }
        // Samples are small and many: gathered into large writes rather than one call each.
        let flushSize = 8 << 20
        var buffer = Data()
        buffer.reserveCapacity(flushSize)
        func flush() throws {
            try Task.checkCancellation()
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }
        for segment in plan.segments {
            switch segment {
            case let .bytes(data):
                buffer.append(data)
            case let .source(index, range):
                let bytes = plan.sources[index]
                var start = range.lowerBound
                while start < range.upperBound {
                    let end = min(range.upperBound, start + flushSize - buffer.count)
                    buffer.append(bytes[bytes.startIndex + start ..< bytes.startIndex + end])
                    start = end
                    if buffer.count >= flushSize {
                        try flush()
                    }
                }
            }
            if buffer.count >= flushSize {
                try flush()
            }
        }
        try flush()
        try handle.synchronize()
    }

    // MARK: - Boxes

    /// Builds the new movie box for one layout of the file.
    private struct Builder {
        let container: MovieContainer
        let tracks: [TrackPlan]
        let chunks: [OutputChunk]
        let keptIDs: Set<Int>
        let rewrite: Rewrite
        let wideOffsets: Bool

        func keepsTopLevel(_ box: MovieBox) -> Bool {
            rewrite.keepsMetadata || bareTopLevel.contains(box.type)
        }

        private func keepsMetadataBox(_ box: MovieBox) -> Bool {
            rewrite.keepsMetadata || !placeBearing.contains(box.type)
        }

        func movie(mediaStart: Int, chunkPositions: [Int]) throws -> Data {
            var tableChunks = [[(position: Int, chunk: OutputChunk)]](repeating: [], count: tracks.count)
            for (index, chunk) in chunks.enumerated() {
                tableChunks[chunk.track].append((mediaStart + chunkPositions[index], chunk))
            }
            let replaced = Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($1.original.box.offset, $0) })
            var body = Data()
            for child in container.movieChildren {
                switch child.type {
                case .movieHeader:
                    var header = container.data(of: child)
                    if let window = rewrite.window {
                        try patchDuration(&header, of: child, in: container, value: window.duration, versionedAt: 24)
                    }
                    body.append(header)
                case .track:
                    guard let index = replaced[child.offset] else { continue }
                    try body.append(track(tracks[index], chunks: tableChunks[index]))
                default:
                    if keepsMetadataBox(child) {
                        body.append(rewrite.replacedBoxes[child.offset] ?? container.data(of: child))
                    }
                }
            }
            return try box(.movie, body, like: container.movie)
        }

        private func track(_ plan: TrackPlan, chunks: [(position: Int, chunk: OutputChunk)]) throws -> Data {
            let reader = MovieByteReader(plan.container.bytes)
            var body = Data()
            let editsData = try plan.edits.map(editList)
            var wroteEdits = false
            for child in plan.track.children {
                switch child.type {
                case .trackHeader:
                    var header = plan.container.data(of: child)
                    if plan.isReplacement {
                        patch(&header, at: child.headerSize + (header[header.startIndex + child.headerSize] == 1 ? 20 : 12),
                              value: UInt32(plan.original.trackID))
                    }
                    if let edits = plan.edits {
                        let duration = edits.reduce(0) { $0 + $1.duration }
                        try patchDuration(&header, of: child, in: plan.container, value: duration, versionedAt: 28, unversionedAt: 20)
                    }
                    body.append(header)
                    if let editsData, !plan.track.children.contains(where: { $0.type == .edits }) {
                        body.append(editsData)
                        wroteEdits = true
                    }
                case .edits:
                    if let editsData {
                        if !wroteEdits {
                            body.append(editsData)
                            wroteEdits = true
                        }
                    } else {
                        body.append(plan.container.data(of: child))
                    }
                case .media:
                    try body.append(media(plan, box: child, reader: reader, chunks: chunks))
                case .trackReferences:
                    if !plan.isReplacement {
                        try body.append(references(child, in: plan.container, reader: reader))
                    }
                default:
                    // A replacement's own metadata boxes give way to the original track's.
                    if plan.isReplacement ? !placeBearing.contains(child.type) : keepsMetadataBox(child) {
                        body.append(plan.container.data(of: child))
                    }
                }
            }
            if plan.isReplacement {
                // The original track's own boxes beyond its picture: references, metadata.
                let picture: Set<MovieBoxType> = [.trackHeader, .edits, .media, .trackApertureDimensions]
                let originalReader = MovieByteReader(container.bytes)
                for child in plan.original.children where !picture.contains(child.type) {
                    if child.type == .trackReferences {
                        try body.append(references(child, in: container, reader: originalReader))
                    } else if keepsMetadataBox(child) {
                        body.append(container.data(of: child))
                    }
                }
            }
            return try box(.track, body, like: plan.track.box)
        }

        /// `tref` with its references to dropped tracks taken out; nothing when none is left.
        private func references(_ box: MovieBox, in container: MovieContainer, reader: MovieByteReader) throws -> Data {
            var body = Data()
            for reference in try reader.boxes(in: box.payload) {
                let ids = try reader.uint32Table(
                    at: reference.payload.lowerBound, count: reference.payload.count / 4, within: reference
                ).filter { keptIDs.contains($0) }
                guard !ids.isEmpty else { continue }
                var payload = Data()
                for id in ids {
                    payload.appendBigEndian(UInt32(id))
                }
                try body.append(self.box(reference.type, payload, like: reference))
            }
            return body.isEmpty ? Data() : try self.box(box.type, body, like: box)
        }

        private func media(
            _ plan: TrackPlan, box media: MovieBox, reader: MovieByteReader, chunks: [(position: Int, chunk: OutputChunk)]
        ) throws -> Data {
            var body = Data()
            for child in try reader.boxes(in: media.payload) {
                switch child.type {
                case .mediaHeader:
                    var header = plan.container.data(of: child)
                    if plan.isCut {
                        let duration = sliced(plan.track.timeToSample, plan.samples).reduce(0) { $0 + $1.count * $1.value }
                        try patchDuration(&header, of: child, in: plan.container, value: duration, versionedAt: 24)
                    }
                    body.append(header)
                case .mediaInformation:
                    var information = Data()
                    for grandchild in try reader.boxes(in: child.payload) {
                        if grandchild.type == .sampleTable {
                            try information.append(sampleTable(plan, reader: reader, chunks: chunks))
                        } else if keepsMetadataBox(grandchild) {
                            information.append(plan.container.data(of: grandchild))
                        }
                    }
                    try body.append(box(child.type, information, like: child))
                default:
                    if keepsMetadataBox(child) {
                        body.append(plan.container.data(of: child))
                    }
                }
            }
            return try box(media.type, body, like: media)
        }

        private func sampleTable(_ plan: TrackPlan, reader: MovieByteReader, chunks: [(position: Int, chunk: OutputChunk)]) throws -> Data {
            let track = plan.track
            let cut = plan.isCut
            var body = Data()
            for child in track.sampleTableChildren {
                if cut, !cuttableTables.contains(child.type) {
                    throw MovieContainerRefusal.unslicedSampleTable(child.type.description)
                }
                let original = plan.container.data(of: child)
                switch child.type {
                case .sampleDescription:
                    if plan.entryBoxes.isEmpty {
                        body.append(original)
                    } else {
                        try body.append(sampleDescription(plan, reader: reader))
                    }
                case .timeToSample where cut:
                    try body.append(runsBox(child, sliced(track.timeToSample, plan.samples), in: plan.container))
                case .compositionOffsets where cut:
                    try body.append(runsBox(child, sliced(track.compositionOffsets ?? [], plan.samples), in: plan.container))
                case .compositionShift where cut:
                    try body.append(compositionShift(plan, like: child))
                case .syncSamples where cut, .partialSyncSamples where cut:
                    let numbers = try reader.sampleNumbers(child).filter(plan.samples.contains).map { $0 - plan.samples.lowerBound + 1 }
                    var payload = versionAndFlags(of: child, in: plan.container)
                    payload.appendBigEndian(UInt32(numbers.count))
                    for number in numbers {
                        payload.appendBigEndian(UInt32(number))
                    }
                    try body.append(box(child.type, payload, like: child))
                case .sampleDependencies where cut:
                    let start = child.payload.lowerBound + 4
                    guard start + plan.samples.upperBound <= child.end else {
                        throw MovieContainerRefusal.malformed("sdtp")
                    }
                    var payload = versionAndFlags(of: child, in: plan.container)
                    payload.append(plan.container.data(start + plan.samples.lowerBound ..< start + plan.samples.upperBound))
                    try body.append(box(child.type, payload, like: child))
                case .sampleToGroup where cut, .compactSampleToGroup where cut:
                    let groups = try reader.sampleGroups(child, sampleCount: track.sampleCount)
                    body.append(sampleToGroup(groups, plan.samples))
                case .sampleToChunk:
                    if cut || plan.isReplacement {
                        try body.append(sampleToChunk(chunks.map(\.chunk), like: child, in: plan.container))
                    } else {
                        body.append(original)
                    }
                case .sampleSizes:
                    if cut || !plan.suffixes.isEmpty {
                        try body.append(sampleSizes(plan, like: child))
                    } else {
                        body.append(original)
                    }
                case .chunkOffsets, .chunkOffsets64:
                    try body.append(chunkOffsets(chunks.map(\.position), like: child, in: plan.container))
                default:
                    body.append(original)
                }
            }
            return try box(track.sampleTable.type, body, like: track.sampleTable)
        }

        private func sampleSizes(_ plan: TrackPlan, like box: MovieBox) throws -> Data {
            var payload = versionAndFlags(of: box, in: plan.container)
            let count = plan.samples.count
            if plan.suffixes.isEmpty, let uniform = plan.track.uniformSampleSize {
                payload.appendBigEndian(UInt32(uniform))
                payload.appendBigEndian(UInt32(count))
            } else {
                payload.appendBigEndian(UInt32(0))
                payload.appendBigEndian(UInt32(count))
                for (offset, sample) in plan.samples.enumerated() {
                    let size = plan.track.size(ofSample: sample) + (plan.suffixes.isEmpty ? 0 : plan.suffixes[offset].count)
                    guard size <= Int(UInt32.max) else {
                        throw MovieContainerRefusal.boxSizeOverflow
                    }
                    payload.appendBigEndian(UInt32(size))
                }
            }
            return try self.box(.sampleSizes, payload, like: box)
        }

        private func sampleToChunk(_ chunks: [OutputChunk], like box: MovieBox, in container: MovieContainer) throws -> Data {
            var runs: [(first: Int, count: Int, description: Int)] = []
            for (index, chunk) in chunks.enumerated() {
                if let last = runs.last, last.count == chunk.samples.count, last.description == chunk.descriptionIndex {
                    continue
                }
                runs.append((index + 1, chunk.samples.count, chunk.descriptionIndex))
            }
            var payload = versionAndFlags(of: box, in: container)
            payload.appendBigEndian(UInt32(runs.count))
            for run in runs {
                payload.appendBigEndian(UInt32(run.first))
                payload.appendBigEndian(UInt32(run.count))
                payload.appendBigEndian(UInt32(run.description))
            }
            return try self.box(.sampleToChunk, payload, like: box)
        }

        private func chunkOffsets(_ offsets: [Int], like box: MovieBox, in container: MovieContainer) throws -> Data {
            let wide = wideOffsets || box.type == .chunkOffsets64
            var payload = versionAndFlags(of: box, in: container)
            payload.appendBigEndian(UInt32(offsets.count))
            for offset in offsets {
                if wide {
                    payload.appendBigEndian(UInt64(offset))
                } else {
                    guard offset <= Int(UInt32.max) else {
                        throw MovieContainerRefusal.chunkOffsetOverflow
                    }
                    payload.appendBigEndian(UInt32(offset))
                }
            }
            return try self.box(wide ? .chunkOffsets64 : .chunkOffsets, payload, like: box)
        }

        /// `stts` or `ctts` with `runs`, in `box`'s version.
        private func runsBox(_ box: MovieBox, _ runs: [MovieRun], in container: MovieContainer) throws -> Data {
            var payload = versionAndFlags(of: box, in: container)
            payload.appendBigEndian(UInt32(runs.count))
            for run in runs {
                payload.appendBigEndian(UInt32(run.count))
                payload.appendBigEndian(UInt32(bitPattern: Int32(truncatingIfNeeded: run.value)))
            }
            return try self.box(box.type, payload, like: box)
        }

        /// `cslg` for the samples kept (ISO/IEC 14496-12 §8.6.1.4), 32-bit fields.
        private func compositionShift(_ plan: TrackPlan, like box: MovieBox) throws -> Data {
            let timing = plan.track.timing()
            let origin = timing.decodeTimes[plan.samples.lowerBound]
            let offsets = plan.samples.map { timing.presentationTimes[$0] - timing.decodeTimes[$0] }
            let least = offsets.min() ?? 0
            let greatest = offsets.max() ?? 0
            let start = (plan.samples.map { timing.presentationTimes[$0] }.min() ?? origin) - origin
            let end = (plan.samples.map { timing.presentationTimes[$0] + timing.durations[$0] }.max() ?? origin) - origin
            var payload = Data([0, 0, 0, 0])
            for value in [max(0, -least), least, greatest, start, end] {
                payload.appendBigEndian(UInt32(bitPattern: Int32(truncatingIfNeeded: value)))
            }
            return try self.box(.compositionShift, payload, like: box)
        }

        /// An `sbgp` (version 1 when it carries a grouping parameter) mapping the kept
        /// samples to their groups.
        private func sampleToGroup(_ groups: MovieSampleGroups, _ samples: Range<Int>) -> Data {
            var runs: [MovieRun] = []
            for sample in samples {
                let index = groups.indices[sample]
                if let last = runs.last, last.value == index {
                    runs[runs.count - 1] = MovieRun(count: last.count + 1, value: index)
                } else {
                    runs.append(MovieRun(count: 1, value: index))
                }
            }
            var payload = Data([groups.parameter == nil ? 0 : 1, 0, 0, 0])
            payload.appendBigEndian(groups.type)
            if let parameter = groups.parameter {
                payload.appendBigEndian(parameter)
            }
            payload.appendBigEndian(UInt32(runs.count))
            for run in runs {
                payload.appendBigEndian(UInt32(run.count))
                payload.appendBigEndian(UInt32(run.value))
            }
            var data = Data()
            data.appendBigEndian(UInt32(8 + payload.count))
            data.appendBigEndian(MovieBoxType.sampleToGroup.rawValue)
            return data + payload
        }

        /// `stsd` with its one entry extended by the plan's boxes, placed right after the
        /// entry's last child box: a QuickTime sample description may end its children with
        /// four zero bytes, and a box after that terminator is never read.
        private func sampleDescription(_ plan: TrackPlan, reader: MovieByteReader) throws -> Data {
            let container = plan.container
            let description = plan.track.sampleDescription
            let entry = try plan.track.onlySampleEntry()
            let childrenStart = entry.offset + DolbyVisionExport.visualSampleEntryHeader
            guard childrenStart <= entry.end else {
                throw MovieContainerRefusal.malformed(entry.type.description)
            }
            let insertion = try reader.boxes(in: childrenStart ..< entry.end).last?.end ?? childrenStart
            var payload = container.data(description.payload.lowerBound ..< entry.offset)
            try payload.append(header(entry.type, payloadCount: entry.payload.count + plan.entryBoxes.count, like: entry))
            payload.append(container.data(entry.payload.lowerBound ..< insertion))
            payload.append(plan.entryBoxes)
            payload.append(container.data(insertion ..< entry.end))
            payload.append(container.data(entry.end ..< description.end))
            return try box(.sampleDescription, payload, like: description)
        }

        private func editList(_ edits: [MovieEdit]) throws -> Data {
            let wide = edits.contains { $0.duration > Int(UInt32.max) || $0.mediaTime > Int(Int32.max) }
            var payload = Data([wide ? 1 : 0, 0, 0, 0])
            payload.appendBigEndian(UInt32(edits.count))
            for edit in edits {
                if wide {
                    payload.appendBigEndian(UInt64(edit.duration))
                    payload.appendBigEndian(Int64(edit.mediaTime))
                } else {
                    payload.appendBigEndian(UInt32(edit.duration))
                    payload.appendBigEndian(Int32(edit.mediaTime))
                }
                payload.appendBigEndian(edit.rate)
            }
            var list = Data()
            list.appendBigEndian(UInt32(8 + payload.count))
            list.appendBigEndian(MovieBoxType.editList.rawValue)
            var edts = Data()
            edts.appendBigEndian(UInt32(16 + payload.count))
            edts.appendBigEndian(MovieBoxType.edits.rawValue)
            return edts + list + payload
        }

        private func box(_ type: MovieBoxType, _ payload: Data, like original: MovieBox) throws -> Data {
            try header(type, payloadCount: payload.count, like: original) + payload
        }
    }

    /// The runs covering `samples`.
    private static func sliced(_ runs: [MovieRun], _ samples: Range<Int>) -> [MovieRun] {
        var result: [MovieRun] = []
        var start = 0
        for run in runs {
            let range = (start ..< start + run.count).clamped(to: samples)
            if !range.isEmpty {
                result.append(MovieRun(count: range.count, value: run.value))
            }
            start += run.count
        }
        return result
    }

    /// A box header in `original`'s form: 32-bit, 64-bit, or running to the end of the file;
    /// 64-bit when the size outgrows 32 bits.
    private static func header(_ type: MovieBoxType, payloadCount: Int, like original: MovieBox) throws -> Data {
        var data = Data()
        if original.extendsToEnd {
            data.appendBigEndian(UInt32(0))
            data.appendBigEndian(type.rawValue)
        } else if original.headerSize == 16 || 8 + payloadCount > Int(UInt32.max) {
            data.appendBigEndian(UInt32(1))
            data.appendBigEndian(type.rawValue)
            data.appendBigEndian(UInt64(16 + payloadCount))
        } else {
            data.appendBigEndian(UInt32(8 + payloadCount))
            data.appendBigEndian(type.rawValue)
        }
        return data
    }

    /// The version and flags of a full box.
    private static func versionAndFlags(of box: MovieBox, in container: MovieContainer) -> Data {
        container.data(box.payload.lowerBound ..< box.payload.lowerBound + 4)
    }

    /// Writes `value` big-endian at `offset` of `data`.
    private static func patch(_ data: inout Data, at offset: Int, value: some FixedWidthInteger) {
        withUnsafeBytes(of: value.bigEndian) { bytes in
            data.replaceSubrange(data.startIndex + offset ..< data.startIndex + offset + bytes.count, with: bytes)
        }
    }

    /// Sets a header's (`mvhd`, `mdhd`, `tkhd`) duration: 64-bit at `versionedAt` of the
    /// payload in version 1, 32-bit at `unversionedAt` (16 for `mvhd` and `mdhd`) in version 0.
    private static func patchDuration(
        _ data: inout Data, of box: MovieBox, in container: MovieContainer, value: Int, versionedAt: Int, unversionedAt: Int = 16
    ) throws {
        let start = box.headerSize
        if data[data.startIndex + start] == 1 {
            patch(&data, at: start + versionedAt, value: UInt64(value))
        } else {
            guard value <= Int(UInt32.max) else {
                throw MovieContainerRefusal.boxSizeOverflow
            }
            patch(&data, at: start + unversionedAt, value: UInt32(value))
        }
    }
}

/// A span of a movie's time, in its movie timescale.
nonisolated struct MovieWindow: Equatable, Sendable {
    let start: Int
    let duration: Int

    var end: Int {
        start + duration
    }
}

/// What a window keeps of one track: its samples, in decode order, and the edit list that
/// shows the window, with media times counted from the first sample kept.
nonisolated struct MovieTrackSelection: Equatable, Sendable {
    let samples: Range<Int>
    let edits: [MovieEdit]
}

/// One sample-to-group mapping (`sbgp` or `csgm`) expanded: each sample's group description
/// index, 0 for none.
nonisolated struct MovieSampleGroups: Sendable {
    let type: UInt32
    let parameter: UInt32?
    let indices: [Int]
}

extension MovieByteReader {
    /// Expands `sbgp` (ISO/IEC 14496-12 §8.9.2) or `csgm` (§8.9.5, its patterns repeated over
    /// their sample counts) into each sample's group description index; samples past the
    /// mapping's end belong to no group.
    nonisolated func sampleGroups(_ box: MovieBox, sampleCount: Int) throws -> MovieSampleGroups {
        var position = box.payload.lowerBound
        let version = try uint8(at: position)
        let flags = try uint32(at: position) & 0x00FF_FFFF
        position += 4
        var indices = [Int](repeating: 0, count: sampleCount)
        if box.type == .sampleToGroup {
            let type = try uint32(at: position)
            position += 4
            var parameter: UInt32?
            if version == 1 {
                parameter = try uint32(at: position)
                position += 4
            }
            let count = try Int(uint32(at: position))
            position += 4
            var sample = 0
            for _ in 0 ..< count {
                let run = try Int(uint32(at: position))
                let index = try Int(uint32(at: position + 4))
                position += 8
                for _ in 0 ..< min(run, sampleCount - sample) {
                    indices[sample] = index
                    sample += 1
                }
            }
            return MovieSampleGroups(type: type, parameter: parameter, indices: indices)
        }
        // csgm: flags carry the field sizes (4, 8, 16 or 32 bits each).
        let fragmentLocal = flags & 0x80 != 0
        let hasParameter = flags & 0x40 != 0
        func bits(_ code: UInt32) -> Int {
            [4, 8, 16, 32][Int(code & 0x3)]
        }
        let patternBits = bits(flags >> 4)
        let countBits = bits(flags >> 2)
        let indexBits = bits(flags)
        let type = try uint32(at: position)
        position += 4
        var parameter: UInt32?
        if hasParameter {
            parameter = try uint32(at: position)
            position += 4
        }
        let patternCount = try Int(uint32(at: position))
        position += 4
        var bitPosition = position * 8
        func read(_ width: Int) throws -> Int {
            var value = 0
            for _ in 0 ..< width {
                let byte = try uint8(at: bitPosition / 8)
                value = value << 1 | Int(byte >> (7 - UInt8(bitPosition % 8)) & 1)
                bitPosition += 1
            }
            return value
        }
        var patterns: [(length: Int, samples: Int)] = []
        for _ in 0 ..< patternCount {
            try patterns.append((read(patternBits), read(countBits)))
        }
        var sample = 0
        for pattern in patterns {
            var values: [Int] = []
            for _ in 0 ..< pattern.length {
                var value = try read(indexBits)
                if fragmentLocal {
                    // The top bit marks a fragment-local index; an unfragmented movie has none.
                    value &= (1 << (indexBits - 1)) - 1
                }
                values.append(value)
            }
            guard !values.isEmpty else { continue }
            for offset in 0 ..< min(pattern.samples, sampleCount - sample) {
                indices[sample] = values[offset % values.count]
                sample += 1
            }
        }
        guard bitPosition <= box.end * 8 else {
            throw MovieContainerRefusal.malformed("csgm")
        }
        return MovieSampleGroups(type: type, parameter: parameter, indices: indices)
    }
}

extension Data {
    nonisolated mutating func appendBigEndian(_ value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
