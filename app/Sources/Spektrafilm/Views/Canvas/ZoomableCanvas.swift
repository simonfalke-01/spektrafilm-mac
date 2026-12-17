import AppKit
import SwiftUI

enum ZoomCommand: Equatable {
    case fit, actualPixels, zoomIn, zoomOut, percent(Double)
}

/// The photo in a native scroll view: pinch to zoom, two-finger pan with momentum,
/// smart zoom, double-click for fit or 100%, drag to pan when zoomed in.
struct ZoomableCanvas: NSViewRepresentable {
    @Bindable var session: PhotoSession

    func makeNSView(context: Context) -> CanvasHostView {
        CanvasHostView(session: session)
    }

    func updateNSView(_ view: CanvasHostView, context: Context) {
        view.sync()
    }
}

/// Centres the document when it is smaller than the visible area.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        let frame = document.frame
        if rect.width > frame.width { rect.origin.x = frame.midX - rect.width / 2 }
        if rect.height > frame.height { rect.origin.y = frame.midY - rect.height / 2 }
        return rect
    }
}

/// Document coordinates are image pixels, so zoom percentages refer to the photo.
final class PhotoDocumentView: NSView {
    let filmContainer = CALayer()
    let filmLayer = CALayer()
    let originalContainer = CALayer()
    let originalLayer = CALayer()
    let splitMask = CALayer()
    let shadowClipLayer = CALayer()
    let detailLayer = CALayer()
    let highlightClipLayer = CALayer()
    var onDoubleClick: ((NSPoint) -> Void)?
    private var dragStart: (point: NSPoint, origin: NSPoint)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(filmContainer)
        filmContainer.addSublayer(filmLayer)
        filmLayer.addSublayer(detailLayer)
        for clip in [shadowClipLayer, highlightClipLayer] {
            clip.magnificationFilter = .linear
            clip.minificationFilter = .trilinear
            filmContainer.addSublayer(clip)
        }
        layer?.addSublayer(originalContainer)
        originalContainer.addSublayer(originalLayer)
        originalContainer.mask = splitMask
        splitMask.backgroundColor = NSColor.black.cgColor
        for content in [filmLayer, originalLayer] {
            content.contentsGravity = .resize
            content.minificationFilter = .trilinear
            content.magnificationFilter = .linear
        }
        let noAnimation: [String: CAAction] = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                                                "transform": NSNull(), "frame": NSNull(), "hidden": NSNull(),
                                                "backgroundColor": NSNull()]
        for item in [filmContainer, filmLayer, originalContainer, originalLayer, splitMask, shadowClipLayer, highlightClipLayer, detailLayer] {
            item.actions = noAnimation
        }
        layer?.actions = noAnimation
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?(convert(event.locationInWindow, from: nil))
            return
        }
        guard let clip = enclosingScrollView?.contentView else { return }
        dragStart = (event.locationInWindow, clip.bounds.origin)
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let scroll = enclosingScrollView else { return }
        let magnification = scroll.magnification
        let delta = NSPoint(x: (event.locationInWindow.x - start.point.x) / magnification,
                            y: (event.locationInWindow.y - start.point.y) / magnification)
        let origin = NSPoint(x: start.origin.x - delta.x, y: start.origin.y - delta.y)
        scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(NSRect(origin: origin, size: scroll.contentView.bounds.size)).origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart != nil { NSCursor.pop() }
        dragStart = nil
    }
}

/// Draggable seam for the split comparison, drawn in screen space so it keeps its size at any zoom.
private final class SeamView: NSView {
    var seamX: CGFloat = 0 { didSet { needsDisplay = true } }
    var imageRect: NSRect = .zero { didSet { needsDisplay = true } }
    var isActive = false { didSet { needsDisplay = true; isHidden = !isActive } }
    var onDrag: ((CGFloat) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isActive else { return nil }
        let local = convert(point, from: superview)
        return abs(local.x - seamX) < 14 && imageRect.insetBy(dx: -14, dy: 0).contains(local) ? self : nil
    }

    override func resetCursorRects() {
        guard isActive else { return }
        addCursorRect(NSRect(x: seamX - 14, y: imageRect.minY, width: 28, height: imageRect.height), cursor: .resizeLeftRight)
    }

    override func mouseDragged(with event: NSEvent) { onDrag?(convert(event.locationInWindow, from: nil).x) }
    override func mouseDown(with event: NSEvent) { onDrag?(convert(event.locationInWindow, from: nil).x) }

    override func draw(_ dirtyRect: NSRect) {
        guard isActive, imageRect.width > 0 else { return }
        let visible = imageRect.intersection(bounds)
        guard !visible.isEmpty else { return }
        NSGraphicsContext.current?.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
        shadow.shadowBlurRadius = 2
        shadow.set()
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSRect(x: seamX - 0.5, y: visible.minY, width: 1, height: visible.height).fill()
        let handle = NSRect(x: seamX - 14, y: visible.midY - 14, width: 28, height: 28)
        NSColor.windowBackgroundColor.withAlphaComponent(0.85).setFill()
        NSBezierPath(ovalIn: handle).fill()
        NSGraphicsContext.current?.restoreGraphicsState()
        if let arrows = NSImage(systemSymbolName: "arrow.left.and.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) {
            let size = arrows.size
            let tinted = arrows.copy() as! NSImage
            tinted.lockFocus()
            NSColor.labelColor.set()
            NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: NSRect(x: handle.midX - size.width / 2, y: handle.midY - size.height / 2, width: size.width, height: size.height))
        }
    }
}

@MainActor
final class CanvasHostView: NSView {
    private let session: PhotoSession
    private let scrollView = NSScrollView()
    private let document = PhotoDocumentView(frame: .zero)
    private let seam = SeamView()
    private var isFitting = true
    private var lastCommandID = 0
    private var documentSize = CGSize.zero
    private var lastClipSourceID: ObjectIdentifier?
    private var clipTask: Task<Void, Never>?
    private var cachedShadowOverlay: CGImage?
    private var cachedHighlightOverlay: CGImage?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(session: PhotoSession) {
        self.session = session
        super.init(frame: .zero)
        let clip = CenteringClipView()
        clip.drawsBackground = false
        scrollView.contentView = clip
        scrollView.documentView = document
        scrollView.allowsMagnification = true
        scrollView.maxMagnification = 16
        scrollView.minMagnification = 0.01
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = true
        scrollView.usesPredominantAxisScrolling = false
        addSubview(scrollView)
        addSubview(seam)
        seam.onDrag = { [weak self] x in self?.dragSeam(to: x) }
        session.previewLayer = document.filmLayer
        document.onDoubleClick = { [weak self] point in self?.toggleZoom(at: point) }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSScrollView.willStartLiveMagnifyNotification, object: scrollView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isFitting = false }
        })
        clip.postsBoundsChangedNotifications = true
        observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.viewportChanged() }
        })
        sync()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        clipTask?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        seam.frame = bounds
        if isFitting { fit() }
        viewportChanged()
    }

    // MARK: state from the session

    func sync() {
        let base = imageSize()
        let margin = session.printApplies && session.showsPrintBorder ? min(base.width, base.height) * 0.04 : 0
        let size = CGSize(width: base.width + margin * 2, height: base.height + margin * 2)
        if size != documentSize {
            documentSize = size
            document.frame = NSRect(origin: .zero, size: size)
            if isFitting { fit() }
        }

        let photoRect = CGRect(x: margin, y: margin, width: base.width, height: base.height)
        document.layer?.backgroundColor = session.printApplies && session.showsPrintBorder ? NSColor(Color.printPaper).cgColor : NSColor.clear.cgColor
        for container in [document.filmContainer, document.originalContainer] {
            container.frame = photoRect
        }
        for content in [document.filmLayer, document.originalLayer, document.shadowClipLayer, document.highlightClipLayer] {
            content.frame = CGRect(origin: .zero, size: base)
        }

        let rendered = session.rendered
        let renderedCG = session.previewSurface == nil ? cgImage(rendered) : nil
        // the live preview is a GPU surface shown as is; otherwise the last exact render
        if let surface = session.previewSurface {
            if document.filmLayer.contents as AnyObject? !== surface { document.filmLayer.contents = surface }
        } else {
            document.filmLayer.contents = renderedCG
        }
        document.detailLayer.frame = CGRect(origin: .zero, size: base)
        document.syncTiles(session.detailTiles, imageSize: base, magnification: scrollView.magnification)
        document.originalLayer.contents = cgImage(session.original)

        let wantShadow = session.showsShadowClippingOverlay
        let wantHighlight = session.showsHighlightClippingOverlay
        if let renderedCG {
            let id = ObjectIdentifier(renderedCG)
            if lastClipSourceID != id {
                // Invalidate old masks, but only run the full-frame clipping pass when visible.
                lastClipSourceID = id
                clipTask?.cancel()
                cachedShadowOverlay = nil
                cachedHighlightOverlay = nil
                document.shadowClipLayer.contents = nil
                document.highlightClipLayer.contents = nil
                clipTask = nil
                if wantShadow || wantHighlight {
                    startClippingOverlayJob(for: renderedCG, id: id)
                }
            } else if (wantShadow || wantHighlight) && cachedShadowOverlay == nil && clipTask == nil {
                startClippingOverlayJob(for: renderedCG, id: id)
            }
            document.shadowClipLayer.contents = cachedShadowOverlay
            document.highlightClipLayer.contents = cachedHighlightOverlay
            document.shadowClipLayer.isHidden = !wantShadow
            document.highlightClipLayer.isHidden = !wantHighlight
        } else {
            lastClipSourceID = nil
            clipTask?.cancel()
            clipTask = nil
            cachedShadowOverlay = nil
            cachedHighlightOverlay = nil
            document.shadowClipLayer.contents = nil
            document.highlightClipLayer.contents = nil
            document.shadowClipLayer.isHidden = true
            document.highlightClipLayer.isHidden = true
        }

        let showsOriginal = session.isPeekingOriginal || session.isSplitComparing
        document.originalContainer.isHidden = !showsOriginal || session.original == nil
        let split = session.isPeekingOriginal ? 1 : session.compareSplit
        document.splitMask.frame = CGRect(x: 0, y: 0, width: photoRect.width * split, height: photoRect.height)

        scrollView.backgroundColor = session.surround == .gray18 ? NSColor(Color.surround18) : NSColor(Color.canvas)
        document.magnificationFilterForZoom(scrollView.magnification)

        if session.zoomCommandID != lastCommandID {
            lastCommandID = session.zoomCommandID
            perform(session.zoomCommand)
        }
        viewportChanged()
    }

    private func startClippingOverlayJob(for image: CGImage, id: ObjectIdentifier) {
        clipTask?.cancel()
        clipTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let masks = ClippingOverlayGPU.renderBoth(image)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.lastClipSourceID == id else { return }
                self.clipTask = nil
                if let masks {
                    self.cachedShadowOverlay = masks.shadows
                    self.cachedHighlightOverlay = masks.highlights
                    self.document.shadowClipLayer.contents = masks.shadows
                    self.document.highlightClipLayer.contents = masks.highlights
                    self.document.shadowClipLayer.isHidden = !self.session.showsShadowClippingOverlay
                    self.document.highlightClipLayer.isHidden = !self.session.showsHighlightClippingOverlay
                }
            }
        }
    }

    private func imageSize() -> CGSize {
        session.fullFrameSize ?? session.original?.size ?? session.rendered?.size ?? CGSize(width: 3000, height: 2000)
    }

    private func cgImage(_ image: NSImage?) -> CGImage? {
        image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // MARK: zoom

    private var fitMagnification: CGFloat {
        guard documentSize.width > 0, documentSize.height > 0 else { return 1 }
        let inset: CGFloat = 32
        let available = CGSize(width: max(bounds.width - inset * 2, 1), height: max(bounds.height - inset * 2, 1))
        return min(available.width / documentSize.width, available.height / documentSize.height)
    }

    private var actualPixelsMagnification: CGFloat { 1 / (window?.backingScaleFactor ?? 2) }

    private func fit() {
        guard documentSize.width > 0 else { return }
        scrollView.minMagnification = min(fitMagnification, 0.01)
        scrollView.magnification = fitMagnification
        isFitting = true
        viewportChanged()
    }

    private func perform(_ command: ZoomCommand?) {
        guard let command else { return }
        let center = scrollView.contentView.bounds.center
        switch command {
        case .fit:
            fit()
            return
        case .actualPixels:
            setMagnification(actualPixelsMagnification, centeredAt: center)
        case .zoomIn:
            setMagnification(scrollView.magnification * 1.5, centeredAt: center)
        case .zoomOut:
            let next = scrollView.magnification / 1.5
            if next <= fitMagnification { fit(); return }
            setMagnification(next, centeredAt: center)
        case .percent(let percent):
            setMagnification(actualPixelsMagnification * percent / 100, centeredAt: center)
        }
    }

    private func setMagnification(_ value: CGFloat, centeredAt point: NSPoint) {
        isFitting = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.allowsImplicitAnimation = true
            scrollView.animator().setMagnification(min(max(value, fitMagnification * 0.5), scrollView.maxMagnification), centeredAt: point)
        }
        viewportChanged()
    }

    private func toggleZoom(at point: NSPoint) {
        if isFitting || scrollView.magnification <= fitMagnification * 1.01 {
            setMagnification(actualPixelsMagnification, centeredAt: point)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                scrollView.animator().magnification = fitMagnification
            }
            isFitting = true
        }
    }

    private func viewportChanged() {
        let percent = scrollView.magnification / actualPixelsMagnification * 100
        if abs(session.zoomPercent - percent) > 0.5 || session.isFitting != isFitting {
            session.zoomPercent = percent
            session.isFitting = isFitting
        }
        document.magnificationFilterForZoom(scrollView.magnification)
        reportViewport()
        let photo = document.convert(document.filmContainer.frame, to: self)
        seam.imageRect = photo
        seam.seamX = photo.minX + photo.width * session.compareSplit
        seam.isActive = session.isSplitComparing && !session.isPeekingOriginal && session.original != nil
        window?.invalidateCursorRects(for: seam)
    }

    /// Tells the session which part of the rendered frame is visible and at what density.
    private func reportViewport() {
        let photo = document.filmContainer.frame
        guard photo.width > 0, photo.height > 0 else { return }
        let visible = scrollView.contentView.bounds.intersection(photo)
        guard !visible.isEmpty else { return }
        let rect = CGRect(x: (visible.minX - photo.minX) / photo.width,
                          y: 1 - (visible.maxY - photo.minY) / photo.height,
                          width: visible.width / photo.width,
                          height: visible.height / photo.height)
        let scale = window?.backingScaleFactor ?? 2
        let longEdge = max(imageSize().width, imageSize().height)
        let fitLongEdge = Int((fitMagnification * scale * longEdge / 256).rounded(.up) * 256)
        let viewport = Viewport(rect: rect, density: scrollView.magnification * scale, fitLongEdge: fitLongEdge)
        if session.viewport != viewport { session.viewport = viewport }
    }

    private func dragSeam(to x: CGFloat) {
        let photo = document.convert(document.filmContainer.frame, to: self)
        guard photo.width > 0 else { return }
        session.compareSplit = min(max((x - photo.minX) / photo.width, 0), 1)
    }
}

private extension PhotoDocumentView {
    /// The base images are smaller than the document, so they always scale smoothly.
    /// Full-resolution tiles show hard pixels once each image pixel covers several screen pixels.
    func magnificationFilterForZoom(_ magnification: CGFloat) {
        let tileFilter = Self.tileFilter(magnification)
        for tile in detailLayer.sublayers ?? [] where tile.magnificationFilter != tileFilter {
            tile.magnificationFilter = tileFilter
        }
    }

    static func tileFilter(_ magnification: CGFloat) -> CALayerContentsFilter {
        magnification >= 1 ? .nearest : .linear
    }

    /// One layer per full-resolution tile. The film layer has a bottom-left
    /// origin; tile rects are normalised with a top-left origin.
    func syncTiles(_ tiles: [String: DetailTile], imageSize base: CGSize, magnification: CGFloat) {
        var existing: [String: CALayer] = [:]
        for layer in detailLayer.sublayers ?? [] {
            guard let name = layer.name else { continue }
            if tiles[name] == nil { layer.removeFromSuperlayer() } else { existing[name] = layer }
        }
        for (key, tile) in tiles {
            let layer = existing[key] ?? {
                let layer = CALayer()
                layer.name = key
                layer.contentsGravity = .resize
                layer.minificationFilter = .trilinear
                layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                                 "hidden": NSNull(), "opacity": NSNull()]
                detailLayer.addSublayer(layer)
                return layer
            }()
            let frame = CGRect(x: tile.rect.minX * base.width, y: (1 - tile.rect.maxY) * base.height,
                               width: tile.rect.width * base.width, height: tile.rect.height * base.height)
            if layer.frame != frame { layer.frame = frame }
            if layer.contents as! CGImage? !== tile.image { layer.contents = tile.image }
            layer.magnificationFilter = Self.tileFilter(magnification)
        }
    }
}

private extension NSRect {
    var center: NSPoint { NSPoint(x: midX, y: midY) }
}

/// Renders 1:1 full-resolution shadow & highlight clipping overlays directly on the Apple Silicon Metal GPU.
private enum ClippingOverlayGPU {
    static func renderBoth(_ image: CGImage) -> (shadows: CGImage, highlights: CGImage)? {
        NativePostDevelopMetal.shared?.renderClippingOverlays(image)
    }
}
