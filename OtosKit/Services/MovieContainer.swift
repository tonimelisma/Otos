import Foundation

/// Movie container guide
///
/// An MP4 or QuickTime movie is a tree of boxes (ISO/IEC 14496-12, Apple's QuickTime File
/// Format): `moov` describes the tracks, and `mdat` holds their compressed samples, which
/// each track's sample table (`stbl`) locates by chunk offsets (`stco`/`co64`), chunk
/// membership (`stsc`) and sample sizes (`stsz`). This type is the one reader of that
/// structure, for writers that keep a movie's container exactly as it is and change only
/// what they must (`MovieContainerWriter`, ADR 0065): a camera's timed-metadata tracks,
/// `uuid` boxes, XML `meta`, edit lists and sample entries survive byte for byte, which
/// `AVAssetWriter` cannot promise.
///
/// It reads what a rewrite needs and refuses, with a typed reason, every structure a rewrite
/// could not keep intact: fragmented movies, data in other files, compact sample sizes,
/// file offsets it does not rewrite (`saio`, an `iloc` item located by file offset), samples
/// outside `mdat` or overlapping each other. An `iloc` whose items live in their `meta`'s own
/// `idat` (construction method 1), as a camera's lens profile does, moves with its box and
/// is kept. Codec facts (transfer function, Dolby Vision configuration) are the platform's,
/// read through AVFoundation by the caller; this type knows boxes, not pictures.
///
/// The file is memory-mapped, so a multi-gigabyte movie costs only the pages read. Callers
/// make sure the original is local before constructing one (`.claude/rules/media.md`).
nonisolated struct MovieContainer: Sendable {
    let bytes: Data
    /// Every top-level box, in file order.
    let topLevel: [MovieBox]
    let movie: MovieBox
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
        let tracks = try movieChildren.filter { $0.type == .track }.map { try MovieTrack(box: $0, reader: reader) }
        self.bytes = bytes
        self.topLevel = topLevel
        self.movie = movie
        self.tracks = tracks
        try validateSampleLayout()
    }

    /// The payloads of the top-level `mdat` boxes.
    var mediaData: [MovieBox] {
        topLevel.filter { $0.type == .mediaData }
    }

    /// Every sample lies inside one `mdat` payload, and no two samples share a byte, so a
    /// writer may insert bytes after any sample without cutting another.
    private func validateSampleLayout() throws {
        var ranges: [Range<Int>] = []
        for track in tracks {
            for (offset, size) in zip(track.sampleOffsets, track.sampleSizes) where size > 0 {
                ranges.append(offset ..< offset + size)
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

    /// The bytes of sample `index` of `track`.
    func sample(_ index: Int, of track: MovieTrack) -> Data {
        let start = bytes.startIndex + track.sampleOffsets[index]
        return bytes[start ..< start + track.sampleSizes[index]]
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

    static let movie = MovieBoxType("moov")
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

/// One track: its media handler, sample entry and sample table, as offsets and sizes.
nonisolated struct MovieTrack: Sendable {
    let box: MovieBox
    let handler: MovieBoxType
    let mediaTimescale: Int
    let sampleDescription: MovieBox
    /// The sample entries (`hvc1`, `mp4a`, …); a rewrite that changes one needs it alone.
    let sampleEntries: [MovieBox]
    let sampleSizeBox: MovieBox
    let chunkOffsetBox: MovieBox
    /// Each sample's size, in decode order.
    let sampleSizes: [Int]
    /// Each sample's first byte in the file, in decode order.
    let sampleOffsets: [Int]
    /// Each sample's decode time, in `mediaTimescale` units.
    let decodeTimes: [Int]
    /// Each sample's presentation time in media time (decode time plus its composition
    /// offset), in `mediaTimescale` units.
    let presentationTimes: [Int]
    /// The track's one edit is the whole media from its start at rate 1, or it has no edit
    /// list: presentation order then equals media presentation order.
    let hasSimpleTimeline: Bool
    /// Each chunk's first byte in the file.
    let chunkOffsets: [Int]

    init(box: MovieBox, reader: MovieByteReader) throws {
        self.box = box
        let children = try reader.boxes(in: box.payload)
        let media = try reader.child(.media, of: children)
        let mediaChildren = try reader.boxes(in: media.payload)
        let header = try reader.child(.mediaHeader, of: mediaChildren)
        let version = try reader.uint8(at: header.payload.lowerBound)
        mediaTimescale = try Int(reader.uint32(at: header.payload.lowerBound + (version == 1 ? 20 : 12)))
        handler = try MovieBoxType(rawValue: reader.uint32(at: reader.child(.handler, of: mediaChildren).payload.lowerBound + 8))
        let information = try reader.boxes(in: reader.child(.mediaInformation, of: mediaChildren).payload)
        if let dataInformation = information.first(where: { $0.type == .dataInformation }) {
            try reader.requireSelfContained(dataInformation)
        }
        let table = try reader.boxes(in: reader.child(.sampleTable, of: information).payload)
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
        let sampleCount = try Int(reader.uint32(at: sampleSizeBox.payload.lowerBound + 8))
        sampleSizes = try uniformSize != 0
            ? Array(repeating: uniformSize, count: sampleCount)
            : reader.uint32Table(at: sampleSizeBox.payload.lowerBound + 12, count: sampleCount, within: sampleSizeBox)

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

        sampleOffsets = try Self.sampleOffsets(
            chunks: chunkOffsets,
            sampleToChunk: reader.sampleToChunk(reader.child(.sampleToChunk, of: table)),
            sizes: sampleSizes
        )
        decodeTimes = try Self.decodeTimes(reader.timeToSample(reader.child(.timeToSample, of: table)), count: sampleCount)
        let offsets = try table.first(where: { $0.type == .compositionOffsets }).map {
            try Self.expand(reader.compositionOffsets($0), count: sampleCount, box: "ctts")
        } ?? Array(repeating: 0, count: sampleCount)
        presentationTimes = zip(decodeTimes, offsets).map { $0 + $1 }
        hasSimpleTimeline = try children.first(where: { $0.type == .edits }).map {
            try reader.editListIsSimple(reader.boxes(in: $0.payload))
        } ?? true
    }

    /// The first byte of every sample, from each chunk's offset and the sizes of the samples
    /// before it in that chunk.
    private static func sampleOffsets(chunks: [Int], sampleToChunk: [(firstChunk: Int, samplesPerChunk: Int)], sizes: [Int]) throws -> [Int] {
        guard let first = sampleToChunk.first, first.firstChunk == 1 else {
            throw MovieContainerRefusal.malformed("stsc")
        }
        var offsets: [Int] = []
        offsets.reserveCapacity(sizes.count)
        var run = 0
        for (index, chunkOffset) in chunks.enumerated() {
            let chunk = index + 1
            while run + 1 < sampleToChunk.count, sampleToChunk[run + 1].firstChunk <= chunk {
                run += 1
            }
            var position = chunkOffset
            for _ in 0 ..< sampleToChunk[run].samplesPerChunk {
                guard offsets.count < sizes.count else {
                    throw MovieContainerRefusal.malformed("stsc")
                }
                offsets.append(position)
                position += sizes[offsets.count - 1]
            }
        }
        guard offsets.count == sizes.count else {
            throw MovieContainerRefusal.malformed("stsc")
        }
        return offsets
    }

    private static func decodeTimes(_ runs: [(count: Int, delta: Int)], count: Int) throws -> [Int] {
        var times: [Int] = []
        times.reserveCapacity(count)
        var time = 0
        for run in runs {
            for _ in 0 ..< run.count {
                times.append(time)
                time += run.delta
            }
        }
        guard times.count == count else {
            throw MovieContainerRefusal.malformed("stts")
        }
        return times
    }

    private static func expand(_ runs: [(count: Int, value: Int)], count: Int, box: String) throws -> [Int] {
        var values: [Int] = []
        values.reserveCapacity(count)
        for run in runs {
            values.append(contentsOf: repeatElement(run.value, count: run.count))
        }
        guard values.count == count else {
            throw MovieContainerRefusal.malformed(box)
        }
        return values
    }

    /// The track's one sample entry; a track with several descriptions switches between
    /// them sample by sample, which a rewrite of one entry would not follow.
    func onlySampleEntry() throws -> MovieBox {
        guard sampleEntries.count == 1 else {
            throw MovieContainerRefusal.multipleSampleDescriptions
        }
        return sampleEntries[0]
    }

    /// The smallest decode-time step between two samples, in `mediaTimescale` units: the
    /// track's highest frame rate is `mediaTimescale / minimumSampleDuration`.
    var minimumSampleDuration: Int? {
        zip(decodeTimes, decodeTimes.dropFirst()).map { $1 - $0 }.filter { $0 > 0 }.min()
    }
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

    func sampleToChunk(_ box: MovieBox) throws -> [(firstChunk: Int, samplesPerChunk: Int)] {
        let count = try Int(uint32(at: box.payload.lowerBound + 4))
        guard box.payload.lowerBound + 8 + 12 * count <= box.end else {
            throw MovieContainerRefusal.malformed("stsc")
        }
        return try (0 ..< count).map {
            let entry = box.payload.lowerBound + 8 + 12 * $0
            return try (Int(uint32(at: entry)), Int(uint32(at: entry + 4)))
        }
    }

    func timeToSample(_ box: MovieBox) throws -> [(count: Int, delta: Int)] {
        let count = try Int(uint32(at: box.payload.lowerBound + 4))
        guard box.payload.lowerBound + 8 + 8 * count <= box.end else {
            throw MovieContainerRefusal.malformed("stts")
        }
        return try (0 ..< count).map {
            let entry = box.payload.lowerBound + 8 + 8 * $0
            return try (Int(uint32(at: entry)), Int(uint32(at: entry + 4)))
        }
    }

    /// Composition offsets, read as signed: version 1 says so, and QuickTime writes signed
    /// offsets under version 0 too.
    func compositionOffsets(_ box: MovieBox) throws -> [(count: Int, value: Int)] {
        let count = try Int(uint32(at: box.payload.lowerBound + 4))
        guard box.payload.lowerBound + 8 + 8 * count <= box.end else {
            throw MovieContainerRefusal.malformed("ctts")
        }
        return try (0 ..< count).map {
            let entry = box.payload.lowerBound + 8 + 8 * $0
            return try (Int(uint32(at: entry)), Int(Int32(bitPattern: uint32(at: entry + 4))))
        }
    }

    /// An edit list with at most one edit that shows media (empty edits only delay the
    /// start) at rate 1. Any other list reorders, repeats or speeds up media, so composed
    /// frames would not follow the samples' presentation order.
    func editListIsSimple(_ children: [MovieBox]) throws -> Bool {
        guard let list = children.first(where: { $0.type == .editList }) else {
            return true
        }
        let version = try uint8(at: list.payload.lowerBound)
        let count = try Int(uint32(at: list.payload.lowerBound + 4))
        let entrySize = version == 1 ? 20 : 12
        guard list.payload.lowerBound + 8 + entrySize * count <= list.end else {
            throw MovieContainerRefusal.malformed("elst")
        }
        var mediaEdits = 0
        for index in 0 ..< count {
            let entry = list.payload.lowerBound + 8 + entrySize * index
            let mediaTime: Int64 = version == 1
                ? try Int64(bitPattern: uint64(at: entry + 8))
                : try Int64(Int32(bitPattern: uint32(at: entry + 4)))
            let rate = try uint32(at: entry + (version == 1 ? 16 : 8))
            if mediaTime == -1 {
                continue
            }
            mediaEdits += 1
            if rate != 0x0001_0000 {
                return false
            }
        }
        return mediaEdits <= 1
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
