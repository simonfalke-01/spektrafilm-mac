import AppKit
import SwiftUI

// Instruments are plots and specimens of the film's physics that are also the controls:
// you drag the thing itself (a curve, a glow, a crystal layer), not a slider about it.
// Every instrument follows the same rules:
// * values change live while dragging, and one undo step is recorded when the drag ends;
// * ⌥ while dragging gives fine control; double-click restores the defaults;
// * the exact values sit underneath as scrubbable readouts (drag sideways, click to type);
// * the system focus ring, arrow keys and VoiceOver adjust the primary value.

/// The recessed glass an instrument is drawn on.
struct ScopeSurface<Content: View>: View {
    var cornerRadius: CGFloat = Radius.medium
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .background(Color.scope, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(LinearGradient(colors: [.black.opacity(0.55), .white.opacity(0.07)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

/// A labelled value under an instrument: drag sideways to scrub, click to type.
/// Dim while at its default, bright once changed.
struct ScrubValue: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    var format: UnitFormat = .plain
    /// Value change per point of horizontal drag; logarithmic values scale by this factor per point instead.
    var sensitivity: Double
    var logarithmic = false
    var alignment: HorizontalAlignment = .leading
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.dragRange) private var dragRange
    @Environment(\.isEnabled) private var isEnabled
    @State private var start: Double?
    @State private var isHovering = false
    @State private var snapTrigger = 0
    @State private var resetTrigger = 0

    private var isChanged: Bool { abs(value - defaultValue) > (range.upperBound - range.lowerBound) * 0.0005 }
    private var isScrubbing: Bool { start != nil }

    var body: some View {
        VStack(alignment: alignment, spacing: 1) {
            Text(title)
                .font(TypeStyle.caption)
                .foregroundStyle(isScrubbing || isHovering ? Color.textPrimary : Color.textMuted)
                .lineLimit(1)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
                .onTapGesture(count: 2) {
                    let wasChanged = isChanged
                    withAnimation(Motion.detent) { value = defaultValue }
                    if wasChanged { resetTrigger += 1 }
                    commitEdit()
                }
                .gesture(scrub)
                .pointerStyle(isEnabled ? .columnResize : nil)
            EditableValue(value: $value, range: range, defaultValue: defaultValue, format: format,
                          alignment: alignment == .trailing ? .trailing : .leading,
                          isEmphasized: isScrubbing)
                .gesture(scrub)
        }
        .fixedSize(horizontal: false, vertical: true)
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
        .contextMenu {
            Button("Reset \(title)") { value = defaultValue; commitEdit() }.disabled(!isChanged)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(format.string(value))
        .accessibilityAdjustableAction { direction in
            let step = logarithmic ? value * 0.05 : (range.upperBound - range.lowerBound) / 100
            value = clamp(value + (direction == .increment ? step : -step))
            commitEdit()
        }
    }

    private var scrub: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { drag in
                if start == nil { start = value }
                dragRange(range)
                let fine = NSEvent.modifierFlags.contains(.option) ? 0.2 : 1
                let distance = Double(drag.translation.width) * fine
                var next = logarithmic ? start! * pow(1 + sensitivity, distance) : start! + distance * sensitivity
                let snapZone = logarithmic ? abs(defaultValue) * 0.03 : sensitivity * 4
                if abs(next - defaultValue) < snapZone {
                    if value != defaultValue { snapTrigger += 1 }
                    next = defaultValue
                }
                value = clamp(next)
            }
            .onEnded { _ in start = nil; commitEdit() }
    }

    private func clamp(_ x: Double) -> Double { min(max(x, range.lowerBound), range.upperBound) }
}

/// Lays out readouts in equal columns under an instrument.
struct ReadoutRow<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(alignment: .top, spacing: Space.xs) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Drag state shared by the instruments: remembers where the drag began and which axis it took.
struct DragAnchor {
    enum Axis { case undecided, horizontal, vertical, free }
    var axis = Axis.undecided
    var values: [Double] = []

    /// Locks to the dominant direction after a few points of travel; ⇧ keeps both axes.
    mutating func resolve(_ translation: CGSize) -> Axis {
        if axis == .undecided {
            if NSEvent.modifierFlags.contains(.shift) {
                axis = .free
            } else if max(abs(translation.width), abs(translation.height)) > 3 {
                axis = abs(translation.width) >= abs(translation.height) ? .horizontal : .vertical
            }
        }
        return axis
    }

    static var fineFactor: Double { NSEvent.modifierFlags.contains(.option) ? 0.2 : 1 }
}

extension Color {
    static func layer(_ index: Int) -> Color {
        switch index {
        case 0: .layerRed
        case 1: .layerGreen
        default: .layerBlue
        }
    }
}

/// Tiny text drawn inside a scope.
struct ScopeLabel: View {
    let text: String
    var emphasis = false
    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: emphasis ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(emphasis ? Color.scopeText : Color.scopeLabel)
            .lineLimit(1)
    }
}

/// Unified translucent overlay chip for controls and live readouts drawn inside instrument scopes.
struct ScopeChip<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: Space.xxs, content: content)
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(Color.scopeText)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(Color.scope.opacity(0.78), in: RoundedRectangle(cornerRadius: Radius.small))
            .overlay(RoundedRectangle(cornerRadius: Radius.small)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
            .contentShape(RoundedRectangle(cornerRadius: Radius.small))
            .fixedSize()
    }
}
