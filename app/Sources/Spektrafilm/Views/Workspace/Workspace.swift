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
    @State private var hovered: Tool?
    @Namespace private var activeTool

    var body: some View {
        GlassEffectContainer {
            VStack(spacing: Space.xxs) {
                ForEach(Tool.allCases) { tool in
                    let isSelected = session.tool == tool
                    Button {
                        if session.isCropping && tool != .develop { session.commitCrop() }
                        withAnimation(Motion.detent) { session.tool = tool }
                    } label: {
                        Image(systemName: tool.symbol)
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: Size.toolButton, height: Size.toolButton)
                            .foregroundStyle(isSelected ? Color.textPrimary : (hovered == tool ? Color.textPrimary.opacity(0.85) : Color.textMuted))
                            .background {
                                if isSelected {
                                    Circle()
                                        .fill(Color.controlHover)
                                        .matchedGeometryEffect(id: "activeTool", in: activeTool)
                                } else if hovered == tool {
                                    Circle().fill(Color.controlHover.opacity(0.5))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(PressFeedbackStyle())
                    .disabled(!session.allows(tool))
                    .opacity(session.allows(tool) ? 1 : 0.38)
                    .onHover { inside in hovered = inside ? tool : (hovered == tool ? nil : hovered) }
                    .help("\(tool.title) (⌘\(String(tool.shortcut.character)))")
                    .accessibilityLabel(tool.title)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(Space.xxs)
            .glassEffect(.regular, in: Capsule())
        }
        .sensoryFeedback(.selection, trigger: session.tool)
    }
}

/// The floating panel for the current tool.
struct ToolPanel: View {
    @Bindable var session: PhotoSession
    var width: CGFloat = Size.panelWidth
    @AppStorage("showsHistogram") private var showsHistogram = true
    @State private var scrollPosition = ScrollPosition()
    @State private var menuHovered = false
    @State private var addHovered = false

    private var optionalModules: [(id: String, title: String, active: Bool)] {
        switch session.tool {
        case .film:
            guard session.hasFilm else { return [] }
            let def = Look()
            return [
                ("film.format", "Format", abs(session.cameraSettings.formatMM - def.camera.formatMM) > 0.01 || session.cameraSettings.lensBlurUM > 0.001),
                ("film.base", "Film Base", session.filmTone.base.on),
                ("film.couplers", "Couplers", session.filmCouplers.on),
                ("camera.filter", "Lens Color Filter", session.cameraSettings.colorFilter != .none),
                ("camera.diffusion", "Lens Diffusion Filter", session.cameraSettings.diffusion.on)
            ]
        case .print:
            guard session.printApplies else { return [] }
            return [
                ("print.preflash", "Preflash", session.printSettings.preflashEV > 0),
                ("print.chemistry", "Chemistry", session.printSettings.chemistry.on),
                ("print.glare", "Glare", session.printSettings.glare.on),
                ("print.diffusion", "Enlarger Diffusion", session.printSettings.diffusion.on),
                ("print.lens", "Enlarger Lens", session.printSettings.lensBlur > 0.001),
                ("print.lamp", "Enlarger Lamp", session.printSettings.lamp != Look().print.lamp),
                ("print.base", "Paper Base", session.printSettings.base.on)
            ]
        case .scan:
            return [
                ("scan.lens", "Scanner Lens", session.scanSettings.lensBlur > 0.001)
            ]
        case .develop:
            let p = session.postDevelop
            let hasVignette = p.number("PostCropVignetteAmount") != 0
            let hasCalibration = ["ShadowTint", "RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation"]
                .contains { p.number($0) != 0 }
            return [
                ("develop.post.vignette", "Vignette", hasVignette),
                ("develop.post.calibration", "Calibration", hasCalibration)
            ]
        case .looks, .science:
            return []
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Text(session.isCropping ? "Crop & Straighten" : session.tool.title)
                    .font(TypeStyle.panelTitle)
                Spacer()
                if !session.isCropping {
                    let modules = optionalModules
                    if !modules.isEmpty {
                        Menu {
                            ForEach(modules, id: \.id) { mod in
                                Toggle(mod.title, isOn: Binding(
                                    get: { session.showsModule(mod.id, active: mod.active) },
                                    set: { _ in
                                        withAnimation(Motion.tactile) { session.toggleModule(mod.id) }
                                    }
                                ))
                                .disabled(mod.active && !session.shownModules.contains(mod.id))
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(addHovered ? Color.textPrimary : Color.textSecondary)
                                .frame(width: 24, height: 24)
                                .background(addHovered ? Color.controlHover : .clear, in: RoundedRectangle(cornerRadius: Radius.small))
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .onHover { addHovered = $0 }
                        .help("Add or show optional adjustments")
                        .accessibilityLabel("Add Adjustment")
                    }
                    Menu {
                        Button("Copy Settings") { session.copyLook() }
                        Button("Paste Settings") { session.pasteLook() }
                        Divider()
                        Button("Reset \(session.tool.title)") { session.reset(tool: session.tool) }
                            .disabled(!session.canReset(tool: session.tool))
                        Button("Reset All Adjustments") { session.resetAll() }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(menuHovered ? Color.textPrimary : Color.textSecondary)
                            .frame(width: 24, height: 24)
                            .background(menuHovered ? Color.controlHover : .clear, in: RoundedRectangle(cornerRadius: Radius.small))
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { menuHovered = $0 }
                    .help("Tool actions")
                    .accessibilityLabel("More")
                }
            }
            .padding(.horizontal, Compact.cardPadding + 2)
            .frame(height: 36)

            Rectangle().fill(Color.panelBorder).frame(height: 0.5)

            ScrollView {
                PanelColumn(spacing: Compact.cardSpacing) {
                    if session.isCropping {
                        CropInspectorPanel(session: session)
                    } else {
                        if session.tool.showsHistogram && showsHistogram {
                            AdjustmentCard(title: "Histogram", isExpanded: session.cardExpanded("workspace.histogram")) {
                                LiveHistogram(session: session)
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
        }
        .onChange(of: session.tool) { _, _ in scrollPosition.scrollTo(edge: .top) }
        .onChange(of: session.isCropping) { _, _ in scrollPosition.scrollTo(edge: .top) }
        .frame(width: width)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel).strokeBorder(Color.panelBorder, lineWidth: 0.5))
        .environment(\.commitEdit, CommitAction(owner: ObjectIdentifier(session)) { [session] in session.commitNow(named: nil) })
        .environment(\.dragRange, DragRangeHint(owner: ObjectIdentifier(session)) { [session] ranges in session.dragRanges = ranges })
    }
}

/// Keep per-frame histogram observation confined to the graph, so a
/// drag does not invalidate the inspector, menus or slider rows.
private struct LiveHistogram: View {
    @Bindable var session: PhotoSession

    var body: some View {
        HistogramGraph(
            histogram: session.histogram,
            showsShadowClipping: $session.showsShadowClipping,
            showsHighlightClipping: $session.showsHighlightClipping,
            onHoverShadows: { session.isPeekingShadowClipping = $0 },
            onHoverHighlights: { session.isPeekingHighlightClipping = $0 }
        )
        .frame(height: Size.histogramHeight)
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
