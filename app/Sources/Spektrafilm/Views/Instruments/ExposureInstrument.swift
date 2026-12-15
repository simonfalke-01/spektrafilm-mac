import SwiftUI

/// The film's characteristic curves (density against log exposure, one per dye layer)
/// with the photo's own exposures lying along them. Exposure slides the photo along the
/// curve; contrast steepens the curve. Shadows on the toe and highlights in the shoulder
/// are visible before they are visible in the photo.
struct FilmCurves: Decodable, Sendable, Equatable {
    let logExposure: [Double?]
    let density: [[Double?]]
    let positive: Bool
    let histogram: Distribution

    struct Distribution: Decodable, Sendable, Equatable {
        let lo: Double
        let hi: Double
        let bins: [[Int]]
    }
}

struct ExposureInstrument: View {
    @Bindable var session: PhotoSession

    var body: some View {
        let camera = $session.cameraSettings
        VStack(alignment: .leading, spacing: Space.xs) {
            CharacteristicCurve(curves: session.filmCurves, exposure: session.exposureBinding, contrast: $session.filmTone.gamma)
                .frame(height: 138)
            ReadoutRow {
                ScrubValue(title: "Exposure", value: session.exposureBinding, range: -5...5, defaultValue: 0,
                           format: .ev, sensitivity: 0.02)
                ScrubValue(title: "Contrast", value: $session.filmTone.gamma, range: 0.5...1.5, defaultValue: 1,
                           format: .with(2), sensitivity: 0.004)
                Spacer(minLength: 0)
                MeteringControl(camera: camera)
            }
        }
    }
}

/// Auto exposure on or off, and how the meter reads the scene.
private struct MeteringControl: View {
    @Binding var camera: CameraSettings
    @Environment(\.commitEdit) private var commitEdit

    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Toggle(isOn: Binding { camera.autoExposure } set: { camera.autoExposure = $0; commitEdit() }) {
                Text("Auto")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .controlSize(.mini)
            .font(TypeStyle.captionStrong)
            .foregroundStyle(camera.autoExposure ? Color.accentColor : Color.textMuted)
            .help("Meter the scene and expose for it, as a camera's automatic mode does")
            Menu {
                Picker("Metering", selection: Binding { camera.metering } set: { camera.metering = $0; commitEdit() }) {
                    ForEach(MeteringMethod.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Text(camera.metering.label).font(TypeStyle.value)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .disabled(!camera.autoExposure)
            .help("Metering pattern")
        }
    }
}

struct CharacteristicCurve: View {
    let curves: FilmCurves?
    @Binding var exposure: Double
    @Binding var contrast: Double
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.dragRange) private var dragRange
    @Environment(\.isEnabled) private var isEnabled
    @State private var anchor: DragAnchor?
    @State private var snapTrigger = 0
    @FocusState private var focused: Bool

    /// Log10 exposure on the film, the film's normal exposure at 0: about 11 stops, so one stop
    /// is wide enough to place exposure precisely.
    private let domain: ClosedRange<Double> = -1.9...1.5
    private static let log2 = 0.30103

    var body: some View {
        ScopeSurface {
            GeometryReader { geometry in
                let plot = CurvePlot(curves: curves, domain: domain, size: geometry.size, contrast: contrast,
                                     shift: exposure * Self.log2)
                ZStack(alignment: .topLeading) {
                    // the film's curves don't change with exposure, only the photo on them does:
                    // separate layers, so a scrub redraws just the photo and its marker
                    CurveLayer(plot: plot, part: .background).equatable()
                    CurveLayer(plot: plot, part: .photo).equatable()
                    CurveLayer(plot: plot, part: .curves).equatable()
                    CurveLayer(plot: plot, part: .marker).equatable()
                    labels(plot)
                }
                .contentShape(Rectangle())
                .gesture(drag(plot))
                .onTapGesture(count: 2) {
                    exposure = 0
                    contrast = 1
                    commitEdit()
                }
                .pointerStyle(anchor == nil ? .grabIdle : .grabActive)
            }
        }
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        // in the key view loop only with keyboard navigation on, so no focus ring appears at launch
        .focusable(interactions: .activate)
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let coarse = press.modifiers.contains(.shift)
            switch press.key {
            case .leftArrow: exposure = clampEV(exposure - (coarse ? 1 : 1.0 / 6))
            case .rightArrow: exposure = clampEV(exposure + (coarse ? 1 : 1.0 / 6))
            case .upArrow: contrast = clampGamma(contrast + (coarse ? 0.1 : 0.02))
            default: contrast = clampGamma(contrast - (coarse ? 0.1 : 0.02))
            }
            commitEdit()
            return .handled
        }
        .opacity(isEnabled ? 1 : 0.5)
        .accessibilityElement()
        .accessibilityLabel("Exposure on the film curve")
        .accessibilityValue("\(UnitFormat.ev.string(exposure)), contrast \(UnitFormat.plain.string(contrast))")
        .accessibilityAdjustableAction { direction in
            exposure = clampEV(exposure + (direction == .increment ? 1.0 / 3 : -1.0 / 3))
            commitEdit()
        }
        .help("Drag sideways for exposure, up and down for contrast. Double-click to reset.")
    }

    private func drag(_ plot: CurvePlot) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { drag in
                if anchor == nil { anchor = DragAnchor(values: [exposure, contrast]) }
                let axis = anchor!.resolve(drag.translation)
                let fine = DragAnchor.fineFactor
                if axis == .horizontal || axis == .free {
                    // the photo follows the pointer one to one along the film's exposure axis
                    let pointsPerStop = Double(plot.size.width) * Self.log2 / (domain.upperBound - domain.lowerBound)
                    var next = anchor!.values[0] + Double(drag.translation.width) / pointsPerStop * fine
                    if abs(next) < 0.08 {
                        if exposure != 0 { snapTrigger += 1 }
                        next = 0
                    }
                    exposure = clampEV((next * 100).rounded() / 100)
                }
                if axis == .vertical || axis == .free {
                    dragRange(0.5...1.5)
                    var next = anchor!.values[1] - Double(drag.translation.height) * 0.004 * fine
                    if abs(next - 1) < 0.015 {
                        if contrast != 1 { snapTrigger += 1 }
                        next = 1
                    }
                    contrast = clampGamma((next * 1000).rounded() / 1000)
                }
            }
            .onEnded { _ in
                anchor = nil
                commitEdit()
            }
    }

    @ViewBuilder
    private func labels(_ plot: CurvePlot) -> some View {
        // stops on the film, fixed: the photo and its mid-gray marker move over them
        ForEach([-6, -4, -2, 0, 2, 4], id: \.self) { stop in
            let x = plot.x(Double(stop) * Self.log2)
            if x > 10, x < plot.size.width - 10 {
                ScopeLabel(text: stop == 0 ? "0 EV" : (stop > 0 ? "+\(stop)" : "−\(-stop)"), emphasis: stop == 0)
                    .fixedSize()
                    .position(x: x, y: plot.size.height - 7)
            }
        }
        if let zones = plot.zones {
            if let toe = zones.toe {
                ScopeLabel(text: "Toe").fixedSize().position(x: (toe.lowerBound + toe.upperBound) / 2, y: 9)
            }
            if let shoulder = zones.shoulder {
                ScopeLabel(text: "Shoulder").fixedSize().position(x: (shoulder.lowerBound + shoulder.upperBound) / 2, y: 9)
            }
        }
        if curves == nil {
            ScopeLabel(text: "Reading the film's curves")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func clampEV(_ value: Double) -> Double { min(max(value, -5), 5) }
    private func clampGamma(_ value: Double) -> Double { min(max(value, 0.5), 1.5) }
}

/// The drawing, redrawn only when what it shows changes.
private struct CurveLayer: View, Equatable {
    enum Part { case background, photo, curves, marker }
    let plot: CurvePlot
    let part: Part

    /// Each part compares only what it draws.
    nonisolated static func == (a: CurveLayer, b: CurveLayer) -> Bool {
        guard a.part == b.part, a.plot.size == b.plot.size, a.plot.contrast == b.plot.contrast else { return false }
        switch a.part {
        case .background, .curves: return a.plot.curves == b.plot.curves
        case .photo: return a.plot.shift == b.plot.shift && a.plot.curves?.histogram == b.plot.curves?.histogram
        case .marker: return a.plot.shift == b.plot.shift && a.plot.curves == b.plot.curves
        }
    }

    var body: some View {
        Canvas { context, _ in
            switch part {
            case .background: plot.drawBackground(in: &context)
            case .photo: plot.drawPhoto(in: &context)
            case .curves: plot.drawCurves(in: &context)
            case .marker: plot.drawMarker(in: &context)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Geometry and drawing of the characteristic curve plot.
private struct CurvePlot: Equatable {
    let curves: FilmCurves?
    let domain: ClosedRange<Double>
    let size: CGSize
    let contrast: Double
    /// Log exposure the photo is shifted by (exposure compensation).
    let shift: Double

    private let top: CGFloat = 20
    private let bottom: CGFloat = 16

    var maxDensity: Double {
        let peak = curves?.density.flatMap { $0.compactMap { $0 } }.max() ?? 2.4
        return max(1, peak * 1.06)
    }

    func x(_ logExposure: Double) -> CGFloat {
        CGFloat((logExposure - domain.lowerBound) / (domain.upperBound - domain.lowerBound)) * size.width
    }

    func value(x: CGFloat) -> Double {
        domain.lowerBound + Double(x / size.width) * (domain.upperBound - domain.lowerBound)
    }

    func y(_ density: Double) -> CGFloat {
        let height = size.height - top - bottom
        return top + height * CGFloat(1 - density / maxDensity)
    }

    /// Density of one layer where the film receives this log exposure (contrast applied).
    func density(channel: Int, logExposure: Double) -> Double? {
        guard let curves else { return nil }
        // the engine interpolates density at log E against log_exposure / gamma
        let target = logExposure * contrast
        let xs = curves.logExposure
        let ds = curves.density[channel]
        // spektrafilm's exposure axis is evenly spaced: index directly
        if xs.count > 2, let first = xs[0], let second = xs[1], second > first {
            let position = (target - first) / (second - first)
            let i = Int(position.rounded(.down))
            guard i >= 0, i + 1 < xs.count, let d0 = ds[i], let d1 = ds[i + 1] else { return nil }
            return d0 + (d1 - d0) * (position - Double(i))
        }
        for i in 1..<xs.count {
            guard let x0 = xs[i - 1], let x1 = xs[i], let d0 = ds[i - 1], let d1 = ds[i] else { continue }
            if target >= x0 && target <= x1 {
                let t = (target - x0) / max(x1 - x0, 1e-9)
                return d0 + (d1 - d0) * t
            }
        }
        return nil
    }

    /// Where the green layer's slope falls below a quarter of its steepest: the toe and the shoulder.
    var zones: (toe: ClosedRange<CGFloat>?, shoulder: ClosedRange<CGFloat>?)? {
        guard curves != nil else { return nil }
        let samples = stride(from: domain.lowerBound, through: domain.upperBound, by: 0.02).map { logE in
            (logE, density(channel: 1, logExposure: logE))
        }
        let points = samples.compactMap { sample in sample.1.map { (sample.0, $0) } }
        guard points.count > 3 else { return nil }
        var slopes: [(Double, Double, Double)] = []
        for i in 1..<points.count {
            slopes.append((points[i].0, points[i].1, abs(points[i].1 - points[i - 1].1) / 0.02))
        }
        let steepest = slopes.map(\.2).max() ?? 1
        let flat = slopes.filter { $0.2 < steepest * 0.25 }
        let densities = points.map(\.1)
        let middle = ((densities.min() ?? 0) + (densities.max() ?? 1)) / 2
        let low = flat.filter { $0.1 < middle }.map(\.0)
        let high = flat.filter { $0.1 >= middle }.map(\.0)
        func range(_ xs: [Double]) -> ClosedRange<CGFloat>? {
            guard let a = xs.min(), let b = xs.max(), x(b) - x(a) > 18 else { return nil }
            return max(0, x(a))...min(size.width, x(b))
        }
        return (range(low), range(high))
    }

    /// Toe and shoulder zones and the grid: fixed to the film.
    func drawBackground(in context: inout GraphicsContext) {
        let plotBottom = size.height - bottom
        if let zones {
            for zone in [zones.toe, zones.shoulder].compactMap({ $0 }) {
                context.fill(Path(CGRect(x: zone.lowerBound, y: 0, width: zone.upperBound - zone.lowerBound, height: plotBottom)),
                             with: .color(.white.opacity(0.035)))
            }
        }
        // grid: every two stops, and density steps of 0.5
        var grid = Path()
        for stop in stride(from: -10.0, through: 10.0, by: 2.0) {
            let gx = x(stop * 0.30103)
            guard gx > 0, gx < size.width else { continue }
            grid.move(to: CGPoint(x: gx, y: top - 6)); grid.addLine(to: CGPoint(x: gx, y: plotBottom))
        }
        for density in stride(from: 0.5, to: maxDensity, by: 0.5) {
            grid.move(to: CGPoint(x: 0, y: y(density))); grid.addLine(to: CGPoint(x: size.width, y: y(density)))
        }
        context.stroke(grid, with: .color(.scopeGrid), lineWidth: 1)
    }

    func drawPhoto(in context: inout GraphicsContext) {
        drawDistribution(in: &context, floor: size.height - bottom)
    }

    /// The scene's mid-gray: where it lands on the film.
    func drawMarker(in context: inout GraphicsContext) {
        let plotBottom = size.height - bottom
        let midX = x(shift)
        var marker = Path()
        marker.move(to: CGPoint(x: midX, y: top - 6)); marker.addLine(to: CGPoint(x: midX, y: plotBottom))
        context.stroke(marker, with: .color(.white.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        if let density = density(channel: 1, logExposure: shift) {
            let point = CGPoint(x: midX, y: y(density))
            context.fill(Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)), with: .color(.white))
            context.stroke(Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)),
                           with: .color(.black.opacity(0.6)), lineWidth: 1)
        }
    }

    /// The photo's exposures, as they land on the film.
    private func drawDistribution(in context: inout GraphicsContext, floor: CGFloat) {
        guard let histogram = curves?.histogram, let first = histogram.bins.first, !first.isEmpty else { return }
        let count = first.count
        let combined = (0..<count).map { i in Double(histogram.bins.reduce(0) { $0 + ($1[safe: i] ?? 0) }) }
        let sorted = combined.sorted(by: >)
        let reference = max(1, sorted[min(sorted.count - 1, 2)])
        let height = (floor - top) * 0.62
        let step = (histogram.hi - histogram.lo) / Double(count)
        var area = Path()
        area.move(to: CGPoint(x: x(histogram.lo + shift), y: floor))
        for (i, value) in combined.enumerated() {
            let logE = histogram.lo + (Double(i) + 0.5) * step + shift
            area.addLine(to: CGPoint(x: x(logE), y: floor - height * CGFloat(min((value / reference).squareRoot(), 1))))
        }
        area.addLine(to: CGPoint(x: x(histogram.hi + shift), y: floor))
        area.closeSubpath()
        context.fill(area, with: .linearGradient(Gradient(colors: [.white.opacity(0.22), .white.opacity(0.08)]),
                                                 startPoint: CGPoint(x: 0, y: floor - height), endPoint: CGPoint(x: 0, y: floor)))
    }

    func drawCurves(in context: inout GraphicsContext) {
        guard let curves else { return }
        for channel in [2, 1, 0] {
            var path = Path()
            var started = false
            for (i, logE) in curves.logExposure.enumerated() {
                guard let logE, let density = curves.density[channel][safe: i] ?? nil else { started = false; continue }
                let point = CGPoint(x: x(logE / contrast), y: y(density))
                guard point.x > -20, point.x < size.width + 20 else { continue }
                if started { path.addLine(to: point) } else { path.move(to: point); started = true }
            }
            let color = Color.layer(channel)
            // a soft halo under the line, drawn as a wide faint stroke (a blur filter costs far more)
            context.stroke(path, with: .color(color.opacity(0.18)), style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
            context.blendMode = .plusLighter
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            context.blendMode = .normal
        }
    }
}
