import SwiftUI

/// Each tool owns one panel. The strip, the Tools menu and ⌘1–⌘6 switch between them.
enum Tool: String, CaseIterable, Identifiable {
    case film, print, scan, develop, looks, science
    var id: String { rawValue }
    var title: String {
        switch self {
        case .film: "Film"
        case .print: "Print"
        case .scan: "Scan"
        case .develop: "Develop"
        case .looks: "Looks"
        case .science: "Color Science"
        }
    }
    var symbol: String {
        switch self {
        case .film: "film"
        case .print: "printer"
        case .scan: "scanner"
        case .develop: "camera.aperture"
        case .looks: "square.stack.3d.up"
        case .science: "atom"
        }
    }
    var shortcut: KeyEquivalent {
        switch self {
        case .film: "1"
        case .print: "2"
        case .scan: "3"
        case .develop: "4"
        case .looks: "5"
        case .science: "6"
        }
    }
    /// Panels for photographic decisions show the histogram; library-style panels don't.
    var showsHistogram: Bool { self != .looks }
}

/// Vertical strip of tools floating beside the panel.
struct ToolStrip: View {
    @Bindable var session: PhotoSession

    var body: some View {
        GlassEffectContainer {
            VStack(spacing: Space.xxs) {
                ForEach(Tool.allCases) { tool in
                    Button {
                        withAnimation(Motion.fast) { session.tool = tool }
                    } label: {
                        Image(systemName: tool.symbol)
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: Size.toolButton, height: Size.toolButton)
                            .foregroundStyle(session.tool == tool ? Color.textPrimary : Color.textMuted)
                            .background {
                                if session.tool == tool {
                                    Circle().fill(Color.controlHover)
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("\(tool.title) (⌘\(String(tool.shortcut.character)))")
                    .accessibilityLabel(tool.title)
                    .accessibilityAddTraits(session.tool == tool ? .isSelected : [])
                }
            }
            .padding(Space.xxs)
            .glassEffect(.regular, in: Capsule())
        }
    }
}

/// The floating panel for the current tool.
struct ToolPanel: View {
    @Bindable var session: PhotoSession
    @AppStorage("showsHistogram") private var showsHistogram = true
    @State private var scrollPosition = ScrollPosition()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(session.tool.title)
                    .font(TypeStyle.panelTitle)
                Spacer()
                Menu {
                    Button("Copy Settings") { session.copyLook() }
                    Button("Paste Settings") { session.pasteLook() }
                    Divider()
                    Button("Reset \(session.tool.title)") { session.reset(tool: session.tool) }
                    Button("Reset All Adjustments") { session.resetAll() }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            }
            .padding(.horizontal, Compact.cardPadding + 2)
            .frame(height: 36)

            Rectangle().fill(Color.separator).frame(height: 1)

            ScrollView {
                PanelColumn(spacing: Compact.cardSpacing) {
                    if session.tool.showsHistogram {
                        AdjustmentCard(title: "Histogram", isExpanded: $showsHistogram) {
                            HistogramGraph(histogram: session.histogram)
                                .frame(height: Size.histogramHeight)
                            CaptureLine(info: session.info)
                        }
                    }
                    switch session.tool {
                    case .film: FilmPanel(session: session)
                    case .print: PrintPanel(session: session)
                    case .scan: ScanPanel(session: session)
                    case .develop: DevelopPanel(session: session)
                    case .looks: LooksPanel(session: session)
                    case .science: SciencePanel(session: session)
                    }
                }
                .padding(Compact.cardSpacing + 2)
            }
            .scrollIndicators(.automatic)
            .scrollPosition($scrollPosition)
            .task {
                if let offset = ProcessInfo.processInfo.environment["SPEKTRAFILM_DEMO_SCROLL"].flatMap(Double.init) {
                    try? await Task.sleep(for: .seconds(2))
                    scrollPosition.scrollTo(y: offset)
                }
            }

            Rectangle().fill(Color.separator).frame(height: 1)
            HStack(spacing: Space.s) {
                Toggle(isOn: $session.isSplitComparing) {
                    Image(systemName: "square.split.2x1")
                        .frame(maxWidth: .infinity)
                }
                .toggleStyle(.button)
                .help("Compare with the original. Hold \\ to see the whole original.")
                .accessibilityLabel("Compare")
                ResetToolButton(session: session)
            }
            .controlSize(.regular)
            .padding(Compact.cardSpacing + 2)
        }
        .frame(width: Size.panelWidth)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel).strokeBorder(Color.panelBorder))
        .environment(\.commitEdit, CommitAction(owner: ObjectIdentifier(session)) { [session] in session.commitNow(named: nil) })
        .environment(\.dragRange, DragRangeHint(owner: ObjectIdentifier(session)) { [session] ranges in session.dragRanges = ranges })
    }
}

/// Camera and exposure of the shot, beneath the histogram.
struct CaptureLine: View {
    let info: ImageInfo
    var body: some View {
        HStack(spacing: Space.s) {
            ForEach(info.exposureSummary, id: \.self) { Text($0) }
            Spacer(minLength: 0)
            if let camera = info.camera { Text(camera) }
        }
        .font(TypeStyle.caption)
        .monospacedDigit()
        .foregroundStyle(Color.textMuted)
        .lineLimit(1)
        .help(info.lens ?? "")
    }
}

/// Its own view: whether anything can be reset depends on every setting, and only this button
/// should re-render when any of them changes.
private struct ResetToolButton: View {
    let session: PhotoSession
    var body: some View {
        Button {
            session.reset(tool: session.tool)
        } label: {
            Text("Reset").frame(maxWidth: .infinity)
        }
        .disabled(!session.canReset(tool: session.tool))
        .help("Reset the \(session.tool.title.lowercased()) settings")
    }
}
