import AppKit
import CoreImage
import Metal
import SpektraEngine

struct OpenedSource: Sendable {
    let original: CGImage
    let uncropped: CGImage
    let fullSize: CGSize
    let uncroppedSize: CGSize
    let highlights: [CGPoint]
    let lens: LensInfo?
}

/// One serialized Metal context per photo. No image or request crosses a process boundary.
actor NativeRenderer {
    private let allowLightroom: Bool
    private let catalogOrientation: String
    private var openedOrientation = ""
    init(allowLightroom: Bool = true, orientation: String = "") {
        self.allowLightroom = allowLightroom
        catalogOrientation = orientation
    }
    nonisolated var usesLightroom: Bool { allowLightroom && PostRenderMode.current.usesLightroom }

    private var engine: FilmPipeline?
    private var stocks: [String: Profile] = [:]
    private var selection: [String] = []
    private var full: RGBImage?
    private var fullTex: (any MTLTexture)?
    /// Screen-resolution Retina settled proxy (2560px long edge) so interactive Fit-to-Window never blocks on 40MP.
    private var settled: RGBImage?
    private var settledTex: (any MTLTexture)?
    private var preview: RGBImage?
    private var previewTex: (any MTLTexture)?
    private var uncroppedProxy: RGBImage?
    private var small: RGBImage?
    private var decodedLinear: CIImage?
    private var decodedDisplay: CIImage?
    private var cachedLens: LensInfo?
    private var cachedUncropped: CGImage?
    private var cachedUncroppedSize: CGSize = .zero
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var settings: SourceSettings?
    private var openedURL: URL?
    /// The long side of the transformed frame over the decoded photo's: crops magnify the film.
    private var frameFraction = 1.0
    struct PostPreviewKey: Equatable, Sendable {
        let look: Look
        let source: SourceSettings
        let exact: Bool

        init(look: Look, source: SourceSettings, exact: Bool) {
            var scan = look
            scan.post = PostDevelopSettings()
            self.look = scan
            self.source = source
            self.exact = exact
        }
    }
    private var postPreview: (key: PostPreviewKey, image: RGBImage, cacheID: Int)?
    private var postFullCache: (key: PostPreviewKey, image: RGBImage, cacheID: Int)?
    private var postActualCache: (key: PostPreviewKey, image: RGBImage, cacheID: Int)?
    private var cropPostCache: (key: PostPreviewKey, image: RGBImage, cacheID: Int)?
    // NativePostDevelopMetal is shared by all windows. Its input IDs must
    // distinguish same-size scans opened by different renderer actors.
    private func newCacheID() -> Int { Int.random(in: 1...Int.max) }

    private func selected(_ look: Look) throws -> FilmPipeline {
        if engine == nil { engine = try FilmPipeline() }
        let pipe = engine!
        guard look.hasFilm else { return pipe }
        let key = [look.film.stock,look.print.paper,look.film.channelOrder.rawValue,look.print.channelOrder.rawValue]
        if key != selection {
            let names = try Profile.stocks()
            func stock(_ name: String, _ order: ChannelOrder) throws -> Profile {
                guard names.contains(name) else { throw PipelineError.invalid("Unknown stock " + name) }
                if stocks[name] == nil { stocks[name] = try Profile.load(name) }
                let profile = stocks[name]!
                return order == .rgb ? profile : try profile.reorderingDyes(order.channels)
            }
            let film = try stock(look.film.stock, look.film.channelOrder)
            let paper = try stock(look.print.paper, look.print.channelOrder)
            guard film.info.stage == .filming, paper.info.stage == .printing else { throw PipelineError.invalid("Invalid film or paper") }
            pipe.select(film: film, paper: paper)
            selection = key
        }
        return pipe
    }

    /// Visible catalog cells share this renderer. No full-size film buffers or files are produced.
    func catalogPreview(_ photo: LibraryPhoto, edits: Adjustments, edge: Int = 640) throws -> CGImage {
        try Task.checkCancellation()
        let url = photo.url
        let look = edits.look
        let pipe = try selected(look)
        let lens = url.isRawImage && edits.source.lens.enabled ? NativeLens.info(url) : nil
        let decoded = try edits.source.decode(url, lens: lens, gpu: pipe.gpu, forDisplay: !look.hasFilm, previewEdge: Float(edge))
        let embedded = CGImageSourceCreateWithURL(url as CFURL, nil).map(CatalogMetadata.embedded) ?? .up
        let original = CatalogMetadata.oriented(decoded, from: embedded, to: CatalogMetadata.orientation(photo.orientation))
        let framed = edits.source.framed(original)
        let image = RGBImage.scaledDown(framed, maxPixels: edge)
        try Task.checkCancellation()
        let input = RGBImage(rendering: image)
        var parameters = try look.parameters(for: pipe, exact: false, preview: true,
            output: look.post.isActive ? .proPhoto : .displayP3, source: edits.source)
        parameters.camera.filmFormatMm *= max(framed.extent.width, framed.extent.height) / max(original.extent.width, original.extent.height)
        let scan = try pipe.process(input, parameters: parameters, fast: true, digested: true)
        let output = try finishPost(scan, settings: look.post, output: .displayP3, linear: false, pipeline: pipe, draft: true)
        return try pipe.picture(output)
    }

    private var balanceUsesFilm = false
    private var balanceFilter: CIRAWFilter?
    func whiteBalancePreview(_ url: URL, source: SourceSettings, look: Look) throws -> CGImage {
        try Task.checkCancellation()
        if balanceUsesFilm != look.hasFilm {
            balanceUsesFilm = look.hasFilm
            balanceFilter = nil
        }
        guard let raw = balanceFilter ?? CIRAWFilter(imageURL: url) else { throw PipelineError.invalid("Unsupported RAW image") }
        if balanceFilter == nil {
            raw.isDraftModeEnabled = true
            raw.scaleFactor = min(1, 1280 / Float(max(raw.nativeSize.width, raw.nativeSize.height)))
            if raw.isLensCorrectionSupported { raw.isLensCorrectionEnabled = false }
            if look.hasFilm {
                raw.boostAmount = 0
                raw.shadowBias = 0
                raw.baselineExposure = 0
                raw.isGamutMappingEnabled = false
                if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }
            }
            balanceFilter = raw
        }
        raw.neutralTemperature = Float(source.temperature)
        raw.neutralTint = Float((source.tint - 1) * 100)
        guard var image = raw.outputImage else { throw PipelineError.invalid("RAW preview unavailable") }
        let pipe = try selected(look)
        if source.lens.enabled, let cachedLens {
            image = try NativeLens.correct(image, info: cachedLens, settings: source.lens, gpu: pipe.gpu)
        }
        image = source.framed(CatalogMetadata.oriented(image, from: raw.orientation, to: CatalogMetadata.orientation(catalogOrientation)))
        if !look.hasFilm, !look.post.isActive,
           let frame = ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: ColorSpaceOption.displayP3.space) { return frame }
        let p = try parameters(look, pipe, source: source, exact: false, preview: true, output: look.post.isActive ? .proPhoto : .displayP3)
        let scanned = try pipe.process(RGBImage(rendering: image), parameters: p, fast: true, digested: true)
        return try pipe.picture(finishPost(scanned, settings: look.post, output: .displayP3, linear: false, pipeline: pipe, draft: true))
    }

    func open(_ url: URL, source: SourceSettings, orientation: String? = nil) throws -> OpenedSource {
        try Task.checkCancellation()
        let pipe = try selected(Look())
        balanceFilter = nil
        let lens = url.isRawImage ? NativeLens.info(url) : nil
        let code = orientation ?? catalogOrientation
        let target = CatalogMetadata.orientation(code)
        let embedded = target == nil ? .up : CGImageSourceCreateWithURL(url as CFURL, nil).map(CatalogMetadata.embedded) ?? .up
        let decoded = CatalogMetadata.oriented(try source.decode(url, lens: lens, gpu: pipe.gpu), from: embedded, to: target)
        let image = source.framed(decoded)
        try Task.checkCancellation()
        // Keep full 40MP float buffer lazy until Export so RAW open / WB / lens changes never stall for 1s+.
        let settledImg = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 2560))
        let proxy = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 1280))
        let uncroppedSmall = RGBImage(rendering: RGBImage.scaledDown(decoded, maxPixels: 2560))
        let thumb = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 256))
        // Reserve a Metal heap sized to the Retina settled canvas so intermediate textures reuse
        // resident Apple Silicon memory without per-frame kernel page-fault zeroing.
        pipe.gpu.heap = pipe.gpu.reservedMemory(width: settledImg.width, height: settledImg.height, keeping: pipe.gpu.heap)
        // the original as the RAW is normally seen, not the engine's flat linear input
        let shownUncropped = url.isRawImage
            ? CatalogMetadata.oriented(try source.decode(url, lens: lens, gpu: pipe.gpu, forDisplay: true), from: embedded, to: target) : decoded
        let shown = RGBImage.scaledDown(source.framed(shownUncropped), maxPixels: 2560)
        try Task.checkCancellation()
        guard let original = ciContext.createCGImage(shown, from: shown.extent, format: .RGBA8, colorSpace: ColorSpaceOption.displayP3.space)
        else { throw PipelineError.invalid("Could not display the original photo.") }
        let uncroppedCI = RGBImage.scaledDown(shownUncropped, maxPixels: 2048)
        guard let uncropped = ciContext.createCGImage(uncroppedCI, from: uncroppedCI.extent, format: .RGBA8, colorSpace: ColorSpaceOption.displayP3.space)
        else { throw PipelineError.invalid("Could not prepare the uncropped photo.") }
        try Task.checkCancellation()
        full = nil
        fullTex = nil
        settled = settledImg
        settledTex = pipe.uploadInput(settledImg)
        preview = proxy
        previewTex = pipe.uploadInput(proxy)
        uncroppedProxy = uncroppedSmall
        decodedLinear = decoded
        decodedDisplay = shownUncropped
        cachedLens = lens
        cachedUncropped = uncropped
        cachedUncroppedSize = decoded.extent.size
        postPreview = nil
        postFullCache = nil
        postActualCache = nil
        cropPostCache = nil
        small = thumb
        settings = source
        openedURL = url
        openedOrientation = code
        frameFraction = max(image.extent.width, image.extent.height) / max(decoded.extent.width, decoded.extent.height)
        return OpenedSource(original: original, uncropped: uncropped, fullSize: image.extent.size,
                            uncroppedSize: decoded.extent.size, highlights: thumb.brightSpots, lens: lens)
    }

    /// Fast geometric re-framing (rotate, flip, crop, straighten) reusing the already-decoded RAW image.
    func reframe(_ source: SourceSettings) throws -> OpenedSource {
        try Task.checkCancellation()
        guard let decoded = decodedLinear, let shownUncropped = decodedDisplay, let uncropped = cachedUncropped else {
            guard let openedURL else { throw PipelineError.invalid("Open a photo first.") }
            return try open(openedURL, source: source, orientation: openedOrientation)
        }
        let old = settings
        let pureQuarterTurn = old != nil && old?.transform == source.transform && old?.quarterTurns != source.quarterTurns
        let deltaTurns = pureQuarterTurn ? (((source.quarterTurns - (old?.quarterTurns ?? 0)) % 4) + 4) % 4 : 0

        let pipe = try selected(Look())
        let fullExtent: CGSize
        if pureQuarterTurn, let existingSettled = settled, let existingPreview = preview, let existingSmall = small {
            if let existingFull = full {
                let rotFull = existingFull.rotated(quarterTurns: deltaTurns)
                full = rotFull
                fullTex = pipe.uploadInput(rotFull)
                fullExtent = CGSize(width: rotFull.width, height: rotFull.height)
            } else {
                fullTex = nil
                fullExtent = source.framed(decoded).extent.size
            }
            let rotSettled = existingSettled.rotated(quarterTurns: deltaTurns)
            let rotPreview = existingPreview.rotated(quarterTurns: deltaTurns)
            settled = rotSettled
            preview = rotPreview
            settledTex = pipe.uploadInput(rotSettled)
            previewTex = pipe.uploadInput(rotPreview)
            small = existingSmall.rotated(quarterTurns: deltaTurns)
        } else {
            let image = source.framed(decoded)
            fullExtent = image.extent.size
            try Task.checkCancellation()
            let nextSettled = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 2560))
            let nextPreview = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 1280))
            pipe.gpu.heap = pipe.gpu.reservedMemory(width: nextSettled.width, height: nextSettled.height, keeping: pipe.gpu.heap)
            full = nil
            fullTex = nil
            settled = nextSettled
            settledTex = pipe.uploadInput(nextSettled)
            preview = nextPreview
            previewTex = pipe.uploadInput(nextPreview)
            small = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 256))
            frameFraction = max(image.extent.width, image.extent.height) / max(decoded.extent.width, decoded.extent.height)
        }

        let shown = RGBImage.scaledDown(source.framed(shownUncropped), maxPixels: 2560)
        try Task.checkCancellation()
        guard let original = ciContext.createCGImage(shown, from: shown.extent, format: .RGBA8, colorSpace: ColorSpaceOption.displayP3.space)
        else { throw PipelineError.invalid("Could not display the original photo.") }

        postPreview = nil
        postFullCache = nil
        postActualCache = nil
        cropPostCache = nil
        settings = source
        return OpenedSource(original: original, uncropped: uncropped, fullSize: fullExtent,
                            uncroppedSize: cachedUncroppedSize,
                            highlights: small?.brightSpots ?? [], lens: cachedLens)
    }

    enum Pass { case live, full, actualPixels, thumbnail }

    private func ensureFull(pipe: FilmPipeline, source: SourceSettings) throws -> RGBImage {
        if let full { return full }
        guard let decodedLinear else { throw PipelineError.invalid("Open a photo first.") }
        let materialized = RGBImage(rendering: source.framed(decodedLinear))
        pipe.gpu.heap = pipe.gpu.reservedMemory(width: materialized.width, height: materialized.height, keeping: pipe.gpu.heap)
        full = materialized
        fullTex = pipe.uploadInput(materialized)
        return materialized
    }

    /// The engine's parameters for `look` on the open photo, as `source` has it now.
    private func parameters(_ look: Look, _ pipe: FilmPipeline, source: SourceSettings?, exact: Bool, preview: Bool = false,
                            output: ColorSpaceOption = .displayP3, linear: Bool = false) throws -> Parameters {
        var p = try look.parameters(for: pipe, exact: exact, preview: preview, output: output, linear: linear,
                                    source: source ?? settings ?? SourceSettings())
        p.camera.filmFormatMm *= frameFraction
        return p
    }

    // Called only while dragging. Read the existing scan directly without
    // materializing an NSImage, rebuilding film parameters or querying Lightroom.
    enum ScrubResult: Sendable {
        case frame(PostPreviewFrame)
        case unavailable
        case busy
    }

    func scrubPost(_ settings: PostDevelopSettings, scan key: PostPreviewKey, displayLongEdge: Int?) -> ScrubResult {
        guard !Task.isCancelled, let metal = NativePostDevelopMetal.shared else { return .unavailable }
        for cached in [postActualCache, postFullCache, postPreview] {
            guard let cached, cached.key == key else { continue }
            guard let frame = metal.renderDisplayP3Surface(cached.image, settings: settings,
                                                          cacheKey: cached.cacheID, displayLongEdge: displayLongEdge)
            else { return .busy }
            return .frame(frame)
        }
        return .unavailable
    }

    // Film needs a scene-linear RAW. No Film starts from the same camera development as Original.
    private func originalInput(_ source: SourceSettings, pass: Pass) throws -> RGBImage {
        guard let decodedDisplay else { throw PipelineError.invalid("Open a photo first.") }
        let image = source.framed(decodedDisplay)
        let edge = pass == .live ? 1280 : 2560
        return RGBImage(rendering: pass == .actualPixels ? image : RGBImage.scaledDown(image, maxPixels: edge))
    }

    func render(_ look: Look, source: SourceSettings? = nil, pass: Pass, exact: Bool) throws -> CGImage {
        try Task.checkCancellation()
        let activeSource = source ?? settings ?? SourceSettings()
        // A post-only edit neither changes the scan nor needs the film pipeline.
        if pass == .actualPixels, look.post.isActive, let cached = postActualCache,
           cached.key == PostPreviewKey(look: look, source: activeSource, exact: exact),
           !usesLightroom,
           let frame = NativePostDevelopMetal.shared?.renderDisplayP3CGImage(
               cached.image, settings: look.post, bits: 16, cacheKey: cached.cacheID) {
            try Task.checkCancellation()
            return frame
        }
        let pipe = try selected(look)
        let input: RGBImage?
        if !look.hasFilm {
            if !look.post.isActive, let decodedDisplay {
                let image = activeSource.framed(decodedDisplay)
                let display = pass == .actualPixels ? image : RGBImage.scaledDown(image, maxPixels: 2560)
                guard let cg = ciContext.createCGImage(display, from: display.extent, format: pass == .live ? .RGBA8 : .RGBA16,
                                                       colorSpace: ColorSpaceOption.displayP3.space) else {
                    throw PipelineError.invalid("Could not display the original photo.")
                }
                return cg
            }
            // Cached post scans already contain the display-referred source.
            let cache = pass == .actualPixels ? postActualCache : (pass == .live ? postPreview : postFullCache)
            if let cache, cache.key == PostPreviewKey(look: look, source: activeSource, exact: exact) {
                input = cache.image
            } else {
                input = try originalInput(activeSource, pass: pass)
            }
        } else {
            input = switch pass {
            case .live: preview
            case .full: settled ?? full
            case .actualPixels: try ensureFull(pipe: pipe, source: activeSource)
            case .thumbnail: small
            }
        }
        guard let input else { throw PipelineError.invalid("Open a photo first.") }
        let quick = pass == .live || pass == .thumbnail
        // Keep Lightroom passes on the canvas; thumbnails show the film and paper stocks.
        let post = pass == .thumbnail ? PostDevelopSettings() : look.post
        let p = try parameters(look, pipe, source: source, exact: exact, preview: quick,
                               output: post.isActive ? .proPhoto : .displayP3)

        // Direct GPU-to-CGImage zero-round-trip path when Post-Develop is inactive:
        // uses pre-uploaded VRAM input texture and packs straight to CGImage on GPU!
        if !post.isActive, pass != .thumbnail {
            let uploaded: (any MTLTexture)? = switch pass {
            case .live: previewTex
            case .full: settledTex
            case .actualPixels: fullTex
            case .thumbnail: nil
            }
            if let uploaded {
                let cg = try pipe.processToCGImage(
                    uploaded: uploaded,
                    autoExposureSource: input,
                    parameters: p,
                    fast: quick,
                    digested: true,
                    bits: quick ? 8 : 16,
                    colorSpace: ColorSpaceOption.displayP3.space
                )
                try Task.checkCancellation()
                return cg
            }
        }

        let scanned: RGBImage
        var postCacheID = 0
        if post.isActive && pass != .thumbnail {
            let key = PostPreviewKey(look: look, source: activeSource, exact: exact)
            if pass == .live {
                if let postPreview, postPreview.key == key {
                    scanned = postPreview.image
                    postCacheID = postPreview.cacheID
                } else {
                    scanned = try pipe.process(input, parameters: p, fast: quick, digested: true)
                    postCacheID = newCacheID()
                    postPreview = (key, scanned, postCacheID)
                }
            } else if pass == .actualPixels {
                if let postActualCache, postActualCache.key == key {
                    scanned = postActualCache.image
                    postCacheID = postActualCache.cacheID
                } else {
                    scanned = try pipe.process(input, parameters: p, fast: false, digested: true)
                    postCacheID = newCacheID()
                    postActualCache = (key, scanned, postCacheID)
                }
            } else {
                if let postFullCache, postFullCache.key == key {
                    scanned = postFullCache.image
                    postCacheID = postFullCache.cacheID
                } else {
                    scanned = try pipe.process(input, parameters: p, fast: false, digested: true)
                    postCacheID = newCacheID()
                    postFullCache = (key, scanned, postCacheID)
                }
            }
        } else {
            scanned = try pipe.process(input, parameters: p, fast: quick, digested: true)
        }
        // Fast fused Metal+MPS GPU path: skip CPU round-trips and redundant ProPhoto->DisplayP3 copies.
        let useDraftGPU = pass == .live || !usesLightroom || !LightroomPostRenderer.isReady
        if post.isActive && useDraftGPU,
           let metal = NativePostDevelopMetal.shared,
           let directCG = metal.renderDisplayP3CGImage(scanned, settings: post, bits: quick ? 8 : 16, cacheKey: postCacheID) {
            try Task.checkCancellation()
            return directCG
        }
        let out = try finishPost(scanned, settings: post, output: .displayP3, linear: false,
                                 pipeline: pipe, draft: pass == .live || !LightroomPostRenderer.isReady)
        try Task.checkCancellation()
        return try pipe.picture(out, bits: quick ? 8 : 16)
    }

    /// Submits a Retina-resolution Lightroom Classic post-develop job and returns immediately so the
    /// actor stays completely free to serve instant live previews while Lightroom processes.
    func submitLightroomFull(_ look: Look, source: SourceSettings? = nil, exact: Bool) throws -> LightroomPostRenderer.PendingJob {
        try Task.checkCancellation()
        let pipe = try selected(look)
        let input = look.hasFilm ? (settled ?? full) : try originalInput(source ?? settings ?? SourceSettings(), pass: .full)
        guard let target = input else { throw PipelineError.invalid("Open a photo first.") }
        let p = try parameters(look, pipe, source: source, exact: exact, preview: false, output: .proPhoto)
        let key = PostPreviewKey(look: look, source: source ?? settings ?? SourceSettings(), exact: exact)
        let scanned: RGBImage
        if let postFullCache, postFullCache.key == key {
            scanned = postFullCache.image
        } else {
            scanned = try pipe.process(target, parameters: p, fast: false, digested: true)
            let cid = newCacheID()
            postFullCache = (key, scanned, cid)
        }
        return try LightroomPostRenderer.submitJob(scanned, adjustments: look.post.values,
                                                   output: .displayP3, linear: false, pipeline: pipe)
    }

    func finishLightroomPicture(_ rendered: RGBImage, look: Look) throws -> CGImage {
        try Task.checkCancellation()
        let pipe = try selected(look)
        let converted = try LightroomPostRenderer.convertProPhoto(rendered, output: .displayP3,
                                                                  linear: false, pipeline: pipe)
        return try pipe.picture(converted, bits: 16)
    }

    func hasActualPixelsCache(for look: Look, source: SourceSettings, exact: Bool) -> Bool {
        if look.post.isActive {
            let key = PostPreviewKey(look: look, source: source, exact: exact)
            return postActualCache?.key == key
        }
        return full != nil && fullTex != nil
    }

    /// Pre-materializes the full sensor resolution buffer in VRAM off the initial open path so
    /// full-resolution preview upgrades run immediately without CPU decode latency.
    func prewarmFull(source: SourceSettings) throws {
        try Task.checkCancellation()
        guard full == nil else { return }
        let pipe = try selected(Look())
        _ = try ensureFull(pipe: pipe, source: source)
    }

    /// Renders the full uncropped image through the complete film, grain, halation, and post-develop
    /// pipeline so Crop & Straighten always displays the exact rendered look (never raw/un-grained pixels).
    func renderUncroppedPreview(_ look: Look, source: SourceSettings, exact: Bool) throws -> CGImage {
        try Task.checkCancellation()
        let pipe = try selected(look)

        var uncroppedSource = source
        uncroppedSource.transform = SourceSettings.Transform()
        uncroppedSource.quarterTurns = 0
        let input = look.hasFilm ? self.uncroppedProxy : try originalInput(uncroppedSource, pass: .full)
        guard let uncroppedProxy = input else { throw PipelineError.invalid("Open a photo first.") }
        var p = try look.parameters(for: pipe, exact: exact, preview: false,
                                    output: look.post.isActive ? .proPhoto : .displayP3,
                                    linear: false, source: uncroppedSource)
        p.camera.filmFormatMm = look.camera.formatMM
        let scanned: RGBImage
        var postCacheID = 0
        if look.post.isActive {
            let key = PostPreviewKey(look: look, source: uncroppedSource, exact: exact)
            if let cropPostCache, cropPostCache.key == key {
                scanned = cropPostCache.image
                postCacheID = cropPostCache.cacheID
            } else {
                scanned = try pipe.process(uncroppedProxy, parameters: p, fast: false, digested: true)
                postCacheID = newCacheID()
                cropPostCache = (key, scanned, postCacheID)
            }
            if let metal = NativePostDevelopMetal.shared,
               let cg = metal.renderDisplayP3CGImage(scanned, settings: look.post, bits: 8, cacheKey: postCacheID) {
                try Task.checkCancellation()
                return cg
            }
        } else {
            scanned = try pipe.process(uncroppedProxy, parameters: p, fast: false, digested: true)
        }
        let out = try finishPost(scanned, settings: look.post, output: .displayP3, linear: false,
                                 pipeline: pipe, draft: true)
        try Task.checkCancellation()
        return try pipe.picture(out, bits: 8)
    }

    func curves(_ look: Look, source: SourceSettings? = nil) throws -> FilmCurves {
        try Task.checkCancellation()
        let pipe = try selected(look)
        guard let small else { throw PipelineError.invalid("Missing source") }
        var p = try parameters(look, pipe, source: source, exact: true)
        p.camera.exposureCompensationEv = 0
        let raw = try pipe.process(small, parameters: p, collect: "log_e_film", digested: true)
        var bins = Array(repeating: Array(repeating: 0, count: 180), count: 3)
        for (i, x) in raw.pixels.enumerated() where x.isFinite {
            bins[i%3][Int(min(179,max(0,(x+3)*30)))] += 1
        }
        let data = pipe.film.data
        return FilmCurves(logExposure: data.logExposure.map { $0.isFinite ? $0 : nil },
                          density: (0..<3).map { c in data.densityCurves.map { $0[c].isFinite ? $0[c] : nil } },
                          positive: pipe.film.info.type == .positive, histogram: .init(lo: -3, hi: 3, bins: bins))
    }

    func strips(_ look: Look, source: SourceSettings? = nil, width: Int, generation: Int, exact: Bool) throws -> GrainStrips {
        let pipe = try selected(look)
        guard let target = full ?? settled else { throw PipelineError.invalid("Missing source") }
        let w = max(32,width), h = 26
        var p = try parameters(look, pipe, source: source, exact: exact)
        p.workflow.route = "input > film > print > scan"
        p.io.scanFilm = false
        p.camera.filmFormatMm *= Double(w) / Double(max(target.width,target.height))
        p.filmRender.grain.active = true
        p.settings.useEnlargerLut = false
        p.settings.useScannerLut = false
        let input = RGBImage(width: w, height: h, pixels: Array(repeating: 0, count: w*h*3))
        func strip(_ size: Bool) throws -> CGImage {
            var samples = [[Float]]()
            for i in 0...4 {
                try Task.checkCancellation()
                var sample = p
                if size { sample.filmRender.grain.particleAreaUm2 = 0.02 * pow(50, Double(i)/4) }
                else { sample.filmRender.grain.blur = Double(i)/2 }
                samples.append(try pipe.process(input, parameters: sample, inject: "log_e_film", digested: true).pixels)
            }
            var mixed = input.pixels
            for i in mixed.indices {
                let x = 4 * Float(i/3%w) / Float(w-1), left = min(3,Int(x)), t = x - Float(left)
                mixed[i] = samples[left][i]*(1-t) + samples[left+1][i]*t
            }
            return try pipe.picture(RGBImage(width: w,height: h,pixels: mixed))
        }
        let density = try pipe.process(input, parameters: p, inject: "log_e_film", collect: "cmy_film", digested: true)
        var layers = [Float](), rms = [Double](repeating: 0, count: 3)
        for c in [2,1,0] {
            let values = stride(from: c, to: density.pixels.count, by: 3).map { Double(density.pixels[$0]) }
            let mean = values.reduce(0,+) / Double(values.count)
            rms[c] = 1000 * sqrt(values.reduce(0) { $0 + ($1-mean)*($1-mean) } / Double(values.count))
            for d in values {
                let v = Float(0.42 + 3.2*(d-mean))
                for i in 0..<3 { layers.append(i == c ? v*0.28 : v) }
            }
        }
        return try GrainStrips(size: strip(true), softness: strip(false),
                               layers: pipe.picture(RGBImage(width:w,height:h*3,pixels:layers)), rms:rms, generation:generation)
    }

    func export(_ url: URL, input: URL, edits: Adjustments, exact: Bool, format: ExportFormat,
                compression: TIFFCompression = .current,
                space: ColorSpaceOption, linear: Bool, metadata: URL?, orientation: String? = nil) throws {
        if openedURL != input || settings != edits.source || openedOrientation != (orientation ?? catalogOrientation) {
            _ = try open(input, source: edits.source, orientation: orientation)
        }
        let look = edits.look, pipe = try selected(look)
        let full: RGBImage
        if !look.hasFilm {
            full = try originalInput(edits.source, pass: .actualPixels)
        } else if let cached = self.full {
            full = cached
        } else if let decodedLinear {
            full = RGBImage(rendering: edits.source.framed(decodedLinear))
            self.full = full
        } else {
            throw PipelineError.invalid("Missing full-resolution source")
        }
        pipe.gpu.heap = pipe.gpu.reservedMemory(width: full.width, height: full.height, keeping: pipe.gpu.heap)
        let isLinear = format == .exr || (format.supportsLinear && linear)
        let post = look.post
        var p = try parameters(look, pipe, source: edits.source, exact: exact,
                               output: post.isActive ? .proPhoto : space, linear: !post.isActive && isLinear)
        p.io.upscaleFactor = look.hasFilm ? look.scan.resolution.rawValue : 1
        let scanned = try pipe.process(full, parameters: p, digested: true)
        let pixels = try finishPost(scanned, settings: post, output: space, linear: isLinear, pipeline: pipe)
        try Task.checkCancellation()
        try pixels.writePhoto(url, format: format, compression: compression, space: space, linear: isLinear, metadata: metadata, pipeline: pipe)
    }

    private func finishPost(_ scanned: RGBImage, settings: PostDevelopSettings, output: ColorSpaceOption,
                            linear: Bool, pipeline: FilmPipeline, draft: Bool = false) throws -> RGBImage {
        guard settings.isActive else { return scanned }
        // Give the canvas feedback during a gesture. Lightroom renders the settled frame and export.
        if !draft && usesLightroom {
            return try LightroomPostRenderer.render(scanned, adjustments: settings.values, output: output,
                                                    linear: linear, pipeline: pipeline)
        }
        let graded = try NativePostDevelop.render(scanned, settings: settings)
        return try LightroomPostRenderer.convertProPhoto(graded, output: output, linear: linear, pipeline: pipeline)
    }
}

extension FilmPipeline {
    func picture(_ image: RGBImage, bits: Int = 8, space: CGColorSpace = ColorSpaceOption.displayP3.space) throws -> CGImage {
        let texture = gpu.upload(rgb: image.pixels, width: image.width, height: image.height)
        return try gpu.image(of: texture, bits: bits, colorSpace: space)
    }
}

extension RGBImage {
    var brightSpots: [CGPoint] {
        var points = [CGPoint]()
        for _ in 0..<3 {
            var peak = -Float.infinity, point = CGPoint.zero
            for i in 0..<(width*height) {
                let value = pixels[i*3] + 2*pixels[i*3+1] + pixels[i*3+2]
                if value <= peak { continue }
                let p = CGPoint(x: (Double(i%width)+0.5)/Double(width), y: (Double(i/width)+0.5)/Double(height))
                if points.contains(where: { hypot($0.x-p.x,$0.y-p.y) < 0.2 }) { continue }
                peak = value
                point = p
            }
            if peak.isFinite { points.append(point) }
        }
        return points
    }

    /// O(N) clockwise 90° quarter-turn rotation directly in memory (zero RAW re-decode).
    func rotated(quarterTurns: Int) -> RGBImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return self }
        let outW = turns % 2 == 0 ? width : height
        let outH = turns % 2 == 0 ? height : width
        var out = [Float](repeating: 0, count: pixels.count)
        let w = width, h = height
        pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                nonisolated(unsafe) let s = srcBase
                nonisolated(unsafe) let d = dstBase
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w {
                        let dx: Int, dy: Int
                        switch turns {
                        case 1: dx = h - 1 - y; dy = x
                        case 2: dx = w - 1 - x; dy = h - 1 - y
                        default: dx = y; dy = w - 1 - x
                        }
                        let si = (y * w + x) * 3
                        let di = (dy * outW + dx) * 3
                        d[di] = s[si]
                        d[di + 1] = s[si + 1]
                        d[di + 2] = s[si + 2]
                    }
                }
            }
        }
        return RGBImage(width: outW, height: outH, pixels: out)
    }
}
