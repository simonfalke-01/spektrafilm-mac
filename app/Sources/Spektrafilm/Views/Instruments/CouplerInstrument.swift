import SwiftUI

/// DIR couplers: as a layer develops it releases inhibitors that hold back development in
/// itself and in the other layers. The matrix shows who inhibits whom (rows release, columns
/// receive); drag a cell up or down. The edge plot shows what diffusion does: inhibitors
/// spreading across an edge overshoot it, the adjacency effect that makes film look sharp.
struct CouplerInstrument: View {
    @Bindable var session: PhotoSession

    var body: some View {
        let couplers = $session.filmCouplers
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .top, spacing: Space.xs) {
                CouplerMatrix(session: session)
                    .frame(width: 132, height: 108)
                EdgeEffectPlot(couplers: couplers, sameDefault: sameDefault)
                    .frame(height: 108)
            }
            ReadoutRow {
                ScrubValue(title: "Amount", value: couplers.amount, range: 0...2, defaultValue: 1,
                           format: .percent, sensitivity: 0.01)
                ScrubValue(title: "Own layer", value: couplers.sameLayer, range: 0...2, defaultValue: 1,
                           format: .percent, sensitivity: 0.01)
                ScrubValue(title: "Others", value: couplers.interLayer, range: 0...2, defaultValue: 1,
                           format: .percent, sensitivity: 0.01)
                ScrubValue(title: "Diffusion", value: couplers.diffusionUM, range: 0...50, defaultValue: 20,
                           format: .with(0, "µm"), sensitivity: 0.15)
            }
        }
    }

    private var sameDefault: RGBValue { RGBValue(session.film?.defaults?.couplerGammaSame ?? [0.34, 0.32, 0.27]) }
}

/// Inhibition strengths: row = the layer that develops, column = the layer it holds back.
private struct CouplerMatrix: View {
    @Bindable var session: PhotoSession
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.dragRange) private var dragRange
    @State private var dragging: Cell?
    @State private var start = 0.0
    @State private var hovered: Cell?

    private struct Cell: Hashable { let from: Int; let to: Int }

    var body: some View {
        ScopeSurface {
            GeometryReader { geometry in
                let header: CGFloat = 14
                let cellWidth = (geometry.size.width - header - 4) / 3
                let cellHeight = (geometry.size.height - header - 4) / 3
                ZStack(alignment: .topLeading) {
                    // column and row headers: who receives, who releases
                    ForEach(0..<3, id: \.self) { index in
                        Circle().fill(Color.layer(index)).frame(width: 6, height: 6)
                            .position(x: header + 2 + cellWidth * (CGFloat(index) + 0.5), y: header / 2 + 1)
                        Circle().fill(Color.layer(index)).frame(width: 6, height: 6)
                            .position(x: header / 2 + 1, y: header + 2 + cellHeight * (CGFloat(index) + 0.5))
                    }
                    ForEach(0..<9, id: \.self) { index in
                        let cell = Cell(from: index / 3, to: index % 3)
                        cellView(cell)
                            .frame(width: cellWidth - 3, height: cellHeight - 3)
                            .position(x: header + 2 + cellWidth * (CGFloat(cell.to) + 0.5),
                                      y: header + 2 + cellHeight * (CGFloat(cell.from) + 0.5))
                            .onHover { inside in hovered = inside ? cell : (hovered == cell ? nil : hovered) }
                            .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                                if dragging == nil { dragging = cell; start = value(cell) }
                                dragRange(0...1)
                                let next = start - Double(drag.translation.height) * 0.004 * DragAnchor.fineFactor
                                setValue((min(max(next, 0), 1) * 1000).rounded() / 1000, cell)
                            }.onEnded { _ in dragging = nil; commitEdit() })
                            .onTapGesture(count: 2) { setValue(defaultValue(cell), cell); commitEdit() }
                            .pointerStyle(.rowResize)
                            .help("\(name(cell.from)) inhibits \(cell.from == cell.to ? "itself" : name(cell.to).lowercased()). "
                                  + "Drag up or down; double-click for the stock's value.")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inhibition between layers")
    }

    private func cellView(_ cell: Cell) -> some View {
        let raw = value(cell)
        let effective = raw * (cell.from == cell.to ? couplers.sameLayer : couplers.interLayer) * couplers.amount
        let active = dragging == cell || hovered == cell
        let changed = abs(raw - defaultValue(cell)) > 0.0005
        return RoundedRectangle(cornerRadius: 4)
            .fill(LinearGradient(colors: [Color.layer(cell.from).opacity(0.25 + min(effective, 1) * 0.6),
                                          Color.layer(cell.to).opacity(0.25 + min(effective, 1) * 0.6)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing)
                .opacity(0.25 + min(effective / 0.45, 1) * 0.75))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(active ? Color.white.opacity(0.9) : .clear, lineWidth: 1.5)
            }
            .overlay {
                Text(String(format: "%.2f", raw).replacingOccurrences(of: "0.", with: "."))
                    .font(.system(size: 10, weight: changed ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(.white.opacity(changed ? 1 : 0.8))
                    .shadow(color: .black.opacity(0.6), radius: 1)
            }
            .accessibilityElement()
            .accessibilityLabel("\(name(cell.from)) onto \(name(cell.to).lowercased())")
            .accessibilityValue(UnitFormat.with(2).string(raw))
            .accessibilityAdjustableAction { direction in
                setValue(min(max(raw + (direction == .increment ? 0.02 : -0.02), 0), 1), cell)
                commitEdit()
            }
    }

    private var couplers: FilmSettings.Couplers { session.filmCouplers }
    private var stock: StockDefaults? { session.film?.defaults }

    private func name(_ channel: Int) -> String { ["Red", "Green", "Blue"][channel] }

    private func defaults(from: Int) -> [Double] {
        switch from {
        case 0: stock?.couplerRToGB ?? [0.35, 0.3]
        case 1: stock?.couplerGToRB ?? [0.15, 0.35]
        default: stock?.couplerBToRG ?? [0.17, 0.23]
        }
    }

    private func defaultValue(_ cell: Cell) -> Double {
        if cell.from == cell.to { return (stock?.couplerGammaSame ?? [0.34, 0.32, 0.27])[cell.from] }
        let others = [0, 1, 2].filter { $0 != cell.from }
        return defaults(from: cell.from)[others.firstIndex(of: cell.to) ?? 0]
    }

    private func pair(from: Int) -> PairValue? {
        switch from {
        case 0: couplers.redToGreenBlue
        case 1: couplers.greenToRedBlue
        default: couplers.blueToRedGreen
        }
    }

    private func value(_ cell: Cell) -> Double {
        if cell.from == cell.to {
            return (couplers.gammaSameLayer ?? RGBValue(stock?.couplerGammaSame ?? [0.34, 0.32, 0.27])).array[cell.from]
        }
        let others = [0, 1, 2].filter { $0 != cell.from }
        let values = pair(from: cell.from) ?? PairValue(defaults(from: cell.from))
        return others.firstIndex(of: cell.to) == 0 ? values.first : values.second
    }

    private func setValue(_ newValue: Double, _ cell: Cell) {
        var look = session.filmCouplers
        if cell.from == cell.to {
            var same = look.gammaSameLayer ?? RGBValue(stock?.couplerGammaSame ?? [0.34, 0.32, 0.27])
            switch cell.from {
            case 0: same.r = newValue
            case 1: same.g = newValue
            default: same.b = newValue
            }
            look.gammaSameLayer = same
        } else {
            let others = [0, 1, 2].filter { $0 != cell.from }
            var values = pair(from: cell.from) ?? PairValue(defaults(from: cell.from))
            if others.firstIndex(of: cell.to) == 0 { values.first = newValue } else { values.second = newValue }
            switch cell.from {
            case 0: look.redToGreenBlue = values
            case 1: look.greenToRedBlue = values
            default: look.blueToRedGreen = values
            }
        }
        session.filmCouplers = look
    }
}

/// Density across a sharp edge, before (dashed) and after inhibitors diffuse across it.
/// Drag sideways for how far they travel, up and down for how strong they are.
private struct EdgeEffectPlot: View {
    @Binding var couplers: FilmSettings.Couplers
    let sameDefault: RGBValue
    @Environment(\.commitEdit) private var commitEdit
    @State private var anchor: DragAnchor?

    /// Distance shown either side of the edge, in µm.
    private let halfWidth = 120.0

    var body: some View {
        ScopeSurface {
            GeometryReader { geometry in
                let size = geometry.size
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in draw(&context, size: size) }
                    HStack {
                        ScopeLabel(text: "Edge")
                        Spacer()
                        ScopeLabel(text: "\(Int(halfWidth * 2)) µm")
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                    if anchor == nil { anchor = DragAnchor(values: [couplers.diffusionUM, couplers.amount]) }
                    let axis = anchor!.resolve(drag.translation)
                    let fine = DragAnchor.fineFactor
                    if axis == .horizontal || axis == .free {
                        let next = anchor!.values[0] + Double(drag.translation.width) * 0.2 * fine
                        couplers.diffusionUM = (min(max(next, 0), 50) * 2).rounded() / 2
                    }
                    if axis == .vertical || axis == .free {
                        let next = anchor!.values[1] - Double(drag.translation.height) * 0.01 * fine
                        couplers.amount = (min(max(next, 0), 2) * 100).rounded() / 100
                    }
                }.onEnded { _ in anchor = nil; commitEdit() })
                .onTapGesture(count: 2) { couplers.diffusionUM = 20; couplers.amount = 1; commitEdit() }
                .pointerStyle(anchor == nil ? .grabIdle : .grabActive)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Edge effect")
        .accessibilityValue("Diffusion \(Int(couplers.diffusionUM)) µm, amount \(UnitFormat.percent.string(couplers.amount))")
        .accessibilityAdjustableAction { direction in
            couplers.diffusionUM = min(max(couplers.diffusionUM + (direction == .increment ? 2 : -2), 0), 50)
            commitEdit()
        }
        .help("Density across an edge. Drag sideways for diffusion, up and down for strength.")
    }

    /// A step edge, then the same edge with inhibitor diffusion: an unsharp mask whose
    /// radius is the diffusion length and whose strength follows the same-layer inhibition.
    private func profile(samples: Int) -> (before: [Double], after: [Double]) {
        let low = 0.45, high = 1.35
        let positions = (0..<samples).map { -halfWidth + 2 * halfWidth * Double($0) / Double(samples - 1) }
        let before = positions.map { $0 < 0 ? low : high }
        guard couplers.on, couplers.diffusionUM > 0.5 else { return (before, before) }
        let sigma = couplers.diffusionUM
        let blurred = positions.map { x in
            // a blurred step is an error function
            low + (high - low) * 0.5 * (1 + erf(x / (sigma * 2.0.squareRoot())))
        }
        let strength = couplers.amount * couplers.sameLayer * (sameDefault.array.reduce(0, +) / 3) * 2.2
        let after = zip(before, blurred).map { d, b in d + strength * (d - b) }
        return (before, after)
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize) {
        let (before, after) = profile(samples: 120)
        let top: CGFloat = 18, bottom: CGFloat = 8
        let lo = 0.0, hi = 1.9
        func point(_ i: Int, _ d: Double) -> CGPoint {
            CGPoint(x: size.width * CGFloat(i) / CGFloat(before.count - 1),
                    y: top + (size.height - top - bottom) * CGFloat(1 - (d - lo) / (hi - lo)))
        }
        var center = Path()
        center.move(to: CGPoint(x: size.width / 2, y: top - 4)); center.addLine(to: CGPoint(x: size.width / 2, y: size.height))
        context.stroke(center, with: .color(.scopeGrid), lineWidth: 1)

        var dashed = Path()
        for (i, d) in before.enumerated() { i == 0 ? dashed.move(to: point(i, d)) : dashed.addLine(to: point(i, d)) }
        context.stroke(dashed, with: .color(.white.opacity(0.3)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

        var line = Path()
        var fill = Path()
        fill.move(to: CGPoint(x: 0, y: size.height))
        for (i, d) in after.enumerated() {
            i == 0 ? line.move(to: point(i, d)) : line.addLine(to: point(i, d))
            fill.addLine(to: point(i, d))
        }
        fill.addLine(to: CGPoint(x: size.width, y: size.height))
        fill.closeSubpath()
        context.fill(fill, with: .linearGradient(Gradient(colors: [.white.opacity(0.16), .white.opacity(0.02)]),
                                                 startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: size.height)))
        context.stroke(line, with: .color(.white.opacity(0.92)), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
    }
}
