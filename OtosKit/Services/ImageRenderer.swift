import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import OSLog
import Synchronization
import UniformTypeIdentifiers

/// Image renderer guide
///
/// The one place a still photo's pixels are made from its original (ADR 0035). A RAW
/// file is developed by `CIRAWFilter` with the newest decoder the file supports — RAW9
/// where Apple offers it, otherwise RAW8 — so the grid, the loupe and every product
/// derived from them show the same rendering; any other still is decoded by Image I/O
/// with its orientation applied. The result is an 8-bit Display P3 bitmap.
///
/// Rendering is blocking CPU and GPU work, so it leaves every actor on named queues
/// (ADR 0032 rule 6). There are two lanes: `background` for enrichment and `interactive`
/// for what the user is looking at, so a backlog of enrichment renders never queues in
/// front of the photo on screen. Each lane develops one RAW at a time — a RAW9
/// development takes about a second, gains nothing from running beside another, and
/// holds 160–340 MB — so the lanes hold at most two at once; the edit pane's renderer and
/// enrichment's default Auto reader (`LiveEditRenderer`) each develop one more on their own
/// queues. Image I/O decodes have their own queue per lane: up to four at once on
/// `background`, where four measured 2.5× the throughput of one and eight no more than four
/// (research 2026-10-31-raw9-speed), and two on `interactive`, for both Compare panes. On
/// `background` they are also admitted by the pixels
/// they decode at (`DecodeBudget`): four HEIC or three 24 MP JPEG previews at once, but one
/// of a 12 MP JPEG, which decodes whole, so a new library's first enrichment does not peak at
/// four whole decodes in flight (research 2026-11-17-first-launch-decodes). Each still's
/// original is decoded by the route its format and size call for (`OriginalRoute`,
/// `DisplayImage.original`; research 2026-11-17-jpeg-decode-routes).
///
/// Every RAW develop logs what set its pace, in one line (`op=render.still`): its wall time
/// (`developMs`) beside the GPU work Core Image reports for it (`gpuMs`, `passes`), the other
/// develops running as it started (`beside`, from `DevelopCensus`) and the kernel's memory
/// pressure then (`systemLevel`, `availablePercent`). Develops beside one cost it 3–23 % on a
/// quiet machine, too little to hold enrichment's for the user's
/// (`docs/research/2026-12-04-raw-develop-contention.md`), so these fields are how a slower
/// develop names its cause.
///
/// The caller has already checked that the original's bytes are local; reading a
/// dataless file here would block on its download.
final nonisolated class ImageRenderer: Sendable {
    /// Which decoder produced a rendering — recorded so a product can say how it was made.
    enum Decoder: String, Sendable {
        case raw9
        case raw8
        /// A RAW file whose camera only an older decoder supports.
        case rawOther
        case imageIO
    }

    struct Rendered: Sendable {
        /// An immutable 8-bit Display P3 bitmap, or an original's decode (`DisplayImage.original`).
        let image: CGImage
        let decoder: Decoder
        /// The original's oriented full-resolution size, for the loupe's 100% document.
        let nativePixelSize: CGSize
        /// `image` as a layer shows it, when its decode already drew it as one (a JPEG's
        /// `wholeDrawn` route); a pane draws any other rendering once (`DisplayImage.shown`).
        let shown: DisplayImage?
        /// How much brighter each part of `image` is in HDR (`HDRLook`, ADR 0087): a RAW's by the
        /// look, an HDR file's by its own; none for an SDR photo.
        /// `image` is the same either way.
        var hdr = RenderedHDR.sdr
        /// The GPU work a RAW's develop took; nil for a still Image I/O decoded.
        var develop: DevelopWork?
    }

    /// The GPU work of one develop, as Core Image reports it (`CIRenderInfo`): how many passes
    /// it ran and how long its kernels took. Beside the develop's wall time it says whether a
    /// slow develop did more GPU work, or waited outside the GPU
    /// (`docs/research/2026-12-04-raw-develop-contention.md`).
    struct DevelopWork: Equatable, Sendable {
        let passes: Int
        let gpuMs: Int
    }

    enum RenderError: Error {
        case unreadable
        case renderFailed
    }

    /// Apple's support for a RAW's camera at the decoder chosen for it could not be fetched
    /// (`CIRAWFilter.downloadResources`): the download failed or did not finish by its
    /// deadline. It is no verdict on the file — the same file develops once the support is
    /// on the Mac — so it is not a `RenderError`, and enrichment paces the row rather than
    /// stamping it undecodable or its source unreadable.
    struct RAWResourcesUnavailable: Error, Equatable, CustomStringConvertible {
        let domain: String
        let code: Int

        var description: String {
            "rawResourcesUnavailable(\(domain) \(code))"
        }
    }

    /// Otos's own part of the decoder: 2 since a still's bytes are decoded as the type its
    /// extension names (`docs/research/2026-11-11-arw-bytes-read-as-tiff.md`). A change to
    /// how Otos hands a still to its decoders that can make an unreadable still readable is
    /// a new revision.
    static let decodeRevision = 2

    /// The decoder a verdict of "cannot decode" is about: Otos's revision and the macOS
    /// build, whose Image I/O and `CIRAWFilter` do the decoding. A still neither could
    /// decode is tried again once either changes (ENR-029).
    static let decoderIdentity = DecodeVerdict.decoder("otos", revision: decodeRevision)

    /// Up to four Image I/O renders at once for enrichment, while the budget holds them.
    static let background = ImageRenderer(lane: "background", qos: .utility, imageDecodes: 4, waiter: .background)
    /// The photos on screen: both Compare panes at once.
    static let interactive = ImageRenderer(lane: "interactive", qos: .userInitiated, imageDecodes: 2, waiter: .user)

    /// No more Image I/O decodes at once, on both lanes together, than four HEIC previews hold
    /// (`DecodeBudget`): three 24 MP JPEG previews, one of a 12 MP JPEG, which decodes whole.
    static let decodeBudget = 4 * 2 * 2560 * 1920 * 4
    /// The one admission both lanes' Image I/O decodes pass (`DecodeBudgetMachine`).
    private static let admission = Admission(DecodeBudgetMachine(budget: decodeBudget))
    /// The renders asked for and not yet rendered, on both lanes: a second ask for one joins it.
    private static let inFlight = Mutex<[RenderKey: InFlightRender]>([:])

    private let lane: String
    private let waiter: DecodeWaiter
    private let rawQueue: OperationQueue
    private let imageQueue: OperationQueue

    private init(lane: String, qos: QualityOfService, imageDecodes: Int, waiter: DecodeWaiter) {
        self.lane = lane
        self.waiter = waiter
        rawQueue = Self.queue("net.melisma.Otos.render.\(lane).raw", qos: qos, width: 1)
        imageQueue = Self.queue("net.melisma.Otos.render.\(lane).image", qos: qos, width: imageDecodes)
    }

    /// The shared decode budget as it is now: what a test reads to see what runs and waits.
    static var decodeBudgetSnapshot: DecodeBudgetMachine {
        admission.machine
    }

    /// How many renders of `url` are asked for and not yet rendered, and how many asks wait on
    /// them: what a test reads to see one decode per photo.
    static func rendersInFlight(of url: URL) -> (renders: Int, asks: Int) {
        let path = url.path(percentEncoded: false)
        return inFlight.withLock { map in
            let renders = map.filter { $0.key.path == path }.map(\.value)
            return (renders.count, renders.reduce(0) { $0 + $1.waiters.count })
        }
    }

    private static func queue(_ name: String, qos: QualityOfService, width: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = name
        queue.qualityOfService = qos
        queue.maxConcurrentOperationCount = width
        return queue
    }

    /// Renders `url` with `recipe` applied so the edited photo's long edge is at most
    /// `longEdge`, or at full size when nil. A cropped photo is developed from a frame
    /// large enough for its crop to reach that size.
    func render(_ url: URL, longEdge: Int?, recipe: EditRecipe = .neutral, forCommand: Bool = false) async throws -> Rendered {
        try await render(url, longEdge: longEdge, recipe: recipe, forCommand: forCommand) { $0 }
    }

    /// Renders `url` as `render(_:longEdge:recipe:)` does and hands the rendering to `finish`
    /// on the lane, inside the render's admission, returning what `finish` makes. What is
    /// made from the pixels — a preview encoded and staged — is made on the lane's queue while
    /// they are held, so the lane bounds it with the decode (`DecodeBudget`) and no actor runs
    /// the encode (ADR 0032 rule 6).
    ///
    /// **One decode per render.** An ask for a render already asked for on either lane — the
    /// pane opening the photo enrichment is rendering, or enrichment reaching the photo on
    /// screen — joins it: the render runs once, and each ask's `finish` runs on the lane, in
    /// the render's admission, with the same pixels. The user joining a background render that
    /// still waits for its turn makes it the user's (`DecodeBudgetMachine.promote`).
    ///
    /// **An ask nobody waits on any more costs nothing.** A cancelled ask leaves its render at
    /// once and hears `CancellationError`; a render whose every ask left before it began is
    /// withdrawn from the budget, or skipped on the queue, before it reads a byte. A render
    /// that began runs to its end, and its pixels go to whoever still waits.
    ///
    /// **The route is the file's.** Its header, read first, names the route that decodes it
    /// (`OriginalRoute`), which is part of the render asked for, so a pane and the lane asking
    /// for the same photo at the same size share one render.
    func render<Product: Sendable>(
        _ url: URL,
        longEdge: Int?,
        recipe: EditRecipe = .neutral,
        forCommand: Bool = false,
        finish: @escaping @Sendable (Rendered) -> Product
    ) async throws -> Product {
        let header = Self.isRAW(url) ? nil : await OriginalHeader.read(url)
        let route = OriginalRoute.of(header, longEdge: longEdge, recipe: recipe)
        let key = RenderKey(url, longEdge: longEdge, recipe: recipe, route: route)
        let ask = Self.nextAsk.withLock { value in
            value &+= 1
            return value
        }
        let user = waiter == .user
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Product, any Error>) in
                let waiter = InFlightRender.Waiter(user: user, command: forCommand) { result in
                    continuation.resume(with: result.map(finish))
                }
                // Decided under the lock `onCancel` takes: a cancellation before this point is
                // seen here, one after it finds the ask waiting and resumes it.
                let joined: Bool? = Self.inFlight.withLock { map in
                    guard !Task.isCancelled else { return nil }
                    if map[key] != nil {
                        map[key]?.waiters[ask] = waiter
                        return true
                    }
                    map[key] = InFlightRender(
                        id: ask,
                        waiters: [ask: waiter],
                        runner: Task.detached(priority: user ? .userInitiated : .utility) {
                            await self.run(key, url: url, header: header, render: ask)
                        }
                    )
                    return false
                }
                switch joined {
                case nil:
                    continuation.resume(throwing: CancellationError())
                case true?:
                    if user {
                        Self.admission.perform(.promote(key))
                    }
                    OtosLog.rendering.debugOperation("render.still", phase: "joined", fields: [
                        "lane": lane, "path": key.path,
                    ])
                case false?:
                    break
                }
            }
        } onCancel: {
            Self.leave(ask, from: key)
        }
    }

    private static let nextAsk = Mutex<UInt64>(0)

    /// A cancelled ask leaves its render and hears `CancellationError`; the last ask to leave a
    /// render that has not begun withdraws it.
    private static func leave(_ ask: UInt64, from key: RenderKey) {
        let left: (waiter: InFlightRender.Waiter, abandoned: Task<Void, Never>?)? = inFlight.withLock { map in
            guard let waiter = map[key]?.waiters.removeValue(forKey: ask) else { return nil }
            guard let render = map[key], render.waiters.isEmpty, !render.began else { return (waiter, nil) }
            map[key] = nil
            return (waiter, render.runner)
        }
        guard let left else { return }
        left.abandoned?.cancel()
        left.waiter.deliver(.failure(CancellationError()))
    }

    /// Returns once no render asked for so far of a file under `folder` is left on either lane:
    /// each has ended, or was withdrawn when its last ask left. A cancelled ask hears so at once
    /// while a render that began runs on, so whoever unmounts the folder's volume waits here.
    static func finishRenders(under folder: String) async {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        let runners = inFlight.withLock { map in
            map.filter { $0.key.path.hasPrefix(prefix) }.map(\.value.runner)
        }
        for runner in runners {
            await runner.value
        }
    }

    /// Whether a render of `url` waits on its lane's queue or runs there: what a test reads to
    /// set up an order on the queue.
    static func isQueued(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        return inFlight.withLock { map in
            map.contains { $0.key.path == path && $0.value.queued }
        }
    }

    /// Whether `render` is still the one asked for `key`, whether the user waits on it, and
    /// whether a command does.
    private static func pending(_ key: RenderKey, render: UInt64) -> (pending: Bool, user: Bool, command: Bool) {
        inFlight.withLock { map in
            guard let current = map[key], current.id == render else { return (false, false, false) }
            return (true, current.wantedByUser, current.wantedByCommand)
        }
    }

    /// The render of `key`, once: admitted by the shared budget (an Image I/O decode; a RAW
    /// lane runs one at a time already), then on this lane's queue, or the interactive lane's
    /// when the user waits on it.
    private func run(_ key: RenderKey, url: URL, header: OriginalHeader?, render: UInt64) async {
        let enqueued = ContinuousClock.now
        let isRAW = Self.isRAW(url)
        var admitted: AdmissionRequest?
        if !isRAW {
            let cost = header.map { DecodeCost.renderBytes($0, longEdge: key.longEdge, route: key.route) } ?? Self.decodeBudget
            let state = Self.pending(key, render: render)
            guard state.pending else { return }
            do {
                admitted = try await Self.admission.admit(
                    DecodeBudgetMachine.Ask(cost: cost, waiter: state.user ? .user : waiter, render: key)
                )
            } catch {
                // Withdrawn: every ask left before its turn came.
                return
            }
        }
        defer {
            if let admitted {
                Self.admission.release(admitted)
            }
        }
        let state = Self.pending(key, render: render)
        guard state.pending else { return }
        let lane = state.user ? Self.interactive : self
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let operation = BlockOperation {
                defer { done.resume() }
                // Begins only for asks still waiting; with none left, nothing is read.
                let begun: Bool = Self.inFlight.withLock { map in
                    guard map[key]?.id == render, map[key]?.waiters.isEmpty == false else { return false }
                    map[key]?.began = true
                    return true
                }
                guard begun else { return }
                let renderAndDeliver = {
                    let result = Self.renderOnQueue(url, key: key, lane: lane, enqueued: enqueued, command: state.command)
                    // Taken out under the lock: an ask arriving after this starts its own render.
                    let waiters = Self.inFlight.withLock { map -> [InFlightRender.Waiter] in
                        let waiters = map[key]?.waiters ?? [:]
                        map[key] = nil
                        return waiters.sorted { $0.key < $1.key }.map(\.value)
                    }
                    for waiter in waiters {
                        waiter.deliver(result)
                    }
                }
                // A RAW's develop is counted while the lane holds it, its pixels' `finish` included.
                if isRAW {
                    DevelopCensus.during(lane.censusKind, renderAndDeliver)
                } else {
                    renderAndDeliver()
                }
            }
            // A command's render goes before every one queued for enrichment, behind only the
            // one running: the lane stays one RAW at a time (ENR-016). Decided as it is queued;
            // a command joining a render already queued leaves its place as it is.
            operation.queuePriority = state.command ? .high : .normal
            (isRAW ? lane.rawQueue : lane.imageQueue).addOperation(operation)
            Self.inFlight.withLock { map in
                if map[key]?.id == render {
                    map[key]?.queued = true
                }
            }
        }
    }

    /// The name a RAW develop on this lane is counted under (`DevelopCensus`).
    private var censusKind: DevelopCensus.Kind {
        waiter == .user ? .interactive : .background
    }

    private static func renderOnQueue(
        _ url: URL,
        key: RenderKey,
        lane renderer: ImageRenderer,
        enqueued: ContinuousClock.Instant,
        command: Bool
    ) -> Result<Rendered, any Error> {
        let start = ContinuousClock.now
        let signpost = OtosSignpost.rendering.beginInterval("ImageRender")
        defer { OtosSignpost.rendering.endInterval("ImageRender", signpost) }
        let lane = renderer.lane
        do {
            let source = try StillSource.read(url)
            // What shares the machine as a RAW's develop starts: the develops beside it and the
            // kernel's memory pressure, read once, here (`DevelopCensus`, `SystemPressure`).
            let beside = isRAW(url) ? DevelopCensus.beside(renderer.censusKind) : nil
            let pressure = isRAW(url) ? SystemPressure.kernelMemory() : nil
            let developStart = ContinuousClock.now
            let rendered = try renderNow(source, longEdge: key.longEdge, recipe: key.recipe, route: key.route)
            // The lane's time splits into reading the original and developing it, so a slow
            // render says whether its source or its decoder set the pace; `queueWaitMs` is the
            // wait for its turn in the budget and its place on the lane. A RAW's develop splits
            // further: `gpuMs` of its kernels over `passes` passes, against `developMs` of wall
            // time, beside the develops and the memory pressure it started with.
            var fields = [
                "lane": lane,
                "decoder": rendered.decoder.rawValue,
                "route": "\(key.route)",
                "hdr": rendered.hdr.isOwed ? "owed" : rendered.hdr.shown.map { "\($0.headroom)" } ?? "none",
                "width": "\(rendered.image.width)",
                "height": "\(rendered.image.height)",
                "bytes": "\(source.data.count)",
                "queueWaitMs": "\(DiagnosticsTiming.milliseconds(from: enqueued, to: start))",
                "command": "\(command)",
                "readMs": "\(DiagnosticsTiming.milliseconds(source.readDuration))",
                "developMs": "\(DiagnosticsTiming.milliseconds(since: developStart))",
                "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
                "path": url.path(percentEncoded: false),
            ]
            if let work = rendered.develop {
                fields["gpuMs"] = "\(work.gpuMs)"
                fields["passes"] = "\(work.passes)"
            }
            if let beside {
                fields["beside"] = beside
                fields.merge(pressure?.logFields ?? ["systemLevel": "unknown"]) { $1 }
            }
            OtosLog.rendering.noticeOperation("render.still", phase: "finish", fields: fields)
            return .success(rendered)
        } catch {
            OtosLog.rendering.errorOperation("render.still", phase: "failed", fields: [
                "lane": lane,
                "decoder": decoderIdentity,
                "path": url.path(percentEncoded: false),
                "error": String(describing: error),
            ])
            return .failure(error)
        }
    }

    /// One render asked for and not yet rendered, and the asks waiting on it, as
    /// `ImageRenderer.inFlight` holds it.
    private nonisolated struct InFlightRender: Sendable {
        struct Waiter: Sendable {
            let user: Bool
            /// A command the person gave waits on it (a RAW's conversion).
            let command: Bool
            /// Runs the ask's `finish` with the result, on the lane, and resumes the ask.
            let deliver: @Sendable (Result<Rendered, any Error>) -> Void
        }

        /// The first ask's number: which render of this key it is.
        let id: UInt64
        var waiters: [UInt64: Waiter]
        /// The task that admits and queues it, cancelled when every ask left before it began.
        let runner: Task<Void, Never>
        var began = false
        /// On its lane's queue, begun or not.
        var queued = false

        var wantedByUser: Bool {
            waiters.values.contains(where: \.user)
        }

        var wantedByCommand: Bool {
            waiters.values.contains(where: \.command)
        }
    }

    /// A still's original, read whole in one timed read before anything decodes it. The
    /// decoders are handed the bytes rather than the file, so every byte a render needs is
    /// read here and the time a render spends waiting on its source is measured apart from
    /// the time it spends developing (`render.still` `readMs` / `developMs`). The bytes are in
    /// a mapped region (`FileBytes.whole`), unmapped when the render lets them go, so a 30 MB
    /// RAW read leaves nothing in the footprint after its render.
    ///
    /// A source carries its file's type, named by its extension, because the bytes alone do
    /// not always name it: a Sony ARW begins as a TIFF, and Image I/O handed only its bytes
    /// reads it as a TIFF with no image in it (`docs/research/2026-11-11-arw-bytes-read-as-tiff.md`).
    /// Every decoder is told the type through this source.
    struct StillSource {
        let url: URL
        let data: Data
        let type: UTType?
        let readDuration: Duration

        static func read(_ url: URL) throws -> StillSource {
            let start = ContinuousClock.now
            let data = try FileBytes.whole(url)
            return StillSource(
                url: url,
                data: data,
                type: UTType(filenameExtension: url.pathExtension),
                readDuration: ContinuousClock.now - start
            )
        }

        /// An Image I/O source over the bytes, told the file's type, that caches nothing.
        func imageSource() -> CGImageSource? {
            var options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let type {
                options[kCGImageSourceTypeIdentifierHint] = type.identifier
            }
            return CGImageSourceCreateWithData(data as CFData, options as CFDictionary)
        }
    }

    static func isRAW(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .rawImage) == true
    }

    private static func renderNow(_ source: StillSource, longEdge: Int?, recipe: EditRecipe, route: OriginalRoute) throws -> Rendered {
        if isRAW(source.url) {
            return try developRAW(source, longEdge: longEdge, recipe: recipe)
        }
        let decoded = try decodeImage(source, outputLongEdge: longEdge, recipe: recipe, route: route)
        guard !recipe.isNeutral else {
            return decoded
        }
        let adjusted = try bitmap(applyingRecipe(recipe, CIImage(cgImage: decoded.image)))
        return Rendered(
            image: adjusted, decoder: decoded.decoder, nativePixelSize: decoded.nativePixelSize, shown: nil,
            hdr: editedGain(
                decoded.hdr, of: CGSize(width: decoded.image.width, height: decoded.image.height), recipe: recipe, edited: adjusted
            )
        )
    }

    // MARK: - HDR (ADR 0087)

    /// What renders gain maps: no intermediates are kept, as each is rendered once.
    private static let gainContext = CIContext(options: [.cacheIntermediates: false])

    /// The gain `make` renders. The picture itself is made already and never waits on its HDR: a
    /// failure is logged, and leaves a photo whose own HDR cannot be read SDR. One of the graphics
    /// processor's says nothing of the photo, so it is asked once more, and then owed.
    static func gain(_ kind: String, _ make: () throws -> GainMap?) -> RenderedHDR {
        let first = attemptedGain(kind, attempt: 1, make)
        return first.isOwed ? attemptedGain(kind, attempt: 2, make) : first
    }

    private static func attemptedGain(_ kind: String, attempt: Int, _ make: () throws -> GainMap?) -> RenderedHDR {
        let start = ContinuousClock.now
        do {
            let gain = try make()
            OtosLog.rendering.debugOperation("render.gain", phase: gain == nil ? "none" : "finish", fields: [
                "kind": kind,
                "width": "\(gain?.width ?? 0)",
                "height": "\(gain?.height ?? 0)",
                "headroom": "\(gain?.headroom ?? 1)",
                "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: start))",
            ])
            return RenderedHDR(gain)
        } catch {
            let notRendered = RenderedHDR.NotRendered(error)
            OtosLog.rendering.errorOperation("render.gain", phase: notRendered == nil ? "failed" : "notRendered", fields: [
                "kind": kind, "attempt": "\(attempt)", "error": String(describing: error),
            ])
            return notRendered.map { RenderedHDR($0) } ?? .sdr
        }
    }

    /// The gain of a RAW developed as `sdr`, by the look (ADR 0094), from `hdr`: the same develop,
    /// edited and framed the same, with its light above white kept.
    static func rawGain(sdr: CGImage, hdr: CIImage, context: CIContext) throws -> GainMap? {
        let placed = hdr.resampled(toWidth: sdr.width, height: sdr.height)
        guard let gain = HDRLook.developed(sdr: CIImage(cgImage: sdr), extended: placed, stops: GainMap.measuredStops) else { return nil }
        return try GainMap.measured(gain, context: context)
    }

    /// The gain an HDR file's own HDR has over `image`, the SDR picture decoded from it: its gain
    /// map applied to that picture at the map's size, or the whole file decoded in HDR.
    ///
    /// The map alone is read for a file with the ISO form of it. It says the same as Core Image's
    /// HDR decode of the whole file, to 0.02 stops at the median, for a quarter of the memory of
    /// a 48 MP HEIC (`docs/research/2026-12-16-iphone-hdr-look.md`); Core Image reads every
    /// maker's encoding of it either way.
    private static func recordedGain(_ still: StillSource, form: OriginalHeader.HDRForm, of image: CGImage) throws -> GainMap? {
        let size = GainMap.size(forWidth: image.width, height: image.height)
        let sdr = CIImage(cgImage: image).resampled(toWidth: size.width, height: size.height)
        let read: CIImage? = switch form {
        case .isoMap:
            CIImage(data: still.data, options: [.auxiliaryHDRGainMap: true, .applyOrientationProperty: true])
                .map { sdr.applyingGainMap($0) }
        case .whole:
            CIImage(data: still.data, options: [.expandToHDR: true, .applyOrientationProperty: true])
                .map { $0.resampled(toWidth: size.width, height: size.height) }
        }
        guard let hdr = read else { throw RenderError.unreadable }
        // Core Image names no headroom for a float file, whose light can be anything.
        let headroom = hdr.contentHeadroom > 1 ? hdr.contentHeadroom : HDRLook.headroom
        guard let gain = HDRLook.recorded(sdr: sdr, hdr: hdr, headroom: headroom) else { return nil }
        return try GainMap.rendered(gain, forWidth: image.width, height: image.height, headroom: headroom, context: gainContext)
    }

    /// An HDR file's `gain` for the photo as `recipe` edited it: moved, turned and cropped with
    /// the photo, and otherwise as the file says, as an edit in iPhone's Photos keeps it.
    static func editedGain(_ hdr: RenderedHDR, of decoded: CGSize, recipe: EditRecipe, edited: CGImage) -> RenderedHDR {
        guard let gain = hdr.shown, recipe.hasGeometry else { return hdr }
        return self.gain("edited") {
            let placed = applyingGeometry(recipe, gain.image(overWidth: Int(decoded.width), height: Int(decoded.height)))
            return try GainMap.rendered(
                placed, forWidth: edited.width, height: edited.height, headroom: gain.headroom, context: gainContext
            )
        }
    }

    /// `hdr` with its map at most half the width and height of `image`, the picture it lights; one
    /// that small already is left as it is.
    static func halvedGain(_ hdr: RenderedHDR, of image: CGImage) -> RenderedHDR {
        let half = GainMap.size(forWidth: image.width, height: image.height)
        guard let gain = hdr.shown, gain.width > half.width || gain.height > half.height else { return hdr }
        return self.gain("halved") {
            try GainMap.rendered(
                gain.image(overWidth: image.width, height: image.height), forWidth: image.width, height: image.height,
                headroom: gain.headroom, context: gainContext
            )
        }
    }

    /// A RAW opened for development, with its oriented full-resolution size: its sensor
    /// size, turned when its orientation (5–8) rotates it a quarter.
    ///
    /// The size is read once, when the filter is made, and never from the filter again:
    /// under RAW9 `CIRAWFilter.nativeSize` changes once a scale factor is set — a
    /// 6192 × 4128 ARW then reads 3302 × 1844, and 3096 × 2064 after a render (research
    /// 2026-10-26). A scale factor computed from those developed the photo at up to twice
    /// the size asked for, and every change of scale between two renders is a fresh
    /// development of seconds.
    struct OpenedRAW {
        let filter: CIRAWFilter
        let decoder: Decoder
        let nativeSize: CGSize
    }

    /// The scale factor that develops a RAW of `nativeSize` so the edited photo's long edge
    /// is at most `outputLongEdge`: a crop keeps a fraction of the frame, so the frame is
    /// developed that much larger, never beyond full resolution.
    static func rawScaleFactor(nativeSize native: CGSize, outputLongEdge: Int?, recipe: EditRecipe) -> Float {
        let nativeLongEdge = max(native.width, native.height)
        guard let outputLongEdge, nativeLongEdge > 0 else {
            return 1
        }
        let fraction = recipe.cropLongEdgeFraction(ofOriginal: native)
        return Float(min(1, Double(outputLongEdge) / (Double(nativeLongEdge) * fraction)))
    }

    /// Opens a RAW for development with the newest decoder the file supports, scaled for
    /// an edited long edge of at most `outputLongEdge`, once Apple's support for its camera
    /// at that decoder is on the Mac (`fetchResources`).
    ///
    /// Blocks its thread while the support downloads: it runs on a render lane's queue or
    /// the live edit renderer's own, never on a shared executor (ADR 0032 rule 6).
    static func openRAW(
        _ source: StillSource,
        outputLongEdge: Int?,
        recipe: EditRecipe
    ) throws -> OpenedRAW {
        guard let filter = CIRAWFilter(imageData: source.data, identifierHint: source.type?.identifier) else {
            throw RenderError.unreadable
        }
        let sensor = filter.nativeSize
        let nativeSize = filter.orientation.rawValue >= 5 ? CGSize(width: sensor.height, height: sensor.width) : sensor
        let decoder: Decoder
        if filter.supportedDecoderVersions.contains(.version9) {
            filter.decoderVersion = .version9
            decoder = .raw9
        } else if filter.supportedDecoderVersions.contains(.version8) {
            filter.decoderVersion = .version8
            decoder = .raw8
        } else {
            decoder = .rawOther
        }
        let fetchStart = ContinuousClock.now
        do {
            // time: deadline — Apple's asset server may never answer; at the deadline Core
            // Image reports a timeout error, and the render waits for that report.
            try fetchResources { reported in
                _ = filter.downloadResources(timeout: rawResourcesDeadline, completionHandler: reported)
            }
        } catch {
            OtosLog.rendering.errorOperation("render.rawResources", phase: "failed", fields: [
                "decoder": decoder.rawValue,
                "error": String(describing: error),
                "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: fetchStart))",
                "path": source.url.path(percentEncoded: false),
            ])
            throw error
        }
        OtosLog.rendering.debugOperation("render.rawResources", phase: "ready", fields: [
            "decoder": decoder.rawValue,
            "elapsedMs": "\(DiagnosticsTiming.milliseconds(since: fetchStart))",
            "path": source.url.path(percentEncoded: false),
        ])
        filter.scaleFactor = rawScaleFactor(nativeSize: nativeSize, outputLongEdge: outputLongEdge, recipe: recipe)
        return OpenedRAW(filter: filter, decoder: decoder, nativeSize: nativeSize)
    }

    /// How long a RAW's development waits for Apple's support for its camera to download. A
    /// camera's support is one asset of about 1.6 MB (`com_apple_MobileAsset_RawCamera_Camera`,
    /// research 2026-11-22), so a minute is a download that is not coming; the row is paced
    /// and its development tried again.
    static let rawResourcesDeadline: TimeInterval = 60

    /// Waits for Apple's report that what a RAW's decoder needs for its camera is on the Mac.
    /// macOS does not install a camera's RAW support with the OS: it is an on-demand asset,
    /// one per camera, fetched by `CIRAWFilter.downloadResources` for the filter's decoder
    /// version, which reports success at once when it is already present (under 0.5 ms
    /// measured; research 2026-11-22). `download` starts that fetch with the reporter it is
    /// handed; Core Image calls the reporter once, on a queue of its own, so this thread's
    /// wait cannot hold up the report. An error throws `RAWResourcesUnavailable`, classified
    /// by its domain and code.
    static func fetchResources(_ download: (@escaping @Sendable ((any Error)?) -> Void) -> Void) throws {
        // The wait blocks its thread: a render lane's queue, never the cooperative pool.
        CooperativePool.reportIfOnPool(OtosLog.rendering, "render.rawResources")
        let outcome = Mutex<(any Error)??>(nil)
        let reported = DispatchSemaphore(value: 0)
        download { error in
            outcome.withLock { $0 = .some(error) }
            reported.signal()
        }
        reported.wait()
        if case let error?? = outcome.withLock({ $0 }) {
            let failure = error as NSError
            throw RAWResourcesUnavailable(domain: failure.domain, code: failure.code)
        }
    }

    /// The developed image for `recipe`. Exposure is set on the filter, where it acts on
    /// the RAW data; everything after is applied to the developed image. Setting a
    /// property before each read matters: under RAW9 below a 0.5 scale factor a second
    /// read of an unchanged filter returns an image at half the requested size, and any
    /// property change restores it (research 2026-10-24).
    ///
    /// `extendedRange` is how far the highlights are kept above white: 0 for the SDR picture,
    /// `HDRLook.extendedRangeAmount` for what its gain map is made from. The two are the same
    /// below two fifths of white, so an edit moves both alike.
    static func developed(_ filter: CIRAWFilter, recipe: EditRecipe, extendedRange: Float = 0) throws -> CIImage {
        filter.scaleFactor = filter.scaleFactor
        filter.extendedDynamicRangeAmount = extendedRange
        filter.exposure = Float(recipe.exposure)
        if let temperature = recipe.temperature {
            filter.neutralTemperature = Float(temperature)
        }
        if let tint = recipe.tint {
            filter.neutralTint = Float(tint)
        }
        // Detail and Optics act in the RAW pipeline when the decoder supports them; nil
        // leaves the decoder's own amount.
        if let sharpening = recipe.sharpening, filter.isSharpnessSupported {
            filter.sharpnessAmount = Float(sharpening / 100)
        }
        if let noise = recipe.noiseReduction, filter.isLuminanceNoiseReductionSupported {
            filter.luminanceNoiseReductionAmount = Float(noise / 100)
        }
        if let color = recipe.colorNoiseReduction, filter.isColorNoiseReductionSupported {
            filter.colorNoiseReductionAmount = Float(color / 100)
        }
        if let detail = recipe.detail, filter.isDetailSupported {
            filter.detailAmount = Float(detail / 100 * 3)
        }
        if let moire = recipe.moireReduction, filter.isMoireReductionSupported {
            filter.moireReductionAmount = Float(moire / 100)
        }
        if let lens = recipe.lensCorrection, filter.isLensCorrectionSupported {
            filter.isLensCorrectionEnabled = lens
        }
        guard let image = filter.outputImage else {
            throw RenderError.renderFailed
        }
        return applying(recipe, toDevelopedRAW: true, image)
    }

    /// Applies the recipe with the Core Image filters macOS provides (ADR 0036): white
    /// balance first, for a still that is not a RAW (a RAW's is applied in its pipeline), then
    /// highlights and shadows (`LocalContrast`) on the picture's own light, then exposure for a
    /// still that is not a RAW (an HDR picture's keeps its white on its peak, `LuminanceCurve`),
    /// then brightness and black point, contrast (`LuminanceCurve`) and saturation, and vibrance.
    /// A neutral value applies no filter.
    static func applying(_ recipe: EditRecipe, toDevelopedRAW isRAW: Bool, _ image: CIImage) -> CIImage {
        let peak = LocalContrast.peak(of: image)
        // What the primaries are comes before everything done with them, as in Lightroom.
        var output = ColorGradeFilters.calibrated(image, by: recipe.calibration)
        if !isRAW, recipe.temperature != nil || recipe.tint != nil {
            output = relativeWhiteBalance(temperature: recipe.temperature ?? 0, tint: recipe.tint ?? 0, output)
        }
        // Highlights and Shadows are one local tone mapper (ADR 0072) on the picture's own light,
        // before Exposure and the tone controls bend it, as the camera look's local contrast acts
        // on scene light before its curve (ADR 0076); its lift never takes a pixel above the peak.
        output = LocalContrast.applied(shadows: recipe.shadows, highlights: recipe.highlights, peak: peak, to: output)
        if !isRAW, recipe.exposure != 0 {
            if peak > 1 {
                // HDR: the gain keeps the picture's white on its peak (`LuminanceCurve`, ADR 0076).
                output = LuminanceCurve.applied(gainStops: recipe.exposure, slope: 1, peak: peak, to: output)
            } else {
                let exposure = CIFilter.exposureAdjust()
                exposure.inputImage = output
                exposure.ev = Float(recipe.exposure)
                output = exposure.outputImage ?? output
            }
        }
        if !isRAW, let noise = recipe.noiseReduction, noise > 0 {
            // Noise reduction alone: its own sharpening is left to the Sharpening control.
            let reduction = CIFilter.noiseReduction()
            reduction.inputImage = output
            reduction.noiseLevel = Float(noise / 100 * 0.1)
            reduction.sharpness = 0
            output = reduction.outputImage ?? output
        }
        if !isRAW, let sharpening = recipe.sharpening, sharpening > 0 {
            let sharpen = CIFilter.sharpenLuminance()
            sharpen.inputImage = output
            sharpen.sharpness = Float(sharpening / 100)
            output = sharpen.outputImage ?? output
        }
        output = applyingTones(recipe, output)
        // Contrast is a slope about mid grey that keeps black and white (`LuminanceCurve`, #15).
        output = LuminanceCurve.applied(gainStops: 0, slope: LuminanceCurve.slope(contrast: recipe.contrast), peak: peak, to: output)
        output = ColorGradeFilters.curved(output, by: recipe.curve)
        if recipe.saturation != 0 {
            let controls = CIFilter.colorControls()
            controls.inputImage = output
            controls.saturation = Float(1 + recipe.saturation / 100)
            output = controls.outputImage ?? output
        }
        if recipe.vibrance != 0 {
            let vibrance = CIFilter.vibrance()
            vibrance.inputImage = output
            vibrance.amount = Float(recipe.vibrance / 100)
            output = vibrance.outputImage ?? output
        }
        return ColorGradeFilters.mixed(output, by: recipe.colorMixer)
    }

    /// Brightness and Black Point (ADR 0067), as one `CIToneCurve` — the filter Apple's Auto
    /// uses for its tones — after exposure and before contrast, on tones as the eye spaces
    /// them (the sRGB tone curve), so a step reads the same in the shadows as in the
    /// highlights. Black Point moves where black begins up to a tenth of the tone range;
    /// Brightness bends what is left by `t + k·t·(1 − t)`, k = brightness/100, which lifts
    /// or lowers the middle by up to a quarter of the range and keeps black and white
    /// where they are. Values above white (HDR) continue the curve's slope rather than
    /// clip. Neutral values apply nothing.
    static func applyingTones(_ recipe: EditRecipe, _ image: CIImage) -> CIImage {
        guard recipe.brightness != 0 || recipe.blackPoint != 0 else {
            return image
        }
        let black = recipe.blackPoint / 100 * 0.1
        let bend = recipe.brightness / 100
        func point(_ fraction: Double) -> CGPoint {
            CGPoint(x: black + (1 - black) * fraction, y: fraction + bend * fraction * (1 - fraction))
        }
        let encoded = CIFilter.linearToSRGBToneCurve()
        encoded.inputImage = image
        let curve = CIFilter.toneCurve()
        curve.inputImage = encoded.outputImage
        curve.point0 = point(0)
        curve.point1 = point(0.25)
        curve.point2 = point(0.5)
        curve.point3 = point(0.75)
        curve.point4 = point(1)
        curve.extrapolate = true
        let linear = CIFilter.sRGBToneCurveToLinear()
        linear.inputImage = curve.outputImage
        return linear.outputImage ?? image
    }

    /// A still's relative white balance: the image is treated as lit by a neutral one
    /// mired cooler per step of `temperature` (warmer output for a positive value) and
    /// one `CITemperatureAndTint` tint unit per step of `tint` (magenta for positive),
    /// mapped to D65. Measured on a mid gray: ±100 moves it from r/b 0.41/0.67 to 0.56/0.38
    /// (research 2026-10-25, white balance and geometry probes).
    static func relativeWhiteBalance(temperature: Double, tint: Double, _ image: CIImage) -> CIImage {
        let filter = CIFilter.temperatureAndTint()
        filter.inputImage = image
        filter.neutral = CIVector(x: 1_000_000 / (d65Mired - temperature), y: tint)
        filter.targetNeutral = CIVector(x: 1_000_000 / d65Mired, y: 0)
        return filter.outputImage ?? image
    }

    private static let d65Mired = 1_000_000 / 6500.0

    /// The whole recipe applied to an upright image that is not a RAW — a decoded still or
    /// a video's frame (`VideoEditComposition`): adjustments, then geometry, then effects.
    static func applyingRecipe(_ recipe: EditRecipe, _ image: CIImage) -> CIImage {
        applyingEffects(recipe, applyingGeometry(recipe, applying(recipe, toDevelopedRAW: false, image)))
    }

    /// Applies the recipe's geometry (`EditGeometry`) to a developed, oriented image.
    static func applyingGeometry(_ recipe: EditRecipe, _ image: CIImage) -> CIImage {
        guard recipe.hasGeometry else {
            return image
        }
        let developed = atOrigin(image)
        let geometry = EditGeometry(recipe: recipe, developedSize: developed.extent.size)
        let frame = CGRect(origin: .zero, size: geometry.frameSize)
        // The edge is clamped before the transform so straightening samples the photo's
        // own edge pixels at the frame's border instead of transparency.
        let placed = developed.clampedToExtent().transformed(by: geometry.transform)
        return atOrigin(placed.cropped(to: geometry.cropRect.integral.intersection(frame)))
    }

    /// Applies the recipe's Effects to the edited, cropped photo: a vignette that follows
    /// the photo's shape. The photo is scaled to a square, `CIVignetteEffect` (a circle) is
    /// applied about its center, and it is scaled back, so the vignette is an ellipse fitted
    /// to the frame, as Lightroom's post-crop vignette is.
    static func applyingEffects(_ recipe: EditRecipe, _ image: CIImage) -> CIImage {
        guard recipe.vignette != 0, image.extent.width > 0, image.extent.height > 0 else {
            return image
        }
        let photo = atOrigin(image)
        let size = photo.extent.size
        let squeeze = size.height / size.width
        let square = photo.transformed(by: CGAffineTransform(scaleX: squeeze, y: 1))
        let side = size.height
        let vignette = CIFilter.vignetteEffect()
        vignette.inputImage = square
        vignette.center = CGPoint(x: side / 2, y: side / 2)
        // Midpoint 0…100 moves the start from a quarter to the whole of the half-diagonal.
        vignette.radius = Float(side / 2 * 2.0.squareRoot() * (0.25 + 0.75 * recipe.vignetteMidpoint / 100))
        vignette.falloff = Float(0.05 + 0.95 * recipe.vignetteFeather / 100)
        // Negative darkens the corners in Lightroom; positive intensity darkens in Core Image.
        vignette.intensity = Float(-recipe.vignette / 100)
        let applied = vignette.outputImage ?? square
        return applied
            .transformed(by: CGAffineTransform(scaleX: 1 / squeeze, y: 1))
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    private static func atOrigin(_ image: CIImage) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    private static func developRAW(_ source: StillSource, longEdge: Int?, recipe: EditRecipe) throws -> Rendered {
        let opened = try openRAW(source, outputLongEdge: longEdge, recipe: recipe)
        let image = try applyingEffects(recipe, applyingGeometry(recipe, developed(opened.filter, recipe: recipe)))
        let (bitmap, work) = try measuredBitmap(image)
        let hdr = gain("developed") {
            let extended = try applyingEffects(
                recipe, applyingGeometry(recipe, developed(opened.filter, recipe: recipe, extendedRange: HDRLook.extendedRangeAmount))
            )
            return try rawGain(sdr: bitmap, hdr: extended, context: gainContext)
        }
        return Rendered(
            image: bitmap, decoder: opened.decoder, nativePixelSize: opened.nativeSize, shown: nil, hdr: hdr, develop: work
        )
    }

    /// Decodes a still that is not a RAW, upright, large enough for the recipe's edited
    /// long edge to reach `outputLongEdge` (the whole original when nil), by `route`, through
    /// the one decode of an original (`DisplayImage.original`). An image in HDR light (HLG, PQ)
    /// is drawn as the SDR picture its preview holds, which its edit starts from and its gain is
    /// over.
    static func decodeImage(_ still: StillSource, outputLongEdge: Int?, recipe: EditRecipe, route: OriginalRoute? = nil) throws -> Rendered {
        guard let source = still.imageSource(), let header = OriginalHeader.read(source, type: still.type) else {
            throw RenderError.unreadable
        }
        // A caller with no route of its own (the edit session's decode) takes the one its
        // header names.
        let route = route ?? OriginalRoute.of(header, longEdge: outputLongEdge, recipe: recipe)
        let decodeLongEdge = header.decodeLongEdge(output: outputLongEdge, recipe: recipe)
        guard var decoded = DisplayImage.original(source, header: header, decodeLongEdge: decodeLongEdge, route: route) else {
            throw RenderError.renderFailed
        }
        if DisplayImage.isHDRLight(decoded.image) {
            guard let drawn = DisplayImage.standardRange(decoded.image) else { throw RenderError.renderFailed }
            decoded = (drawn.cgImage, drawn)
        }
        return Rendered(
            image: decoded.image, decoder: .imageIO, nativePixelSize: header.orientedSize, shown: decoded.drawn,
            hdr: header.hdr.map { form in gain("recorded") { try recordedGain(still, form: form, of: decoded.image) } } ?? .sdr
        )
    }

    /// Renders every pixel into an 8-bit Display P3 bitmap. `createCGImage` may return an
    /// image that renders lazily on first draw; the bitmap makes the work happen here, on
    /// the lane, rather than wherever the image is first drawn.
    static func bitmap(
        _ image: CIImage,
        context: CIContext = CIContext(options: [.cacheIntermediates: false])
    ) throws -> CGImage {
        try measuredBitmap(image, context: context).image
    }

    /// `bitmap(_:context:)`, and the GPU work Core Image reports for the render.
    static func measuredBitmap(
        _ image: CIImage,
        context: CIContext = CIContext(options: [.cacheIntermediates: false])
    ) throws -> (image: CGImage, work: DevelopWork) {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 0, height > 0, let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) else {
            throw RenderError.renderFailed
        }
        let rowBytes = width * 4
        var data = Data(count: rowBytes * height)
        let info = try data.withUnsafeMutableBytes { buffer in
            let destination = CIRenderDestination(
                bitmapData: buffer.baseAddress!, width: width, height: height, bytesPerRow: rowBytes, format: .RGBA8
            )
            destination.colorSpace = colorSpace
            return try context.startTask(toRender: image, from: extent, to: destination, at: .zero).waitUntilCompleted()
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: rowBytes,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else {
            throw RenderError.renderFailed
        }
        return (cgImage, DevelopWork(passes: info.passCount, gpuMs: Int((info.kernelExecutionTime * 1000).rounded())))
    }
}
