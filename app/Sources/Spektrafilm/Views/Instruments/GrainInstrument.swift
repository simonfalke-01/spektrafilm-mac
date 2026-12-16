import CoreGraphics
import SwiftUI

/// An exact full-resolution render of a small part of the photo, for judging grain.
struct LoupeImage {
    let image: CGImage
    /// Normalised within the rendered frame, top-left origin.
    let rect: CGRect
    let generation: Int
}

/// The loupe renders this much more than it shows in each direction, so it pans over real pixels.
let loupeOverscan: CGFloat = 2

/// Kept for engine API compatibility.
struct GrainStrips {
    let size: CGImage
    let softness: CGImage
    let layers: CGImage
    let rms: [Double]
    let generation: Int
}

struct GrainInstrument: View {
    @Bindable var session: PhotoSession

    var body: some View {
        let grain = $session.filmGrain
        let stock = session.film?.defaults ?? .engine
        VStack(alignment: .leading, spacing: Space.xs) {
            VStack(alignment: .leading, spacing: Compact.rowSpacing) {
                HStack(spacing: Space.xs) {
                    Text("Loupe")
                        .font(TypeStyle.caption)
                        .foregroundStyle(Color.textMuted)
                    if session.isRenderingLoupe {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer()
                    CompactSegments(selection: $session.loupeMagnification, options: [1, 2], label: { "\($0):1" })
                        .frame(width: 72)
                        .help("Loupe magnification")
                }
                .frame(height: Compact.rowHeight)
                GrainLoupe(session: session)
                    .frame(height: 116)
            }
            VStack(alignment: .leading, spacing: Compact.rowSpacing) {
                SliderRow(title: "Crystal size", value: grain.particleArea, range: 0.02...1, defaultValue: 0.2,
                          format: .with(2, "µm²"), step: 0.01,
                          help: "Mean silver halide crystal area across all emulsion layers.")
                SliderRow(title: "Softness", value: session.override(\.filmGrain.blur, default: stock.grainBlur),
                          range: 0...2, defaultValue: stock.grainBlur, format: .with(2, "px"), step: 0.02,
                          help: "Final optical softening applied to grain structure.")
                SliderRow(title: "Dye clouds", value: session.override(\.filmGrain.dyeCloudBlurUM, default: stock.grainDyeCloudBlur),
                          range: 0...5, defaultValue: stock.grainDyeCloudBlur, format: .with(1, "µm"), step: 0.1,
                          help: "Dye cloud diffusion radius around developed silver grains.")
            }
        }
        // The loupe follows every grain change while it happens, however it is made.
        .onChange(of: session.filmGrain) { session.refreshLoupes() }
    }
}

// MARK: - Loupe

/// Full-resolution grain preview of the actual photo. Drag to pan; magnification sits cleanly above the frame.
private struct GrainLoupe: View {
    @Bindable var session: PhotoSession
    @State private var dragStart: CGPoint?

    var body: some View {
        ScopeSurface {
            GeometryReader { geometry in
                let size = geometry.size
                ZStack(alignment: .topLeading) {
                    let target = session.loupeCenter ?? session.loupe.map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) }
                        ?? session.viewport.map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) } ?? CGPoint(x: 0.5, y: 0.5)
                    if let underlay = session.loupeUnderlay(target: target, viewSize: size) {
                        Image(decorative: underlay.image, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                            .frame(width: underlay.size.width, height: underlay.size.height)
                            .offset(underlay.offset)
                            .frame(width: size.width, height: size.height)
                            .clipped()
                    }
                    if let loupe = session.loupe {
                        let scale: CGFloat = session.loupeMagnification == 2 ? 1 : 2
                        let imageSize = CGSize(width: CGFloat(loupe.image.width) / scale, height: CGFloat(loupe.image.height) / scale)
                        Image(decorative: loupe.image, scale: scale)
                            .interpolation(.none)
                            .frame(width: imageSize.width, height: imageSize.height)
                            .offset(session.loupeOffset(showing: target))
                            .frame(width: size.width, height: size.height)
                            .clipped()
                            .opacity(loupe.generation == session.pipelineGeneration ? 1 : 0.6)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                    guard let loupe = session.loupe else { return }
                    if dragStart == nil { dragStart = session.loupeCenter ?? CGPoint(x: loupe.rect.midX, y: loupe.rect.midY) }
                    if let target = session.loupeTarget(from: dragStart!, translation: drag.translation) {
                        session.loupeCenter = target
                        session.refreshLoupes()
                    }
                }.onEnded { _ in dragStart = nil })
                .pointerStyle(dragStart == nil ? .grabIdle : .grabActive)
                .onAppear { session.setLoupeSize(size) }
                .onChange(of: size) { session.setLoupeSize(size) }
            }
        }
        .onAppear { session.wantsLoupe = true }
        .onDisappear { session.wantsLoupe = false }
        .accessibilityElement()
        .accessibilityLabel("Grain loupe")
        .accessibilityValue("Full-resolution grain preview")
        .help("Full-resolution grain preview. Drag to pan.")
    }
}
