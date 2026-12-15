import AppKit
import SpektraEngine

@MainActor
final class RenderPipeline {
    private weak var owner: PhotoSession?
    private let renderer = NativeRenderer()
    private var opening: Task<Void,Never>?
    private var rendering: Task<Void,Never>?
    private var instruments: Task<Void,Never>?
    private var thumbs: Task<Void,Never>?
    private var currentFrame: CGImage?
    private var ready = false
    private(set) var currentGeneration = 0
    private var exact: Bool { UserDefaults.standard.bool(forKey: "exactRendering") }

    init(session: PhotoSession) { owner = session }

    func open() {
        guard let session = owner else { return }
        opening?.cancel()
        rendering?.cancel()
        instruments?.cancel(); instruments = nil
        thumbs?.cancel()
        ready = false
        currentFrame = nil
        currentGeneration += 1
        session.renderStatus = .developing
        let source = session.sourceSettings, url = session.fileURL
        opening = Task { [weak self, weak session, renderer] in
            do {
                let result = try await renderer.open(url, source: source)
                guard !Task.isCancelled, let self, let session else { return }
                session.original = NSImage(frameImage: result.original)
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

    func adjustmentsChanged(sourceChanged: Bool = false) {
        if sourceChanged { open(); return }
        guard ready, let session = owner else { return }
        rendering?.cancel()
        instruments?.cancel(); instruments = nil
        thumbs?.cancel()
        currentGeneration += 1
        let id = currentGeneration
        currentFrame = nil
        session.detailTiles = [:]
        session.renderStatus = .refining
        var look = session.adjustments.look
        look.camera.compensationEV = session.displayedExposure
        let quality = exact
        rendering = Task { [weak self, weak session, renderer] in
            do {
                let live = try await renderer.render(look, pass: .live, exact: quality)
                guard !Task.isCancelled, let session, self?.currentGeneration == id else { return }
                session.show(live, refined: false)
                try await Task.sleep(for: .milliseconds(130))
                let frame = try await renderer.render(look, pass: .full, exact: quality)
                guard !Task.isCancelled, let self, currentGeneration == id else { return }
                currentFrame = frame
                session.show(frame, refined: true)
                session.renderStatus = .idle
                session.engineError = nil
                refreshLoupesNow()
                session.filmCurves = try await renderer.curves(look)
                try Task.checkCancellation()
                scheduleThumbnails(look)
            } catch {
                guard !Task.isCancelled else { return }
                session?.engineError = error.localizedDescription
                session?.renderStatus = .idle
            }
        }
    }

    func liveExposureChanged() { adjustmentsChanged() }
    func viewportChanged() { if owner?.loupeCenter == nil { loupeChanged() } }
    func loupeChanged() { refreshLoupesNow() }

    func refreshLoupesNow() {
        guard let session = owner, let image = currentFrame else { return }
        let turns = session.sourceSettings.quarterTurns
        let id = currentGeneration
        func crop(_ center: CGPoint, _ scale: CGFloat) -> LoupeImage? {
            let view = session.loupeViewSize
            let w = min(image.width, max(1,Int((turns%2 == 0 ? view.width : view.height)*scale)))
            let h = min(image.height, max(1,Int((turns%2 == 0 ? view.height : view.width)*scale)))
            let x = min(image.width-w, max(0,Int(center.x*CGFloat(image.width))-w/2))
            let y = min(image.height-h, max(0,Int(center.y*CGFloat(image.height))-h/2))
            let rect = CGRect(x:x,y:y,width:w,height:h)
            guard let pixels = image.cropping(to: rect) else { return nil }
            let relative = rect.applying(.init(scaleX: 1/CGFloat(image.width), y: 1/CGFloat(image.height)))
            return LoupeImage(image: pixels.rotated(quarterTurns: turns) ?? pixels, rect: relative, generation:id)
        }
        let middle = CGPoint(x: 0.5,y: 0.5)
        if session.wantsHalationLoupe {
            let spots = session.highlights
            session.halationLoupe = crop(spots.isEmpty ? middle : spots[session.highlightIndex % spots.count], 2)
        }
        if session.wantsLoupe {
            let center = session.loupeCenter ?? session.viewport.map { CGPoint(x:$0.rect.midX,y:$0.rect.midY) } ?? middle
            session.loupe = crop(center, loupeOverscan * (session.loupeMagnification == 2 ? 1 : 2))
            let width = Int(session.loupeViewSize.width)
            if session.grainStrips?.generation == id && session.grainStrips?.size.width == width { return }
            guard instruments == nil else { return }
            let look = session.adjustments.look, quality = exact
            instruments = Task { [weak self, weak session, renderer] in
                defer { if self?.currentGeneration == id { self?.instruments = nil } }
                do {
                    let strips = try await renderer.strips(look,width:width,generation:id,exact:quality)
                    guard !Task.isCancelled, self?.currentGeneration == id else { return }
                    session?.grainStrips = strips
                } catch { if !Task.isCancelled { session?.engineError = error.localizedDescription } }
            }
        }
    }

    private func scheduleThumbnails(_ base: Look) {
        guard let session = owner else { return }
        let catalog = session.catalog
        thumbs = Task(priority: .utility) { [weak session, renderer] in
            for stock in catalog.films + catalog.papers {
                guard !Task.isCancelled, session != nil else { return }
                let film = catalog.film(stock.id) != nil
                var look = base
                if film {
                    look.film.stock = stock.id
                    if let target = stock.targetPrint, catalog.paper(target) != nil { look.print.paper = target }
                } else {
                    look.print.paper = stock.id
                    look.scan.scansNegative = false
                    if catalog.film(look.film.stock)?.isSlide == true { look.film.stock = "kodak_portra_400" }
                }
                do {
                    let image = try await renderer.render(look, pass: .thumbnail, exact: false)
                    guard !Task.isCancelled else { return }
                    session?.setThumbnail(NSImage(frameImage: image), key: (film ? "film:" : "paper:") + stock.id)
                } catch { if !Task.isCancelled { session?.engineError = error.localizedDescription } }
            }
        }
    }

    func export(to url: URL, format: ExportFormat, colorSpace: ColorSpaceOption, linear: Bool, copyMetadata: Bool,
                metadataSource: URL?, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> URL {
        guard let session = owner else { throw PipelineError.invalid("The photo is closed.") }
        try await renderer.export(url, input: session.fileURL, edits: session.adjustments, exact: exact, format: format,
                                  space: colorSpace, linear: linear, metadata: copyMetadata ? metadataSource ?? session.fileURL : nil,
                                  progress: progress)
        return url
    }
}

extension NSImage {
    convenience init(frameImage image: CGImage) {
        self.init(cgImage: image, size: NSSize(width:image.width,height:image.height))
    }
}

extension CGImage {
    /// The image turned clockwise by quarter turns, as the canvas shows it.
    func rotated(quarterTurns: Int) -> CGImage? {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return self }
        let swaps = turns % 2 == 1
        let width = swaps ? height : self.width, height = swaps ? self.width : self.height
        guard let space = colorSpace,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | (bitsPerComponent == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)) else { return nil }
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -CGFloat(turns) * .pi / 2)
        context.draw(self, in: CGRect(x: -CGFloat(self.width) / 2, y: -CGFloat(self.height) / 2,
                                      width: CGFloat(self.width), height: CGFloat(self.height)))
        return context.makeImage()
    }
}
