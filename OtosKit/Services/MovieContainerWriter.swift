import Foundation

/// Movie container writer guide
///
/// Writes a movie that is its original byte for byte except for what one track gains:
/// bytes appended after each of its samples, and boxes appended to its one sample entry
/// (ADR 0067). Every other box, track, edit list and byte of `mdat` is copied as it is; what
/// the additions move is rewritten to match:
/// - the track's sample sizes (`stsz`) and the sample entry's `stsd`;
/// - every track's chunk offsets (`stco`/`co64`), since bytes inserted in `mdat`, or a
///   `moov` that grew in front of it, move the chunks after them;
/// - the sizes of `mdat`, `moov` and the boxes between `moov` and the changed tables.
///
/// Two steps, so a caller can check free space and nothing is written for a refusal:
/// `plan` works out every changed box, the file's layout and its exact size, refusing what
/// it cannot write in the original's box forms (a 32-bit size or offset that would
/// overflow); `write` streams the plan into a new file, checking for cancellation as it
/// goes. A writer of re-encoded samples replaces this suffix plan with its own sample
/// layout and keeps the rest.
nonisolated enum MovieContainerWriter {
    /// What one track gains.
    struct Addition: Sendable {
        /// The index of the track in `MovieContainer.tracks`.
        let track: Int
        /// The bytes to append after each sample, in decode order; empty for none.
        let sampleSuffixes: [Data]
        /// Whole boxes to add inside the track's one sample entry, after its last child box.
        let sampleEntryBoxes: Data
        /// Where the entry's child boxes start, from the entry's first byte: 86 for a visual
        /// sample entry in MP4 and QuickTime alike.
        let sampleEntryChildrenOffset: Int
    }

    /// A rewrite worked out in full: what goes where, and how big the file will be.
    struct Plan: Sendable {
        fileprivate let segments: [Segment]
        /// The new file's size in bytes.
        let outputSize: Int
        /// The bytes the addition inserts into `mdat`.
        let insertedBytes: Int
        /// How many samples gained a suffix.
        let changedSamples: Int
    }

    fileprivate enum Segment: Sendable {
        /// A range of the original file, copied as it is.
        case original(Range<Int>)
        case bytes(Data)

        var count: Int {
            switch self {
            case let .original(range): range.count
            case let .bytes(data): data.count
            }
        }
    }

    /// The boxes whose children a rewrite may change.
    private static let containers: Set<MovieBoxType> = [.movie, .track, .media, .mediaInformation, .sampleTable]

    static func plan(_ container: MovieContainer, _ addition: Addition) throws -> Plan {
        let track = container.tracks[addition.track]
        let entry = try track.onlySampleEntry()
        guard addition.sampleSuffixes.count == track.sampleSizes.count else {
            throw MovieContainerRefusal.additionCountMismatch(samples: track.sampleSizes.count, additions: addition.sampleSuffixes.count)
        }
        var insertions: [(position: Int, suffix: Data)] = []
        var sizes: [Int] = []
        sizes.reserveCapacity(track.sampleSizes.count)
        for (index, suffix) in addition.sampleSuffixes.enumerated() {
            let size = track.sampleSizes[index]
            if !suffix.isEmpty {
                // An empty sample's end is its start, where a chunk may begin: the suffix
                // would land before the chunk instead of after the sample.
                guard size > 0 else {
                    throw MovieContainerRefusal.emptySample
                }
                insertions.append((track.sampleOffsets[index] + size, suffix))
            }
            guard size + suffix.count <= Int(UInt32.max) else {
                throw MovieContainerRefusal.boxSizeOverflow
            }
            sizes.append(size + suffix.count)
        }
        insertions.sort { $0.position < $1.position }

        let reader = MovieByteReader(container.bytes)
        var replacements = try [
            track.sampleSizeBox.offset: sampleSizes(sizes, replacing: track.sampleSizeBox, in: container),
            track.sampleDescription.offset: sampleDescription(
                track.sampleDescription, entry: entry, adding: addition.sampleEntryBoxes,
                childrenOffset: addition.sampleEntryChildrenOffset, in: container, reader: reader
            ),
        ]
        // Offsets do not change the size of `moov` (each table keeps its width), so its
        // growth is known before the offsets are.
        let movieGrowth = try rebuilt(container.movie, in: container, reader: reader, replacing: replacements).count
            - container.movie.size
        let shifts = (insertions.map { ($0.position, $0.suffix.count) } + [(container.movie.end, movieGrowth)])
            .sorted { $0.0 < $1.0 }
        var positions: [Int] = []
        var cumulative = [0]
        for (position, delta) in shifts {
            positions.append(position)
            cumulative.append(cumulative[cumulative.count - 1] + delta)
        }
        func shifted(_ offset: Int) -> Int {
            // Bytes inserted at or before `offset` move it: a chunk that starts where a
            // sample ended starts after that sample's suffix.
            var low = 0
            var high = positions.count
            while low < high {
                let middle = (low + high) / 2
                if positions[middle] <= offset {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            return offset + cumulative[low]
        }
        for other in container.tracks {
            replacements[other.chunkOffsetBox.offset] = try chunkOffsets(
                other.chunkOffsets.map(shifted), replacing: other.chunkOffsetBox, in: container
            )
        }
        let movie = try rebuilt(container.movie, in: container, reader: reader, replacing: replacements)

        var segments: [Segment] = []
        var cursor = 0
        var pending = insertions[...]
        for box in container.topLevel {
            if box.offset > cursor {
                segments.append(.original(cursor ..< box.offset))
            }
            cursor = box.end
            if box == container.movie {
                segments.append(.bytes(movie))
                continue
            }
            let inside = pending.prefix { $0.position <= box.end }
            guard !inside.isEmpty else {
                segments.append(.original(box.offset ..< box.end))
                continue
            }
            pending = pending.dropFirst(inside.count)
            let growth = inside.reduce(0) { $0 + $1.suffix.count }
            try segments.append(.bytes(header(box.type, payloadCount: box.payload.count + growth, like: box)))
            var position = box.payload.lowerBound
            for insertion in inside {
                segments.append(.original(position ..< insertion.position))
                segments.append(.bytes(insertion.suffix))
                position = insertion.position
            }
            segments.append(.original(position ..< box.end))
        }
        if cursor < container.bytes.count {
            segments.append(.original(cursor ..< container.bytes.count))
        }
        guard pending.isEmpty else {
            throw MovieContainerRefusal.sampleOutsideMediaData
        }
        let inserted = insertions.reduce(0) { $0 + $1.suffix.count }
        return Plan(
            segments: segments,
            outputSize: segments.reduce(0) { $0 + $1.count },
            insertedBytes: inserted,
            changedSamples: insertions.count
        )
    }

    /// Writes `plan` into a new file at `url`. Throws `CancellationError` when the task is
    /// cancelled, leaving the partial file for the caller's scratch folder to remove.
    static func write(_ plan: Plan, of container: MovieContainer, to url: URL) throws {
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
            case let .original(range):
                var start = range.lowerBound
                while start < range.upperBound {
                    let end = min(range.upperBound, start + flushSize - buffer.count)
                    buffer.append(container.bytes[container.bytes.startIndex + start ..< container.bytes.startIndex + end])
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

    /// `box` with its children rebuilt wherever a replacement lies inside it.
    private static func rebuilt(
        _ box: MovieBox, in container: MovieContainer, reader: MovieByteReader, replacing replacements: [Int: Data]
    ) throws -> Data {
        if let replacement = replacements[box.offset] {
            return replacement
        }
        guard replacements.keys.contains(where: { box.payload.contains($0) }) else {
            return container.data(of: box)
        }
        guard containers.contains(box.type) else {
            throw MovieContainerRefusal.malformed("replacement inside \(box.type)")
        }
        var body = Data()
        var position = box.payload.lowerBound
        for child in try reader.boxes(in: box.payload) {
            try body.append(rebuilt(child, in: container, reader: reader, replacing: replacements))
            position = child.end
        }
        let start = container.bytes.startIndex
        body.append(container.bytes[start + position ..< start + box.end])
        return try header(box.type, payloadCount: body.count, like: box) + body
    }

    /// A box header in `original`'s form: 32-bit, 64-bit, or running to the end of the file.
    private static func header(_ type: MovieBoxType, payloadCount: Int, like original: MovieBox) throws -> Data {
        var data = Data()
        if original.extendsToEnd {
            data.appendBigEndian(UInt32(0))
            data.appendBigEndian(type.rawValue)
        } else if original.headerSize == 16 {
            data.appendBigEndian(UInt32(1))
            data.appendBigEndian(type.rawValue)
            data.appendBigEndian(UInt64(16 + payloadCount))
        } else {
            guard 8 + payloadCount <= Int(UInt32.max) else {
                throw MovieContainerRefusal.boxSizeOverflow
            }
            data.appendBigEndian(UInt32(8 + payloadCount))
            data.appendBigEndian(type.rawValue)
        }
        return data
    }

    /// The version and flags of a full box.
    private static func versionAndFlags(of box: MovieBox, in container: MovieContainer) -> Data {
        let start = container.bytes.startIndex + box.payload.lowerBound
        return container.bytes[start ..< start + 4]
    }

    private static func sampleSizes(_ sizes: [Int], replacing box: MovieBox, in container: MovieContainer) throws -> Data {
        var payload = versionAndFlags(of: box, in: container)
        payload.appendBigEndian(UInt32(0))
        payload.appendBigEndian(UInt32(sizes.count))
        for size in sizes {
            payload.appendBigEndian(UInt32(size))
        }
        return try header(.sampleSizes, payloadCount: payload.count, like: box) + payload
    }

    private static func chunkOffsets(_ offsets: [Int], replacing box: MovieBox, in container: MovieContainer) throws -> Data {
        var payload = versionAndFlags(of: box, in: container)
        payload.appendBigEndian(UInt32(offsets.count))
        for offset in offsets {
            if box.type == .chunkOffsets {
                guard offset <= Int(UInt32.max) else {
                    throw MovieContainerRefusal.chunkOffsetOverflow
                }
                payload.appendBigEndian(UInt32(offset))
            } else {
                payload.appendBigEndian(UInt64(offset))
            }
        }
        return try header(box.type, payloadCount: payload.count, like: box) + payload
    }

    /// `stsd` with its one entry extended by `boxes`, placed right after the entry's last child
    /// box: a QuickTime sample description may end its children with four zero bytes, and a
    /// box after that terminator is never read.
    private static func sampleDescription(
        _ description: MovieBox,
        entry: MovieBox,
        adding boxes: Data,
        childrenOffset: Int,
        in container: MovieContainer,
        reader: MovieByteReader
    ) throws -> Data {
        let start = container.bytes.startIndex
        let childrenStart = entry.offset + childrenOffset
        guard childrenStart <= entry.end else {
            throw MovieContainerRefusal.malformed(entry.type.description)
        }
        let insertion = try reader.boxes(in: childrenStart ..< entry.end).last?.end ?? childrenStart
        var payload = container.bytes[start + description.payload.lowerBound ..< start + entry.offset]
        try payload.append(header(entry.type, payloadCount: entry.payload.count + boxes.count, like: entry))
        payload.append(container.bytes[start + entry.payload.lowerBound ..< start + insertion])
        payload.append(boxes)
        payload.append(container.bytes[start + insertion ..< start + entry.end])
        payload.append(container.bytes[start + entry.end ..< start + description.end])
        return try header(.sampleDescription, payloadCount: payload.count, like: description) + payload
    }
}

extension Data {
    nonisolated mutating func appendBigEndian(_ value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
