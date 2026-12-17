import AppKit
import SpektraEngine

@MainActor
final class RenderPipeline {
    private weak var owner: PhotoSession?
    private let renderer: NativeRenderer
    private var opening: Task<Void,Never>?
    private var rendering: Task<Void,Never>?
    private var draft: Task<Void, Never>?
    private var actualPixelsTask: Task<Void, Never>?
    private var cropPreviewTask: Task<Void, Never>?
    private var pendingDraft: (look: Look, source: SourceSettings, exact: Bool, full: Bool, generation: Int)?
    private var scrubTask: Task<Void, Never>?
    private var pendingPost: PostDevelopSettings?
    private var fullScanKey: NativeRenderer.PostPreviewKey?
    private var thumbs: Task<Void,Never>?
    private var currentFrame: CGImage?
    private var currentFrameIsActualPixels = false
    private var ready = false
    private var nextThumbnail = 0
    private(set) var currentGeneration = 0
    private var exact: Bool { UserDefaults.standard.bool(forKey: "exactRendering") }
    private var alwaysFullResPreview: Bool {
        UserDefaults.standard.object(forKey: "fullResPreview") as? Bool ?? true
    }

    init(session: PhotoSession, allowLightroom: Bool = true, orientation: String = "") {
        owner = session
        renderer = NativeRenderer(allowLightroom: allowLightroom, orientation: orientation)
    }

    private var balanceTask: Task<Void, Never>?
    private var pendingBalance: SourceSettings?

    func previewWhiteBalance(_ source: SourceSettings) {
        guard let session = owner else { return }
        pendingBalance = source
        guard balanceTask == nil else { return }
        rendering?.cancel()
        actualPixelsTask?.cancel()
        cancelDraft()
        thumbs?.cancel()
        thumbs = nil
        let url = session.fileURL, look = session.adjustments.look
        balanceTask = Task(priority: .userInitiated) { [weak self, weak session, renderer] in
            while let self, let value = self.pendingBalance, !Task.isCancelled {
                self.pendingBalance = nil
                if let frame = try? await renderer.whiteBalancePreview(url, source: value, look: look), !Task.isCancelled {
                    session?.show(frame, refined: false)
                }
            }
            if !Task.isCancelled { self?.balanceTask = nil }
        }
    }

    private func stopBalance() {
        balanceTask?.cancel()
        balanceTask = nil
        pendingBalance = nil
    }

    func close() {
        stopBalance()
        endScrub()
        cancelDraft()
        opening?.cancel()
        rendering?.cancel()
        actualPixelsTask?.cancel()
        cropPreviewTask?.cancel()
        thumbs?.cancel()
        owner = nil
    }

    func open() {
        guard let session = owner else { return }
        endScrub()
        fullScanKey = nil
        opening?.cancel()
        rendering?.cancel()
        actualPixelsTask?.cancel()
        actualPixelsTask = nil
        cancelDraft()
        cropPreviewTask?.cancel()
        thumbs?.cancel()
        thumbs = nil
        ready = false
        nextThumbnail = 0
        currentFrame = nil
        currentFrameIsActualPixels = false
        currentGeneration += 1
        session.renderStatus = .developing
        let source = session.sourceSettings, url = session.fileURL
        opening = Task { [weak self, weak session, renderer] in
            do {
                let result = try await renderer.open(url, source: source)
                guard !Task.isCancelled, let self, let session else { return }
                session.fullFrameSize = result.fullSize
                session.original = NSImage(frameImage: result.original)
                session.uncroppedOriginal = NSImage(frameImage: result.uncropped)
                session.uncroppedSize = result.uncroppedSize
                session.loupe = nil
                session.halationLoupe = nil
                session.highlights = result.highlights
                session.highlightIndex = 0
                session.lensInfo = result.lens
                session.engineError = nil
                ready = true
                adjustmentsChanged()
            } catch {
                guard !Task.isCancelled else { return }
                session?.engineError = error.localizedDescription
                session?.renderStatus = .idle
            }
        }
    }

    func reframe() {
        guard ready, let session = owner else { open(); return }
        endScrub()
        fullScanKey = nil
        opening?.cancel()
        rendering?.cancel()
        actualPixelsTask?.cancel()
        actualPixelsTask = nil
        cancelDraft()
        cropPreviewTask?.cancel()
        thumbs?.cancel()
        thumbs = nil
        nextThumbnail = 0
        currentFrame = nil
        currentFrameIsActualPixels = false
        currentGeneration += 1
        let source = session.sourceSettings
        opening = Task { [weak self, weak session, renderer] in
            do {
                let result = try await renderer.reframe(source)
                guard !Task.isCancelled, let self, let session else { return }
                session.fullFrameSize = result.fullSize
                session.original = NSImage(frameImage: result.original)
                session.loupe = nil
                session.halationLoupe = nil
                session.highlights = result.highlights
                session.highlightIndex = 0
                session.engineError = nil
                adjustmentsChanged()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                session?.engineError = error.localizedDescription
                session?.renderStatus = .idle
            }
        }
    }

    func endScrub() {
        scrubTask?.cancel()
        scrubTask = nil
        pendingPost = nil
        owner?.clearPreview()
    }

    func scrubPost(_ post: PostDevelopSettings) {
        guard ready, let session = owner else { return }
        pendingPost = post
        guard scrubTask == nil else { return }
        var look = session.adjustments.look
        look.camera.compensationEV = session.displayedExposure
        let source = session.sourceSettings
        let key = NativeRenderer.PostPreviewKey(look: look, source: source, exact: exact)
        scrubTask = Task(priority: .userInitiated) { [weak self, weak session, renderer] in
            while !Task.isCancelled, let self, let session, var settings = pendingPost {
                pendingPost = nil
                for key in session.bypassedPostKeys { settings.values.removeValue(forKey: key) }
                let displayEdge = session.isFitting && !session.wantsLoupe && !session.wantsHalationLoupe
                    ? session.viewport?.fitLongEdge : nil
                let result = await renderer.scrubPost(settings, scan: key, displayLongEdge: displayEdge)
                guard !Task.isCancelled else { return }
                switch result {
                case .frame(let live):
                    session.showPreview(live)
                case .busy:
                    // Core Animation still owns every surface. Do not enqueue
                    // a full 16-bit CGImage conversion behind the in-flight frames.
                    continue
                case .unavailable:
                    var temporary = look
                    temporary.post = settings
                    let actual = fullScanKey == key
                    if let image = try? await renderer.render(temporary, source: source,
                                                             pass: actual ? .actualPixels : .live, exact: key.exact),
                       !Task.isCancelled {
                        session.show(image, refined: false)
                    }
                }
            }
            if !Task.isCancelled { self?.scrubTask = nil }
        }
    }

    func adjustmentsChanged(sourceChanged: Bool = false, reframeOnly: Bool = false) {
        stopBalance()
        scrubTask?.cancel()
        scrubTask = nil
        pendingPost = nil
        if sourceChanged {
            if reframeOnly { reframe() } else { open() }
            return
        }
        guard ready, let session = owner else { return }
        rendering?.cancel()
        actualPixelsTask?.cancel()
        actualPixelsTask = nil
        currentGeneration += 1
        let id = currentGeneration
        var look = session.adjustments.look
        look.camera.compensationEV = session.displayedExposure
        if !session.bypassedPostKeys.isEmpty {
            for key in session.bypassedPostKeys {
                look.post.values.removeValue(forKey: key)
            }
        }
        let source = session.sourceSettings
        let quality = exact
        let wantsLightroom = look.post.isActive && renderer.usesLightroom
        let key = NativeRenderer.PostPreviewKey(look: look, source: source, exact: quality)
        if look.post.isActive, !wantsLightroom, fullScanKey == key {
            // The 1:1 film scan is resident. Do one full-resolution pass now,
            // coalescing only requests that arrive while the GPU is busy.
            queueDraft(look, source: source, exact: quality, actual: true)
            return
        }
        fullScanKey = nil
        currentFrame = nil
        currentFrameIsActualPixels = false
        session.detailTiles = [:]
        session.renderStatus = .refining
        if look.post.isActive {
            queueDraft(look, source: source, exact: quality, actual: false)
        } else {
            cancelDraft()
        }
        rendering = Task { [weak self, weak session, renderer] in
            do {
                if look.post.isActive {
                    if wantsLightroom {
                        // Only the external Lightroom job waits for the gesture to settle.
                        try await Task.sleep(for: .milliseconds(220))
                    } else {
                        // Cold scan: let the live frame land before starting the expensive film pass.
                        await self?.draft?.value
                        try Task.checkCancellation()
                    }
                } else {
                    let live = try await renderer.render(look, source: source, pass: .live, exact: quality)
                    guard !Task.isCancelled, self?.currentGeneration == id else { return }
                    session?.show(live, refined: false)
                    try await Task.sleep(for: .milliseconds(130))
                }
                let frame: CGImage
                var settledIsActual = false
                if wantsLightroom && LightroomPostRenderer.isReady {
                    // Wait for Lightroom outside the actor so subsequent drags never stall instant preview.
                    let job = try await renderer.submitLightroomFull(look, source: source, exact: quality)
                    let lrImage = try await LightroomPostRenderer.awaitJob(job)
                    try Task.checkCancellation()
                    frame = try await renderer.finishLightroomPicture(lrImage, look: look)
                    session?.lightroomNotice = nil
                } else {
                    // If the full sensor resolution film scan is already cached, render directly at true 1:1 full res on Metal GPU.
                    let directActual = await renderer.hasActualPixelsCache(for: look, source: source, exact: quality)
                    frame = try await renderer.render(look, source: source, pass: directActual ? .actualPixels : .full, exact: quality)
                    settledIsActual = directActual
                    session?.lightroomNotice = (session?.isCatalogPhoto != true && look.post.isActive && PostRenderMode.current == .lightroom && !LightroomPostRenderer.isReady)
                        ? "Lightroom Classic render catalog is not connected. Using Native for preview and export. Open the Spektrafilm Render catalog in Lightroom Classic, or set Renderer to Automatic in Settings."
                        : nil
                }
                guard !Task.isCancelled, let self, let session, currentGeneration == id else { return }
                cancelDraft()
                currentFrame = frame
                currentFrameIsActualPixels = settledIsActual
                if settledIsActual && look.post.isActive { fullScanKey = key }
                session.show(frame, refined: true)
                session.renderStatus = .idle
                session.engineError = nil
                refreshLoupesNow()
                if !look.hasFilm {
                    session.filmCurves = nil
                } else if session.tool == .film || session.filmCurves == nil {
                    session.filmCurves = try await renderer.curves(look, source: source)
                }
                try Task.checkCancellation()
                scheduleThumbnails(look)
                upgradeToActualPixelsIfNeeded()
                // Only a visible crop overlay needs an additional uncropped render.
                if session.isCropping { prepareCropPreview() }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                session?.engineError = error.localizedDescription
                session?.renderStatus = .idle
            }
        }
    }

    private func cancelDraft() {
        draft?.cancel()
        draft = nil
        pendingDraft = nil
    }

    /// Finish each draft and then take the newest request. Repeated slider events cannot starve the canvas.
    private func queueDraft(_ look: Look, source: SourceSettings, exact: Bool, actual: Bool) {
        pendingDraft = (look, source, exact, actual, currentGeneration)
        guard draft == nil else { return }
        draft = Task(priority: .userInitiated) { [weak self, renderer] in
            while !Task.isCancelled, let self, let (look, source, quality, full, id) = pendingDraft {
                pendingDraft = nil
                do {
                    let frame = try await renderer.render(look, source: source,
                                                          pass: full ? .actualPixels : .live, exact: quality)
                    guard !Task.isCancelled, let session = owner else { break }
                    // Never publish a completed draft over a newer settled frame.
                    guard id == currentGeneration || pendingDraft?.full == full else { continue }
                    if full {
                        currentFrame = frame
                        currentFrameIsActualPixels = true
                        session.renderStatus = .idle
                        session.engineError = nil
                        session.lightroomNotice = nil
                    }
                    session.show(frame, refined: full && id == currentGeneration)
                    if full { refreshLoupesNow() }
                } catch {
                    if full, id == currentGeneration, !Task.isCancelled {
                        owner?.engineError = error.localizedDescription
                        owner?.renderStatus = .idle
                    }
                }
            }
            if !Task.isCancelled { self?.draft = nil }
        }
    }

    func liveExposureChanged() { adjustmentsChanged() }
    func viewportChanged() {
        if owner?.loupeCenter == nil { loupeChanged() }
        upgradeToActualPixelsIfNeeded()
    }
    func loupeChanged() {
        refreshLoupesNow()
        upgradeToActualPixelsIfNeeded()
    }

    /// Upgrades the settled preview frame to true 1:1 full sensor resolution on Metal GPU
    /// unconditionally when "Always load full-resolution preview" is enabled, or on zoom / loupe otherwise.
    private func upgradeToActualPixelsIfNeeded() {
        guard ready, let session = owner, currentFrame != nil, !currentFrameIsActualPixels else { return }
        let needsFull = alwaysFullResPreview
            || (!session.isFitting && session.zoomPercent >= 50)
            || session.wantsLoupe || session.wantsHalationLoupe
        guard needsFull else { return }
        guard actualPixelsTask == nil else { return }
        let id = currentGeneration
        var look = session.adjustments.look
        look.camera.compensationEV = session.displayedExposure
        if !session.bypassedPostKeys.isEmpty {
            for key in session.bypassedPostKeys {
                look.post.values.removeValue(forKey: key)
            }
        }
        let source = session.sourceSettings
        let quality = exact
        actualPixelsTask = Task { [weak self, weak session, renderer] in
            defer { if self?.currentGeneration == id { self?.actualPixelsTask = nil } }
            do {
                let frame = try await renderer.render(look, source: source, pass: .actualPixels, exact: quality)
                guard !Task.isCancelled, let self, let session, currentGeneration == id else { return }
                currentFrame = frame
                currentFrameIsActualPixels = true
                if look.post.isActive && !renderer.usesLightroom {
                    fullScanKey = NativeRenderer.PostPreviewKey(look: look, source: source, exact: quality)
                }
                session.show(frame, refined: true)
                refreshLoupesNow()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    func prepareCropPreview() {
        guard ready, let session = owner else { return }
        cropPreviewTask?.cancel()
        var look = session.adjustments.look
        look.camera.compensationEV = session.displayedExposure
        if !session.bypassedPostKeys.isEmpty {
            for key in session.bypassedPostKeys {
                look.post.values.removeValue(forKey: key)
            }
        }
        let source = session.sourceSettings
        let quality = exact
        cropPreviewTask = Task { [weak session, renderer] in
            if let cg = try? await renderer.renderUncroppedPreview(look, source: source, exact: quality),
               !Task.isCancelled {
                session?.cropPreview = NSImage(frameImage: cg)
            }
        }
    }

    func refreshLoupesNow() {
        guard let session = owner, let image = currentFrame else { return }
        let id = currentGeneration
        func crop(_ center: CGPoint, _ scale: CGFloat) -> LoupeImage? {
            let view = session.loupeViewSize
            let w = min(image.width, max(1, Int(view.width * scale)))
            let h = min(image.height, max(1, Int(view.height * scale)))
            let x = min(image.width-w, max(0,Int(center.x*CGFloat(image.width))-w/2))
            let y = min(image.height-h, max(0,Int(center.y*CGFloat(image.height))-h/2))
            let rect = CGRect(x:x,y:y,width:w,height:h)
            guard let pixels = image.cropping(to: rect) else { return nil }
            let relative = rect.applying(.init(scaleX: 1/CGFloat(image.width), y: 1/CGFloat(image.height)))
            return LoupeImage(image: pixels, rect: relative, generation: id)
        }
        let middle = CGPoint(x: 0.5,y: 0.5)
        if session.wantsHalationLoupe {
            let spots = session.highlights
            session.halationLoupe = crop(spots.isEmpty ? middle : spots[session.highlightIndex % spots.count], 2)
        }
        if session.wantsLoupe {
            let center = session.loupeCenter ?? session.viewport.map { CGPoint(x:$0.rect.midX,y:$0.rect.midY) } ?? middle
            session.loupe = crop(center, loupeOverscan * (session.loupeMagnification == 2 ? 1 : 2))
        }
    }

    // The thumbnail and photo passes share the film pipeline. Never submit
    // offscreen stock work while the user is in Develop.
    func toolChanged() {
        guard let session = owner else { return }
        if session.tool != .film && session.tool != .print {
            thumbs?.cancel()
            thumbs = nil
        } else if ready, currentFrame != nil {
            scheduleThumbnails(session.adjustments.look)
        }
    }

    private func scheduleThumbnails(_ base: Look) {
        guard let session = owner, session.tool == .film || session.tool == .print, thumbs == nil else { return }
        let catalog = session.catalog, source = session.sourceSettings
        let stocks = catalog.films + catalog.papers
        guard nextThumbnail < stocks.count else { return }
        let start = nextThumbnail
        thumbs = Task(priority: .utility) { [weak self, weak session, renderer] in
            defer { if !Task.isCancelled { self?.thumbs = nil } }
            for index in start..<stocks.count {
                guard !Task.isCancelled, session != nil else { return }
                let stock = stocks[index]
                let film = catalog.film(stock.id) != nil
                var look = base
                if !look.hasFilm { look.film.stock = FilmSettings().stock }
                if film {
                    look.film.stock = stock.id
                    if let target = stock.targetPrint, catalog.paper(target) != nil { look.print.paper = target }
                } else {
                    look.print.paper = stock.id
                    look.scan.scansNegative = false
                    if catalog.film(look.film.stock)?.isSlide == true { look.film.stock = "kodak_portra_400" }
                }
                do {
                    let image = try await renderer.render(look, source: source, pass: .thumbnail, exact: false)
                    guard !Task.isCancelled else { return }
                    session?.setThumbnail(NSImage(frameImage: image), key: (film ? "film:" : "paper:") + stock.id)
                } catch { if !Task.isCancelled { session?.engineError = error.localizedDescription } }
                guard !Task.isCancelled else { return }
                self?.nextThumbnail = index + 1
            }
        }
    }

    func export(to url: URL, format: ExportFormat, compression: TIFFCompression = .current,
                colorSpace: ColorSpaceOption, linear: Bool, copyMetadata: Bool,
                metadataSource: URL?) async throws {
        guard let session = owner else { throw PipelineError.invalid("The photo is closed.") }
        try await renderer.export(url, input: session.fileURL, edits: session.adjustments, exact: exact,
                                  format: format, compression: compression,
                                  space: colorSpace, linear: linear, metadata: copyMetadata ? metadataSource ?? session.fileURL : nil)
    }
}

extension NSImage {
    convenience init(frameImage image: CGImage) {
        self.init(cgImage: image, size: NSSize(width:image.width,height:image.height))
    }
}
