import SpektraEngine
import IOSurface
import AppKit
import SwiftUI
import Observation

/// State of one open photo window.
@MainActor
@Observable
final class PhotoSession {
    let catalog: Catalog
    let fileURL: URL
    let isLightroomSession: Bool
    var lightroomTarget: URL?
    let isRaw: Bool

    // The settings, stored in slices observed separately: a view reads only the slice it shows,
    // so dragging one setting re-renders that card and the photo, not the whole window.
    var sourceSettings = SourceSettings() { didSet { sliceChanged(oldValue != sourceSettings) { $0.source = oldValue } } }
    var cameraSettings = CameraSettings() { didSet { sliceChanged(oldValue != cameraSettings) { $0.look.camera = oldValue } } }
    var filmStock = FilmSettings().stock { didSet { sliceChanged(oldValue != filmStock) { $0.look.film.stock = oldValue } } }
    var filmTone = FilmTone() { didSet { sliceChanged(oldValue != filmTone) { $0.look.film.gamma = oldValue.gamma; $0.look.film.channelOrder = oldValue.channelOrder } } }
    var filmGrain = FilmSettings.Grain() { didSet { sliceChanged(oldValue != filmGrain) { $0.look.film.grain = oldValue } } }
    var filmHalation = FilmSettings.Halation() { didSet { sliceChanged(oldValue != filmHalation) { $0.look.film.halation = oldValue } } }
    var filmCouplers = FilmSettings.Couplers() { didSet { sliceChanged(oldValue != filmCouplers) { $0.look.film.couplers = oldValue } } }
    var printSettings = PrintSettings() { didSet { sliceChanged(oldValue != printSettings) { $0.look.print = oldValue } } }
    var scanSettings = ScanSettings() { didSet { sliceChanged(oldValue != scanSettings) { $0.look.scan = oldValue } } }

    struct FilmTone: Equatable {
        var gamma = FilmSettings().gamma
        var channelOrder = FilmSettings().channelOrder
    }

    /// All settings together: for the engine, undo, copy and paste. Reading it observes every slice,
    /// so views read slices instead; setting it updates only the slices that differ.
    var adjustments: Adjustments {
        get {
            Adjustments(source: sourceSettings,
                        look: Look(camera: cameraSettings,
                                   film: FilmSettings(stock: filmStock, gamma: filmTone.gamma, grain: filmGrain, halation: filmHalation,
                                                      couplers: filmCouplers, channelOrder: filmTone.channelOrder),
                                   print: printSettings, scan: scanSettings))
        }
        set {
            let old = adjustments
            guard newValue != old else { return }
            isBatching = true
            if newValue.source != sourceSettings { sourceSettings = newValue.source }
            if newValue.look.camera != cameraSettings { cameraSettings = newValue.look.camera }
            if newValue.look.film.stock != filmStock { filmStock = newValue.look.film.stock }
            let tone = FilmTone(gamma: newValue.look.film.gamma, channelOrder: newValue.look.film.channelOrder)
            if tone != filmTone { filmTone = tone }
            if newValue.look.film.grain != filmGrain { filmGrain = newValue.look.film.grain }
            if newValue.look.film.halation != filmHalation { filmHalation = newValue.look.film.halation }
            if newValue.look.film.couplers != filmCouplers { filmCouplers = newValue.look.film.couplers }
            if newValue.look.print != printSettings { printSettings = newValue.look.print }
            if newValue.look.scan != scanSettings { scanSettings = newValue.look.scan }
            isBatching = false
            settingsChanged(from: old)
        }
    }

    @ObservationIgnored private var isBatching = false

    private func sliceChanged(_ changed: Bool, restoringOld: (inout Adjustments) -> Void) {
        guard changed, !isBatching else { return }
        var old = adjustments
        restoringOld(&old)
        settingsChanged(from: old)
    }

    private func settingsChanged(from old: Adjustments) {
        pipeline?.adjustmentsChanged(sourceChanged: sourceSettings.needsDecode(from: old.source))
        if !isRestoring { scheduleCommit() }
    }

    enum RenderStatus { case idle, developing, refining }
    var renderStatus = RenderStatus.idle
    var engineError: String?
    /// True when the canvas shows a render with every spatial effect.
    private(set) var isShowingRefined = false
    @ObservationIgnored private var pipeline: RenderPipeline?

    // Presentation state
    var browserTab: BrowserTab = .films
    var isSplitComparing = false
    var isPeekingOriginal = false
    var compareSplit: Double = 0.5
    var showsBrowser = true
    var showsInspector = true
    var surround = Surround.dark
    var showsPrintBorder = false
    var showsClipping = false
    var expandedGroups: Set<String> = []
    var expandedPanels: Set<String> = ["basic"]
    var tool = Tool.film
    // Canvas zoom: commands go to the canvas, the canvas reports back.
    private(set) var zoomCommand: ZoomCommand?
    private(set) var zoomCommandID = 0
    var zoomPercent: Double = 100
    var isFitting = true
    func zoom(_ command: ZoomCommand) {
        zoomCommand = command
        zoomCommandID += 1
    }
    var isNamingLook = false
    var lensInfo: LensInfo?
    /// What the canvas shows: the visible part of the photo (0...1, unrotated) and pixel density.
    var viewport: Viewport? { didSet { if viewport != oldValue { pipeline?.viewportChanged() } } }
    /// Exact full-resolution tiles shown over the photo when zoomed in, by engine tile key.
    var detailTiles: [String: DetailTile] = [:]
    /// Full-resolution tiles are being rendered for the visible part of the photo.
    var isRenderingDetail = false
    /// The film's characteristic curves and the photo's exposures on them (exposure 0, contrast 1).
    var filmCurves: FilmCurves?
    /// Grain loupe: an exact full-resolution render of a small region.
    var loupe: LoupeImage?
    var isRenderingLoupe = false
    /// Halation loupe: the same, around one of the photo's brightest highlights.
    var halationLoupe: LoupeImage?
    var isRenderingHalationLoupe = false
    var wantsHalationLoupe = false { didSet { if wantsHalationLoupe != oldValue { pipeline?.loupeChanged() } } }
    /// The brightest spots of the photo (normalised, unrotated), brightest first.
    var highlights: [CGPoint] = []
    var highlightIndex = 0 { didSet { if highlightIndex != oldValue { pipeline?.loupeChanged() } } }
    /// This film's real grain: crystal size from fine to coarse, and softness from crisp to soft.
    var grainStrips: GrainStrips?
    /// 2: each image pixel drawn as a point (two screen pixels); 1: as one screen pixel.
    var loupeMagnification = 2 { didSet { if loupeMagnification != oldValue { pipeline?.loupeChanged() } } }
    /// Shown while a grain loupe is on screen; only then is it rendered.
    var wantsLoupe = false { didSet { if wantsLoupe != oldValue { pipeline?.loupeChanged() } } }
    /// Centre of the loupe (normalised, unrotated). nil follows the centre of the canvas.
    var loupeCenter: CGPoint? { didSet { if loupeCenter != oldValue { pipeline?.loupeChanged() } } }
    @ObservationIgnored private(set) var loupeViewSize = CGSize(width: 250, height: 112)

    /// Called while a grain or halation value is dragged.
    func refreshLoupes() { pipeline?.refreshLoupesNow() }

    func setLoupeSize(_ size: CGSize) {
        guard size.width > 8, size.height > 8, size != loupeViewSize else { return }
        loupeViewSize = size
        pipeline?.loupeChanged()
    }

    /// Normalised size of one image pixel in the loupe, unrotated.
    private func loupePixel(_ loupe: LoupeImage) -> CGSize {
        let odd = sourceSettings.quarterTurns % 2 == 1
        let width = CGFloat(odd ? loupe.image.height : loupe.image.width)
        let height = CGFloat(odd ? loupe.image.width : loupe.image.height)
        return CGSize(width: loupe.rect.width / max(width, 1), height: loupe.rect.height / max(height, 1))
    }

    private var loupePointsPerPixel: CGFloat { loupeMagnification == 2 ? 1 : 0.5 }

    /// Where the loupe looks after dragging by a translation (screen points) from a starting centre.
    func loupeTarget(from start: CGPoint, translation: CGSize) -> CGPoint? {
        guard let loupe else { return nil }
        let pixel = loupePixel(loupe)
        // the photo follows the pointer, so the centre moves the other way; undo the display rotation
        var dx = -Double(translation.width / loupePointsPerPixel), dy = -Double(translation.height / loupePointsPerPixel)
        for _ in 0..<(sourceSettings.quarterTurns % 4) { (dx, dy) = (dy, -dx) }
        return CGPoint(x: min(max(start.x + dx * pixel.width, 0), 1), y: min(max(start.y + dy * pixel.height, 0), 1))
    }

    /// The whole-frame render around `target` at the loupe's scale, drawn under the exact
    /// render so that panning past it shows the photo (softer) rather than empty space.
    func loupeUnderlay(target: CGPoint, viewSize: CGSize) -> (image: CGImage, size: CGSize, offset: CGSize)? {
        guard let base = rendered?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let turns = sourceSettings.quarterTurns % 4
        let odd = turns % 2 == 1
        // the photo's full resolution, unrotated
        let full: CGSize
        if let loupe {
            let pixel = loupePixel(loupe)
            full = CGSize(width: 1 / pixel.width, height: 1 / pixel.height)
        } else if let width = info.pixelWidth, let height = info.pixelHeight {
            full = (width > height) == (base.width > base.height) ? CGSize(width: width, height: height) : CGSize(width: height, height: width)
        } else {
            return nil
        }
        let scale = CGFloat(base.width) / full.width  // rendered pixels per full-resolution pixel
        let view = CGSize(width: (odd ? viewSize.height : viewSize.width) / loupePointsPerPixel,
                          height: (odd ? viewSize.width : viewSize.height) / loupePointsPerPixel)
        let center = CGPoint(x: target.x * CGFloat(base.width), y: target.y * CGFloat(base.height))
        let crop = CGRect(x: center.x - view.width * scale, y: center.y - view.height * scale,
                          width: view.width * scale * 2, height: view.height * scale * 2)
            .integral.intersection(CGRect(x: 0, y: 0, width: base.width, height: base.height))
        guard !crop.isEmpty, let piece = base.cropping(to: crop), let turned = piece.rotated(quarterTurns: turns) else { return nil }
        var size = CGSize(width: crop.width / scale * loupePointsPerPixel, height: crop.height / scale * loupePointsPerPixel)
        var dx = Double((crop.midX - center.x) / scale * loupePointsPerPixel), dy = Double((crop.midY - center.y) / scale * loupePointsPerPixel)
        for _ in 0..<turns { (dx, dy) = (-dy, dx) }
        if odd { size = CGSize(width: size.height, height: size.width) }
        return (turned, size, CGSize(width: dx, height: dy))
    }

    /// How far to shift the loupe image so that `target` sits in the middle of the view.
    func loupeOffset(showing target: CGPoint) -> CGSize {
        guard let loupe else { return .zero }
        let pixel = loupePixel(loupe)
        var dx = Double((loupe.rect.midX - target.x) / pixel.width), dy = Double((loupe.rect.midY - target.y) / pixel.height)
        for _ in 0..<(sourceSettings.quarterTurns % 4) { (dx, dy) = (-dy, dx) }
        return CGSize(width: dx * loupePointsPerPixel, height: dy * loupePointsPerPixel)
    }
    var pipelineGeneration: Int { pipeline?.currentGeneration ?? 0 }
    var showsPanel = true
    var filmCategory = StockFamily.colorNegative
    var paperIsCine = false
    var cardExpansion: [String: Bool] = [:]
    var diffusionTab = DiffusionPlace.lens
    var diffusionPart = DiffusionPart.core
    var darkroomTab = DarkroomPart.preflash
    var colorScienceTab = ColorSciencePart.input
    var grainChannel = ChannelChoice.all
    var halationChannel = ChannelChoice.all
    var couplerChannel = ChannelChoice.red

    // Saving
    /// The save or export being written, shown in the title bar.
    var activity: SaveActivity?
    /// The last save or export that failed, shown as an alert.
    var saveFailure: SaveFailure?
    /// Where Save writes a photo that did not come from Lightroom.
    var saveDestination: SaveDestination?
    /// The window showing this photo: sheets attach to it.
    @ObservationIgnored weak var window: NSWindow?

    // Images
    /// The last exact render (grain, halation and every other effect).
    var rendered: NSImage? { didSet { if let image = rendered?.cgImage(forProposedRect: nil, context: nil, hints: nil) { analyse(image) } } }
    /// The live preview while editing: drawn by the GPU straight into a surface the canvas
    /// shows without copying. Cleared when an exact render arrives.
    var previewSurface: IOSurface?
    var previewSize: CGSize?
    var original: NSImage?
    var filmThumbnails: [String: NSImage] = [:]
    var paperThumbnails: [String: NSImage] = [:]
    private(set) var histogram: Histogram?
    let info: ImageInfo

    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var committed = Adjustments()
    @ObservationIgnored private var commitTask: Task<Void, Never>?
    @ObservationIgnored private var isRestoring = false

    init(catalog: Catalog, fileURL: URL, isLightroomSession: Bool, isRaw: Bool) {
        self.catalog = catalog
        self.fileURL = fileURL
        self.isLightroomSession = isLightroomSession
        self.isRaw = isRaw
        self.info = ImageInfo.read(from: fileURL)
        self.pipeline = RenderPipeline(session: self)
    }

    func startRendering() { pipeline?.open() }

    func show(_ image: CGImage, refined: Bool) {
        if !refined { previewFrames += 1 }
        rendered = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        previewSurface = nil
        isShowingRefined = refined
    }

    /// A live preview frame, with a small copy for the histogram.
    /// Preview frames shown so far (for measuring how well the canvas keeps up).
    @ObservationIgnored private(set) var previewFrames = 0

    func showPreview(_ surface: IOSurface, size: CGSize, histogramImage: CGImage?) {
        previewFrames += 1
        previewSurface = surface
        previewSize = size
        isShowingRefined = false
        if let histogramImage { analyse(histogramImage) }
    }

    func setThumbnail(_ image: NSImage, key: String) {
        if key.hasPrefix("film:") { filmThumbnails[String(key.dropFirst(5))] = image }
        if key.hasPrefix("paper:") { paperThumbnails[String(key.dropFirst(6))] = image }
    }

    func export(to url: URL, format: ExportFormat, colorSpace: ColorSpaceOption, linear: Bool, copyMetadata: Bool,
                metadataSource: URL?) async throws {
        guard let pipeline else { throw PipelineError.invalid("The photo isn't ready yet.") }
        try await pipeline.export(to: url, format: format, colorSpace: colorSpace, linear: linear,
                                  copyMetadata: copyMetadata, metadataSource: metadataSource)
    }

    var fileName: String { fileURL.lastPathComponent }
    var film: Stock? { catalog.film(filmStock) }
    var paper: Stock? { catalog.paper(printSettings.paper) }
    var printApplies: Bool { film?.isSlide != true }

    var subtitle: String {
        guard let film else { return "" }
        if film.isSlide { return film.displayName }
        return "\(film.displayName) on \(paper?.shortName ?? "paper")"
    }

    // MARK: choices

    /// Chooses a film. The print paper is the photographer's choice and never changes with it.
    func selectFilm(_ id: String) {
        guard let next = catalog.film(id) else { return }
        adjustments.look.film.stock = id
        filmCategory = next.family
        commitNow(named: "Choose Film")
    }

    func selectPaper(_ id: String) {
        adjustments.look.print.paper = id
        paperIsCine = catalog.paper(id)?.isCine ?? false
        commitNow(named: "Choose Paper")
    }

    func apply(_ look: Look, named name: String) {
        adjustments.look = look
        commitNow(named: name)
    }

    /// Applies a saved look, with its lens correction when it has one.
    func apply(_ saved: SavedLook) {
        adjustments = saved.applied(to: adjustments)
        commitNow(named: "Apply Look")
    }

    /// Whether the photo has exactly this look.
    func shows(_ saved: SavedLook) -> Bool {
        saved.look == adjustments.look && (saved.lens.map { $0 == sourceSettings.lens.correction } ?? true)
    }

    /// The settings a new photo opens with: not an edit, so not undoable, and set before rendering starts.
    func start(with saved: SavedLook) {
        let renderer = pipeline
        pipeline = nil
        restore(saved.applied(to: adjustments))
        pipeline = renderer
    }

    func rotate(clockwise: Bool) {
        adjustments.source.quarterTurns = (adjustments.source.quarterTurns + (clockwise ? 1 : 3)) % 4
        commitNow(named: clockwise ? "Rotate Right" : "Rotate Left")
    }

    func reset<Value>(_ path: WritableKeyPath<Adjustments, Value>, named name: String) {
        adjustments[keyPath: path] = Adjustments()[keyPath: path]
        commitNow(named: name)
    }

    /// Restores the settings a tool owns, keeping the chosen film and paper.
    func reset(tool: Tool) {
        var next = adjustments
        let fresh = Adjustments()
        switch tool {
        case .film:
            let science = next.look.camera
            next.look.camera = fresh.look.camera
            next.look.camera.spectralMethod = science.spectralMethod
            next.look.camera.adaptationWindow = science.adaptationWindow
            next.look.camera.adaptationSurface = science.adaptationSurface
            next.look.camera.spectralBlurNM = science.spectralBlurNM
            next.look.camera.inputGamutOn = science.inputGamutOn
            next.look.camera.inputGamutAlgorithm = science.inputGamutAlgorithm
            next.look.camera.inputGamutKnee = science.inputGamutKnee
            let stock = next.look.film.stock
            let order = next.look.film.channelOrder
            next.look.film = fresh.look.film
            next.look.film.stock = stock
            next.look.film.channelOrder = order
        case .print:
            let paper = next.look.print.paper
            let order = next.look.print.channelOrder
            next.look.print = fresh.look.print
            next.look.print.paper = paper
            next.look.print.channelOrder = order
        case .scan:
            let gamut = (next.look.scan.outputGamut, next.look.scan.outputGamutKnee)
            next.look.scan = fresh.look.scan
            (next.look.scan.outputGamut, next.look.scan.outputGamutKnee) = gamut
        case .develop:
            let turns = next.source.quarterTurns
            next.source = fresh.source
            next.source.quarterTurns = turns
        case .looks:
            return
        case .science:
            next.look.camera.spectralMethod = fresh.look.camera.spectralMethod
            next.look.camera.adaptationWindow = fresh.look.camera.adaptationWindow
            next.look.camera.adaptationSurface = fresh.look.camera.adaptationSurface
            next.look.camera.spectralBlurNM = fresh.look.camera.spectralBlurNM
            next.look.camera.inputGamutOn = fresh.look.camera.inputGamutOn
            next.look.camera.inputGamutAlgorithm = fresh.look.camera.inputGamutAlgorithm
            next.look.camera.inputGamutKnee = fresh.look.camera.inputGamutKnee
            next.look.scan.outputGamut = fresh.look.scan.outputGamut
            next.look.scan.outputGamutKnee = fresh.look.scan.outputGamutKnee
            next.look.film.channelOrder = .rgb
            next.look.print.channelOrder = .rgb
        }
        adjustments = next
        commitNow(named: "Reset \(tool.title)")
    }

    func canReset(tool: Tool) -> Bool {
        PhotoSessionResetProbe(adjustments).differs(for: tool)
    }

    func resetAll() {
        var fresh = Adjustments()
        fresh.look.film.stock = adjustments.look.film.stock
        fresh.look.print.paper = adjustments.look.print.paper
        adjustments = fresh
        commitNow(named: "Reset All Adjustments")
    }

    // MARK: copy and paste

    func copyLook() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let data = try? JSONEncoder().encode(adjustments.look) {
            pasteboard.setData(data, forType: NSPasteboard.PasteboardType(UTType.spektrafilmLook.identifier))
        }
    }

    var canPasteLook: Bool {
        NSPasteboard.general.data(forType: NSPasteboard.PasteboardType(UTType.spektrafilmLook.identifier)) != nil
    }

    func pasteLook() {
        guard let data = NSPasteboard.general.data(forType: NSPasteboard.PasteboardType(UTType.spektrafilmLook.identifier)),
              let look = try? JSONDecoder().decode(Look.self, from: data) else { return }
        apply(look, named: "Paste Settings")
    }

    // MARK: undo

    /// Coalesces continuous edits (a slider drag) into one undo step.
    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.commitNow(named: nil)
        }
    }

    /// Camera exposure while it is being scrubbed. Only the exposure readout, the curve and the
    /// canvas follow it (the GPU applies it); the settings, and with them the rest of the window
    /// and the exact render, take it once when the edit ends.
    var liveExposure: Double?
    var displayedExposure: Double { liveExposure ?? cameraSettings.compensationEV }

    /// The exposure binding for scrubbing controls.
    var exposureBinding: Binding<Double> {
        Binding { [unowned self] in displayedExposure } set: { [unowned self] value in
            if printSettings.followsCamera {
                // the enlarger follows the camera: the exposure changes the print too, so it is baked in
                cameraSettings.compensationEV = value
            } else {
                liveExposure = value
                pipeline?.liveExposureChanged()
            }
        }
    }

    /// The ranges of the one or two values being dragged right now, if a control reported them.
    @ObservationIgnored var dragRanges: [ClosedRange<Double>]?

    func commitNow(named name: String?) {
        dragRanges = nil
        if let live = liveExposure {
            liveExposure = nil
            cameraSettings.compensationEV = live
        }
        commitTask?.cancel()
        guard adjustments != committed else { return }
        let previous = committed
        committed = adjustments
        registerUndo(restoring: previous, name: name ?? actionName(from: previous, to: adjustments))
    }

    private func registerUndo(restoring previous: Adjustments, name: String) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { session in
            MainActor.assumeIsolated {
                let current = session.adjustments
                session.restore(previous)
                session.registerUndo(restoring: current, name: name)
            }
        }
        undoManager.setActionName(name)
    }

    private func restore(_ value: Adjustments) {
        commitTask?.cancel()
        isRestoring = true
        adjustments = value
        committed = value
        isRestoring = false
    }

    private func actionName(from old: Adjustments, to new: Adjustments) -> String {
        if old.source != new.source { return "Change Source Settings" }
        if old.look.camera != new.look.camera { return "Change Camera Settings" }
        if old.look.film != new.look.film { return "Change Film Settings" }
        if old.look.print != new.look.print { return "Change Print Settings" }
        return "Change Scan Settings"
    }

    // MARK: analysis

    private func analyse(_ cgImage: CGImage) {
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Histogram.analyse(cgImage)
            await MainActor.run { self?.histogram = result }
        }
    }
}

import UniformTypeIdentifiers

/// Answers whether a tool's settings differ from their defaults.
private struct PhotoSessionResetProbe {
    let adjustments: Adjustments
    init(_ adjustments: Adjustments) { self.adjustments = adjustments }

    func differs(for tool: Tool) -> Bool {
        let fresh = Adjustments()
        let look = adjustments.look
        switch tool {
        case .film:
            var camera = look.camera, film = look.film
            camera.spectralMethod = fresh.look.camera.spectralMethod
            camera.adaptationWindow = fresh.look.camera.adaptationWindow
            camera.adaptationSurface = fresh.look.camera.adaptationSurface
            camera.spectralBlurNM = fresh.look.camera.spectralBlurNM
            camera.inputGamutOn = fresh.look.camera.inputGamutOn
            camera.inputGamutAlgorithm = fresh.look.camera.inputGamutAlgorithm
            camera.inputGamutKnee = fresh.look.camera.inputGamutKnee
            film.stock = fresh.look.film.stock
            film.channelOrder = fresh.look.film.channelOrder
            return camera != fresh.look.camera || film != fresh.look.film
        case .print:
            var print = look.print
            print.paper = fresh.look.print.paper
            print.channelOrder = fresh.look.print.channelOrder
            return print != fresh.look.print
        case .scan:
            var scan = look.scan
            scan.outputGamut = fresh.look.scan.outputGamut
            scan.outputGamutKnee = fresh.look.scan.outputGamutKnee
            return scan != fresh.look.scan
        case .develop:
            var source = adjustments.source
            source.quarterTurns = 0
            return source != fresh.source
        case .looks:
            return false
        case .science:
            let camera = look.camera
            return camera.spectralMethod != fresh.look.camera.spectralMethod || camera.adaptationWindow != fresh.look.camera.adaptationWindow
                || camera.adaptationSurface != fresh.look.camera.adaptationSurface || camera.spectralBlurNM != fresh.look.camera.spectralBlurNM
                || camera.inputGamutOn != fresh.look.camera.inputGamutOn || camera.inputGamutAlgorithm != fresh.look.camera.inputGamutAlgorithm
                || camera.inputGamutKnee != fresh.look.camera.inputGamutKnee || look.scan.outputGamut != fresh.look.scan.outputGamut
                || look.scan.outputGamutKnee != fresh.look.scan.outputGamutKnee
                || look.film.channelOrder != .rgb || look.print.channelOrder != .rgb
        }
    }
}

struct Viewport: Equatable, Sendable {
    /// Visible part of the photo, normalised and unrotated, top-left origin.
    var rect: CGRect
    /// Screen pixels per full-resolution image pixel.
    var density: Double
    /// Long edge, in pixels, that fills the canvas at fit.
    var fitLongEdge: Int
}

struct DetailTile {
    let key: String
    let image: CGImage
    /// Normalised, unrotated, top-left origin.
    let rect: CGRect
    let generation: Int
}
