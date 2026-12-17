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
    let catalogOrientation: String
    @ObservationIgnored private var catalogSave: ((Adjustments) throws -> Void)?
    var isCatalogPhoto: Bool { catalogSave != nil }
    private var hasUnsavedCatalogEdits = false

    func startCatalog(_ edits: Adjustments, save: @escaping (Adjustments) throws -> Void) {
        let renderer = pipeline
        pipeline = nil
        restore(edits)
        catalogSave = save
        pipeline = renderer
    }

    private func persistCatalog() {
        guard let catalogSave else { return }
        do {
            try catalogSave(committed)
            hasUnsavedCatalogEdits = false
        } catch {
            hasUnsavedCatalogEdits = true
            saveFailure = SaveFailure(title: "Couldn’t save catalog edits", message: error.localizedDescription)
        }
    }

    @discardableResult
    func flushCatalog() -> Bool {
        if isCropping { commitCrop() }
        commitNow(named: nil)
        if hasUnsavedCatalogEdits { persistCatalog() }
        return !hasUnsavedCatalogEdits
    }

    func leaveCatalogPhoto() {
        undoManager?.removeAllActions(withTarget: self)
        pipeline?.close()
        histogramTask?.cancel()
    }


    // The settings, stored in slices observed separately: a view reads only the slice it shows,
    // so dragging one setting re-renders that card and the photo, not the whole window.
    var sourceSettings = SourceSettings() { didSet { sliceChanged(oldValue != sourceSettings) { $0.source = oldValue } } }
    var cameraSettings = CameraSettings() { didSet { sliceChanged(oldValue != cameraSettings) { $0.look.camera = oldValue } } }
    var filmStock = FilmSettings().stock { didSet { sliceChanged(oldValue != filmStock) { $0.look.film.stock = oldValue } } }
    var filmTone = FilmTone() { didSet { sliceChanged(oldValue != filmTone) { $0.look.film.chemistry = oldValue.chemistry; $0.look.film.base = oldValue.base; $0.look.film.channelOrder = oldValue.channelOrder } } }
    var filmGrain = FilmSettings.Grain() { didSet { sliceChanged(oldValue != filmGrain) { $0.look.film.grain = oldValue } } }
    var filmHalation = FilmSettings.Halation() { didSet { sliceChanged(oldValue != filmHalation) { $0.look.film.halation = oldValue } } }
    var filmCouplers = FilmSettings.Couplers() { didSet { sliceChanged(oldValue != filmCouplers) { $0.look.film.couplers = oldValue } } }
    var printSettings = PrintSettings() { didSet { sliceChanged(oldValue != printSettings) { $0.look.print = oldValue } } }
    var scanSettings = ScanSettings() { didSet { sliceChanged(oldValue != scanSettings) { $0.look.scan = oldValue } } }
    var postDevelop = PostDevelopSettings() { didSet { sliceChanged(oldValue != postDevelop) { $0.look.post = oldValue } } }

    struct FilmTone: Equatable {
        var chemistry = FilmSettings().chemistry
        var base = FilmSettings().base
        var channelOrder = FilmSettings().channelOrder
    }

    /// All settings together: for the engine, undo, copy and paste. Reading it observes every slice,
    /// so views read slices instead; setting it updates only the slices that differ.
    var adjustments: Adjustments {
        get {
            Adjustments(source: sourceSettings,
                        look: Look(camera: cameraSettings,
                                   film: FilmSettings(stock: filmStock, chemistry: filmTone.chemistry, base: filmTone.base, grain: filmGrain, halation: filmHalation,
                                                      couplers: filmCouplers, channelOrder: filmTone.channelOrder),
                                   print: printSettings, scan: scanSettings, post: postDevelop))
        }
        set {
            let old = adjustments
            guard newValue != old else { return }
            isBatching = true
            if newValue.source != sourceSettings { sourceSettings = newValue.source }
            if newValue.look.camera != cameraSettings { cameraSettings = newValue.look.camera }
            if newValue.look.film.stock != filmStock {
                filmStock = newValue.look.film.stock
                if let film { filmCategory = film.family }
            }
            let tone = FilmTone(chemistry: newValue.look.film.chemistry, base: newValue.look.film.base,
                                channelOrder: newValue.look.film.channelOrder)
            if tone != filmTone { filmTone = tone }
            if newValue.look.film.grain != filmGrain { filmGrain = newValue.look.film.grain }
            if newValue.look.film.halation != filmHalation { filmHalation = newValue.look.film.halation }
            if newValue.look.film.couplers != filmCouplers { filmCouplers = newValue.look.film.couplers }
            if newValue.look.print != printSettings {
                let paperChanged = newValue.look.print.paper != printSettings.paper
                printSettings = newValue.look.print
                if paperChanged, let paper { paperIsCine = paper.isCine }
            }
            if newValue.look.scan != scanSettings { scanSettings = newValue.look.scan }
            if newValue.look.post != postDevelop { postDevelop = newValue.look.post }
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
        if !allows(tool) { tool = .film }
        let rawDecode = sourceSettings.needsRawDecode(from: old.source)
        let reframe = !rawDecode && sourceSettings.needsReframe(from: old.source)
        pipeline?.adjustmentsChanged(sourceChanged: rawDecode || reframe, reframeOnly: reframe)
        if !isRestoring { scheduleCommit() }
    }

    enum RenderStatus { case idle, developing, refining }
    var renderStatus = RenderStatus.idle
    var engineError: String?
    /// Non-fatal status notice (for example when Lightroom Classic is selected but not connected).
    var lightroomNotice: String?
    /// True when the canvas shows a render with every spatial effect.
    private(set) var isShowingRefined = false
    @ObservationIgnored private var pipeline: RenderPipeline?

    // Presentation state
    var browserTab: BrowserTab = .films
    var isSplitComparing = false
    var isPeekingOriginal = false
    var compareSplit: Double = 0.5
    var isCropping = false
    var cropDraft = SourceSettings.Transform()
    var cropDraftQuarterTurns = 0
    var cropAspect = CropAspect.free
    var cropAspectLocked = false
    var cropAspectPortrait = false
    var cropGrid = CropGrid.thirds
    var isStraightening = false
    /// Uncropped film-developed render in source orientation, shown live during Crop & Straighten.
    var cropPreview: NSImage?
    /// Temporarily bypassed post-develop keys while holding a preview eye button (not saved to undo).
    var bypassedPostKeys: Set<String> = [] { didSet { if bypassedPostKeys != oldValue { pipeline?.adjustmentsChanged() } } }
    var showsBrowser = true
    var showsInspector = true
    var surround = Surround.dark
    var showsPrintBorder = false
    var showsShadowClipping = false
    var showsHighlightClipping = false
    var isPeekingShadowClipping = false
    var isPeekingHighlightClipping = false
    var showsShadowClippingOverlay: Bool { showsShadowClipping || isPeekingShadowClipping }
    var showsHighlightClippingOverlay: Bool { showsHighlightClipping || isPeekingHighlightClipping }
    var showsClipping: Bool {
        get { showsShadowClipping || showsHighlightClipping }
        set {
            showsShadowClipping = newValue
            showsHighlightClipping = newValue
        }
    }
    var expandedGroups: Set<String> = []
    var expandedPanels: Set<String> = ["basic"]
    /// Optional inspector cards explicitly revealed by the user via the panel '+' menu.
    var shownModules: Set<String> = []
    var tool = Tool.film { didSet { if tool != oldValue { pipeline?.toolChanged() } } }

    func showsModule(_ id: String, active: Bool) -> Bool {
        active || shownModules.contains(id)
    }

    func toggleModule(_ id: String) {
        if shownModules.contains(id) {
            shownModules.remove(id)
        } else {
            shownModules.insert(id)
            cardExpansion[id] = true
        }
    }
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
    /// What the canvas shows: the visible part of the rendered frame (0...1) and pixel density.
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
    /// The brightest spots in the transformed frame (normalised), brightest first.
    var highlights: [CGPoint] = []
    var highlightIndex = 0 { didSet { if highlightIndex != oldValue { pipeline?.loupeChanged() } } }
    /// 2: each image pixel drawn as a point (two screen pixels); 1: as one screen pixel.
    var loupeMagnification = 2 { didSet { if loupeMagnification != oldValue { pipeline?.loupeChanged() } } }
    /// Shown while a grain loupe is on screen; only then is it rendered.
    var wantsLoupe = false { didSet { if wantsLoupe != oldValue { pipeline?.loupeChanged() } } }
    /// Centre of the loupe in the transformed frame (normalised). nil follows the canvas centre.
    var loupeCenter: CGPoint? { didSet { if loupeCenter != oldValue { pipeline?.loupeChanged() } } }
    @ObservationIgnored private(set) var loupeViewSize = CGSize(width: 250, height: 112)

    /// Called while a grain or halation value is dragged.
    func refreshLoupes() { pipeline?.refreshLoupesNow() }

    func setLoupeSize(_ size: CGSize) {
        guard size.width > 8, size.height > 8, size != loupeViewSize else { return }
        loupeViewSize = size
        pipeline?.loupeChanged()
    }

    /// Normalised size of one image pixel in the loupe.
    private func loupePixel(_ loupe: LoupeImage) -> CGSize {
        CGSize(width: loupe.rect.width / CGFloat(loupe.image.width),
               height: loupe.rect.height / CGFloat(loupe.image.height))
    }

    private var loupePointsPerPixel: CGFloat { loupeMagnification == 2 ? 1 : 0.5 }

    /// Where the loupe looks after dragging by a translation (screen points) from a starting centre.
    func loupeTarget(from start: CGPoint, translation: CGSize) -> CGPoint? {
        guard let loupe else { return nil }
        let pixel = loupePixel(loupe)
        let dx = translation.width * pixel.width / loupePointsPerPixel
        let dy = translation.height * pixel.height / loupePointsPerPixel
        return CGPoint(x: min(max(start.x - dx, 0), 1), y: min(max(start.y - dy, 0), 1))
    }

    /// The whole-frame render around `target` at the loupe's scale, drawn under the exact
    /// render so that panning past it shows the photo (softer) rather than empty space.
    func loupeUnderlay(target: CGPoint, viewSize: CGSize) -> (image: CGImage, size: CGSize, offset: CGSize)? {
        guard let base = rendered?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let full: CGSize
        if let loupe {
            let pixel = loupePixel(loupe)
            full = CGSize(width: 1 / pixel.width, height: 1 / pixel.height)
        } else if let size = original?.size {
            full = size
        } else {
            return nil
        }
        let scale = CGFloat(base.width) / full.width  // rendered pixels per full-resolution pixel
        let view = CGSize(width: viewSize.width / loupePointsPerPixel, height: viewSize.height / loupePointsPerPixel)
        let center = CGPoint(x: target.x * CGFloat(base.width), y: target.y * CGFloat(base.height))
        let crop = CGRect(x: center.x - view.width * scale, y: center.y - view.height * scale,
                          width: view.width * scale * 2, height: view.height * scale * 2)
            .integral.intersection(CGRect(x: 0, y: 0, width: base.width, height: base.height))
        guard !crop.isEmpty, let piece = base.cropping(to: crop) else { return nil }
        let size = CGSize(width: crop.width / scale * loupePointsPerPixel, height: crop.height / scale * loupePointsPerPixel)
        let dx = (crop.midX - center.x) / scale * loupePointsPerPixel
        let dy = (crop.midY - center.y) / scale * loupePointsPerPixel
        return (piece, size, CGSize(width: dx, height: dy))
    }

    /// How far to shift the loupe image so that `target` sits in the middle of the view.
    func loupeOffset(showing target: CGPoint) -> CGSize {
        guard let loupe else { return .zero }
        let pixel = loupePixel(loupe)
        let dx = (loupe.rect.midX - target.x) / pixel.width
        let dy = (loupe.rect.midY - target.y) / pixel.height
        return CGSize(width: dx * loupePointsPerPixel, height: dy * loupePointsPerPixel)
    }
    var pipelineGeneration: Int { pipeline?.currentGeneration ?? 0 }
    var showsPanel = true
    var filmCategory = StockFamily.colorNegative
    var paperIsCine = false
    var cardExpansion: [String: Bool] = (UserDefaults.standard.dictionary(forKey: "cardExpansion") as? [String: Bool]) ?? [:] {
        didSet { UserDefaults.standard.set(cardExpansion, forKey: "cardExpansion") }
    }
    var diffusionTab = DiffusionPlace.lens
    var diffusionPart = DiffusionPart.core
    var darkroomTab = DarkroomPart.preflash
    var colorScienceTab = ColorSciencePart.input
    var grainChannel = ChannelChoice.all
    var halationChannel = ChannelChoice.all
    var couplerChannel = ChannelChoice.red
    var couplerDyeChannel = ChannelChoice.all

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
    @ObservationIgnored weak var previewLayer: CALayer?
    @ObservationIgnored private var postFrame: PostPreviewFrame?
    var previewSurface: IOSurface? { postFrame?.surface }
    var original: NSImage?
    /// Full uncropped display frame in source orientation, for interactive non-destructive cropping.
    var uncroppedOriginal: NSImage?
    /// Decoded full-resolution framed pixel dimensions (used by ZoomableCanvas so 100% zoom is always true 1:1 sensor pixels).
    var fullFrameSize: CGSize?
    /// Decoded size before cropping or turning, for crop aspect presets.
    var uncroppedSize: CGSize?
    var filmThumbnails: [String: NSImage] = [:]
    var paperThumbnails: [String: NSImage] = [:]
    private(set) var histogram: Histogram?
    let info: ImageInfo

    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var committed = Adjustments()
    @ObservationIgnored private var commitTask: Task<Void, Never>?
    @ObservationIgnored private var histogramTask: Task<Void, Never>?
    @ObservationIgnored private var isRestoring = false

    init(catalog: Catalog, fileURL: URL, isLightroomSession: Bool, isRaw: Bool, catalogOnly: Bool = false, orientation: String = "") {
        self.catalog = catalog
        self.fileURL = fileURL
        self.isLightroomSession = isLightroomSession
        self.isRaw = isRaw
        self.catalogOrientation = orientation
        self.info = ImageInfo.read(from: fileURL)
        self.pipeline = RenderPipeline(session: self, allowLightroom: !catalogOnly, orientation: orientation)
    }

    func startRendering() { pipeline?.open() }

    // An in-progress slider is local to its row. Publishing the whole
    // PostDevelopSettings dictionary here would invalidate every control.
    func previewWhiteBalance(_ value: Double, at path: WritableKeyPath<SourceSettings, Double>) {
        var next = sourceSettings
        next.whiteBalance = .custom
        next[keyPath: path] = value
        pipeline?.previewWhiteBalance(next)
    }

    func finishWhiteBalance(_ value: Double, at path: WritableKeyPath<SourceSettings, Double>) {
        var next = sourceSettings
        next.whiteBalance = .custom
        next[keyPath: path] = value
        if next == sourceSettings { pipeline?.adjustmentsChanged() }
        else { sourceSettings = next }
    }

    func previewPostValue(_ value: Double, for key: String) {
        var post = postDevelop
        post.setNumber(value, for: key)
        pipeline?.scrubPost(post)
    }

    func finishPostValue(_ value: Double, for key: String) {
        var post = postDevelop
        post.setNumber(value, for: key)
        if post == postDevelop {
            // The slider returned to its start. Clear any in-flight preview.
            pipeline?.adjustmentsChanged()
        } else {
            postDevelop = post
        }
    }

    func refreshPostDevelop() {
        if postDevelop.isActive { pipeline?.adjustmentsChanged() }
    }

    func show(_ image: CGImage, refined: Bool) {
        if !refined { previewFrames += 1 }
        rendered = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        postFrame = nil
        isShowingRefined = refined
    }

    /// Preview frames shown so far (for measuring how well the canvas keeps up).
    @ObservationIgnored private(set) var previewFrames = 0

    func showPreview(_ frame: PostPreviewFrame) {
        previewFrames += 1
        histogramTask?.cancel()
        histogramTask = nil
        postFrame = frame
        histogram = frame.histogram
        // A changing surface does not change the document layout, scroll
        // position, zoom or viewport. Publish only the layer's contents.
        previewLayer?.contents = frame.surface
        isShowingRefined = false
    }

    func clearPreview() { postFrame = nil }

    func setThumbnail(_ image: NSImage, key: String) {
        if key.hasPrefix("film:") { filmThumbnails[String(key.dropFirst(5))] = image }
        if key.hasPrefix("paper:") { paperThumbnails[String(key.dropFirst(6))] = image }
    }

    func export(to url: URL, format: ExportFormat, compression: TIFFCompression = .current,
                colorSpace: ColorSpaceOption, linear: Bool, copyMetadata: Bool,
                metadataSource: URL?) async throws {
        guard let pipeline else { throw PipelineError.invalid("The photo isn't ready yet.") }
        try await pipeline.export(to: url, format: format, compression: compression,
                                  colorSpace: colorSpace, linear: linear,
                                  copyMetadata: copyMetadata, metadataSource: metadataSource)
    }

    var fileName: String { fileURL.lastPathComponent }
    var film: Stock? { catalog.film(filmStock) }
    var paper: Stock? { catalog.paper(printSettings.paper) }
    var hasFilm: Bool { filmStock != FilmSettings.none }
    var printApplies: Bool { hasFilm && film?.isSlide != true }

    func allows(_ tool: Tool) -> Bool {
        switch tool {
        case .print: printApplies
        case .scan, .science: hasFilm
        case .develop, .film, .looks: true
        }
    }

    func removeFilm() {
        guard hasFilm else { return }
        adjustments.look.film.stock = FilmSettings.none
        commitNow(named: "No Film")
    }

    var subtitle: String {
        if let activity { return activity.title }
        if renderStatus == .developing && original == nil { return isRaw ? "Developing RAW…" : "Opening photo…" }
        if isCropping { return "Crop & Straighten" }
        if isPeekingOriginal { return "Original" }
        if isSplitComparing { return "Original  |  " + (film?.shortName ?? "Edited") }
        guard let film else { return postDevelop.presetName ?? "No Film" }
        if film.isSlide { return film.displayName }
        return "\(film.displayName) on \(paper?.shortName ?? "paper")"
    }

    // MARK: choices

    /// Chooses a film. The print paper is the photographer's choice and never changes with it.
    func selectFilm(_ id: String) {
        guard let next = catalog.film(id) else { return }
        var look = adjustments.look
        look.film.stock = id
        // A black-and-white negative goes onto black-and-white print stock.
        if next.isBlackAndWhite, paper?.isBlackAndWhite != true, let target = next.targetPrint, catalog.paper(target) != nil {
            look.print.paper = target
        }
        adjustments.look = look
        filmCategory = next.family
        commitNow(named: "Choose Film")
    }

    func selectPaper(_ id: String) {
        guard printApplies else { return }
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
    func start(with saved: SavedLook?) {
        let renderer = pipeline
        pipeline = nil
        restore(saved?.applied(to: adjustments) ?? .original)
        pipeline = renderer
    }

    func rotate(clockwise: Bool) {
        let step = clockwise ? 1 : 3
        if isCropping {
            cropDraftQuarterTurns = (cropDraftQuarterTurns + step) % 4
        } else {
            let orientation: CGImagePropertyOrientation = clockwise ? .right : .left
            if let cur = rendered { rendered = cur.transformed(orientation: orientation) }
            if let orig = original { original = orig.transformed(orientation: orientation) }
            adjustments.source.quarterTurns = (adjustments.source.quarterTurns + step) % 4
            commitNow(named: clockwise ? "Rotate Right" : "Rotate Left")
        }
    }

    var activeTransform: SourceSettings.Transform {
        isCropping ? cropDraft : sourceSettings.transform
    }

    var activeQuarterTurns: Int {
        isCropping ? cropDraftQuarterTurns : sourceSettings.quarterTurns
    }

    var displayedFlippedHorizontally: Bool {
        let t = activeTransform
        return activeQuarterTurns % 2 == 0 ? t.flipHorizontal : t.flipVertical
    }

    var displayedFlippedVertically: Bool {
        let t = activeTransform
        return activeQuarterTurns % 2 == 0 ? t.flipVertical : t.flipHorizontal
    }

    func flipHorizontal() {
        let turns = activeQuarterTurns
        let even = turns % 2 == 0
        if isCropping {
            if even { cropDraft.flipHorizontal.toggle() } else { cropDraft.flipVertical.toggle() }
            if cropDraft.straighten != 0 { cropDraft.straighten = -cropDraft.straighten }
            var rect = SourceSettings.displayCropRect(from: cropDraft, quarterTurns: turns)
            rect.origin.x = 1 - rect.maxX
            SourceSettings.setDisplayCropRect(rect, on: &cropDraft, quarterTurns: turns)
        } else {
            var next = sourceSettings.transform
            if even { next.flipHorizontal.toggle() } else { next.flipVertical.toggle() }
            if next.straighten != 0 { next.straighten = -next.straighten }
            if next.crop {
                var rect = SourceSettings.displayCropRect(from: next, quarterTurns: turns)
                rect.origin.x = 1 - rect.maxX
                SourceSettings.setDisplayCropRect(rect, on: &next, quarterTurns: turns)
            }
            if let cur = rendered { rendered = cur.transformed(orientation: .upMirrored) }
            if let orig = original { original = orig.transformed(orientation: .upMirrored) }
            sourceSettings.transform = next
            commitNow(named: "Flip Horizontally")
        }
    }

    func flipVertical() {
        let turns = activeQuarterTurns
        let even = turns % 2 == 0
        if isCropping {
            if even { cropDraft.flipVertical.toggle() } else { cropDraft.flipHorizontal.toggle() }
            if cropDraft.straighten != 0 { cropDraft.straighten = -cropDraft.straighten }
            var rect = SourceSettings.displayCropRect(from: cropDraft, quarterTurns: turns)
            rect.origin.y = 1 - rect.maxY
            SourceSettings.setDisplayCropRect(rect, on: &cropDraft, quarterTurns: turns)
        } else {
            var next = sourceSettings.transform
            if even { next.flipVertical.toggle() } else { next.flipHorizontal.toggle() }
            if next.straighten != 0 { next.straighten = -next.straighten }
            if next.crop {
                var rect = SourceSettings.displayCropRect(from: next, quarterTurns: turns)
                rect.origin.y = 1 - rect.maxY
                SourceSettings.setDisplayCropRect(rect, on: &next, quarterTurns: turns)
            }
            if let cur = rendered { rendered = cur.transformed(orientation: .downMirrored) }
            if let orig = original { original = orig.transformed(orientation: .downMirrored) }
            sourceSettings.transform = next
            commitNow(named: "Flip Vertically")
        }
    }

    func beginCrop() {
        guard !isCropping else { return }
        cropDraft = sourceSettings.transform
        cropDraftQuarterTurns = sourceSettings.quarterTurns
        isStraightening = false
        if sourceSettings.transform.isIdentity && sourceSettings.quarterTurns == 0 {
            if let rendered {
                cropPreview = rendered
            }
            if !isShowingRefined {
                pipeline?.prepareCropPreview()
            }
        } else {
            // Keep any already-rendered uncropped preview visible while refreshing in background
            // so Crop mode never flashes raw un-developed pixels.
            pipeline?.prepareCropPreview()
        }
        isCropping = true
    }

    func commitCrop() {
        guard isCropping else { return }
        let nextTransform = cropDraft
        let nextTurns = cropDraftQuarterTurns
        var nextSource = sourceSettings
        nextSource.transform = nextTransform
        nextSource.quarterTurns = nextTurns
        if nextSource != sourceSettings {
            // Synchronously frame the preview before leaving Crop mode so the canvas never
            // flashes the uncropped/unrotated image while the full pipeline reframes.
            if let src = cropPreview ?? uncroppedOriginal, let immediate = src.framed(using: nextSource) {
                rendered = immediate
            }
            if let orig = uncroppedOriginal, let immediateOrig = orig.framed(using: nextSource) {
                original = immediateOrig
            }
            isCropping = false
            isStraightening = false
            sourceSettings = nextSource
            commitNow(named: "Crop & Straighten")
        } else {
            isCropping = false
            isStraightening = false
        }
    }

    func cancelCrop() {
        guard isCropping else { return }
        isCropping = false
        isStraightening = false
    }

    func toggleCrop() {
        if isCropping { commitCrop() } else { beginCrop() }
    }

    func resetCrop() {
        let fresh = SourceSettings.Transform()
        isStraightening = false
        if isCropping {
            cropDraft = fresh
            cropAspect = .free
            cropAspectLocked = false
            cropAspectPortrait = false
        } else if sourceSettings.transform != fresh {
            sourceSettings.transform = fresh
            cropAspect = .free
            cropAspectLocked = false
            cropAspectPortrait = false
            commitNow(named: "Reset Crop & Transform")
        }
    }

    func resetCropAndOrientation() {
        let fresh = SourceSettings.Transform()
        isStraightening = false
        cropAspect = .free
        cropAspectLocked = false
        cropAspectPortrait = false
        if isCropping {
            cropDraft = fresh
            cropDraftQuarterTurns = 0
        } else {
            var next = sourceSettings
            next.transform = fresh
            next.quarterTurns = 0
            if next != sourceSettings {
                sourceSettings = next
                commitNow(named: "Reset Crop & Transform")
            }
        }
    }

    /// Preset aspect ratio (width / height in displayed pixels), independent of the lock state.
    var baseCropRatio: Double? {
        guard cropAspect != .free else { return nil }
        let base: Double?
        if cropAspect == .original, let size = uncroppedSize, size.width > 0, size.height > 0 {
            let displayed = SourceSettings.displayedFrameSize(sourceSize: size, straighten: activeTransform.straighten,
                                                              quarterTurns: activeQuarterTurns)
            base = Double(displayed.width / displayed.height)
        } else {
            base = cropAspect.ratio
        }
        guard let base, base > 0 else { return nil }
        return cropAspectPortrait ? (1 / base) : base
    }

    /// Target aspect ratio when locked, or nil when unconstrained.
    var activeCropRatio: Double? {
        cropAspectLocked ? baseCropRatio : nil
    }

    func applyCropAspect(_ aspect: CropAspect) {
        cropAspect = aspect
        cropAspectLocked = aspect != .free
        if !isCropping { beginCrop() }
        applyLockedAspectToDraft()
    }

    func toggleCropAspectOrientation() {
        cropAspectPortrait.toggle()
        if isCropping { applyLockedAspectToDraft() }
    }

    func applyLockedAspectToDraft() {
        guard let targetRatio = activeCropRatio,
              let size = uncroppedSize, size.width > 0, size.height > 0 else { return }
        let turns = activeQuarterTurns
        let displayed = SourceSettings.displayedFrameSize(sourceSize: size, straighten: cropDraft.straighten,
                                                          quarterTurns: turns)
        let frameRatio = Double(displayed.width / displayed.height)
        var rect = SourceSettings.displayCropRect(from: cropDraft, quarterTurns: turns)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let normRatio = targetRatio / frameRatio
        var w = Double(rect.width)
        var h = w / normRatio
        if h > 1 {
            h = 1
            w = h * normRatio
        }
        if w > 1 {
            w = 1
            h = w / normRatio
        }
        let x = min(max(Double(center.x) - w / 2, 0), 1 - w)
        let y = min(max(Double(center.y) - h / 2, 0), 1 - h)
        rect = CGRect(x: x, y: y, width: w, height: h)
        SourceSettings.setDisplayCropRect(rect, on: &cropDraft, quarterTurns: turns)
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
            next.look.post = fresh.look.post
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
              let look = try? LookMigration.look(from: data) else { return }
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
        persistCatalog()
        registerUndo(restoring: previous, name: name ?? actionName(from: previous, to: adjustments))
    }

    private func registerUndo(restoring previous: Adjustments, name: String) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { session in
            MainActor.assumeIsolated {
                let current = session.adjustments
                session.restore(previous)
                session.persistCatalog()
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
        if old.look.post != new.look.post { return "Change Post-Develop Settings" }
        return "Change Scan Settings"
    }

    // MARK: analysis

    private func analyse(_ cgImage: CGImage) {
        histogramTask?.cancel()
        histogramTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let result = Histogram.analyse(cgImage)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self?.histogram = result
            }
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
            return source != fresh.source || look.post != fresh.look.post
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
    /// Visible part of the rendered frame, normalised, top-left origin.
    var rect: CGRect
    /// Screen pixels per full-resolution image pixel.
    var density: Double
    /// Long edge, in pixels, that fills the canvas at fit.
    var fitLongEdge: Int
}

struct DetailTile {
    let key: String
    let image: CGImage
    /// Normalised within the rendered frame, top-left origin.
    let rect: CGRect
    let generation: Int
}

private extension NSImage {
    private static let fastCIContext = CIContext()

    /// Instant GPU-backed 90° quarter-turn or mirror transform for zero-latency preview updates.
    func transformed(orientation: CGImagePropertyOrientation) -> NSImage {
        guard let cg = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return self }
        let ci = CIImage(cgImage: cg).oriented(orientation)
        guard let out = Self.fastCIContext.createCGImage(ci, from: ci.extent, format: .RGBA8,
                                                         colorSpace: cg.colorSpace ?? ColorSpaceOption.displayP3.space)
        else { return self }
        return NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height))
    }

    /// Synchronous crop, straighten, flip, and quarter-turn framing for zero-flash crop commits.
    func framed(using source: SourceSettings) -> NSImage? {
        guard let cg = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let ci = source.framed(CIImage(cgImage: cg))
        guard !ci.extent.isEmpty,
              let out = Self.fastCIContext.createCGImage(ci, from: ci.extent, format: .RGBA8,
                                                         colorSpace: cg.colorSpace ?? ColorSpaceOption.displayP3.space)
        else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height))
    }
}
