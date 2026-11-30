import Foundation

/// Movie container guide
///
/// An MP4 or QuickTime movie is a tree of boxes (ISO/IEC 14496-12, Apple's QuickTime File
/// Format): `moov` describes the tracks, and `mdat` holds their compressed samples, which
/// each track's sample table (`stbl`) locates by chunk offsets (`stco`/`co64`), chunk
/// membership (`stsc`) and sample sizes (`stsz`), and times by its time-to-sample (`stts`)
/// and composition offsets (`ctts`); its edit list (`elst`) places media time in movie time.
/// This type is the one reader of that structure, for the writer that keeps a movie's
/// container as it is and changes only what it must (`MovieContainerWriter`, ADR 0067,
/// ADR 0069): a camera's timed-metadata tracks, `uuid` boxes, XML `meta`, edit lists and
/// sample entries survive byte for byte, which `AVAssetWriter` cannot promise.
///
/// It reads what a rewrite needs and refuses, with a typed reason, every structure a rewrite
/// could not keep intact: fragmented movies, data in other files, compact sample sizes,
/// file offsets it does not rewrite (`saio`, an `iloc` item located by file offset), chunks
/// outside `mdat` or overlapping each other. An `iloc` whose items live in their `meta`'s own
/// `idat` (construction method 1), as a camera's lens profile does, moves with its box and
/// is kept. Codec facts (transfer function, Dolby Vision configuration) are the platform's,
/// read through AVFoundation by the caller; this type knows boxes, not pictures.
///
/// Tables are kept as the file writes them — runs of durations, chunks, one size for every
/// sample when the file gives one — so a track of a million PCM sound samples costs a few
/// runs, not a million entries; per-sample arrays are made only on request (`timing()`), for
/// a video track's frames. The file is memory-mapped, so a multi-gigabyte movie costs only
/// the pages read. Callers make sure the original is local before constructing one
/// (`.claude/rules/media.md`).
nonisolated struct MovieContainer: Sendable {
    let bytes: Data
    /// Every top-level box, in file order.
    let topLevel: [MovieBox]
    let movie: MovieBox
    /// The movie box's children, in file order.
    let movieChildren: [MovieBox]
    let movieHeader: MovieBox
    /// Ticks per second of movie time, which edit lists and track durations count in.
    let movieTimescale: Int
    /// The movie's duration, in movie time.
    let movieDuration: Int
    let tracks: [MovieTrack]

    init(contentsOf url: URL) throws {
        try self.init(bytes: Data(contentsOf: url, options: .alwaysMapped))
    }

    init(bytes: Data) throws {
        let reader = MovieByteReader(bytes)
        let topLevel = try reader.boxes(in: 0 ..< bytes.count)
        if topLevel.contains(where: { $0.type == .movieFragment }) {
            throw MovieContainerRefusal.fragmented
        }
        let movies = topLevel.filter { $0.type == .movie }
        guard let movie = movies.first else {
            throw MovieContainerRefusal.noMovieBox
        }
        guard movies.count == 1 else {
            throw MovieContainerRefusal.multipleMovieBoxes
        }
        let movieChildren = try reader.boxes(in: movie.payload)
        if movieChildren.contains(where: { $0.type == .movieExtends }) {
            throw MovieContainerRefusal.fragmented
        }
        if try topLevel.contains(where: { try reader.metaLocatesItemsByFileOffset($0) })
            || movieChildren.contains(where: { try reader.metaLocatesItemsByFileOffset($0) })
        {
            throw MovieContainerRefusal.unrewrittenOffsets("iloc")
        }
        let header = try reader.child(.movieHeader, of: movieChildren)
        let timing = try reader.timescaleAndDuration(of: header)
        movieHeader = header
        movieTimescale = timing.timescale
        movieDuration = timing.duration
        let tracks = try movieChildren.filter { $0.type == .track }.map { try MovieTrack(box: $0, reader: reader) }
        self.bytes = bytes
        self.topLevel = topLevel
        self.movie = movie
        self.movieChildren = movieChildren
        self.tracks = tracks
        try validateSampleLayout()
    }

    /// The payloads of the top-level `mdat` boxes.
    var mediaData: [MovieBox] {
        topLevel.filter { $0.type == .mediaData }
    }

    /// Every chunk lies inside one `mdat` payload, and no two chunks share a byte, so a writer
    /// may move any chunk, or take part of one, without cutting another.
    private func validateSampleLayout() throws {
        var ranges: [Range<Int>] = []
        for track in tracks {
            for chunk in track.chunks where chunk.byteCount > 0 {
                ranges.append(chunk.offset ..< chunk.offset + chunk.byteCount)
            }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        let payloads = mediaData.map(\.payload)
        var previousEnd = 0
        for range in ranges {
            guard range.lowerBound >= previousEnd else {
                throw MovieContainerRefusal.overlappingSamples
            }
            guard payloads.contains(where: { $0.contains(range.lowerBound) && range.upperBound <= $0.upperBound }) else {
                throw MovieContainerRefusal.sampleOutsideMediaData
            }
            previousEnd = range.upperBound
        }
    }

    /// The index in `tracks` of the one video track; nil when there is none.
    func videoTrackIndex() throws -> Int? {
        let videos = tracks.indices.filter { tracks[$0].handler == .videoHandler }
        guard videos.count <= 1 else {
            throw MovieContainerRefusal.multipleVideoTracks
        }
        return videos.first
    }

    /// The bytes of `box`, header included.
    func data(of box: MovieBox) -> Data {
        bytes[bytes.startIndex + box.offset ..< bytes.startIndex + box.end]
    }

    /// The bytes of `range` of the file.
    func data(_ range: Range<Int>) -> Data {
        bytes[bytes.startIndex + range.lowerBound ..< bytes.startIndex + range.upperBound]
    }

    /// The bytes of sample `index` of `track`.
    func sample(_ index: Int, of track: MovieTrack) -> Data {
        data(track.byteRange(ofSample: index))
    }
}

/// Why a movie's container cannot be rewritten safely. Each case is a structure the writer
/// would not keep intact, so the caller exports the original unchanged and logs the case.
nonisolated enum MovieContainerRefusal: Error, Equatable, Sendable {
    case malformed(String)
    case fragmented
    case noMovieBox
    case multipleMovieBoxes
    case multipleVideoTracks
    case externalDataReference
    case compactSampleSizes
    case multipleSampleDescriptions
    case unrewrittenOffsets(String)
    case sampleOutsideMediaData
    case overlappingSamples
    case emptySample
    /// An addition named a different number of samples than the track has.
    case additionCountMismatch(samples: Int, additions: Int)
    case chunkOffsetOverflow
    case boxSizeOverflow
    /// A trim met an edit list it cannot cut: one that speeds up media, or shows media from
    /// before the first sample a decoder needs.
    case unsupportedEditList
    /// A trim would cut a sample table the writer does not know how to cut.
    case unslicedSampleTable(String)

    /// The case as an `op=` field value.
    var diagnosticName: String {
        switch self {
        case let .malformed(box): "malformed(\(box))"
        case .fragmented: "fragmented"
        case .noMovieBox: "noMovieBox"
        case .multipleMovieBoxes: "multipleMovieBoxes"
        case .multipleVideoTracks: "multipleVideoTracks"
        case .externalDataReference: "externalDataReference"
        case .compactSampleSizes: "compactSampleSizes"
        case .multipleSampleDescriptions: "multipleSampleDescriptions"
        case let .unrewrittenOffsets(box): "unrewrittenOffsets(\(box))"
        case .sampleOutsideMediaData: "sampleOutsideMediaData"
        case .overlappingSamples: "overlappingSamples"
        case .emptySample: "emptySample"
        case let .additionCountMismatch(samples, additions): "additionCountMismatch(samples:\(samples),additions:\(additions))"
        case .chunkOffsetOverflow: "chunkOffsetOverflow"
        case .boxSizeOverflow: "boxSizeOverflow"
        case .unsupportedEditList: "unsupportedEditList"
        case let .unslicedSampleTable(box): "unslicedSampleTable(\(box))"
        }
    }
}

/// A box's four-character type.
nonisolated struct MovieBoxType: Hashable, Sendable, CustomStringConvertible {
    let rawValue: UInt32

    init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    init(_ name: StaticString) {
        precondition(name.utf8CodeUnitCount == 4)
        var value: UInt32 = 0
        name.withUTF8Buffer { buffer in
            for byte in buffer {
                value = value << 8 | UInt32(byte)
            }
        }
        rawValue = value
    }

    var description: String {
        let scalars = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: rawValue >> UInt32($0)) }
        return String(decoding: scalars, as: UTF8.self)
    }

    static let fileType = MovieBoxType("ftyp")
    static let movie = MovieBoxType("moov")
    static let movieHeader = MovieBoxType("mvhd")
    static let trackHeader = MovieBoxType("tkhd")
    static let trackReferences = MovieBoxType("tref")
    static let syncSamples = MovieBoxType("stss")
    static let partialSyncSamples = MovieBoxType("stps")
    static let sampleDependencies = MovieBoxType("sdtp")
    static let compositionShift = MovieBoxType("cslg")
    static let sampleGroupDescription = MovieBoxType("sgpd")
    static let sampleToGroup = MovieBoxType("sbgp")
    static let compactSampleToGroup = MovieBoxType("csgm")
    static let uuid = MovieBoxType("uuid")
    static let free = MovieBoxType("free")
    static let skip = MovieBoxType("skip")
    static let wide = MovieBoxType("wide")
    static let trackApertureDimensions = MovieBoxType("tapt")
    static let metadataHandler = MovieBoxType("meta")
    static let soundHandler = MovieBoxType("soun")
    static let movieFragment = MovieBoxType("moof")
    static let movieExtends = MovieBoxType("mvex")
    static let mediaData = MovieBoxType("mdat")
    static let track = MovieBoxType("trak")
    static let media = MovieBoxType("mdia")
    static let mediaHeader = MovieBoxType("mdhd")
    static let handler = MovieBoxType("hdlr")
    static let mediaInformation = MovieBoxType("minf")
    static let dataInformation = MovieBoxType("dinf")
    static let dataReference = MovieBoxType("dref")
    static let sampleTable = MovieBoxType("stbl")
    static let sampleDescription = MovieBoxType("stsd")
    static let timeToSample = MovieBoxType("stts")
    static let compositionOffsets = MovieBoxType("ctts")
    static let sampleToChunk = MovieBoxType("stsc")
    static let sampleSizes = MovieBoxType("stsz")
    static let compactSampleSizes = MovieBoxType("stz2")
    static let chunkOffsets = MovieBoxType("stco")
    static let chunkOffsets64 = MovieBoxType("co64")
    static let auxiliaryOffsets = MovieBoxType("saio")
    static let edits = MovieBoxType("edts")
    static let editList = MovieBoxType("elst")
    static let userData = MovieBoxType("udta")
    static let meta = MovieBoxType("meta")
    static let itemLocations = MovieBoxType("iloc")
    static let hevcConfiguration = MovieBoxType("hvcC")
    static let videoHandler = MovieBoxType("vide")
}

/// One box: where it is in the file and how its header is written.
nonisolated struct MovieBox: Equatable, Sendable {
    let type: MovieBoxType
    /// The box's first byte in the file.
    let offset: Int
    let size: Int
    /// 8, or 16 when the size is written as 64 bits.
    let headerSize: Int
    /// The size field was 0: the box runs to the end of the file.
    let extendsToEnd: Bool

    var end: Int {
        offset + size
    }

    var payload: Range<Int> {
        offset + headerSize ..< end
    }
}

/// One track: its identity, media handler, sample entries and sample table, kept as the file
/// writes its tables.
nonisolated struct MovieTrack: Sendable {
    let box: MovieBox
    /// The track box's children, in file order.
    let children: [MovieBox]
    let header: MovieBox
    let trackID: Int
    let handler: MovieBoxType
    let media: MovieBox
    let mediaHeader: MovieBox
    let mediaTimescale: Int
    let sampleTable: MovieBox
    /// The sample table's children, in file order.
    let sampleTableChildren: [MovieBox]
    let sampleDescription: MovieBox
    /// The sample entries (`hvc1`, `mp4a`, …); a rewrite that changes one needs it alone.
    let sampleEntries: [MovieBox]
    let sampleSizeBox: MovieBox
    let chunkOffsetBox: MovieBox
    let sampleCount: Int
    /// The size every sample has, when `stsz` gives one for all of them.
    let uniformSampleSize: Int?
    /// Each sample's size, when `stsz` lists them; empty when it gives one for all.
    private let sizeTable: [Int]
    /// Each chunk, in chunk order, with the samples it holds.
    let chunks: [MovieChunk]
    /// `stts`: runs of samples with the same duration, in decode order.
    let timeToSample: [MovieRun]
    /// `ctts`: runs of samples with the same composition offset; nil when the track has none.
    let compositionOffsets: [MovieRun]?
    /// The sync samples (`stss`), 0-based; nil when every sample is one.
    let syncSamples: [Int]?
    /// The edit list (`elst`); nil when the track has none.
    let edits: [MovieEdit]?

    init(box: MovieBox, reader: MovieByteReader) throws {
        self.box = box
        children = try reader.boxes(in: box.payload)
        header = try reader.child(.trackHeader, of: children)
        trackID = try reader.trackID(of: header)
        media = try reader.child(.media, of: children)
        let mediaChildren = try reader.boxes(in: media.payload)
        mediaHeader = try reader.child(.mediaHeader, of: mediaChildren)
        mediaTimescale = try reader.timescaleAndDuration(of: mediaHeader).timescale
        handler = try MovieBoxType(rawValue: reader.uint32(at: reader.child(.handler, of: mediaChildren).payload.lowerBound + 8))
        let information = try reader.boxes(in: reader.child(.mediaInformation, of: mediaChildren).payload)
        if let dataInformation = information.first(where: { $0.type == .dataInformation }) {
            try reader.requireSelfContained(dataInformation)
        }
        sampleTable = try reader.child(.sampleTable, of: information)
        let table = try reader.boxes(in: sampleTable.payload)
        sampleTableChildren = table
        if table.contains(where: { $0.type == .compactSampleSizes }) {
            throw MovieContainerRefusal.compactSampleSizes
        }
        if table.contains(where: { $0.type == .auxiliaryOffsets }) {
            throw MovieContainerRefusal.unrewrittenOffsets("saio")
        }
        if try children.contains(where: { try reader.metaLocatesItemsByFileOffset($0) }) {
            throw MovieContainerRefusal.unrewrittenOffsets("iloc")
        }

        sampleDescription = try reader.child(.sampleDescription, of: table)
        sampleEntries = try reader.boxes(in: sampleDescription.payload.lowerBound + 8 ..< sampleDescription.end)

        sampleSizeBox = try reader.child(.sampleSizes, of: table)
        let uniformSize = try Int(reader.uint32(at: sampleSizeBox.payload.lowerBound + 4))
        let samples = try Int(reader.uint32(at: sampleSizeBox.payload.lowerBound + 8))
        sampleCount = samples
        uniformSampleSize = uniformSize != 0 ? uniformSize : nil
        sizeTable = try uniformSize != 0
            ? []
            : reader.uint32Table(at: sampleSizeBox.payload.lowerBound + 12, count: samples, within: sampleSizeBox)

        let chunkOffsets: [Int]
        if let offsets = table.first(where: { $0.type == .chunkOffsets }) {
            chunkOffsetBox = offsets
            let count = try Int(reader.uint32(at: offsets.payload.lowerBound + 4))
            chunkOffsets = try reader.uint32Table(at: offsets.payload.lowerBound + 8, count: count, within: offsets)
        } else {
            let offsets = try reader.child(.chunkOffsets64, of: table)
            chunkOffsetBox = offsets
            let count = try Int(reader.uint32(at: offsets.payload.lowerBound + 4))
            chunkOffsets = try reader.uint64Table(at: offsets.payload.lowerBound + 8, count: count, within: offsets)
        }
        chunks = try Self.makeChunks(
            offsets: chunkOffsets,
            sampleToChunk: reader.sampleToChunk(reader.child(.sampleToChunk, of: table)),
            sampleCount: sampleCount,
            uniformSize: uniformSampleSize,
            sizes: sizeTable
        )
        timeToSample = try reader.runs(reader.child(.timeToSample, of: table), signed: false)
        guard timeToSample.reduce(0, { $0 + $1.count }) == sampleCount else {
            throw MovieContainerRefusal.malformed("stts")
        }
        compositionOffsets = try table.first(where: { $0.type == .compositionOffsets }).map {
            let runs = try reader.runs($0, signed: true)
            guard runs.reduce(0, { $0 + $1.count }) == samples else {
                throw MovieContainerRefusal.malformed("ctts")
            }
            return runs
        }
        syncSamples = try table.first(where: { $0.type == .syncSamples }).map { try reader.sampleNumbers($0) }
        edits = try children.first(where: { $0.type == .edits }).flatMap { try reader.editList(reader.boxes(in: $0.payload)) }
    }

    /// Each chunk's first sample and byte count, from `stsc`'s runs and the sizes.
    private static func makeChunks(
        offsets: [Int],
        sampleToChunk: [(firstChunk: Int, samplesPerChunk: Int, descriptionIndex: Int)],
        sampleCount: Int,
        uniformSize: Int?,
        sizes: [Int]
    ) throws -> [MovieChunk] {
        guard let first = sampleToChunk.first, first.firstChunk == 1 else {
            throw MovieContainerRefusal.malformed("stsc")
        }
        var chunks: [MovieChunk] = []
        chunks.reserveCapacity(offsets.count)
        var run = 0
        var sample = 0
        for (index, offset) in offsets.enumerated() {
            while run + 1 < sampleToChunk.count, sampleToChunk[run + 1].firstChunk <= index + 1 {
                run += 1
            }
            let count = sampleToChunk[run].samplesPerChunk
            guard sample + count <= sampleCount else {
                throw MovieContainerRefusal.malformed("stsc")
            }
            let bytes = uniformSize.map { $0 * count } ?? sizes[sample ..< sample + count].reduce(0, +)
            chunks.append(MovieChunk(
                offset: offset, firstSample: sample, sampleCount: count, byteCount: bytes,
                descriptionIndex: sampleToChunk[run].descriptionIndex
            ))
            sample += count
        }
        guard sample == sampleCount else {
            throw MovieContainerRefusal.malformed("stsc")
        }
        return chunks
    }

    /// The size of sample `index`.
    func size(ofSample index: Int) -> Int {
        uniformSampleSize ?? sizeTable[index]
    }

    /// Each sample's size, in decode order.
    var sampleSizes: [Int] {
        uniformSampleSize.map { Array(repeating: $0, count: sampleCount) } ?? sizeTable
    }

    /// The bytes of `count` samples from `first`, which lie in one chunk, end to end.
    func byteCount(ofSamples range: Range<Int>) -> Int {
        uniformSampleSize.map { $0 * range.count } ?? sizeTable[range].reduce(0, +)
    }

    /// The index in `chunks` of the chunk holding sample `index`.
    func chunkIndex(ofSample index: Int) -> Int {
        var low = 0
        var high = chunks.count
        while low < high {
            let middle = (low + high) / 2
            if chunks[middle].firstSample + chunks[middle].sampleCount <= index {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }

    /// Where sample `index`'s bytes are in the file.
    func byteRange(ofSample index: Int) -> Range<Int> {
        let chunk = chunks[chunkIndex(ofSample: index)]
        let start = chunk.offset + byteCount(ofSamples: chunk.firstSample ..< index)
        return start ..< start + size(ofSample: index)
    }

    /// The media's duration: the sum of its samples' durations, in `mediaTimescale` units.
    var mediaDuration: Int {
        timeToSample.reduce(0) { $0 + $1.count * $1.value }
    }

    /// Each sample's decode time, duration and presentation time, in `mediaTimescale` units
    /// and decode order. Made on each call: a caller that needs them asks once.
    func timing() -> MovieSampleTiming {
        var decodeTimes: [Int] = []
        var durations: [Int] = []
        decodeTimes.reserveCapacity(sampleCount)
        durations.reserveCapacity(sampleCount)
        var time = 0
        for run in timeToSample {
            for _ in 0 ..< run.count {
                decodeTimes.append(time)
                durations.append(run.value)
                time += run.value
            }
        }
        var presentationTimes = decodeTimes
        if let compositionOffsets {
            var index = 0
            for run in compositionOffsets {
                for _ in 0 ..< run.count {
                    presentationTimes[index] += run.value
                    index += 1
                }
            }
        }
        return MovieSampleTiming(decodeTimes: decodeTimes, durations: durations, presentationTimes: presentationTimes)
    }

    /// Each sample's presentation time in media time (decode time plus its composition
    /// offset), in decode order.
    var presentationTimes: [Int] {
        timing().presentationTimes
    }

    /// Each sample's decode time, in decode order.
    var decodeTimes: [Int] {
        timing().decodeTimes
    }

    /// The track's one sample entry; a track with several descriptions switches between
    /// them sample by sample, which a rewrite of one entry would not follow.
    func onlySampleEntry() throws -> MovieBox {
        guard sampleEntries.count == 1 else {
            throw MovieContainerRefusal.multipleSampleDescriptions
        }
        return sampleEntries[0]
    }

    /// The track's one edit is the whole media from its start at rate 1, or it has no edit
    /// list: presentation order then equals media presentation order. Empty edits only delay
    /// the start.
    var hasSimpleTimeline: Bool {
        guard let edits else {
            return true
        }
        let media = edits.filter { !$0.isEmpty }
        return media.count <= 1 && media.allSatisfy(\.isNormalRate)
    }

    /// The smallest decode-time step between two samples, in `mediaTimescale` units: the
    /// track's highest frame rate is `mediaTimescale / minimumSampleDuration`. The last
    /// sample's duration is left out, since nothing follows it.
    var minimumSampleDuration: Int? {
        var remaining = sampleCount - 1
        var smallest: Int?
        for run in timeToSample where remaining > 0 {
            let counted = min(run.count, remaining)
            remaining -= counted
            if counted > 0, run.value > 0 {
                smallest = min(smallest ?? run.value, run.value)
            }
        }
        return smallest
    }
}

/// One chunk: where it starts, the samples it holds and their bytes.
nonisolated struct MovieChunk: Equatable, Sendable {
    let offset: Int
    let firstSample: Int
    let sampleCount: Int
    let byteCount: Int
    /// The 1-based sample entry its samples use.
    let descriptionIndex: Int

    var samples: Range<Int> {
        firstSample ..< firstSample + sampleCount
    }
}

/// A run of samples sharing one value: a duration (`stts`) or composition offset (`ctts`).
nonisolated struct MovieRun: Equatable, Sendable {
    let count: Int
    let value: Int
}

/// One edit of an edit list: `duration` of movie time showing media from `mediaTime` (in
/// the track's media time) at `rate`, or nothing when `mediaTime` is -1.
nonisolated struct MovieEdit: Equatable, Sendable {
    let duration: Int
    let mediaTime: Int
    /// The rate as written: a 16.16 fixed-point number.
    let rate: UInt32

    static let normalRate: UInt32 = 0x0001_0000

    var isEmpty: Bool {
        mediaTime == -1
    }

    var isNormalRate: Bool {
        rate == Self.normalRate
    }
}

/// Per-sample times of one track, in decode order and `mediaTimescale` units.
nonisolated struct MovieSampleTiming: Sendable {
    let decodeTimes: [Int]
    let durations: [Int]
    let presentationTimes: [Int]
}

/// Big-endian reads over a movie's bytes, each bounds-checked: a read past the end is a
/// malformed box, never a crash.
nonisolated struct MovieByteReader: Sendable {
    let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    func uint8(at offset: Int) throws -> UInt8 {
        guard offset >= 0, offset < bytes.count else {
            throw MovieContainerRefusal.malformed("truncated")
        }
        return bytes[bytes.startIndex + offset]
    }

    func uint16(at offset: Int) throws -> UInt16 {
        try UInt16(uint8(at: offset)) << 8 | UInt16(uint8(at: offset + 1))
    }

    func uint32(at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else {
            throw MovieContainerRefusal.malformed("truncated")
        }
        let start = bytes.startIndex + offset
        return bytes[start ..< start + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    func uint64(at offset: Int) throws -> UInt64 {
        try UInt64(uint32(at: offset)) << 32 | UInt64(uint32(at: offset + 4))
    }

    /// The boxes laid end to end in `range`. A box whose size runs past the range, or a size
    /// smaller than its header, is malformed; fewer than 8 trailing bytes are padding.
    func boxes(in range: Range<Int>) throws -> [MovieBox] {
        var boxes: [MovieBox] = []
        var position = range.lowerBound
        while position + 8 <= range.upperBound {
            let declared = try Int(uint32(at: position))
            let type = try MovieBoxType(rawValue: uint32(at: position + 4))
            var headerSize = 8
            var size = declared
            if declared == 1 {
                guard position + 16 <= range.upperBound else {
                    throw MovieContainerRefusal.malformed(type.description)
                }
                size = try Int(exactly: uint64(at: position + 8)) ?? Int.max
                headerSize = 16
            } else if declared == 0 {
                size = range.upperBound - position
            }
            guard size >= headerSize, size <= range.upperBound - position else {
                throw MovieContainerRefusal.malformed(type.description)
            }
            boxes.append(MovieBox(type: type, offset: position, size: size, headerSize: headerSize, extendsToEnd: declared == 0))
            position += size
        }
        return boxes
    }

    func child(_ type: MovieBoxType, of boxes: [MovieBox]) throws -> MovieBox {
        guard let box = boxes.first(where: { $0.type == type }) else {
            throw MovieContainerRefusal.malformed("missing \(type)")
        }
        return box
    }

    func uint32Table(at offset: Int, count: Int, within box: MovieBox) throws -> [Int] {
        guard count >= 0, offset + 4 * count <= box.end else {
            throw MovieContainerRefusal.malformed(box.type.description)
        }
        return try (0 ..< count).map { try Int(uint32(at: offset + 4 * $0)) }
    }

    func uint64Table(at offset: Int, count: Int, within box: MovieBox) throws -> [Int] {
        guard count >= 0, offset + 8 * count <= box.end else {
            throw MovieContainerRefusal.malformed(box.type.description)
        }
        return try (0 ..< count).map {
            guard let value = try Int(exactly: uint64(at: offset + 8 * $0)) else {
                throw MovieContainerRefusal.malformed(box.type.description)
            }
            return value
        }
    }

    func sampleToChunk(_ box: MovieBox) throws -> [(firstChunk: Int, samplesPerChunk: Int, descriptionIndex: Int)] {
        let count = try Int(uint32(at: box.payload.lowerBound + 4))
        guard count >= 0, box.payload.lowerBound + 8 + 12 * count <= box.end else {
            throw MovieContainerRefusal.malformed("stsc")
        }
        return try (0 ..< count).map {
            let entry = box.payload.lowerBound + 8 + 12 * $0
            return try (Int(uint32(at: entry)), Int(uint32(at: entry + 4)), Int(uint32(at: entry + 8)))
        }
    }

    /// The runs of `stts` (durations, unsigned) or `ctts` (composition offsets, read as
    /// signed: version 1 says so, and QuickTime writes signed offsets under version 0 too).
    func runs(_ box: MovieBox, signed: Bool) throws -> [MovieRun] {
        let count = try Int(uint32(at: box.payload.lowerBound + 4))
        guard count >= 0, box.payload.lowerBound + 8 + 8 * count <= box.end else {
            throw MovieContainerRefusal.malformed(box.type.description)
        }
        return try (0 ..< count).map {
            let entry = box.payload.lowerBound + 8 + 8 * $0
            let value = try uint32(at: entry + 4)
            return try MovieRun(count: Int(uint32(at: entry)), value: signed ? Int(Int32(bitPattern: value)) : Int(value))
        }
    }

    /// The 0-based sample indices a sample-number box (`stss`, `stps`) lists.
    func sampleNumbers(_ box: MovieBox) throws -> [Int] {
        let count = try Int(uint32(at: box.payload.lowerBound + 4))
        return try uint32Table(at: box.payload.lowerBound + 8, count: count, within: box).map { $0 - 1 }
    }

    /// The edits of an edit list (`elst`, versions 0 and 1); nil when `children` has none.
    func editList(_ children: [MovieBox]) throws -> [MovieEdit]? {
        guard let list = children.first(where: { $0.type == .editList }) else {
            return nil
        }
        let version = try uint8(at: list.payload.lowerBound)
        let count = try Int(uint32(at: list.payload.lowerBound + 4))
        let entrySize = version == 1 ? 20 : 12
        guard count >= 0, list.payload.lowerBound + 8 + entrySize * count <= list.end else {
            throw MovieContainerRefusal.malformed("elst")
        }
        return try (0 ..< count).map { index in
            let entry = list.payload.lowerBound + 8 + entrySize * index
            if version == 1 {
                guard let duration = try Int(exactly: uint64(at: entry)) else {
                    throw MovieContainerRefusal.malformed("elst")
                }
                return try MovieEdit(
                    duration: duration, mediaTime: Int(Int64(bitPattern: uint64(at: entry + 8))), rate: uint32(at: entry + 16)
                )
            }
            return try MovieEdit(
                duration: Int(uint32(at: entry)), mediaTime: Int(Int32(bitPattern: uint32(at: entry + 4))), rate: uint32(at: entry + 8)
            )
        }
    }

    /// A movie or media header's (`mvhd`, `mdhd`) timescale and duration, versions 0 and 1.
    func timescaleAndDuration(of header: MovieBox) throws -> (timescale: Int, duration: Int) {
        let start = header.payload.lowerBound
        if try uint8(at: start) == 1 {
            guard let duration = try Int(exactly: uint64(at: start + 24)) else {
                throw MovieContainerRefusal.malformed(header.type.description)
            }
            return try (Int(uint32(at: start + 20)), duration)
        }
        return try (Int(uint32(at: start + 12)), Int(uint32(at: start + 16)))
    }

    /// A track header's (`tkhd`) track ID, versions 0 and 1.
    func trackID(of header: MovieBox) throws -> Int {
        let start = header.payload.lowerBound
        return try Int(uint32(at: start + (uint8(at: start) == 1 ? 20 : 12)))
    }

    /// Every data reference is the movie file itself (flag 1); data in another file is
    /// out of reach of a rewrite.
    func requireSelfContained(_ dataInformation: MovieBox) throws {
        guard let reference = try boxes(in: dataInformation.payload).first(where: { $0.type == .dataReference }) else {
            return
        }
        for entry in try boxes(in: reference.payload.lowerBound + 8 ..< reference.end) {
            guard try uint32(at: entry.payload.lowerBound) & 1 == 1 else {
                throw MovieContainerRefusal.externalDataReference
            }
        }
    }

    /// Whether `box` is a `meta` (directly, or inside `udta`) whose `iloc` locates an item by
    /// file offset (construction method 0), an offset a rewrite would move. Items in the
    /// `meta`'s own `idat` (method 1) or in another item (method 2) move with their box. An
    /// ISO `meta` is a full box (four zero bytes of version and flags before its children);
    /// a QuickTime `meta` starts with its children.
    func metaLocatesItemsByFileOffset(_ box: MovieBox) throws -> Bool {
        if box.type == .userData {
            return try boxes(in: box.payload).contains { try metaLocatesItemsByFileOffset($0) }
        }
        guard box.type == .meta, box.payload.count >= 4 else {
            return false
        }
        let start = try uint32(at: box.payload.lowerBound) == 0 ? box.payload.lowerBound + 4 : box.payload.lowerBound
        return try boxes(in: start ..< box.end).filter { $0.type == .itemLocations }.contains {
            try itemLocationsUseFileOffsets($0)
        }
    }

    /// Reads an `iloc` (ISO/IEC 14496-12 §8.11.3, versions 0 to 2) and says whether any item
    /// uses construction method 0. Version 0 has no method field: all its items are method 0.
    private func itemLocationsUseFileOffsets(_ box: MovieBox) throws -> Bool {
        var position = box.payload.lowerBound
        let version = try uint8(at: position)
        guard version <= 2 else {
            throw MovieContainerRefusal.malformed("iloc")
        }
        let sizes = try uint8(at: position + 4)
        let moreSizes = try uint8(at: position + 5)
        let offsetSize = Int(sizes >> 4)
        let lengthSize = Int(sizes & 0x0F)
        let baseOffsetSize = Int(moreSizes >> 4)
        let indexSize = version == 0 ? 0 : Int(moreSizes & 0x0F)
        position += 6
        let itemCount: Int
        if version < 2 {
            itemCount = try Int(uint16(at: position))
            position += 2
        } else {
            itemCount = try Int(uint32(at: position))
            position += 4
        }
        for _ in 0 ..< itemCount {
            position += version < 2 ? 2 : 4
            var method = 0
            if version > 0 {
                method = try Int(uint16(at: position) & 0x0F)
                position += 2
            }
            if method == 0 {
                return true
            }
            position += 2 + baseOffsetSize
            let extentCount = try Int(uint16(at: position))
            position += 2 + extentCount * (indexSize + offsetSize + lengthSize)
            guard position <= box.end else {
                throw MovieContainerRefusal.malformed("iloc")
            }
        }
        return false
    }
}
