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
    static let label: CGFloat = 86
    static let value: CGFloat = 50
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
        return unit == "%" ? text + "%" : "\(text) \(unit)"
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
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { isEditing = false }
                    .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
                    .onAppear { focused = true }
            } else {
                Text(format.string(value))
                    .foregroundStyle(isChanged ? Color.textPrimary : Color.textMuted)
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

    @Environment(\.dragRange) private var dragRange
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.isEnabled) private var isEnabled
    @State private var fineAnchor: CGFloat?
    @State private var fineStart: Double = 0
    @State private var snapTrigger = 0

    private var span: Double { range.upperBound - range.lowerBound }

    var body: some View {
        HStack(spacing: Space.xs) {
            Text(title)
                .font(TypeStyle.label)
                .foregroundStyle(Color.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: Compact.label, alignment: .leading)
                .onTapGesture(count: 2, perform: reset)
            GeometryReader { geometry in
                Track(fraction: fraction(value), origin: fraction(defaultValue), style: style)
                    .contentShape(Rectangle())
                    .gesture(drag(width: geometry.size.width))
                    .simultaneousGesture(TapGesture(count: 2).onEnded(reset))
            }
            .frame(height: Compact.rowHeight)
            .focusable(interactions: .activate)
            .onMoveCommand(perform: move)
            EditableValue(value: $value, range: range, defaultValue: defaultValue, format: format)
                .frame(width: Compact.value)
        }
        .frame(height: Compact.rowHeight)
        .opacity(isEnabled ? 1 : 0.4)
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        .help(help ?? "")
        .contextMenu { Button("Reset \(title)", action: reset) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(format.string(value))
        .accessibilityAdjustableAction { direction in nudge(direction == .increment ? step : -step) }
    }

    private func fraction(_ v: Double) -> CGFloat {
        CGFloat((min(max(v, range.lowerBound), range.upperBound) - range.lowerBound) / span)
    }

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                dragRange(range)
                let usable = max(width - Track.thumbWidth, 1)
                var next: Double
                if NSEvent.modifierFlags.contains(.option) {
                    if fineAnchor == nil { fineAnchor = drag.location.x; fineStart = value }
                    next = fineStart + Double((drag.location.x - (fineAnchor ?? 0)) / usable) * span * 0.1
                } else {
                    fineAnchor = nil
                    next = range.lowerBound + Double((drag.location.x - Track.thumbWidth / 2) / usable) * span
                    if abs(next - defaultValue) < span * 0.015 {
                        if value != defaultValue { snapTrigger += 1 }
                        next = defaultValue
                    }
                }
                value = min(max(next, range.lowerBound), range.upperBound)
            }
            .onEnded { _ in
                fineAnchor = nil
                commitEdit()
            }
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
        value = defaultValue
        commitEdit()
    }
}

/// Thin track with a small pill thumb. The fill runs from the default value to the current one.
private struct Track: View {
    static let thumbWidth: CGFloat = 9
    static let thumbHeight: CGFloat = 14
    static let line: CGFloat = 3
    let fraction: CGFloat
    let origin: CGFloat
    let style: TrackStyle

    var body: some View {
        GeometryReader { geometry in
            let usable = max(geometry.size.width - Self.thumbWidth, 1)
            let x = Self.thumbWidth / 2 + usable * fraction
            let originX = Self.thumbWidth / 2 + usable * origin
            ZStack(alignment: .leading) {
                switch style {
                case .neutral:
                    Capsule().fill(Color.sliderTrack).frame(height: Self.line)
                    Capsule().fill(Color.selection).frame(width: abs(x - originX), height: Self.line).offset(x: min(x, originX))
                case .gradient(let colors):
                    Capsule().fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)).frame(height: Self.line)
                case .channel(let color):
                    Capsule().fill(LinearGradient(colors: [Color.sliderTrack, color], startPoint: .leading, endPoint: .trailing))
                        .frame(height: Self.line)
                }
                Capsule()
                    .fill(Color.sliderThumb)
                    .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                    .frame(width: Self.thumbWidth, height: Self.thumbHeight)
                    .offset(x: x - Self.thumbWidth / 2)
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

    var body: some View {
        VStack(alignment: .leading, spacing: Compact.cardSpacing + 2) {
            HStack(spacing: Space.xs) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.textMuted)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 8)
                Text(title)
                    .font(TypeStyle.cardTitle)
                    .foregroundStyle(isOn?.wrappedValue == false ? Color.textMuted : Color.textPrimary)
                Spacer(minLength: 0)
                accessory()
                if let isOn {
                    Toggle(title, isOn: Binding {
                        isOn.wrappedValue
                    } set: { on in
                        isOn.wrappedValue = on
                        if on { withAnimation(Motion.normal) { isExpanded = true } }
                        commitEdit()
                    })
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                }
            }
            .frame(height: 18)
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(Motion.normal) { isExpanded.toggle() } }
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

    var body: some View {
        PanelColumn(spacing: Compact.rowSpacing) {
            Button {
                withAnimation(Motion.normal) { isExpanded.toggle() }
            } label: {
                HStack(spacing: Space.xxs) {
                    Text("Fine-tune")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    Spacer()
                }
                .font(TypeStyle.caption)
                .foregroundStyle(Color.textMuted)
                .frame(height: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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

/// Label and a compact menu on one row, or a full-width menu without a label.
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
            Picker(title ?? "", selection: $selection) {
                ForEach(options, id: \.self) { Text(label($0)).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: selection) { commitEdit() }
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
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                let isSelected = option == selection
                Text(label(option))
                    .font(isSelected ? TypeStyle.captionStrong : TypeStyle.caption)
                    .foregroundStyle(isSelected ? Color.textPrimary : Color.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: Compact.rowHeight)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: Radius.control - 1)
                                .fill(Color.segmentSelected)
                                .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                                .matchedGeometryEffect(id: "selection", in: namespace)
                        } else if hovered == option {
                            RoundedRectangle(cornerRadius: Radius.control - 1).fill(Color.controlHover)
                        }
                    }
                    .overlay(alignment: .leading) {
                        // hairline dividers between unselected neighbours only
                        if index > 0, !isSelected, options[index - 1] != selection {
                            Rectangle().fill(Color.separator).frame(width: 1, height: 10)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(Motion.fast) { selection = option } }
                    .onHover { inside in hovered = inside ? option : (hovered == option ? nil : hovered) }
            }
        }
        .padding(1)
        .background(Color.control, in: RoundedRectangle(cornerRadius: Radius.control))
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

    var body: some View {
        HStack {
            Text(title).font(TypeStyle.captionStrong).foregroundStyle(Color.textMuted)
            Spacer()
            HStack(spacing: 2) {
                // dyes follow the layers as coated and as the dye-layer view shows them: yellow, magenta, cyan
                ForEach((dyes ? [.all, .blue, .green, .red] : ChannelChoice.allCases).filter { includesAll || $0 != .all }) { channel in
                    Button {
                        selection = channel
                    } label: {
                        Circle()
                            .fill(channel == .all
                                  ? AnyShapeStyle(AngularGradient(colors: dyes ? [.cyan, .pink, .yellow, .cyan] : [.red, .green, .blue, .red],
                                                                  center: .center))
                                  : AnyShapeStyle(dyes ? channel.dyeColor : channel.color))
                            .frame(width: 10, height: 10)
                            .padding(3)
                            .overlay(Circle().strokeBorder(Color.textPrimary, lineWidth: selection == channel ? 1.5 : 0))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(dyes ? channel.dyeLabel : channel.label)
                    .accessibilityLabel(dyes ? channel.dyeLabel : channel.label)
                    .accessibilityAddTraits(selection == channel ? .isSelected : [])
                }
            }
        }
        .frame(height: 18)
        .padding(.top, 2)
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
    @State private var snapTrigger = 0

    var body: some View {
        VStack(spacing: Compact.rowSpacing) {
            GeometryReader { geometry in
                let size = geometry.size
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
                    .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                    Circle()
                        .strokeBorder(Color.white, lineWidth: 2)
                        .background(Circle().fill(Color.black.opacity(0.2)))
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .frame(width: 12, height: 12)
                        .position(x: size.width / 2 * (1 + yellow / limit), y: size.height / 2 * (1 - magenta / limit))
                }
                .clipShape(RoundedRectangle(cornerRadius: Radius.small))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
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
                }.onEnded { _ in anchor = nil; commitEdit() })
                .simultaneousGesture(TapGesture(count: 2).onEnded { yellow = 0; magenta = 0; commitEdit() })
            }
            .frame(height: 88)
            .sensoryFeedback(.alignment, trigger: snapTrigger)
            .accessibilityElement()
            .accessibilityLabel("Print colour")
            .accessibilityValue("Yellow \(Int(yellow)), magenta \(Int(magenta))")

            HStack(spacing: Space.xs) {
                Text("Yellow").font(TypeStyle.label)
                EditableValue(value: $yellow, range: -limit...limit, defaultValue: 0, format: .cc, alignment: .leading)
                Spacer()
                Text("Magenta").font(TypeStyle.label)
                EditableValue(value: $magenta, range: -limit...limit, defaultValue: 0, format: .cc, alignment: .leading)
                    .frame(width: 30)
            }
            .frame(height: Compact.rowHeight)
        }
        .opacity(isEnabled ? 1 : 0.4)
    }

    private func clamp(_ value: Double) -> Double { min(max(value, -limit), limit) }
}

// MARK: - Levels

/// Output levels over the photo's histogram: drag the black and white handles.
struct LevelsControl: View {
    let histogram: Histogram?
    @Binding var black: Double
    @Binding var white: Double
    @Binding var blackOn: Bool
    @Binding var whiteOn: Bool
    @Environment(\.commitEdit) private var commitEdit
    @Environment(\.dragRange) private var dragRange
    @State private var dragging: Point?
    @State private var snapTrigger = 0

    private enum Point { case black, white }
    static let blackDefault = 0.01, whiteDefault = 0.98

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ScopeSurface {
                GeometryReader { geometry in
                    let size = geometry.size
                    let bar = CGRect(x: 8, y: size.height - 22, width: size.width - 16, height: 8)
                    ZStack(alignment: .topLeading) {
                        HistogramGraph(histogram: histogram, lumaOnly: true, plain: true)
                            .frame(width: bar.width, height: bar.minY - 12)
                            .offset(x: bar.minX, y: 6)
                        // where the paper's black and white land: everything outside is shaded
                        Rectangle().fill(.black.opacity(0.45))
                            .frame(width: max(0, bar.width * black), height: bar.minY - 6)
                            .offset(x: bar.minX, y: 0)
                            .opacity(blackOn ? 1 : 0)
                        Rectangle().fill(.black.opacity(0.45))
                            .frame(width: max(0, bar.width * (1 - white)), height: bar.minY - 6)
                            .offset(x: bar.minX + bar.width * white, y: 0)
                            .opacity(whiteOn ? 1 : 0)
                        LinearGradient(colors: [.black, .white], startPoint: .leading, endPoint: .trailing)
                            .frame(width: bar.width, height: bar.height)
                            .clipShape(Capsule())
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
                            .offset(x: bar.minX, y: bar.minY)
                        handle(.black, x: bar.minX + bar.width * black, y: bar.maxY + 1)
                        handle(.white, x: bar.minX + bar.width * white, y: bar.maxY + 1)
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        let value = Double((drag.location.x - bar.minX) / bar.width)
                        if dragging == nil {
                            // the nearer handle, so a click anywhere moves the right one
                            dragging = abs(value - black) <= abs(value - white) ? .black : .white
                        }
                        dragRange(dragging == .black ? 0...0.3 : 0.7...1)
                        set(dragging!, to: value)
                    }.onEnded { _ in dragging = nil; commitEdit() })
                    .onTapGesture(count: 2) {
                        black = Self.blackDefault; white = Self.whiteDefault
                        blackOn = false; whiteOn = false
                        commitEdit()
                    }
                    .pointerStyle(.columnResize)
                }
            }
            .frame(height: 104)
            .sensoryFeedback(.alignment, trigger: snapTrigger)
            .help("Drag the handles to set where the paper's black and white fall. Double-click to reset.")
            ReadoutRow {
                ScrubValue(title: blackOn ? "Black" : "Black (paper)", value: Binding { black } set: { black = $0; blackOn = true },
                           range: 0...0.3, defaultValue: Self.blackDefault, format: .with(3), sensitivity: 0.001)
                Spacer(minLength: 0)
                ScrubValue(title: whiteOn ? "White" : "White (paper)", value: Binding { white } set: { white = $0; whiteOn = true },
                           range: 0.7...1, defaultValue: Self.whiteDefault, format: .with(3), sensitivity: 0.001, alignment: .trailing)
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
            blackOn = true
        case .white:
            var next = min(max(value, 0.7), 1)
            if abs(next - Self.whiteDefault) < 0.004 { if white != Self.whiteDefault { snapTrigger += 1 }; next = Self.whiteDefault }
            white = (next * 1000).rounded() / 1000
            whiteOn = true
        }
    }

    private func handle(_ point: Point, x: CGFloat, y: CGFloat) -> some View {
        let on = point == .black ? blackOn : whiteOn
        let active = dragging == point
        return Triangle()
            .fill(point == .black ? Color.black : Color.white)
            .overlay(Triangle().stroke(Color.white.opacity(active ? 1 : 0.7), lineWidth: 1))
            .frame(width: active ? 15 : 13, height: active ? 12 : 11)
            .shadow(color: .black.opacity(0.5), radius: 1.5)
            .opacity(on ? 1 : 0.55)
            .position(x: x, y: y + 6)
            .allowsHitTesting(false)
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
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
                            .strokeBorder(isSelected ? Color.selection : Color.clear, lineWidth: 2)
                            .padding(-2)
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
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Immediate contact feedback with fixed geometry.
struct PressFeedbackStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(configuration.isPressed ? nil : Motion.fast, value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

// MARK: - Histogram

/// Luminance as a soft fill with smoothed RGB lines over it.
struct HistogramGraph: View {
    let histogram: Histogram?
    var lumaOnly = false
    /// Without its own well, for drawing inside an instrument.
    var plain = false

    var body: some View {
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
        .background(plain ? Color.clear : Color.well, in: RoundedRectangle(cornerRadius: Radius.small))
        .overlay { if histogram == nil { ProgressView().controlSize(.mini) } }
        .accessibilityElement()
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
