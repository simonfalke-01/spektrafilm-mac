import AppKit
import SwiftUI

/// Interactive Lightroom-style Crop & Straighten stage drawn over the full uncropped photo.
struct CropOverlayView: View {
    @Bindable var session: PhotoSession

    private enum Handle: Equatable {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
        case rotate
    }

    @State private var activeHandle: Handle?
    @State private var startRect: CGRect = .zero
    @State private var startAngle: Double = 0
    @State private var startPointerAngle: Double = 0
    @State private var rotateFineWasHeld = false
    @State private var hoverHandle: Handle?
    @State private var rotateCursorBucket: Int = 0
    @State private var rotateSnapTrigger = 0
    @State private var photoPanOffset: CGSize = .zero

    private static let sidePadding: CGFloat = 32
    private static let topPadding: CGFloat = 28
    /// Clears the floating bottom HUD capsule with generous space for the bottom edge handle and rotate zone.
    private static let bottomPadding: CGFloat = 78
    private static let outwardHit: CGFloat = 4.5
    private static let inwardHit: CGFloat = 12

    private var draft: SourceSettings.Transform { session.cropDraft }
    private var turns: Int { session.activeQuarterTurns }

    var body: some View {
        GeometryReader { geometry in
            let surroundColor = session.surround == .gray18 ? Color.surround18 : Color.canvas
            if let image = session.cropPreview ?? ((session.sourceSettings.transform.isIdentity && session.sourceSettings.quarterTurns == 0) ? session.rendered : nil) ?? session.uncroppedOriginal ?? session.original {
                let layout = computeLayout(canvas: geometry.size, imageSize: image.size)
                let shiftedValidRect = layout.validRect.offsetBy(dx: photoPanOffset.width, dy: photoPanOffset.height)
                let shiftedCenter = CGPoint(x: layout.center.x + photoPanOffset.width, y: layout.center.y + photoPanOffset.height)
                let cropRect = cropScreenRect(in: shiftedValidRect)
                let showFineGrid = session.isStraightening || activeHandle == .rotate

                ZStack {
                    surroundColor.ignoresSafeArea()

                    // Full uncropped image rotated, flipped, and panned live at 60fps (LrC behavior: pan moves the photo under the stationary crop frame)
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: layout.sourceRect.width, height: layout.sourceRect.height)
                        .scaleEffect(x: draft.flipHorizontal ? -1 : 1, y: draft.flipVertical ? -1 : 1)
                        .rotationEffect(.degrees(Double(turns) * 90 - draft.straighten))
                        .position(shiftedCenter)
                        .allowsHitTesting(false)

                    // Dimmed surround mask, guides, border, and corner/edge handles
                    Canvas { context, size in
                        // Dim cropped-out photo area toward the exact canvas surround color (keeps background color unchanged)
                        var mask = Path(CGRect(origin: .zero, size: size))
                        mask.addRect(cropRect)
                        context.fill(mask, with: .color(surroundColor.opacity(0.76)), style: FillStyle(eoFill: true))

                        // Subtle valid inscribed bounds cue while straightening
                        if showFineGrid {
                            context.stroke(Path(shiftedValidRect),
                                           with: .color(.white.opacity(0.22)),
                                           style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        }

                        // Composition or fine straighten grid inside the crop rect
                        drawGrid(in: &context, rect: cropRect, fine: showFineGrid)

                        // Crisp crop frame border (dark halo + bright hairline)
                        context.stroke(Path(cropRect), with: .color(.black.opacity(0.55)), lineWidth: 2.5)
                        context.stroke(Path(cropRect), with: .color(.white.opacity(0.95)), lineWidth: 1)

                        // Corner L-brackets and edge bars (highlights hovered/active handle)
                        drawHandles(in: &context, rect: cropRect, highlighted: activeHandle ?? hoverHandle)
                    }
                    .allowsHitTesting(false)

                    // Interactive hit & gesture layer covering the full canvas
                    Color.clear
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case let .active(pt):
                                let hit = hitTest(pt, cropRect: cropRect)
                                hoverHandle = hit
                                if hit == .rotate {
                                    rotateCursorBucket = Self.rotateBucket(at: pt, cropRect: cropRect)
                                }
                            case .ended:
                                hoverHandle = nil
                            }
                        }
                        .pointerStyle(pointerStyle(for: activeHandle ?? hoverHandle, rotateBucket: rotateCursorBucket))
                        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                            if activeHandle == .rotate || (activeHandle == nil && hitTest(drag.startLocation, cropRect: cropRect) == .rotate) {
                                rotateCursorBucket = Self.rotateBucket(at: drag.location, cropRect: cropRect)
                            }
                            handleDrag(drag, layout: layout, cropRect: cropRect)
                        }.onEnded { _ in
                            activeHandle = nil
                            session.isStraightening = false
                            if photoPanOffset != .zero {
                                withAnimation(Motion.enter) {
                                    photoPanOffset = .zero
                                }
                            }
                        })
                        .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { tap in
                            if hitTest(tap.location, cropRect: cropRect) == .move {
                                session.commitCrop()
                            }
                        })

                    // Live rotation angle pill while rotating/straightening (collision-free placement)
                    if showFineGrid {
                        let pillY = cropRect.minY > 52 ? cropRect.minY - 22 : cropRect.minY + 24
                        Text(UnitFormat.with(1, "°", signed: true).string(draft.straighten))
                            .font(TypeStyle.value)
                            .foregroundStyle(Color.textPrimary)
                            .padding(.horizontal, Space.s)
                            .padding(.vertical, Space.xxs + 1)
                            .glassEffect(.regular, in: Capsule())
                            .position(x: cropRect.midX, y: pillY)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .animation(Motion.fast, value: showFineGrid)
                .overlay(alignment: .bottom) {
                    cropHUD()
                        .padding(.bottom, Space.m)
                }
            } else {
                surroundColor.ignoresSafeArea()
            }
        }
        .sensoryFeedback(.alignment, trigger: rotateSnapTrigger)
    }

    // MARK: - HUD

    private func cropHUD() -> some View {
        let dims = croppedPixelDimensions()
        let isUnchanged = draft.isIdentity && session.activeQuarterTurns == 0
        return HStack(alignment: .center, spacing: Space.s) {
            Text("\(dims.width) × \(dims.height)")
                .font(TypeStyle.value)
                .foregroundStyle(Color.textPrimary)
                .frame(minWidth: 86, alignment: .leading)

            hudDivider

            StraightenDial(
                angle: Binding {
                    session.cropDraft.straighten
                } set: {
                    session.cropDraft.straighten = $0
                },
                onEditingChanged: { session.isStraightening = $0 }
            )

            hudDivider

            CropHUDGridMenu(cropGrid: $session.cropGrid)

            hudDivider

            CropHUDTextButton(title: "Reset", disabled: isUnchanged, help: "Reset crop and orientation") {
                withAnimation(Motion.detent) {
                    session.resetCropAndOrientation()
                }
            }

            CropHUDTextButton(title: "Cancel", disabled: false, help: "Cancel crop (Esc)") {
                session.cancelCrop()
            }

            Button("Done") { session.commitCrop() }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .help("Apply crop (Return)")
        }
        .padding(.leading, Space.s)
        .padding(.trailing, Space.xs)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: Capsule())
    }

    private var hudDivider: some View {
        Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 0.5, height: 14)
    }

    private func croppedPixelDimensions() -> (width: Int, height: Int) {
        let sourceSize = session.uncroppedSize ?? session.uncroppedOriginal?.size ?? CGSize(width: 1, height: 1)
        let displayed = SourceSettings.displayedFrameSize(sourceSize: sourceSize, straighten: draft.straighten, quarterTurns: turns)
        let norm = SourceSettings.displayCropRect(from: draft, quarterTurns: turns)
        return (max(1, Int((displayed.width * norm.width).rounded())),
                max(1, Int((displayed.height * norm.height).rounded())))
    }

    // MARK: - Geometry

    private struct LayoutGeometry {
        let center: CGPoint
        /// Unrotated source image size in screen points.
        let sourceRect: CGRect
        /// Largest upright valid rectangle in screen points (after straighten & quarterTurns).
        let validRect: CGRect
    }

    private func computeLayout(canvas: CGSize, imageSize: CGSize) -> LayoutGeometry {
        let availW = max(1, canvas.width - Self.sidePadding * 2)
        let availH = max(1, canvas.height - Self.topPadding - Self.bottomPadding)
        let orientedW = turns % 2 == 0 ? imageSize.width : imageSize.height
        let orientedH = turns % 2 == 0 ? imageSize.height : imageSize.width
        let fitScale = min(availW / max(1, orientedW), availH / max(1, orientedH))
        let srcW = imageSize.width * fitScale
        let srcH = imageSize.height * fitScale
        let center = CGPoint(x: canvas.width / 2, y: Self.topPadding + availH / 2)
        let inscribed = SourceSettings.inscribedScale(degrees: draft.straighten, sourceSize: imageSize)
        let validW = orientedW * fitScale * inscribed
        let validH = orientedH * fitScale * inscribed
        return LayoutGeometry(
            center: center,
            sourceRect: CGRect(x: center.x - srcW / 2, y: center.y - srcH / 2, width: srcW, height: srcH),
            validRect: CGRect(x: center.x - validW / 2, y: center.y - validH / 2, width: validW, height: validH)
        )
    }

    private func cropScreenRect(in validRect: CGRect) -> CGRect {
        let norm = SourceSettings.displayCropRect(from: draft, quarterTurns: turns)
        return CGRect(
            x: validRect.minX + norm.minX * validRect.width,
            y: validRect.minY + norm.minY * validRect.height,
            width: norm.width * validRect.width,
            height: norm.height * validRect.height
        )
    }

    // MARK: - Drawing

    private func drawGrid(in context: inout GraphicsContext, rect: CGRect, fine: Bool) {
        if fine {
            var minor = Path()
            for i in 1..<10 where i != 5 {
                let x = rect.minX + rect.width * CGFloat(i) / 10
                let y = rect.minY + rect.height * CGFloat(i) / 10
                minor.move(to: CGPoint(x: x, y: rect.minY)); minor.addLine(to: CGPoint(x: x, y: rect.maxY))
                minor.move(to: CGPoint(x: rect.minX, y: y)); minor.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.stroke(minor, with: .color(.white.opacity(0.28)), lineWidth: 0.75)
            var mid = Path()
            mid.move(to: CGPoint(x: rect.midX, y: rect.minY)); mid.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            mid.move(to: CGPoint(x: rect.minX, y: rect.midY)); mid.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            context.stroke(mid, with: .color(.white.opacity(0.55)), lineWidth: 1)
            return
        }
        var lines = Path()
        switch session.cropGrid {
        case .thirds:
            for i in 1...2 {
                let f = CGFloat(i) / 3
                lines.move(to: CGPoint(x: rect.minX + rect.width * f, y: rect.minY))
                lines.addLine(to: CGPoint(x: rect.minX + rect.width * f, y: rect.maxY))
                lines.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * f))
                lines.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * f))
            }
        case .grid:
            for i in 1..<6 {
                let f = CGFloat(i) / 6
                lines.move(to: CGPoint(x: rect.minX + rect.width * f, y: rect.minY))
                lines.addLine(to: CGPoint(x: rect.minX + rect.width * f, y: rect.maxY))
                lines.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * f))
                lines.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * f))
            }
        case .golden:
            for f in [CGFloat(0.381966), CGFloat(0.618034)] {
                lines.move(to: CGPoint(x: rect.minX + rect.width * f, y: rect.minY))
                lines.addLine(to: CGPoint(x: rect.minX + rect.width * f, y: rect.maxY))
                lines.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * f))
                lines.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * f))
            }
        case .diagonal:
            let short = min(rect.width, rect.height)
            lines.move(to: CGPoint(x: rect.minX, y: rect.minY)); lines.addLine(to: CGPoint(x: rect.minX + short, y: rect.minY + short))
            lines.move(to: CGPoint(x: rect.maxX, y: rect.minY)); lines.addLine(to: CGPoint(x: rect.maxX - short, y: rect.minY + short))
            lines.move(to: CGPoint(x: rect.minX, y: rect.maxY)); lines.addLine(to: CGPoint(x: rect.minX + short, y: rect.maxY - short))
            lines.move(to: CGPoint(x: rect.maxX, y: rect.maxY)); lines.addLine(to: CGPoint(x: rect.maxX - short, y: rect.maxY - short))
        case .off:
            return
        }
        context.stroke(lines, with: .color(.black.opacity(0.45)), lineWidth: 1.5)
        context.stroke(lines, with: .color(.white.opacity(0.62)), lineWidth: 0.85)
    }

    private func handlePath(for handle: Handle, in rect: CGRect, arm: CGFloat, bar: CGFloat) -> Path {
        var path = Path()
        switch handle {
        case .topLeft:
            path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))
        case .topRight:
            path.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))
        case .bottomRight:
            path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        case .bottomLeft:
            path.move(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
        case .top:
            path.move(to: CGPoint(x: rect.midX - bar / 2, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX + bar / 2, y: rect.minY))
        case .bottom:
            path.move(to: CGPoint(x: rect.midX - bar / 2, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.midX + bar / 2, y: rect.maxY))
        case .left:
            path.move(to: CGPoint(x: rect.minX, y: rect.midY - bar / 2))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.midY + bar / 2))
        case .right:
            path.move(to: CGPoint(x: rect.maxX, y: rect.midY - bar / 2))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY + bar / 2))
        case .move, .rotate:
            break
        }
        return path
    }

    private func drawHandles(in context: inout GraphicsContext, rect crop: CGRect, highlighted: Handle?) {
        // Sit flush on the outside edge of the crop rect so cropped pixels stay unobstructed.
        let rect = crop.insetBy(dx: -1.25, dy: -1.25)
        let arm = min(18, min(rect.width, rect.height) * 0.28)
        let bar = min(20, min(rect.width, rect.height) * 0.25)
        let allHandles: [Handle] = [.topLeft, .topRight, .bottomRight, .bottomLeft, .top, .bottom, .left, .right]

        var idle = Path()
        for handle in allHandles where handle != highlighted {
            idle.addPath(handlePath(for: handle, in: rect, arm: arm, bar: bar))
        }
        context.stroke(idle, with: .color(.black.opacity(0.6)),
                       style: StrokeStyle(lineWidth: 4.5, lineCap: .square, lineJoin: .miter))
        context.stroke(idle, with: .color(.white.opacity(0.92)),
                       style: StrokeStyle(lineWidth: 2.5, lineCap: .square, lineJoin: .miter))

        if let highlighted, allHandles.contains(highlighted) {
            let active = handlePath(for: highlighted, in: rect, arm: arm, bar: bar)
            context.stroke(active, with: .color(.black.opacity(0.75)),
                           style: StrokeStyle(lineWidth: 5.5, lineCap: .square, lineJoin: .miter))
            context.stroke(active, with: .color(.white),
                           style: StrokeStyle(lineWidth: 3.5, lineCap: .square, lineJoin: .miter))
        }
    }

    // MARK: - Hit testing & direct manipulation

    private func hitTest(_ point: CGPoint, cropRect: CGRect) -> Handle {
        // Resize handles live on the border and inward; stepping just outside any corner or edge enters rotate.
        let outerBounds = cropRect.insetBy(dx: -Self.outwardHit, dy: -Self.outwardHit)
        guard outerBounds.contains(point) else { return .rotate }

        let corners: [(Handle, CGPoint)] = [
            (.topLeft, CGPoint(x: cropRect.minX, y: cropRect.minY)),
            (.topRight, CGPoint(x: cropRect.maxX, y: cropRect.minY)),
            (.bottomLeft, CGPoint(x: cropRect.minX, y: cropRect.maxY)),
            (.bottomRight, CGPoint(x: cropRect.maxX, y: cropRect.maxY))
        ]
        if let hit = corners.min(by: { hypot($0.1.x - point.x, $0.1.y - point.y) < hypot($1.1.x - point.x, $1.1.y - point.y) }),
           hypot(hit.1.x - point.x, hit.1.y - point.y) <= Self.inwardHit {
            return hit.0
        }
        if point.x >= cropRect.minX && point.x <= cropRect.maxX {
            if point.y >= cropRect.minY - Self.outwardHit && point.y <= cropRect.minY + Self.inwardHit { return .top }
            if point.y <= cropRect.maxY + Self.outwardHit && point.y >= cropRect.maxY - Self.inwardHit { return .bottom }
        }
        if point.y >= cropRect.minY && point.y <= cropRect.maxY {
            if point.x >= cropRect.minX - Self.outwardHit && point.x <= cropRect.minX + Self.inwardHit { return .left }
            if point.x <= cropRect.maxX + Self.outwardHit && point.x >= cropRect.maxX - Self.inwardHit { return .right }
        }
        if cropRect.contains(point) { return .move }
        return .rotate
    }

    private func pointerStyle(for handle: Handle?, rotateBucket: Int) -> PointerStyle {
        switch handle {
        case .top: .frameResize(position: .top)
        case .bottom: .frameResize(position: .bottom)
        case .left: .frameResize(position: .leading)
        case .right: .frameResize(position: .trailing)
        case .topLeft: .frameResize(position: .topLeading)
        case .topRight: .frameResize(position: .topTrailing)
        case .bottomLeft: .frameResize(position: .bottomLeading)
        case .bottomRight: .frameResize(position: .bottomTrailing)
        case .move: activeHandle == .move ? .grabActive : .grabIdle
        case .rotate: .image(Self.rotateCursorImages[rotateBucket], hotSpot: UnitPoint(x: 0.5, y: 0.5))
        case nil: .default
        }
    }

    /// Maps pointer position relative to `cropRect` into 24 crisp 15° orientation buckets so the
    /// curved double-arrow always opens directly inward toward the targeted edge or corner
    /// (e.g., opening upward along the bottom edge, downward along the top edge, and curving around each corner).
    private static func rotateBucket(at point: CGPoint, cropRect: CGRect) -> Int {
        // Vector from the closest point on the crop rectangle to the pointer gives exact edge
        // normals on all 4 sides and smooth 360° corner wrapping at all 4 corners.
        let clampedX = min(max(point.x, cropRect.minX), cropRect.maxX)
        let clampedY = min(max(point.y, cropRect.minY), cropRect.maxY)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        let swiftAngle: CGFloat
        if abs(dx) > 0.5 || abs(dy) > 0.5 {
            swiftAngle = atan2(dy, dx)
        } else {
            swiftAngle = atan2(point.y - cropRect.midY, point.x - cropRect.midX)
        }
        // bucket 0 = top edge (swiftAngle = -π/2); bucket 12 = bottom edge (+π/2);
        // bucket 6 = left edge (π); bucket 18 = right edge (0).
        let appKitDeg = -((swiftAngle + .pi / 2) * 180 / .pi)
        let raw = Int((appKitDeg / 15).rounded())
        return ((raw % 24) + 24) % 24
    }

    /// 24 pre-rendered @2x Retina curved double-arrow cursor images matching macOS frameResize proportions
    /// (sleek 1.35pt black core, crisp 1.1pt white outline, subtle cursor shadow, sharp arrowheads).
    private static let rotateCursorImages: [Image] = (0..<24).map { bucket in
        let angleDeg = CGFloat(bucket) * 15
        let scale = 2
        let ptSize = 22
        let pxSize = ptSize * scale
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pxSize,
            height: pxSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return Image(systemName: "arrow.triangle.2.circlepath")
        }
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.translateBy(x: CGFloat(ptSize) / 2, y: CGFloat(ptSize) / 2)
        // Standard CGContext is bottom-up (+Y up): bucket 0 draws the arc at +Y opening downward
        // (hugging the top edge). Rotating CCW by +angleDeg places bucket 6 on left (opening right),
        // bucket 12 on bottom (opening upward), and bucket 18 on right (opening left).
        ctx.rotate(by: angleDeg * .pi / 180)

        let arcCenter = CGPoint(x: 0, y: -3.2)
        let r: CGFloat = 7.4
        let aStart: CGFloat = 50 * .pi / 180
        let aEnd: CGFloat = 130 * .pi / 180

        let shaft = CGMutablePath()
        shaft.addArc(center: arcCenter, radius: r, startAngle: aStart, endAngle: aEnd, clockwise: false)

        func headPath(angle: CGFloat, dir: CGFloat) -> CGMutablePath {
            let p = CGMutablePath()
            let tipBase = CGPoint(x: arcCenter.x + cos(angle) * r, y: arcCenter.y + sin(angle) * r)
            let tx = -sin(angle) * dir
            let ty = cos(angle) * dir
            let nx = cos(angle)
            let ny = sin(angle)
            let tip = CGPoint(x: tipBase.x + tx * 2.5, y: tipBase.y + ty * 2.5)
            let back = CGPoint(x: tipBase.x - tx * 1.9, y: tipBase.y - ty * 1.9)
            p.move(to: tip)
            p.addLine(to: CGPoint(x: back.x + nx * 2.5, y: back.y + ny * 2.5))
            p.addLine(to: CGPoint(x: back.x - nx * 2.5, y: back.y - ny * 2.5))
            p.closeSubpath()
            return p
        }

        let rightHead = headPath(angle: aStart, dir: -1)
        let leftHead = headPath(angle: aEnd, dir: 1)

        // Subtle macOS cursor shadow + crisp white border
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -0.75), blur: 1.3,
                      color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(3.5)
        ctx.addPath(shaft)
        ctx.strokePath()
        for head in [rightHead, leftHead] {
            ctx.setLineWidth(2.0)
            ctx.addPath(head)
            ctx.strokePath()
            ctx.addPath(head)
            ctx.fillPath()
        }
        ctx.restoreGState()

        // Razor-sharp black interior matching macOS native cursors
        ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(1.4)
        ctx.addPath(shaft)
        ctx.strokePath()
        ctx.addPath(rightHead)
        ctx.fillPath()
        ctx.addPath(leftHead)
        ctx.fillPath()

        guard let cgImage = ctx.makeImage() else {
            return Image(systemName: "arrow.triangle.2.circlepath")
        }
        return Image(cgImage, scale: CGFloat(scale), label: Text("Rotate"))
    }

    private func handleDrag(_ drag: DragGesture.Value, layout: LayoutGeometry, cropRect: CGRect) {
        let valid = layout.validRect
        guard valid.width > 1, valid.height > 1 else { return }
        if activeHandle == nil {
            let picked = hitTest(drag.startLocation, cropRect: cropRect)
            activeHandle = picked
            startRect = SourceSettings.displayCropRect(from: draft, quarterTurns: turns)
            startAngle = draft.straighten
            startPointerAngle = atan2(drag.startLocation.y - layout.center.y, drag.startLocation.x - layout.center.x)
            rotateFineWasHeld = NSEvent.modifierFlags.contains(.option)
            if picked == .rotate { session.isStraightening = true }
        }
        guard let handle = activeHandle else { return }

        if handle == .rotate {
            let currentAngle = atan2(drag.location.y - layout.center.y, drag.location.x - layout.center.x)
            let fineHeld = NSEvent.modifierFlags.contains(.option)
            if fineHeld != rotateFineWasHeld {
                // Re-anchor smoothly when toggling Option mid-drag so the angle never snaps.
                startAngle = draft.straighten
                startPointerAngle = currentAngle
                rotateFineWasHeld = fineHeld
            }
            var delta = (startPointerAngle - currentAngle) * 180 / .pi
            if delta > 180 { delta -= 360 }
            if delta < -180 { delta += 360 }
            let fine = fineHeld ? 0.25 : 1.0
            var next = startAngle + delta * fine
            if abs(next) < 0.35 && !fineHeld {
                if draft.straighten != 0 { rotateSnapTrigger += 1 }
                next = 0
            }
            session.cropDraft.straighten = min(45, max(-45, (next * 10).rounded() / 10))
            return
        }

        let dx = drag.translation.width / valid.width
        let dy = drag.translation.height / valid.height
        let minSize: CGFloat = 0.05

        if handle == .move {
            // Lightroom Classic behavior: dragging inside the crop frame pans the photo 1:1
            // beneath a stationary crop frame, clamping cleanly at the valid photo boundaries.
            let nx = min(max(startRect.minX - dx, 0), 1 - startRect.width)
            let ny = min(max(startRect.minY - dy, 0), 1 - startRect.height)
            let next = CGRect(x: nx, y: ny, width: startRect.width, height: startRect.height)
            SourceSettings.setDisplayCropRect(next, on: &session.cropDraft, quarterTurns: turns)
            photoPanOffset = CGSize(
                width: (startRect.minX - nx) * valid.width,
                height: (startRect.minY - ny) * valid.height
            )
            return
        }

        // Aspect lock (free by default; hold Shift to constrain aspect ratio, Option to resize symmetrically from center)
        let modifiers = NSEvent.modifierFlags
        let shiftHeld = modifiers.contains(.shift)
        let optionHeld = modifiers.contains(.option)
        let lockedRatio: Double? = {
            if session.cropAspect == .free {
                return shiftHeld ? Double((startRect.width * valid.width) / max(1, startRect.height * valid.height)) : nil
            }
            if shiftHeld { return session.cropAspectLocked ? nil : session.baseCropRatio }
            return session.activeCropRatio
        }()
        let frameRatio = Double(valid.width / valid.height)
        let normRatio = lockedRatio.map { CGFloat($0 / frameRatio) }

        func clampedCorner(_ proposedW: CGFloat, _ proposedH: CGFloat, maxW: CGFloat, maxH: CGFloat, r: CGFloat) -> (CGFloat, CGFloat) {
            let minW = max(minSize, minSize * r)
            let w: CGFloat
            if proposedW / r <= proposedH {
                w = min(proposedW, maxH * r)
            } else {
                w = min(proposedH * r, maxW)
            }
            let finalW = min(max(w, minW), min(maxW, maxH * r))
            return (finalW, finalW / r)
        }

        var left = startRect.minX
        var right = startRect.maxX
        var top = startRect.minY
        var bottom = startRect.maxY

        if optionHeld {
            let cx = startRect.midX
            let cy = startRect.midY
            let maxW = max(minSize, min(cx, 1 - cx) * 2)
            let maxH = max(minSize, min(cy, 1 - cy) * 2)
            var w = startRect.width
            var h = startRect.height
            switch handle {
            case .left:
                w = min(max((cx - (startRect.minX + dx)) * 2, minSize), maxW)
                if let r = normRatio {
                    let cappedW = min(max(w, max(minSize, minSize * r)), min(maxW, maxH * r))
                    w = cappedW; h = cappedW / r
                }
            case .right:
                w = min(max(((startRect.maxX + dx) - cx) * 2, minSize), maxW)
                if let r = normRatio {
                    let cappedW = min(max(w, max(minSize, minSize * r)), min(maxW, maxH * r))
                    w = cappedW; h = cappedW / r
                }
            case .top:
                h = min(max((cy - (startRect.minY + dy)) * 2, minSize), maxH)
                if let r = normRatio {
                    let cappedH = min(max(h, max(minSize, minSize / r)), min(maxH, maxW / r))
                    h = cappedH; w = cappedH * r
                }
            case .bottom:
                h = min(max(((startRect.maxY + dy) - cy) * 2, minSize), maxH)
                if let r = normRatio {
                    let cappedH = min(max(h, max(minSize, minSize / r)), min(maxH, maxW / r))
                    h = cappedH; w = cappedH * r
                }
            case .topLeft:
                w = min(max((cx - (startRect.minX + dx)) * 2, minSize), maxW)
                h = min(max((cy - (startRect.minY + dy)) * 2, minSize), maxH)
                if let r = normRatio { (w, h) = clampedCorner(w, h, maxW: maxW, maxH: maxH, r: r) }
            case .topRight:
                w = min(max(((startRect.maxX + dx) - cx) * 2, minSize), maxW)
                h = min(max((cy - (startRect.minY + dy)) * 2, minSize), maxH)
                if let r = normRatio { (w, h) = clampedCorner(w, h, maxW: maxW, maxH: maxH, r: r) }
            case .bottomLeft:
                w = min(max((cx - (startRect.minX + dx)) * 2, minSize), maxW)
                h = min(max(((startRect.maxY + dy) - cy) * 2, minSize), maxH)
                if let r = normRatio { (w, h) = clampedCorner(w, h, maxW: maxW, maxH: maxH, r: r) }
            case .bottomRight:
                w = min(max(((startRect.maxX + dx) - cx) * 2, minSize), maxW)
                h = min(max(((startRect.maxY + dy) - cy) * 2, minSize), maxH)
                if let r = normRatio { (w, h) = clampedCorner(w, h, maxW: maxW, maxH: maxH, r: r) }
            case .move, .rotate:
                break
            }
            left = cx - w / 2
            right = cx + w / 2
            top = cy - h / 2
            bottom = cy + h / 2
        } else {
            switch handle {
            case .left:
                left = min(max(startRect.minX + dx, 0), right - minSize)
                if let r = normRatio {
                    let w = right - left
                    let h = w / r
                    let midY = startRect.midY
                    if h <= 1 {
                        top = min(max(midY - h / 2, 0), 1 - h)
                        bottom = top + h
                    } else {
                        top = 0; bottom = 1
                        left = max(0, right - r)
                    }
                }
            case .right:
                right = max(min(startRect.maxX + dx, 1), left + minSize)
                if let r = normRatio {
                    let w = right - left
                    let h = w / r
                    let midY = startRect.midY
                    if h <= 1 {
                        top = min(max(midY - h / 2, 0), 1 - h)
                        bottom = top + h
                    } else {
                        top = 0; bottom = 1
                        right = min(1, left + r)
                    }
                }
            case .top:
                top = min(max(startRect.minY + dy, 0), bottom - minSize)
                if let r = normRatio {
                    let h = bottom - top
                    let w = h * r
                    let midX = startRect.midX
                    if w <= 1 {
                        left = min(max(midX - w / 2, 0), 1 - w)
                        right = left + w
                    } else {
                        left = 0; right = 1
                        top = max(0, bottom - 1 / r)
                    }
                }
            case .bottom:
                bottom = max(min(startRect.maxY + dy, 1), top + minSize)
                if let r = normRatio {
                    let h = bottom - top
                    let w = h * r
                    let midX = startRect.midX
                    if w <= 1 {
                        left = min(max(midX - w / 2, 0), 1 - w)
                        right = left + w
                    } else {
                        left = 0; right = 1
                        bottom = min(1, top + 1 / r)
                    }
                }
            case .topLeft:
                left = min(max(startRect.minX + dx, 0), right - minSize)
                top = min(max(startRect.minY + dy, 0), bottom - minSize)
                if let r = normRatio {
                    let (w, h) = clampedCorner(right - left, bottom - top, maxW: right, maxH: bottom, r: r)
                    left = right - w; top = bottom - h
                }
            case .topRight:
                right = max(min(startRect.maxX + dx, 1), left + minSize)
                top = min(max(startRect.minY + dy, 0), bottom - minSize)
                if let r = normRatio {
                    let (w, h) = clampedCorner(right - left, bottom - top, maxW: 1 - left, maxH: bottom, r: r)
                    right = left + w; top = bottom - h
                }
            case .bottomLeft:
                left = min(max(startRect.minX + dx, 0), right - minSize)
                bottom = max(min(startRect.maxY + dy, 1), top + minSize)
                if let r = normRatio {
                    let (w, h) = clampedCorner(right - left, bottom - top, maxW: right, maxH: 1 - top, r: r)
                    left = right - w; bottom = top + h
                }
            case .bottomRight:
                right = max(min(startRect.maxX + dx, 1), left + minSize)
                bottom = max(min(startRect.maxY + dy, 1), top + minSize)
                if let r = normRatio {
                    let (w, h) = clampedCorner(right - left, bottom - top, maxW: 1 - left, maxH: 1 - top, r: r)
                    right = left + w; bottom = top + h
                }
            case .move, .rotate:
                break
            }
        }

        let next = CGRect(x: left, y: top, width: max(minSize, right - left), height: max(minSize, bottom - top))
        SourceSettings.setDisplayCropRect(next, on: &session.cropDraft, quarterTurns: turns)
    }
}

/// Precision horizontal vernier straighten dial inside the Crop HUD.
/// Uses global drag coordinates and fixed geometry so scrubbing across 0° never jitters.
private struct StraightenDial: View {
    @Binding var angle: Double
    let onEditingChanged: (Bool) -> Void
    @State private var dragStartAngle: Double?
    @State private var fineWasHeld = false
    @State private var dragOriginX: CGFloat = 0
    @State private var suppress = false
    @State private var hovering = false
    @State private var lastMajorBucket: Int = 0
    @State private var snapTrigger = 0
    @State private var tickTrigger = 0
    @State private var resetTrigger = 0

    private static let dialWidth: CGFloat = 86
    private static let pointsPerDegree: CGFloat = 3.2

    var body: some View {
        let active = dragStartAngle != nil || hovering
        let isLevel = abs(angle) < 0.05
        HStack(spacing: Space.xs) {
            // Scrolling vernier degree scale with fixed center needle
            Canvas { context, size in
                let midX = size.width / 2
                let midY = size.height / 2
                // Draw degree ticks every 2° within visible range
                let visibleHalfDeg = Int(ceil(midX / Self.pointsPerDegree)) + 2
                let centerDeg = Int(angle.rounded())
                let minDeg = max(-45, centerDeg - visibleHalfDeg)
                let maxDeg = min(45, centerDeg + visibleHalfDeg)

                for deg in minDeg...maxDeg where deg % 2 == 0 {
                    let x = midX + CGFloat(Double(deg) - angle) * Self.pointsPerDegree
                    guard x >= 0, x <= size.width else { continue }
                    let distNorm = abs(x - midX) / max(1, midX)
                    let fade = max(0, 1 - pow(distNorm, 1.8))
                    let isZero = deg == 0
                    let isMajor = deg % 10 == 0
                    let tickH: CGFloat = isZero ? 10 : (isMajor ? 8 : 5)
                    let tickW: CGFloat = isZero ? 1.5 : 1
                    let opacity = (isZero ? 0.85 : (isMajor ? 0.55 : 0.30)) * fade
                    let rect = CGRect(x: x - tickW / 2, y: midY - tickH / 2, width: tickW, height: tickH)
                    context.fill(Path(rect), with: .color(Color.primary.opacity(opacity)))
                }

                // Fixed center precision needle
                let needleH: CGFloat = active ? 13 : 11
                let needleRect = CGRect(x: midX - 0.75, y: midY - needleH / 2, width: 1.5, height: needleH)
                context.fill(
                    Path(roundedRect: needleRect, cornerRadius: 0.75),
                    with: .color(Color.primary.opacity(isLevel && active ? 1.0 : (active ? 0.92 : 0.72)))
                )
            }
            .frame(width: Self.dialWidth, height: 18)

            Text(UnitFormat.with(1, "°", signed: true).string(angle))
                .font(TypeStyle.value)
                .foregroundStyle(!isLevel || active ? Color.textPrimary : Color.textSecondary)
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 4)
        .frame(height: 20)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .pointerStyle(.columnResize)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { drag in
            if dragStartAngle == nil {
                if NSApp.currentEvent?.clickCount == 2 {
                    suppress = true
                    let wasNonZero = abs(angle) >= 0.05
                    withAnimation(Motion.detent) { angle = 0 }
                    if wasNonZero { resetTrigger += 1 }
                    return
                }
                suppress = false
                dragStartAngle = angle
                dragOriginX = drag.location.x
                fineWasHeld = NSEvent.modifierFlags.contains(.option)
                lastMajorBucket = Int((angle / 5).rounded())
                onEditingChanged(true)
            }
            guard !suppress, let start = dragStartAngle else { return }
            let fineHeld = NSEvent.modifierFlags.contains(.option)
            if fineHeld != fineWasHeld {
                dragStartAngle = angle
                dragOriginX = drag.location.x
                fineWasHeld = fineHeld
            }
            let scale = fineHeld ? 0.05 : (1.0 / Double(Self.pointsPerDegree))
            var next = (dragStartAngle ?? start) - Double(drag.location.x - dragOriginX) * scale
            if abs(next) < 0.25 && !fineHeld {
                if angle != 0 { snapTrigger += 1 }
                next = 0
            }
            let clamped = min(45, max(-45, (next * 10).rounded() / 10))
            let bucket = Int((clamped / 5).rounded())
            if bucket != lastMajorBucket && clamped != 0 {
                lastMajorBucket = bucket
                tickTrigger += 1
            }
            angle = clamped
        }.onEnded { _ in
            let wasSuppressed = suppress
            dragStartAngle = nil
            suppress = false
            if !wasSuppressed { onEditingChanged(false) }
        })
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        .sensoryFeedback(.selection, trigger: tickTrigger)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
        .help("Drag sideways to straighten (double-click to reset, ⌥ for fine control)")
    }
}

private struct CropHUDTextButton: View {
    let title: String
    let disabled: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(disabled ? Color.textSubtle : (hovering ? Color.textPrimary : Color.textSecondary))
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(hovering && !disabled ? Color.controlHover : .clear, in: RoundedRectangle(cornerRadius: Radius.small))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedbackStyle())
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help(help)
    }
}

private struct CropHUDGridMenu: View {
    @Binding var cropGrid: CropGrid
    @State private var hovering = false

    var body: some View {
        Menu {
            Picker("Overlay Grid", selection: $cropGrid) {
                ForEach(CropGrid.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "grid")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(cropGrid == .off && !hovering ? Color.textMuted : Color.textPrimary)
                .frame(width: 22, height: 20)
                .background(hovering ? Color.controlHover : .clear, in: RoundedRectangle(cornerRadius: Radius.small))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .help("Overlay grid: \(cropGrid.label) (O to cycle)")
    }
}
