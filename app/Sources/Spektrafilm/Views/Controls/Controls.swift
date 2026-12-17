import AppKit
import SwiftUI

// MARK: - Edit commits

/// Called when an edit finishes, so undo gets one step. Equatable by owner so rows don't
/// invalidate on every environment update.
struct CommitAction: Equatable {
    var owner: ObjectIdentifier?
    var run: @MainActor () -> Void = {}
    static func == (lhs: CommitAction, rhs: CommitAction) -> Bool { lhs.owner == rhs.owner }
    @MainActor func callAsFunction() { run() }
}

/// Called while a control is dragged, with the range of the value it drags, so the preview can
/// prepare looks across that range and keep up at the display's refresh rate.
struct DragRangeHint: Equatable {
    var owner: ObjectIdentifier?
    var run: @MainActor ([ClosedRange<Double>]) -> Void = { _ in }
    static func == (lhs: DragRangeHint, rhs: DragRangeHint) -> Bool { lhs.owner == rhs.owner }
    /// A control that moves one value.
    @MainActor func callAsFunction(_ range: ClosedRange<Double>) { run([range]) }
    /// A pad that moves two values at once.
    @MainActor func callAsFunction(_ x: ClosedRange<Double>, _ y: ClosedRange<Double>) { run([x, y]) }
}

extension EnvironmentValues {
    @Entry var commitEdit = CommitAction()
    @Entry var dragRange = DragRangeHint()
}

/// Compact geometry shared by every row in a card.
enum Compact {
    static let rowHeight: CGFloat = 20
    static let rowSpacing: CGFloat = 4
    static let label: CGFloat = Size.labelColumn
    static let value: CGFloat = Size.valueColumn
    static let cardPadding: CGFloat = 10
    static let cardSpacing: CGFloat = 6
}

// MARK: - Column layout

/// Stacks rows at exactly the width offered. Unlike a VStack, a child that wants more room
/// can never widen the column or re-centre its siblings: panel geometry is fixed by the
/// panel, never by its content.
struct PanelColumn: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? Size.panelWidth
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let gaps = spacing * CGFloat(max(heights.filter { $0 > 0 }.count - 1, 0))
        return CGSize(width: width, height: heights.reduce(0, +) + gaps)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for subview in subviews {
            let height = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: height))
            if height > 0 { y += height + spacing }
        }
    }
}

// MARK: - Number formatting

struct UnitFormat: Equatable {
    var decimals = 2
    var unit = ""
    var signed = false
    var scale: Double = 1

    func string(_ value: Double) -> String {
        let shown = value * scale
        let factor = pow(10, Double(decimals))
        let rounded = (shown * factor).rounded() / factor
        var text = abs(rounded).formatted(.number.precision(.fractionLength(decimals)).grouping(.never))
        if rounded < 0 { text = "−" + text } else if signed && rounded > 0 { text = "+" + text }
        if unit.isEmpty { return text }
        return (unit == "%" || unit == "°") ? text + unit : "\(text) \(unit)"
    }

    func parse(_ text: String) -> Double? {
        let cleaned = text.replacingOccurrences(of: unit, with: "").replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        return Double(cleaned).map { $0 / scale }
    }

    static let ev = UnitFormat(decimals: 2, unit: "EV", signed: true)
    static let percent = UnitFormat(decimals: 0, unit: "%", scale: 100)
    static let cc = UnitFormat(decimals: 0, signed: true)
    static let plain = UnitFormat(decimals: 2)
    static func with(_ decimals: Int, _ unit: String = "", signed: Bool = false) -> UnitFormat {
        UnitFormat(decimals: decimals, unit: unit, signed: signed)
    }
}

/// A value readout you can click to type into. Dim at the default, bright once changed.
struct EditableValue: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    let format: UnitFormat
    var alignment: Alignment = .trailing
    var isEmphasized = false
    @Environment(\.commitEdit) private var commitEdit
    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var isChanged: Bool { abs(value - defaultValue) > (range.upperBound - range.lowerBound) * 0.0005 }

    var body: some View {
        Group {
            if isEditing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(alignment == .leading ? .leading : .trailing)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.controlHover, in: RoundedRectangle(cornerRadius: Radius.small))
                    .overlay(RoundedRectangle(cornerRadius: Radius.small)
                        .strokeBorder(Color.textPrimary.opacity(0.35), lineWidth: 1))
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { isEditing = false }
                    .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
                    .onAppear {
                        focused = true
                        DispatchQueue.main.async {
                            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                        }
                    }
            } else {
                Text(format.string(value))
                    .fontWeight(isEmphasized ? .medium : .regular)
                    .foregroundStyle(isEmphasized || isChanged ? Color.textPrimary : Color.textMuted)
                    .contentShape(Rectangle())
                    .onTapGesture { draft = format.string(value); isEditing = true }
                    .help("Click to type a value")
            }
        }
        .font(TypeStyle.value)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: alignment)
    }

    private func commit() {
        guard isEditing else { return }
        isEditing = false
        if let parsed = format.parse(draft) {
            value = min(max(parsed, range.lowerBound), range.upperBound)
            commitEdit()
        }
    }
}

// MARK: - Slider

enum TrackStyle {
    case neutral
    /// The track shows what moving does, e.g. blue to yellow.
    case gradient([Color])
    /// Per-channel values: from the track colour to the channel's colour.
    case channel(Color)

    static let temperature = TrackStyle.gradient([Color(red: 0.3, green: 0.55, blue: 1), Color(red: 1, green: 0.78, blue: 0.3)])
    static let tint = TrackStyle.gradient([Color(red: 0.3, green: 0.78, blue: 0.4), Color(red: 0.9, green: 0.3, blue: 0.8)])
    static let warmth = TrackStyle.gradient([Color(red: 0.55, green: 0.72, blue: 1), Color(red: 1, green: 0.7, blue: 0.42)])
    static let luminance = TrackStyle.gradient([Color(white: 0.16), Color(white: 0.46), Color(white: 0.84)])
    static let vibrance = TrackStyle.gradient([
        Color(white: 0.30), Color(white: 0.36),
        Color(hue: 0.12, saturation: 0.58, brightness: 0.64),
        Color(hue: 0.38, saturation: 0.54, brightness: 0.60),
        Color(hue: 0.62, saturation: 0.60, brightness: 0.64),
        Color(hue: 0.95, saturation: 0.62, brightness: 0.66)
    ])
    static let saturation = TrackStyle.gradient([
        Color(white: 0.26), Color(white: 0.34),
        Color(hue: 0.08, saturation: 0.70, brightness: 0.68),
        Color(hue: 0.34, saturation: 0.66, brightness: 0.64),
        Color(hue: 0.60, saturation: 0.70, brightness: 0.68),
        Color(hue: 0.94, saturation: 0.72, brightness: 0.70)
    ])
}

/// One compact row: label, track, value. Drag or click the track, Option for fine control,
/// double-click to reset, click the value to type. Snaps to the default.
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    var format: UnitFormat = .plain
    var step: Double = 0.01
    var style: TrackStyle = .neutral
    var help: String?
    var labelWidth: CGFloat = Compact.label
    var valueWidth: CGFloat = Compact.value
    var onEditingChanged: ((Bool) -> Void)?
    var onScrub: ((Double) -> Void)?
    var onScrubEnd: ((Double) -> Void)?

    @State private var scrubValue: Double?
    private var displayedValue: Double { scrubValue ?? value }
    private var readout: Binding<Double> {
        Binding { displayedValue } set: { value = $0 }
    }

    @Environment(\.dragRange) private var dragRange
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.isEnabled) private var isEnabled
    @State private var fineAnchor: CGFloat?
    @State private var fineStart: Double = 0
    @State private var isDragging = false
    @State private var isFineDragging = false
    @State private var suppressDrag = false
    @State private var isHoveringTrack = false
    @State private var snapTrigger = 0
    @State private var resetTrigger = 0

    private var span: Double { range.upperBound - range.lowerBound }
    private var isAtDefault: Bool { abs(displayedValue - defaultValue) <= span * 0.0005 }

    var body: some View {
        HStack(spacing: Space.xs) {
            Text(title)
                .font(TypeStyle.label)
                .foregroundStyle(isDragging ? Color.textPrimary : Color.textPrimary.opacity(isHoveringTrack ? 1 : 0.92))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: labelWidth, alignment: .leading)
                .onTapGesture(count: 2, perform: reset)
            GeometryReader { geometry in
                Track(fraction: fraction(displayedValue), origin: fraction(defaultValue), style: style,
                      isHovering: isHoveringTrack, isDragging: isDragging,
                      isFine: isFineDragging, isAtOrigin: isAtDefault)
                    .contentShape(Rectangle())
                    .onHover { isHoveringTrack = $0 }
                    .gesture(drag(width: geometry.size.width))
            }
            .frame(height: Compact.rowHeight)
            .focusable(interactions: .activate)
            .onMoveCommand(perform: move)
            EditableValue(value: readout, range: range, defaultValue: defaultValue, format: format,
                          isEmphasized: isDragging)
                .frame(width: valueWidth)
        }
        .frame(height: Compact.rowHeight)
        .opacity(isEnabled ? 1 : 0.4)
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
        .onDisappear {
            if scrubValue != nil { finishScrub(); commitEdit() }
        }
        .help(help ?? "")
        .contextMenu { Button("Reset \(title)", action: reset) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(format.string(displayedValue))
        .accessibilityAdjustableAction { direction in nudge(direction == .increment ? step : -step) }
    }

    private func fraction(_ v: Double) -> CGFloat {
        CGFloat((min(max(v, range.lowerBound), range.upperBound) - range.lowerBound) / span)
    }

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if !isDragging {
                    isDragging = true
                    if NSApp.currentEvent?.clickCount == 2 {
                        suppressDrag = true
                        reset()
                        return
                    }
                    suppressDrag = false
                    onEditingChanged?(true)
                }
                guard !suppressDrag else { return }
                dragRange(range)
                let usable = max(width - Track.thumbWidth, 1)
                let fine = NSEvent.modifierFlags.contains(.option)
                isFineDragging = fine
                var next: Double
                if fine {
                    if fineAnchor == nil { fineAnchor = drag.location.x; fineStart = displayedValue }
                    next = fineStart + Double((drag.location.x - (fineAnchor ?? 0)) / usable) * span * 0.1
                } else {
                    fineAnchor = nil
                    next = range.lowerBound + Double((drag.location.x - Track.thumbWidth / 2) / usable) * span
                    if abs(next - defaultValue) < span * 0.015 {
                        if displayedValue != defaultValue { snapTrigger += 1 }
                        next = defaultValue
                    }
                }
                let clamped = min(max(next, range.lowerBound), range.upperBound)
                guard clamped != displayedValue else { return }
                if let onScrub {
                    scrubValue = clamped
                    onScrub(clamped)
                } else {
                    value = clamped
                }
            }
            .onEnded { _ in
                let wasSuppressed = suppressDrag
                isDragging = false
                isFineDragging = false
                suppressDrag = false
                fineAnchor = nil
                if !wasSuppressed {
                    finishScrub()
                    onEditingChanged?(false)
                    commitEdit()
                }
            }
    }

    private func finishScrub() {
        guard let last = scrubValue else { return }
        scrubValue = nil
        if let onScrubEnd { onScrubEnd(last) } else { value = last }
    }

    private func move(_ direction: MoveCommandDirection) {
        let multiplier = NSEvent.modifierFlags.contains(.shift) ? 10.0 : 1.0
        switch direction {
        case .left, .down: nudge(-step * multiplier)
        case .right, .up: nudge(step * multiplier)
        @unknown default: break
        }
    }

    private func nudge(_ delta: Double) {
        value = min(max(value + delta, range.lowerBound), range.upperBound)
        commitEdit()
    }

    private func reset() {
        let changed = !isAtDefault
        withAnimation(Motion.detent) {
            value = defaultValue
        }
        if changed { resetTrigger += 1 }
        commitEdit()
    }
}

/// Thin studio track with a recessed bezel, precision origin detent, and machined pill thumb.
struct Track: View {
    static let thumbWidth: CGFloat = 9
    static let thumbHeight: CGFloat = 14
    static let line: CGFloat = Size.sliderTrack
    let fraction: CGFloat
    let origin: CGFloat
    let style: TrackStyle
    var isHovering = false
    var isDragging = false
    var isFine = false
    var isAtOrigin = false
    @Environment(\.colorScheme) private var colorScheme

    private var isActive: Bool { isDragging || isHovering }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let usable = max(width - Self.thumbWidth, 1)
            let x = Self.thumbWidth / 2 + usable * fraction
            let originX = Self.thumbWidth / 2 + usable * origin
            let hasFill = abs(fraction - origin) > 0.002
            let fillStart: CGFloat = origin <= 0.001 ? 0 : (origin >= 0.999 ? x : min(x, originX))
            let fillEnd: CGFloat = origin >= 0.999 ? width : (origin <= 0.001 ? x : max(x, originX))
            let activeThumbW: CGFloat = isDragging ? (isFine ? 8 : 8.5) : Self.thumbWidth
            let activeThumbH: CGFloat = isDragging ? 15 : Self.thumbHeight
            let detentLit = isActive && isAtOrigin
            ZStack(alignment: .leading) {
                // Recessed track body with subtle inner top edge
                ZStack(alignment: .leading) {
                    switch style {
                    case .neutral:
                        Capsule().fill(Color.sliderTrack)
                        if hasFill {
                            Capsule()
                                .fill(isDragging ? Color.textPrimary.opacity(0.62) : Color.sliderFill)
                                .frame(width: max(0, fillEnd - fillStart), height: Self.line)
                                .offset(x: fillStart)
                        }
                    case .gradient(let colors):
                        Capsule().fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                    case .channel(let color):
                        Capsule().fill(LinearGradient(colors: [Color.sliderTrack, color], startPoint: .leading, endPoint: .trailing))
                    }
                }
                .frame(height: Self.line)
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(Color.trackBorder, lineWidth: 0.5))

                // Calibrated instrument scale notches (9 evenly spaced ticks across thumb travel)
                // plus full-height center origin hairline peeking above and below the thumb at zero.
                Canvas { context, size in
                    let trackTop = size.height / 2 - Self.line / 2 - 1.5
                    let steps = width < 96 ? 4 : 8
                    let minorColor = isActive ? Color.textSecondary.opacity(0.45) : Color.tick.opacity(0.75)
                    for step in 0...steps {
                        let f = CGFloat(step) / CGFloat(steps)
                        let tx = Self.thumbWidth / 2 + usable * f
                        let isOriginTick = origin > 0.05 && origin < 0.95 && abs(f - origin) < 0.02
                        if isOriginTick { continue }
                        let tickH: CGFloat = 2.5
                        let rect = CGRect(x: tx - 0.5, y: trackTop - tickH, width: 1, height: tickH)
                        context.fill(Path(rect), with: .color(minorColor))
                    }
                    if origin > 0.05 && origin < 0.95 {
                        let tickW: CGFloat = detentLit ? 1.5 : 1
                        let topInset: CGFloat = detentLit ? 0.5 : 1.0
                        let color = detentLit ? Color.textPrimary.opacity(0.85) : Color.tick
                        // Peeks above and below the 14pt thumb so zero lock remains visible even when centered
                        let rect = CGRect(x: originX - tickW / 2, y: topInset, width: tickW, height: max(4, size.height - topInset * 2))
                        context.fill(Path(rect), with: .color(color))
                    }
                }
                .allowsHitTesting(false)

                // Machined studio thumb with subtle vertical bevel and vernier fine-mode groove
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: isActive
                                ? [Color.white, Color(white: colorScheme == .dark ? 0.92 : 0.97)]
                                : [Color(white: colorScheme == .dark ? 0.95 : 1.0), Color(white: colorScheme == .dark ? 0.85 : 0.95)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .overlay {
                        if isFine {
                            Capsule()
                                .fill(Color.black.opacity(0.38))
                                .frame(width: 1, height: 6)
                        }
                    }
                    .overlay(Capsule().strokeBorder(isDragging ? Color.black.opacity(0.45) : Color.thumbBorder, lineWidth: 0.5))
                    .shadow(color: .black.opacity(isDragging ? 0.48 : (isHovering ? 0.38 : 0.30)),
                            radius: isDragging ? 2.2 : (isHovering ? 1.6 : 1),
                            y: isDragging ? 1 : 0.5)
                    .frame(width: activeThumbW, height: activeThumbH)
                    .offset(x: x - activeThumbW / 2)
                    .animation(Motion.tactile, value: isDragging)
                    .animation(Motion.tactile, value: isHovering)
                    .animation(Motion.tactile, value: isFine)
            }
            .frame(height: geometry.size.height)
        }
    }
}

// MARK: - Cards

/// A compact card. With a switch, turning it on reveals the controls; the header toggles expansion.
struct AdjustmentCard<Content: View, Accessory: View>: View {
    let title: String
    var isOn: Binding<Bool>?
    @Binding var isExpanded: Bool
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content
    @Environment(\.commitEdit) private var commitEdit
    @State private var headerHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: Compact.cardSpacing + 2) {
            HStack(spacing: Space.xs) {
                Button {
                    withAnimation(Motion.normal) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(headerHovered ? Color.textPrimary : Color.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 8)
                        Text(title)
                            .font(TypeStyle.cardTitle)
                            .foregroundStyle(isOn?.wrappedValue == false ? Color.textMuted : Color.textPrimary)
                        Spacer(minLength: 0)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { headerHovered = $0 }
                .sensoryFeedback(.selection, trigger: isExpanded)
                accessory()
                if let isOn {
                    Toggle(title, isOn: Binding {
                        isOn.wrappedValue
                    } set: { on in
                        isOn.wrappedValue = on
                        withAnimation(Motion.normal) { isExpanded = on }
                        commitEdit()
                    })
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                }
            }
            .frame(height: 18)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
                PanelColumn(spacing: Compact.rowSpacing) {
                    content()
                }
                .disabled(isOn.map { !$0.wrappedValue } ?? false)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, Compact.cardPadding)
        .padding(.vertical, Compact.cardPadding - 2)
        .background(Color.card, in: RoundedRectangle(cornerRadius: Radius.card))
    }
}

extension AdjustmentCard where Accessory == EmptyView {
    init(title: String, isOn: Binding<Bool>? = nil, isExpanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, isOn: isOn, isExpanded: isExpanded, accessory: { EmptyView() }, content: content)
    }
}

/// Rarely needed depth at the end of a card. The whole row toggles it.
struct AdvancedSection<Content: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder var content: () -> Content
    @State private var hovered = false

    var body: some View {
        PanelColumn(spacing: Compact.rowSpacing) {
            Button {
                withAnimation(Motion.normal) { isExpanded.toggle() }
            } label: {
                HStack(spacing: Space.xxs) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 8)
                    Text("Fine-tune")
                    Spacer()
                }
                .font(TypeStyle.caption)
                .foregroundStyle(hovered ? Color.textPrimary : Color.textMuted)
                .frame(height: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .sensoryFeedback(.selection, trigger: isExpanded)
            .padding(.top, 2)
            if isExpanded {
                content()
            }
        }
    }
}

/// A small heading inside a card.
struct CardHeading: View {
    let title: String
    var body: some View {
        Text(title)
            .font(TypeStyle.captionStrong)
            .foregroundStyle(Color.textMuted)
            .frame(height: 16, alignment: .bottom)
    }
}

// MARK: - Choices

/// Full-width native macOS NSPopUpButton that fills the offered column width instead of
/// hugging its text like SwiftUI's default Picker(.menu).
struct NativePopUpButton<Option: Hashable>: NSViewRepresentable {
    @Binding var selection: Option
    let options: [Option]
    let label: (Option) -> String
    var onSelect: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        button.lineBreakMode = .byTruncatingTail
        button.isEnabled = context.environment.isEnabled
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.target = context.coordinator
        button.action = #selector(Coordinator.changed(_:))
        rebuild(button)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        button.isEnabled = context.environment.isEnabled
        let titles = options.map(label)
        if button.itemTitles != titles {
            rebuild(button)
        }
        if let idx = options.firstIndex(of: selection), button.indexOfSelectedItem != idx {
            button.selectItem(at: idx)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        let fitting = nsView.fittingSize
        let width = proposal.width ?? fitting.width
        return CGSize(width: max(44, width), height: fitting.height)
    }

    private func rebuild(_ button: NSPopUpButton) {
        button.removeAllItems()
        for option in options {
            button.addItem(withTitle: label(option))
        }
        if let idx = options.firstIndex(of: selection) {
            button.selectItem(at: idx)
        }
    }

    final class Coordinator: NSObject {
        var parent: NativePopUpButton
        init(parent: NativePopUpButton) { self.parent = parent }

        @MainActor @objc func changed(_ sender: NSPopUpButton) {
            let idx = sender.indexOfSelectedItem
            guard idx >= 0, idx < parent.options.count else { return }
            let chosen = parent.options[idx]
            if parent.selection != chosen {
                parent.selection = chosen
                parent.onSelect?()
            }
        }
    }
}

/// Full-width native macOS NSPopUpButton for action menus with sections, checkmarks, and dividers.
struct NativeActionPopUp: NSViewRepresentable {
    struct Entry {
        enum Kind {
            case item(title: String, checked: Bool = false, action: @MainActor () -> Void)
            case header(String)
            case divider
        }
        let kind: Kind
        static func item(_ title: String, checked: Bool = false, action: @escaping @MainActor () -> Void) -> Self {
            Self(kind: .item(title: title, checked: checked, action: action))
        }
        static func header(_ title: String) -> Self { Self(kind: .header(title)) }
        static let divider = Self(kind: .divider)
    }

    let title: String
    let entries: [Entry]
    var pullsDown = true

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: pullsDown)
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        button.lineBreakMode = .byTruncatingTail
        button.isEnabled = context.environment.isEnabled
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        updateMenu(button, coordinator: context.coordinator)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        button.isEnabled = context.environment.isEnabled
        if button.pullsDown != pullsDown { button.pullsDown = pullsDown }
        updateMenu(button, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        let fitting = nsView.fittingSize
        let width = proposal.width ?? fitting.width
        return CGSize(width: max(44, width), height: fitting.height)
    }

    private func updateMenu(_ button: NSPopUpButton, coordinator: Coordinator) {
        var signature: [String] = [pullsDown ? "PD" : "PU", title]
        var actions: [Int: @MainActor () -> Void] = [:]
        var tag = 1
        for entry in entries {
            switch entry.kind {
            case .divider:
                signature.append("-")
            case let .header(sectionTitle):
                signature.append("H:" + sectionTitle)
            case let .item(itemTitle, checked, action):
                signature.append((checked ? "*" : "") + itemTitle)
                actions[tag] = action
                tag += 1
            }
        }
        coordinator.actions = actions
        guard coordinator.lastSignature != signature else { return }
        coordinator.lastSignature = signature

        let menu = NSMenu()
        menu.autoenablesItems = false
        var selectedItem: NSMenuItem?
        if pullsDown {
            menu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        var currentTag = 1
        for entry in entries {
            switch entry.kind {
            case .divider:
                menu.addItem(.separator())
            case let .header(sectionTitle):
                menu.addItem(.sectionHeader(title: sectionTitle))
            case let .item(itemTitle, checked, _):
                let item = NSMenuItem(title: itemTitle, action: #selector(Coordinator.triggered(_:)), keyEquivalent: "")
                item.target = coordinator
                item.tag = currentTag
                item.state = checked ? .on : .off
                if checked { selectedItem = item }
                currentTag += 1
                menu.addItem(item)
            }
        }
        if !pullsDown && selectedItem == nil {
            let custom = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            custom.isEnabled = false
            custom.state = .on
            menu.insertItem(.separator(), at: 0)
            menu.insertItem(custom, at: 0)
            selectedItem = custom
        }
        button.menu = menu
        if !pullsDown, let selectedItem {
            button.select(selectedItem)
        }
    }

    final class Coordinator: NSObject {
        var actions: [Int: @MainActor () -> Void] = [:]
        var lastSignature: [String] = []

        @MainActor @objc func triggered(_ sender: NSMenuItem) {
            actions[sender.tag]?()
        }
    }
}

/// Label and a compact full-width native macOS menu on one row, or a full-width menu without a label.
struct MenuRow<Option: Hashable>: View {
    var title: String?
    @Binding var selection: Option
    let options: [Option]
    let label: (Option) -> String
    @Environment(\.commitEdit) private var commitEdit

    var body: some View {
        HStack(spacing: Space.xs) {
            if let title {
                Text(title).font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
            }
            NativePopUpButton(selection: $selection, options: options, label: label) {
                commitEdit()
            }
            .frame(maxWidth: .infinity)
        }
        .frame(minHeight: Compact.rowHeight)
    }
}

extension MenuRow where Option: LabeledOption {
    init(_ title: String?, selection: Binding<Option>) {
        self.init(title: title, selection: selection, options: Array(Option.allCases), label: { $0.label })
    }
}

/// Compact segmented choice, with an optional label column.
struct SegmentRow<Option: Hashable>: View {
    var title: String?
    @Binding var selection: Option
    let options: [Option]
    let label: (Option) -> String
    @Environment(\.commitEdit) private var commitEdit

    var body: some View {
        HStack(spacing: Space.xs) {
            if let title { Text(title).font(TypeStyle.label).frame(width: Compact.label, alignment: .leading) }
            CompactSegments(selection: $selection, options: options, label: label)
                .accessibilityLabel(title ?? "")
                .onChange(of: selection) { commitEdit() }
        }
        .frame(minHeight: Compact.rowHeight)
    }
}

/// A segmented control for narrow panels: segments share the width they are given
/// instead of demanding their natural width. Selection slides between segments.
struct CompactSegments<Option: Hashable>: View {
    @Binding var selection: Option
    let options: [Option]
    let label: (Option) -> String
    @State private var hovered: Option?
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                let isSelected = option == selection
                Text(label(option))
                    .font(isSelected ? TypeStyle.captionStrong : TypeStyle.caption)
                    .foregroundStyle(isSelected ? Color.textPrimary : Color.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: Compact.rowHeight - 2)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: Radius.control - 1)
                                .fill(Color.segmentSelected)
                                .overlay(RoundedRectangle(cornerRadius: Radius.control - 1)
                                    .strokeBorder(Color.segmentBorder, lineWidth: 0.5))
                                .matchedGeometryEffect(id: "selection", in: namespace)
                        } else if hovered == option {
                            RoundedRectangle(cornerRadius: Radius.control - 1).fill(Color.controlHover)
                        }
                    }
                    .overlay(alignment: .leading) {
                        // hairline dividers centered inside the 2pt gap between idle neighbours only
                        let showDivider = index > 0
                            && !isSelected && options[index - 1] != selection
                            && hovered != option && hovered != options[index - 1]
                        Rectangle()
                            .fill(Color.separator)
                            .frame(width: 1, height: 10)
                            .offset(x: -1.5)
                            .opacity(showDivider ? 1 : 0)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard option != selection else { return }
                        withAnimation(Motion.detent) { selection = option }
                    }
                    .onHover { inside in hovered = inside ? option : (hovered == option ? nil : hovered) }
            }
        }
        .padding(2)
        .background(Color.control, in: RoundedRectangle(cornerRadius: Radius.control))
        .sensoryFeedback(.selection, trigger: selection)
        .accessibilityRepresentation {
            Picker("", selection: $selection) {
                ForEach(options, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}

/// A checkbox with an optional one-line explanation.
struct CheckRow: View {
    let title: String
    @Binding var isOn: Bool
    var detail: String?
    @Environment(\.commitEdit) private var commitEdit

    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(TypeStyle.label)
            .onChange(of: isOn) { commitEdit() }
            .help(detail ?? "")
            .frame(minHeight: Compact.rowHeight)
    }
}

// MARK: - Per-channel values

enum ChannelChoice: String, CaseIterable, Identifiable {
    case all, red, green, blue
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: "All"
        case .red: "Red"
        case .green: "Green"
        case .blue: "Blue"
        }
    }
    var color: Color {
        switch self {
        case .all: Color(white: 0.8)
        case .red: Color(red: 0.95, green: 0.32, blue: 0.32)
        case .green: Color(red: 0.32, green: 0.8, blue: 0.42)
        case .blue: Color(red: 0.32, green: 0.55, blue: 1)
        }
    }
    var trackStyle: TrackStyle { self == .all ? .neutral : .channel(color) }

    /// Grain lives in the dyes each layer forms: cyan for red, magenta for green, yellow for blue.
    var dyeLabel: String {
        switch self {
        case .all: "All"
        case .red: "Cyan"
        case .green: "Magenta"
        case .blue: "Yellow"
        }
    }
    var dyeColor: Color {
        switch self {
        case .all: Color(white: 0.8)
        case .red: Color(red: 0.25, green: 0.85, blue: 0.97)
        case .green: Color(red: 0.97, green: 0.42, blue: 0.80)
        case .blue: Color(red: 1.0, green: 0.87, blue: 0.3)
        }
    }
    var dyeTrackStyle: TrackStyle { self == .all ? .neutral : .channel(dyeColor) }
}

/// Coloured dots choosing which channel the sliders below edit. All scales the three together.
struct ChannelSelector: View {
    let title: String
    @Binding var selection: ChannelChoice
    var includesAll = true
    /// Dye colours (cyan, magenta, yellow) for settings of the dyes rather than of the light.
    var dyes = false
    /// When non-nil, always reserves the quiet indicator dot slot underneath so height never jumps mid-drag.
    var modified: Set<ChannelChoice>? = nil
    @State private var hovered: ChannelChoice?

    var body: some View {
        HStack {
            Text(title).font(TypeStyle.captionStrong).foregroundStyle(Color.textMuted)
            Spacer()
            HStack(spacing: 3) {
                // dyes follow the layers as coated and as the dye-layer view shows them: yellow, magenta, cyan
                ForEach((dyes ? [.all, .blue, .green, .red] : ChannelChoice.allCases).filter { includesAll || $0 != .all }) { channel in
                    let isSelected = selection == channel
                    let isHovered = hovered == channel
                    Button {
                        withAnimation(Motion.detent) { selection = channel }
                    } label: {
                        VStack(spacing: 2) {
                            Circle()
                                .fill(channel == .all
                                      ? AnyShapeStyle(AngularGradient(colors: dyes ? [.cyan, .pink, .yellow, .cyan] : [.red, .green, .blue, .red],
                                                                      center: .center))
                                      : AnyShapeStyle(dyes ? channel.dyeColor : channel.color))
                                .frame(width: 10, height: 10)
                                .padding(3)
                                .overlay(
                                    Circle().strokeBorder(
                                        isSelected ? Color.textPrimary : (isHovered ? Color.textPrimary.opacity(0.38) : .clear),
                                        lineWidth: isSelected ? 1.5 : 1
                                    )
                                )
                                .animation(Motion.tactile, value: isSelected)
                                .animation(Motion.tactile, value: isHovered)
                            if let modified {
                                Circle()
                                    .fill(modified.contains(channel) ? Color.textSecondary : .clear)
                                    .frame(width: 3, height: 3)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressFeedbackStyle())
                    .onHover { inside in hovered = inside ? channel : (hovered == channel ? nil : hovered) }
                    .help(dyes ? channel.dyeLabel : channel.label)
                    .accessibilityLabel(dyes ? channel.dyeLabel : channel.label)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .frame(minHeight: 18)
        .padding(.top, 2)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

extension Binding where Value == RGBValue {
    func channel(_ choice: ChannelChoice) -> Binding<Double> {
        switch choice {
        case .red: return Binding<Double> { wrappedValue.r } set: { wrappedValue.r = $0 }
        case .green: return Binding<Double> { wrappedValue.g } set: { wrappedValue.g = $0 }
        case .blue: return Binding<Double> { wrappedValue.b } set: { wrappedValue.b = $0 }
        case .all: break
        }
        return Binding<Double> { (wrappedValue.r + wrappedValue.g + wrappedValue.b) / 3 } set: { mean in
            let current = (wrappedValue.r + wrappedValue.g + wrappedValue.b) / 3
            guard current > 0 else { wrappedValue = RGBValue(mean, mean, mean); return }
            let factor = mean / current
            wrappedValue = RGBValue(wrappedValue.r * factor, wrappedValue.g * factor, wrappedValue.b * factor)
        }
    }
}

extension RGBValue {
    func value(_ choice: ChannelChoice) -> Double {
        switch choice {
        case .red: r
        case .green: g
        case .blue: b
        case .all: (r + g + b) / 3
        }
    }
}

// MARK: - Filtration pad

/// Print colour on two axes, as with a darkroom colour analyser: blue to yellow across,
/// green to magenta up. Drag the puck, Option for fine control, double-click to centre.
struct FiltrationPad: View {
    @Binding var yellow: Double
    @Binding var magenta: Double
    var limit: Double = 50
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.dragRange) private var dragRange
    @Environment(\.isEnabled) private var isEnabled
    @State private var anchor: (point: CGPoint, y: Double, m: Double)?
    @State private var isDragging = false
    @State private var isHovering = false
    @State private var suppressDrag = false
    @State private var snapTrigger = 0
    @State private var resetTrigger = 0

    private var isCentered: Bool { abs(yellow) < 0.01 && abs(magenta) < 0.01 }

    var body: some View {
        VStack(spacing: Compact.rowSpacing) {
            ScopeSurface {
                GeometryReader { geometry in
                    let size = geometry.size
                    let active = isDragging || isHovering
                    ZStack {
                        LinearGradient(colors: [Color(red: 0.25, green: 0.42, blue: 0.9), Color(white: 0.5), Color(red: 0.92, green: 0.78, blue: 0.2)],
                                       startPoint: .leading, endPoint: .trailing)
                        LinearGradient(colors: [Color(red: 0.85, green: 0.25, blue: 0.75), .clear, Color(red: 0.25, green: 0.75, blue: 0.35)],
                                       startPoint: .top, endPoint: .bottom)
                            .blendMode(.overlay)
                        Path { path in
                            path.move(to: CGPoint(x: size.width / 2, y: 0)); path.addLine(to: CGPoint(x: size.width / 2, y: size.height))
                            path.move(to: CGPoint(x: 0, y: size.height / 2)); path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                        }
                        .stroke(Color.white.opacity(active && isCentered ? 0.65 : 0.35), lineWidth: 0.5)
                        Circle()
                            .strokeBorder(Color.white, lineWidth: isDragging ? 2 : 1.75)
                            .background(Circle().fill(Color.black.opacity(0.22)))
                            .shadow(color: .black.opacity(0.5), radius: isDragging ? 2.5 : 1.5)
                            .frame(width: isDragging ? 13 : (isHovering ? 12 : 11),
                                   height: isDragging ? 13 : (isHovering ? 12 : 11))
                            .position(x: size.width / 2 * (1 + yellow / limit), y: size.height / 2 * (1 - magenta / limit))
                            .animation(Motion.tactile, value: isDragging)
                            .animation(Motion.tactile, value: isHovering)
                    }
                    .contentShape(Rectangle())
                    .onHover { isHovering = $0 }
                    .pointerStyle(isDragging ? .grabActive : .grabIdle)
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        if !isDragging {
                            isDragging = true
                            if NSApp.currentEvent?.clickCount == 2 {
                                suppressDrag = true
                                let wasOff = !isCentered
                                withAnimation(Motion.detent) { yellow = 0; magenta = 0 }
                                if wasOff { resetTrigger += 1 }
                                commitEdit()
                                return
                            }
                            suppressDrag = false
                        }
                        guard !suppressDrag else { return }
                        dragRange(-limit...limit, -limit...limit)
                        if NSEvent.modifierFlags.contains(.option) {
                            if anchor == nil { anchor = (drag.location, yellow, magenta) }
                            let start = anchor!
                            yellow = clamp(start.y + Double((drag.location.x - start.point.x) / size.width) * limit * 0.2)
                            magenta = clamp(start.m - Double((drag.location.y - start.point.y) / size.height) * limit * 0.2)
                        } else {
                            anchor = nil
                            var y = (Double(drag.location.x / size.width) * 2 - 1) * limit
                            var m = (1 - Double(drag.location.y / size.height) * 2) * limit
                            if abs(y) < limit * 0.04 && abs(m) < limit * 0.04 {
                                if yellow != 0 || magenta != 0 { snapTrigger += 1 }
                                y = 0; m = 0
                            }
                            yellow = clamp(y.rounded())
                            magenta = clamp(m.rounded())
                        }
                    }.onEnded { _ in
                        let wasSuppressed = suppressDrag
                        isDragging = false
                        suppressDrag = false
                        anchor = nil
                        if !wasSuppressed { commitEdit() }
                    })
                }
            }
            .frame(height: 84)
            .sensoryFeedback(.alignment, trigger: snapTrigger)
            .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
            .accessibilityElement()
            .accessibilityLabel("Print color")
            .accessibilityValue("Yellow \(Int(yellow)), magenta \(Int(magenta))")

            VStack(spacing: Compact.rowSpacing) {
                SliderRow(
                    title: "Yellow",
                    value: $yellow,
                    range: -limit...limit,
                    defaultValue: 0,
                    format: .cc,
                    step: 1,
                    style: .gradient([Color(red: 0.28, green: 0.46, blue: 0.88), Color(white: 0.48), Color(red: 0.90, green: 0.76, blue: 0.22)])
                )
                SliderRow(
                    title: "Magenta",
                    value: $magenta,
                    range: -limit...limit,
                    defaultValue: 0,
                    format: .cc,
                    step: 1,
                    style: .gradient([Color(red: 0.26, green: 0.72, blue: 0.36), Color(white: 0.48), Color(red: 0.84, green: 0.28, blue: 0.74)])
                )
            }
        }
        .opacity(isEnabled ? 1 : 0.4)
    }

    private func clamp(_ value: Double) -> Double { min(max(value, -limit), limit) }
}

// MARK: - Levels

/// Output levels over the photo's histogram: crisp hairline boundaries matching Tone Curve,
/// paired with native aligned Black and White point sliders.
struct LevelsControl: View {
    let histogram: Histogram?
    @Binding var black: Double
    @Binding var white: Double
    @Binding var blackOn: Bool
    @Binding var whiteOn: Bool
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.dragRange) private var dragRange
    @State private var dragging: Point?
    @State private var hovered: Point?
    @State private var suppressDrag = false
    @State private var snapTrigger = 0
    @State private var resetTrigger = 0

    private enum Point { case black, white }
    static let blackDefault = 0.01, whiteDefault = 0.98

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ScopeSurface {
                GeometryReader { geometry in
                    let size = geometry.size
                    let inset: CGFloat = 6
                    let plotW = max(1, size.width - inset * 2)
                    let blackX = inset + plotW * black
                    let whiteX = inset + plotW * white
                    ZStack(alignment: .topLeading) {
                        HistogramGraph(histogram: histogram, lumaOnly: true, plain: true)
                            .frame(width: plotW, height: max(1, size.height - 10))
                            .offset(x: inset, y: 6)
                        // Subtle shaded clip zones outside black and white points
                        if blackOn && black > 0.001 {
                            Rectangle().fill(Color.black.opacity(0.45))
                                .frame(width: plotW * black, height: size.height)
                                .offset(x: inset, y: 0)
                        }
                        if whiteOn && white < 0.999 {
                            Rectangle().fill(Color.black.opacity(0.45))
                                .frame(width: plotW * (1 - white), height: size.height)
                                .offset(x: whiteX, y: 0)
                        }
                        // Quarter-tone hairline guides matching Tone Curve
                        Canvas { ctx, sz in
                            var grid = Path()
                            for i in 1...3 {
                                let x = inset + plotW * CGFloat(i) / 4
                                grid.move(to: CGPoint(x: x, y: 0))
                                grid.addLine(to: CGPoint(x: x, y: sz.height))
                            }
                            ctx.stroke(grid, with: .color(Color.white.opacity(0.06)), lineWidth: 0.5)
                        }
                        .allowsHitTesting(false)

                        marker(.black, x: blackX, height: size.height)
                        marker(.white, x: whiteX, height: size.height)
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let pt) = phase {
                            let val = Double((pt.x - inset) / plotW)
                            hovered = abs(val - black) <= abs(val - white) ? .black : .white
                        } else {
                            hovered = nil
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        let value = Double((drag.location.x - inset) / plotW)
                        if dragging == nil && !suppressDrag {
                            if NSApp.currentEvent?.clickCount == 2 {
                                suppressDrag = true
                                withAnimation(Motion.detent) {
                                    black = Self.blackDefault; white = Self.whiteDefault
                                    blackOn = false; whiteOn = false
                                }
                                resetTrigger += 1
                                commitEdit()
                                return
                            }
                            dragging = abs(value - black) <= abs(value - white) ? .black : .white
                        }
                        guard !suppressDrag, let dragging else { return }
                        dragRange(dragging == .black ? 0...0.3 : 0.7...1)
                        set(dragging, to: value)
                    }.onEnded { _ in
                        let wasSuppressed = suppressDrag
                        dragging = nil
                        suppressDrag = false
                        if !wasSuppressed { commitEdit() }
                    })
                    .pointerStyle(.columnResize)
                }
            }
            .frame(height: Size.histogramHeight)
            .sensoryFeedback(.alignment, trigger: snapTrigger)
            .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
            .help("Drag vertical markers to set black and white points. Double-click to reset to paper defaults.")

            VStack(spacing: Compact.rowSpacing) {
                SliderRow(
                    title: "Black",
                    value: Binding { black } set: { value in
                        black = value
                        blackOn = abs(value - Self.blackDefault) > 0.0005
                    },
                    range: 0...0.3,
                    defaultValue: Self.blackDefault,
                    format: .with(3),
                    step: 0.001,
                    help: "Output black point (paper default 0.010)."
                )
                SliderRow(
                    title: "White",
                    value: Binding { white } set: { value in
                        white = value
                        whiteOn = abs(value - Self.whiteDefault) > 0.0005
                    },
                    range: 0.7...1,
                    defaultValue: Self.whiteDefault,
                    format: .with(3),
                    step: 0.001,
                    help: "Output white point (paper default 0.980)."
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Levels")
    }

    private func set(_ point: Point, to value: Double) {
        switch point {
        case .black:
            var next = min(max(value, 0), 0.3)
            if abs(next - Self.blackDefault) < 0.004 { if black != Self.blackDefault { snapTrigger += 1 }; next = Self.blackDefault }
            black = (next * 1000).rounded() / 1000
            blackOn = abs(black - Self.blackDefault) > 0.0005
        case .white:
            var next = min(max(value, 0.7), 1)
            if abs(next - Self.whiteDefault) < 0.004 { if white != Self.whiteDefault { snapTrigger += 1 }; next = Self.whiteDefault }
            white = (next * 1000).rounded() / 1000
            whiteOn = abs(white - Self.whiteDefault) > 0.0005
        }
    }

    private func marker(_ point: Point, x: CGFloat, height: CGFloat) -> some View {
        let on = point == .black ? blackOn : whiteOn
        let active = dragging == point
        let near = hovered == point && dragging == nil
        let emphasis = active || near
        return ZStack {
            Rectangle()
                .fill(Color.white.opacity(emphasis ? 0.9 : (on ? 0.65 : 0.32)))
                .frame(width: active ? 1.5 : 1, height: height)
            Circle()
                .fill(point == .black ? Color(white: 0.14) : Color(white: 0.94))
                .overlay(Circle().strokeBorder(Color.white.opacity(emphasis ? 1 : 0.82), lineWidth: active ? 1.5 : 1.25))
                .frame(width: active ? 9 : (near ? 8 : 7), height: active ? 9 : (near ? 8 : 7))
                .position(x: 0.75, y: height - 9)
        }
        .frame(width: 1.5, height: height)
        .position(x: x, y: height / 2)
        .animation(Motion.tactile, value: active)
        .animation(Motion.tactile, value: near)
        .allowsHitTesting(false)
    }
}

// MARK: - Presets

/// A frame in a preset grid: the photo rendered with that choice, named underneath.
struct PresetTile: View {
    let title: String
    let image: NSImage?
    let isSelected: Bool
    var badge: String?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Color.thumbnailPlaceholder
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if let image {
                            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        } else {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Radius.tile))
                    .overlay(alignment: .topLeading) {
                        if let badge {
                            Text(badge).font(TypeStyle.captionStrong).padding(.horizontal, 3)
                                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 3))
                                .padding(2)
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: Radius.tile + 2)
                            .strokeBorder(isSelected ? Color.selection : (isHovered ? Color.textPrimary.opacity(0.28) : Color.clear),
                                          lineWidth: isSelected ? 2 : 1)
                            .padding(-2)
                            .animation(Motion.tactile, value: isHovered)
                    }
                Text(title)
                    .font(isSelected ? TypeStyle.captionStrong : TypeStyle.caption)
                    .foregroundStyle(isSelected || isHovered ? Color.textPrimary : Color.textMuted)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.9)
            }
            .padding(2)
        }
        .buttonStyle(PressFeedbackStyle())
        .onHover { isHovered = $0 }
        .sensoryFeedback(.selection, trigger: isSelected)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Immediate tactile press feedback with strictly fixed layout geometry.
struct PressFeedbackStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.76 : 1)
            .animation(configuration.isPressed ? nil : Motion.tactile, value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

// MARK: - Histogram

/// Luminance as a soft fill with smoothed RGB lines over it, plus optional corner clipping indicators.
struct HistogramGraph: View {
    let histogram: Histogram?
    var lumaOnly = false
    /// Without its own well, for drawing inside an instrument.
    var plain = false
    var showsShadowClipping: Binding<Bool>?
    var showsHighlightClipping: Binding<Bool>?
    var onHoverShadows: ((Bool) -> Void)?
    var onHoverHighlights: ((Bool) -> Void)?

    var body: some View {
        ZStack(alignment: .top) {
            Canvas { context, size in
                guard let histogram else { return }
                context.fill(area(histogram.luminance, size), with: .color(Color.textMuted.opacity(lumaOnly ? 0.5 : 0.3)))
                guard !lumaOnly else { return }
                for (values, color) in [(histogram.red, ChannelChoice.red.color),
                                        (histogram.green, ChannelChoice.green.color),
                                        (histogram.blue, ChannelChoice.blue.color)] {
                    context.stroke(line(values, size), with: .color(color), lineWidth: 1)
                }
            }
            if !plain, let showsShadowClipping, let showsHighlightClipping {
                HStack {
                    ClippingIndicator(
                        channels: histogram?.shadowChannels,
                        isOn: showsShadowClipping,
                        onHover: onHoverShadows,
                        help: "Shadow clipping overlay (J)"
                    )
                    Spacer()
                    ClippingIndicator(
                        channels: histogram?.highlightChannels,
                        isOn: showsHighlightClipping,
                        onHover: onHoverHighlights,
                        help: "Highlight clipping overlay (J)"
                    )
                }
                .padding(4)
            }
        }
        .background(plain ? Color.clear : Color.well, in: RoundedRectangle(cornerRadius: Radius.small))
        .overlay { if histogram == nil { ProgressView().controlSize(.mini) } }
        .accessibilityElement(children: plain ? .ignore : .contain)
        .accessibilityLabel("Histogram")
    }

    private func point(_ index: Int, _ value: Double, _ count: Int, _ size: CGSize) -> CGPoint {
        CGPoint(x: CGFloat(index) / CGFloat(max(count - 1, 1)) * size.width, y: size.height - CGFloat(value) * (size.height - 2))
    }

    private func line(_ values: [Double], _ size: CGSize) -> Path {
        Path { path in
            for (index, value) in values.enumerated() {
                let p = point(index, value, values.count, size)
                if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
        }
    }

    private func area(_ values: [Double], _ size: CGSize) -> Path {
        var path = line(values, size)
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.addLine(to: CGPoint(x: 0, y: size.height))
        path.closeSubpath()
        return path
    }
}

private struct ClippingIndicator: View {
    let channels: Histogram.ClippedChannels?
    @Binding var isOn: Bool
    var onHover: ((Bool) -> Void)?
    let help: String
    @State private var hovering = false

    private var indicatorColor: Color {
        guard let c = channels, c.any else {
            return isOn || hovering ? Color.textSecondary : Color.textSubtle.opacity(0.6)
        }
        switch (c.red, c.green, c.blue) {
        case (true, true, true): return Color.textPrimary
        case (true, true, false): return Color(red: 1.0, green: 0.84, blue: 0.25)
        case (false, true, true): return Color(red: 0.30, green: 0.86, blue: 0.96)
        case (true, false, true): return Color(red: 0.96, green: 0.38, blue: 0.82)
        case (true, false, false): return ChannelChoice.red.color
        case (false, true, false): return ChannelChoice.green.color
        case (false, false, true): return ChannelChoice.blue.color
        default: return Color.textSubtle.opacity(0.6)
        }
    }

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Image(systemName: "triangle.fill")
                .font(.system(size: 7.5))
                .foregroundStyle(indicatorColor)
                .frame(width: 16, height: 16)
                .background(
                    isOn ? Color.segmentSelected : (hovering ? Color.controlHover : .clear),
                    in: RoundedRectangle(cornerRadius: Radius.small)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.small)
                        .strokeBorder(isOn ? Color.segmentBorder : .clear, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedbackStyle())
        .onHover { inside in
            hovering = inside
            onHover?(inside)
        }
        .sensoryFeedback(.selection, trigger: isOn)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
