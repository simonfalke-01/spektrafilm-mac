import SwiftUI

/// Film formats drawn to scale from a common corner. Bigger film enlarges less, so grain and
/// halation shrink in the photo. Click a frame to shoot on it.
struct FormatInstrument: View {
    @Bindable var session: PhotoSession

    var body: some View {
        let camera = $session.cameraSettings
        VStack(alignment: .leading, spacing: Space.xs) {
            FormatChart(longEdge: camera.formatMM)
                .frame(height: 96)
            ReadoutRow {
                ScrubValue(title: "Long edge", value: camera.formatMM, range: 8...120, defaultValue: 36,
                           format: .with(1, "mm"), sensitivity: 0.006, logarithmic: true)
                ScrubValue(title: "Lens softness", value: camera.lensBlurUM, range: 0...20, defaultValue: 0,
                           format: .with(1, "µm"), sensitivity: 0.05)
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 1) {
                    Text("Grain scale").font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                    Text(UnitFormat.percent.string(36 / max(session.cameraSettings.formatMM, 1)))
                        .font(TypeStyle.value)
                        .foregroundStyle(Color.textMuted)
                        .help("Grain and halation size in the photo relative to 35 mm film")
                }
            }
        }
    }
}

private struct FormatChart: View {
    @Binding var longEdge: Double
    @Environment(\.commitEdit) private var commitEdit
    @State private var hovered: FilmFormat?

    /// Frame sizes (long × short edge, mm).
    private func frame(_ format: FilmFormat) -> CGSize {
        switch format {
        case .super8: CGSize(width: 8, height: 5.8)
        case .sixteen: CGSize(width: 12, height: 7.5)
        case .halfFrame: CGSize(width: 24, height: 18)
        case .thirtyFive: CGSize(width: 36, height: 24)
        case .sixFourFive: CGSize(width: 56, height: 41.5)
        case .sixSix: CGSize(width: 57, height: 56)
        case .sixSeven: CGSize(width: 70, height: 56)
        case .sixNine: CGSize(width: 84, height: 56)
        case .fourFive: CGSize(width: 120, height: 96)
        }
    }

    var body: some View {
        ScopeSurface {
            GeometryReader { geometry in
                let size = geometry.size
                let inset: CGFloat = 8
                let scale = min((size.width - inset * 2) / 120, (size.height - inset * 2) / 96)
                let origin = CGPoint(x: inset, y: size.height - inset)
                let selected = FilmFormat.matching(longEdge)
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for format in FilmFormat.allCases.reversed() {
                            let mm = frame(format)
                            let rect = CGRect(x: origin.x, y: origin.y - mm.height * scale, width: mm.width * scale, height: mm.height * scale)
                            let isSelected = format == selected
                            let isHovered = format == hovered
                            if isSelected {
                                context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(Color.accentColor.opacity(0.22)))
                            }
                            context.stroke(Path(roundedRect: rect, cornerRadius: 2),
                                           with: .color(isSelected ? Color.accentColor : .white.opacity(isHovered ? 0.7 : 0.22)),
                                           lineWidth: isSelected ? 1.5 : 1)
                        }
                        if selected == nil {
                            let rect = CGRect(x: origin.x, y: origin.y - longEdge * 2 / 3 * scale,
                                              width: longEdge * scale, height: longEdge * 2 / 3 * scale)
                            context.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(.accentColor),
                                           style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                        }
                    }
                    VStack(alignment: .trailing, spacing: 1) {
                        ScopeLabel(text: (hovered ?? selected)?.label ?? "Custom", emphasis: true)
                        let mm = (hovered ?? selected).map(frame) ?? CGSize(width: longEdge, height: longEdge * 2 / 3)
                        ScopeLabel(text: "\(UnitFormat.with(mm.width < 20 ? 1 : 0).string(mm.width)) × "
                                   + "\(UnitFormat.with(mm.height < 20 ? 1 : 0).string(mm.height)) mm")
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(6)
                    .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase { hovered = format(at: point, origin: origin, scale: scale) } else { hovered = nil }
                }
                .onTapGesture { point in
                    if let format = format(at: point, origin: origin, scale: scale) {
                        longEdge = format.longEdgeMM
                        commitEdit()
                    }
                }
                .pointerStyle(hovered == nil ? nil : .link)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Film format")
        .accessibilityValue(FilmFormat.matching(longEdge)?.label ?? "Custom, \(Int(longEdge)) mm")
        .accessibilityAdjustableAction { direction in
            let all = FilmFormat.allCases
            let index = all.firstIndex { $0.longEdgeMM >= longEdge - 0.25 } ?? 3
            let next = min(max(index + (direction == .increment ? 1 : -1), 0), all.count - 1)
            longEdge = all[next].longEdgeMM
            commitEdit()
        }
    }

    /// The smallest frame containing the point: frames share a corner, so each owns the band outside the smaller ones.
    private func format(at point: CGPoint, origin: CGPoint, scale: CGFloat) -> FilmFormat? {
        let x = (point.x - origin.x) / scale
        let y = (origin.y - point.y) / scale
        guard x >= 0, y >= 0 else { return nil }
        return FilmFormat.allCases
            .sorted { frame($0).width * frame($0).height < frame($1).width * frame($1).height }
            .first { x <= frame($0).width && y <= frame($0).height }
    }
}
