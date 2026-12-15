import CoreGraphics
import SwiftUI

/// An exact full-resolution render of a small part of the photo, for judging grain.
struct LoupeImage {
    let image: CGImage
    /// Normalised, unrotated, top-left origin.
    let rect: CGRect
    let generation: Int
}

/// The loupe renders this much more than it shows in each direction, so it pans over real pixels.
let loupeOverscan: CGFloat = 2

struct GrainInstrument: View {
    @Bindable var session: PhotoSession

    var body: some View {
        let grain = $session.filmGrain
        VStack(alignment: .leading, spacing: Space.s - 2) {
            GrainLoupe(session: session)
                .frame(height: 116)
            GrainStrip(title: "Crystal size", detail: "All layers", image: session.grainStrips?.size,
                       value: grain.particleArea, range: 0.02...1, defaultValue: 0.2, format: .with(2, "µm²"),
                       logarithmic: true, ends: ("Finer", "Coarser"), onDrag: session.refreshLoupes)
            GrainStrip(title: "Softness", detail: nil, image: session.grainStrips?.softness,
                       value: grain.blur, range: 0...2, defaultValue: 0.65, format: .with(2, "px"),
                       logarithmic: false, ends: ("Crisp", "Soft"), onDrag: session.refreshLoupes)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Dye layers").font(TypeStyle.label)
                    Text("crystal size relative to all layers").font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                }
                LayerGrain(grain: grain, strips: session.grainStrips, onDrag: session.refreshLoupes)
                    .frame(height: 60)
            }
            ReadoutRow {
                ScrubValue(title: "Dye clouds", value: grain.dyeCloudBlurUM, range: 0...5, defaultValue: 1,
                           format: .with(1, "µm"), sensitivity: 0.02)
            }
        }
        // the loupe and the strips follow every grain change while it happens, however it is made
        .onChange(of: session.filmGrain) { session.refreshLoupes() }
    }
}

// MARK: - Loupe

/// The grain of the actual photo at full resolution, rendered by the engine with every effect.
/// Drag to look elsewhere; the magnification chip switches between 1:1 and 2:1.
private struct GrainLoupe: View {
    @Bindable var session: PhotoSession
    /// Where the drag started looking. While dragging, the loupe keeps rendering around the
    /// pointer's position and each image is drawn where it belongs relative to it, so the photo
    /// pans freely and nothing snaps back.
    @State private var dragStart: CGPoint?

    var body: some View {
        ScopeSurface {
            GeometryReader { geometry in
                let size = geometry.size
                ZStack(alignment: .topLeading) {
                    // the whole-frame render underneath: panning ahead of the exact render shows the photo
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
                        // 2:1 draws each image pixel as one point (two screen pixels); 1:1 as one screen pixel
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
                    HStack(spacing: Space.xxs) {
                        Button {
                            session.loupeMagnification = session.loupeMagnification == 2 ? 1 : 2
                        } label: {
                            Text(session.loupeMagnification == 2 ? "2:1" : "1:1")
                                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.6), in: Capsule())
                                .foregroundStyle(Color.scopeText)
                        }
                        .buttonStyle(.plain)
                        .help("Magnification: each image pixel as one or two screen pixels")
                        if session.isRenderingLoupe {
                            ProgressView().controlSize(.mini)
                                .padding(3)
                                .background(.black.opacity(0.6), in: Circle())
                        }
                    }
                    .padding(6)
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
                .pointerStyle(.grabIdle)
                .onAppear { session.setLoupeSize(size) }
                .onChange(of: size) { session.setLoupeSize(size) }
            }
        }
        .onAppear { session.wantsLoupe = true }
        .onDisappear { session.wantsLoupe = false }
        .accessibilityElement()
        .accessibilityLabel("Grain loupe")
        .accessibilityValue("Full-resolution render of part of the photo")
        .help("The photo's grain at full resolution. Drag to look elsewhere.")
    }

}

// MARK: - Grain strips

/// This film's real grain, at the photo's pixel scale.
struct GrainStrips {
    let size: CGImage
    let softness: CGImage
    /// Each dye layer's own grain, yellow, magenta and cyan from the top, in its dye colour.
    let layers: CGImage
    /// RMS granularity of the cyan, magenta and yellow layers (density σ × 1000).
    let rms: [Double]
    let generation: Int
}

/// A slider whose track is the film's actual grain, rendered by the engine at five values and
/// blended into one strip. Drag along it; the loupe above follows.
private struct GrainStrip: View {
    let title: String
    let detail: String?
    let image: CGImage?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    let format: UnitFormat
    let logarithmic: Bool
    let ends: (String, String)
    let onDrag: () -> Void
    @Environment(\.commitEdit) private var commitEdit
    @State private var isDragging = false
    @State private var isHovering = false
    @State private var snapTrigger = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(TypeStyle.label)
                if let detail { Text(detail).font(TypeStyle.caption).foregroundStyle(Color.textMuted) }
                Spacer()
                EditableValue(value: $value, range: range, defaultValue: defaultValue, format: format)
                    .frame(width: 64)
            }
            GeometryReader { geometry in
                let width = geometry.size.width
                let x = CGFloat(fraction(value)) * width
                ZStack(alignment: .leading) {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .interpolation(.none)
                            .frame(width: width, height: geometry.size.height, alignment: .leading)
                            .clipped()
                    } else {
                        Color.scope.overlay(ProgressView().controlSize(.mini))
                    }
                    HStack {
                        Text(ends.0)
                        Spacer()
                        Text(ends.1)
                    }
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(isHovering || isDragging ? 0.85 : 0))
                    .shadow(color: .black, radius: 2)
                    .padding(.horizontal, 6)
                    .allowsHitTesting(false)
                    // the value: a bright line through the strip with a grip above and below
                    Capsule()
                        .fill(Color.white)
                        .frame(width: isDragging ? 3 : 2, height: geometry.size.height + 6)
                        .shadow(color: .black.opacity(0.8), radius: 1.5)
                        .position(x: min(max(x, 1.5), width - 1.5), y: geometry.size.height / 2)
                        .allowsHitTesting(false)
                }
                .frame(height: geometry.size.height)
                .clipShape(RoundedRectangle(cornerRadius: Radius.small + 1))
                .overlay(RoundedRectangle(cornerRadius: Radius.small + 1).strokeBorder(Color.white.opacity(0.12)))
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    isDragging = true
                    var next = value(at: Double(min(max(drag.location.x / width, 0), 1)))
                    let snapZone = (range.upperBound - range.lowerBound) * 0.012
                    if abs(next - defaultValue) < (logarithmic ? defaultValue * 0.04 : snapZone) {
                        if value != defaultValue { snapTrigger += 1 }
                        next = defaultValue
                    }
                    value = (next * 1000).rounded() / 1000
                    onDrag()
                }.onEnded { _ in isDragging = false; commitEdit() })
                .onTapGesture(count: 2) { value = defaultValue; commitEdit() }
                .pointerStyle(.columnResize)
            }
            .frame(height: 26)
        }
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(format.string(value))
        .accessibilityAdjustableAction { direction in
            let step = logarithmic ? value * 0.1 : (range.upperBound - range.lowerBound) / 20
            value = min(max(value + (direction == .increment ? step : -step), range.lowerBound), range.upperBound)
            commitEdit()
        }
        .help("\(title): drag along the strip of this film's grain. Double-click to reset.")
    }

    private func fraction(_ v: Double) -> Double {
        let v = min(max(v, range.lowerBound), range.upperBound)
        if logarithmic { return log(v / range.lowerBound) / log(range.upperBound / range.lowerBound) }
        return (v - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    private func value(at fraction: Double) -> Double {
        if logarithmic { return range.lowerBound * pow(range.upperBound / range.lowerBound, fraction) }
        return range.lowerBound + fraction * (range.upperBound - range.lowerBound)
    }
}

// MARK: - Dye layers

/// The grain of each dye layer on its own, measured from the engine: the film's density in that
/// layer around its mean, drawn in the dye's colour, with its crystal size relative to all layers
/// (its RMS granularity, density σ × 1000, is in the tooltip). Yellow (blue-sensitive) on top, then
/// magenta, then cyan, as the layers are coated. Drag a layer sideways for coarser or finer crystals in it.
private struct LayerGrain: View {
    @Binding var grain: FilmSettings.Grain
    let strips: GrainStrips?
    var onDrag: () -> Void = {}
    @Environment(\.commitEdit) private var commitEdit
    @State private var dragging: Int?
    @State private var hovered: Int?
    @State private var start: Double = 1

    /// Top to bottom as coated; channel index is the sensitivity (0 red, 1 green, 2 blue).
    private let order = [2, 1, 0]
    /// Grain is dye: each layer's grain is named by the dye it forms, coloured as that dye.
    private let dyeNames = ["Cyan", "Magenta", "Yellow"]
    private let sensitivity = ["red", "green", "blue"]
    private let dyeColors: [Color] = [Color(red: 0.25, green: 0.85, blue: 0.97), Color(red: 0.97, green: 0.42, blue: 0.80),
                                      Color(red: 1.0, green: 0.87, blue: 0.3)]

    var body: some View {
        ScopeSurface(cornerRadius: Radius.small + 1) {
            GeometryReader { geometry in
                let size = geometry.size
                let band = size.height / 3
                ZStack(alignment: .topLeading) {
                    if let image = strips?.layers {
                        // the engine stacks the three layers in one image; each goes into its own row,
                        // drawn pixel for pixel (never scaled, which would change the grain)
                        let rows = image.height / 3
                        ForEach(0..<3, id: \.self) { row in
                            if let layer = image.cropping(to: CGRect(x: 0, y: row * rows, width: image.width, height: rows)) {
                                Image(decorative: layer, scale: 1)
                                    .interpolation(.none)
                                    .frame(width: size.width, height: band, alignment: .topLeading)
                                    .clipped()
                                    .offset(y: CGFloat(row) * band)
                            }
                        }
                    } else {
                        ProgressView().controlSize(.mini).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    ForEach(Array(order.enumerated()), id: \.offset) { row, channel in
                        let active = dragging == channel || hovered == channel
                        HStack(spacing: Space.xxs) {
                            Text(dyeNames[channel])
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(dyeColors[channel])
                            Spacer(minLength: 0)
                            Text("×" + UnitFormat.with(1).string(grain.particleScale.array[channel]))
                                .font(.system(size: 9.5, weight: active ? .semibold : .regular).monospacedDigit())
                                .foregroundStyle(active ? Color.scopeText : Color.scopeLabel)
                        }
                        .padding(.horizontal, 7)
                        .frame(width: size.width, height: band)
                        .background(LinearGradient(colors: [.black.opacity(0.7), .black.opacity(0), .black.opacity(0), .black.opacity(0.7)],
                                                   startPoint: .leading, endPoint: .trailing))
                        .overlay(alignment: .top) {
                            if row > 0 { Rectangle().fill(.black.opacity(0.75)).frame(height: 1) }
                        }
                        .overlay {
                            if active { Rectangle().strokeBorder(Color.white.opacity(0.35), lineWidth: 1) }
                        }
                        .offset(y: CGFloat(row) * band)
                        .help("\(dyeNames[channel]) dye, formed in the layer that records \(sensitivity[channel]) light"
                              + (strips?.rms[safe: channel].map { ". RMS granularity \(UnitFormat.with($0 < 10 ? 1 : 0).string($0))." } ?? "."))
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase { hovered = order[min(max(Int(point.y / band), 0), 2)] } else { hovered = nil }
                }
                .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                    if dragging == nil {
                        let row = min(max(Int(drag.startLocation.y / band), 0), 2)
                        dragging = order[row]
                        start = grain.particleScale.array[order[row]]
                    }
                    guard let channel = dragging else { return }
                    // 100 points sideways doubles or halves the layer's crystals
                    let next = min(max(start * pow(2, Double(drag.translation.width) / 100 * DragAnchor.fineFactor), 0.1), 6)
                    setScale((next * 100).rounded() / 100, channel: channel)
                    onDrag()
                }.onEnded { _ in dragging = nil; commitEdit() })
                .pointerStyle(.columnResize)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Dye layer grain")
        .accessibilityValue(order.map { "\(dyeNames[$0]) crystals ×\(UnitFormat.with(1).string(grain.particleScale.array[$0]))" }
            .joined(separator: ", "))
        .help("Each dye layer's own grain. Drag a layer sideways for coarser or finer crystals.")
    }

    private func setScale(_ value: Double, channel: Int) {
        switch channel {
        case 0: grain.particleScale.r = value
        case 1: grain.particleScale.g = value
        default: grain.particleScale.b = value
        }
    }
}
