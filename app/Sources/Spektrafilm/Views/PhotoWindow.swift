import AppKit
import SwiftUI

struct PhotoWindow: View {
    @Bindable var session: PhotoSession
    @Environment(\.undoManager) private var undoManager
    @AppStorage("postRenderMode") private var postRenderMode = PostRenderMode.automatic
    @AppStorage("showsHistogram") private var showsHistogram = true
    @AppStorage("panelWidth") private var savedPanelWidth: Double = Double(Size.panelWidth)
    @State private var livePanelWidth: CGFloat?
    @State private var looksStore = LooksStore.shared
    @State private var showRenderDetails = false

    private var activePanelWidth: CGFloat {
        min(max(livePanelWidth ?? CGFloat(savedPanelWidth), Size.panelMinWidth), Size.panelMaxWidth)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            CanvasView(session: session)
            if session.showsPanel {
                PanelResizeHandle(
                    width: activePanelWidth,
                    onDrag: { livePanelWidth = $0 },
                    onCommit: { final in
                        savedPanelWidth = Double(final)
                        livePanelWidth = nil
                    },
                    onReset: {
                        savedPanelWidth = Double(Size.panelMinWidth)
                        livePanelWidth = nil
                    }
                )
                .padding(.vertical, Size.panelInset + Radius.panel)
                ToolPanel(session: session, width: activePanelWidth)
                    .padding(.vertical, Size.panelInset)
                    .padding(.trailing, Size.panelInset)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            ToolStrip(session: session)
                .padding(.top, Size.panelInset)
                .padding(.trailing, Size.panelInset)
        }
        .background(Color.canvas)
        .animation(Motion.enter, value: session.showsPanel)
        .navigationTitle(session.fileName)
        .navigationSubtitle(session.subtitle)
        .toolbarTitleMenu {
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([session.fileURL])
            }
        }
        .toolbar {
            if let issue = session.engineError ?? session.lightroomNotice {
                ToolbarItem(placement: .status) {
                    Button(session.engineError == nil ? "Lightroom connection" : "Render error",
                           systemImage: session.engineError == nil ? "info.circle" : "exclamationmark.triangle") {
                        showRenderDetails = true
                    }
                    .help(issue)
                    .popover(isPresented: $showRenderDetails) {
                        VStack(alignment: .leading, spacing: Space.m) {
                            Text(issue).textSelection(.enabled)
                            if session.engineError != nil {
                                Button("Retry") { showRenderDetails = false; session.startRendering() }
                            }
                        }.padding(Space.m).frame(width: 304, alignment: .leading)
                    }
                }
            }
            ToolbarItem {
                Menu {
                    Button("Zoom In") { session.zoom(.zoomIn) }
                    Button("Zoom Out") { session.zoom(.zoomOut) }
                    Divider()
                    Button("Zoom to Fit") { session.zoom(.fit) }
                    Button("Actual Pixels") { session.zoom(.actualPixels) }
                    Divider()
                    ForEach([25.0, 50, 100, 200, 400], id: \.self) { percent in
                        Button("\(Int(percent))%") { session.zoom(.percent(percent)) }
                    }
                } label: {
                    Text(session.isFitting ? "Fit" : "\(Int(session.zoomPercent.rounded()))%")
                        .monospacedDigit()
                        .frame(minWidth: 44)
                }
                .help("Zoom")
            }
            ToolbarSpacer(.fixed)
            // Global geometry & transform tools
            ToolbarItemGroup {
                Toggle(isOn: Binding { session.isCropping } set: { $0 ? session.beginCrop() : session.commitCrop() }) {
                    Label("Crop", systemImage: "crop")
                }
                .help("Crop & Straighten (R)")
                Button { session.rotate(clockwise: false) } label: {
                    Label("Rotate Left", systemImage: "rotate.left")
                }
                .help("Rotate Left (⌘[)")
                Button { session.rotate(clockwise: true) } label: {
                    Label("Rotate Right", systemImage: "rotate.right")
                }
                .help("Rotate Right (⌘])")
            }
            ToolbarSpacer(.fixed)
            // Canvas inspection & view options
            ToolbarItemGroup {
                Toggle(isOn: $session.isSplitComparing) { Label("Compare", systemImage: "square.split.2x1") }
                    .help("Split comparison (⌘⌥C). Hold \\ to peek original.")
                    .disabled(session.isCropping)
                Toggle(isOn: $session.showsClipping) {
                    Label("Clipping", systemImage: "sun.max.trianglebadge.exclamationmark")
                }
                .help("Show shadow & highlight clipping (J)")
                .disabled(session.isCropping)
                Menu {
                    Toggle("Show Histogram", isOn: $showsHistogram)
                    Toggle("Show Print Border", isOn: $session.showsPrintBorder).disabled(!session.printApplies)
                    Divider()
                    Picker("Surround", selection: $session.surround) {
                        ForEach(Surround.allCases) { Text($0.label).tag($0) }
                    }
                    Divider()
                    Picker("Crop Grid", selection: $session.cropGrid) {
                        ForEach(CropGrid.allCases) { Text($0.label).tag($0) }
                    }
                } label: {
                    Label("View Options", systemImage: "eye")
                }
                .help("Canvas and display options")
            }
            ToolbarSpacer(.fixed)
            // Quick looks & photo actions
            ToolbarItemGroup {
                Menu {
                    Button { session.removeFilm() } label: {
                        if session.hasFilm { Text("No Film") }
                        else { Label("No Film", systemImage: "checkmark") }
                    }.disabled(!session.hasFilm)
                    Divider()
                    if looksStore.looks.isEmpty {
                        Text("No Saved Looks")
                    } else {
                        ForEach(looksStore.looks) { saved in
                            Button {
                                session.apply(saved)
                            } label: {
                                if session.shows(saved) {
                                    Label(saved.name, systemImage: "checkmark")
                                } else {
                                    Text(saved.name)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Save Look…") {
                        if session.isCropping { session.commitCrop() }
                        session.tool = .looks
                        session.showsPanel = true
                        session.isNamingLook = true
                    }
                    Button("Manage Looks") {
                        if session.isCropping { session.commitCrop() }
                        withAnimation(Motion.detent) { session.tool = .looks }
                        session.showsPanel = true
                    }
                } label: {
                    Label("Looks", systemImage: "square.stack.3d.up")
                }
                .help("Apply or save looks")

                Menu {
                    Button("Copy Settings") { session.copyLook() }
                    Button("Paste Settings") { session.pasteLook() }
                    Divider()
                    Picker("Source Input", selection: $session.sourceSettings.kind) {
                        ForEach(SourceKind.allCases) { Text($0.label).tag($0) }
                    }
                    .disabled(!session.hasFilm)
                    Button("Color Science") {
                        if session.isCropping { session.commitCrop() }
                        withAnimation(Motion.detent) { session.tool = .science }
                        session.showsPanel = true
                    }
                    .disabled(!session.hasFilm)
                    Divider()
                    Button("Reset \(session.tool.title)") { session.reset(tool: session.tool) }
                        .disabled(!session.canReset(tool: session.tool))
                    Button("Reset All Adjustments") { session.resetAll() }
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle")
                }
                .help("Settings, input mode, and reset actions")
            }
            ToolbarSpacer(.fixed)
            // Output & inspector
            ToolbarItemGroup {
                Button { session.presentExport() } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .help("Export a copy at full resolution (⌘E)")
                    .disabled(session.activity != nil)
                Toggle(isOn: $session.showsPanel) { Label("Inspector", systemImage: "sidebar.trailing") }
                    .help("Show or hide the inspector (⌘⌥I)")
            }
            if session.lightroomTarget != nil {
                ToolbarSpacer(.fixed)
                ToolbarItem {
                    Button("Save") { session.save() }
                        .buttonStyle(.glassProminent)
                        .help("Save to Lightroom (⌘S)")
                        .disabled(session.activity != nil)
                }
            }
        }
        .alert(session.saveFailure?.title ?? "", isPresented: Binding { session.saveFailure != nil } set: { if !$0 { session.saveFailure = nil } },
               presenting: session.saveFailure) { _ in
            Button("OK") {}
        } message: { failure in
            Text(failure.message)
        }
        .focusedSceneValue(session)
        .background(OriginalPeekMonitor(session: session))
        .background(WindowReader { session.window = $0 })
        .onAppear {
            session.undoManager = undoManager
            session.startRendering()
        }
        .onChange(of: undoManager) { _, manager in session.undoManager = manager }
        .onChange(of: postRenderMode) { session.refreshPostDevelop() }
    }
}

/// Hold \ to see the original. Handles key repeat so nothing beeps, and stays out of the way while typing.
private struct OriginalPeekMonitor: NSViewRepresentable {
    let session: PhotoSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install(for: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.remove() }

    @MainActor
    final class Coordinator {
        let session: PhotoSession
        private var monitor: Any?
        private weak var view: NSView?

        init(session: PhotoSession) { self.session = session }

        func install(for view: NSView) {
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                let keyCode = event.keyCode
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
                let isDown = event.type == .keyDown
                let windowNumber = event.windowNumber
                let handled = MainActor.assumeIsolated {
                    self.handle(keyCode: keyCode, flags: flags, isDown: isDown, windowNumber: windowNumber)
                }
                return handled ? nil : event
            }
        }

        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(keyCode: UInt16, flags: NSEvent.ModifierFlags, isDown: Bool, windowNumber: Int) -> Bool {
            guard flags.isEmpty,
                  let window = view?.window, window.windowNumber == windowNumber,
                  !(window.firstResponder is NSText) else { return false }
            let backslash: UInt16 = 42
            if keyCode == backslash {
                session.isPeekingOriginal = isDown
                return true
            }
            guard isDown else { return false }
            switch keyCode {
            case 15: // R — toggle Crop & Straighten (Lightroom convention)
                session.toggleCrop()
                return true
            case 38: // J — toggle shadow and highlight clipping overlay (Lightroom convention)
                session.showsClipping.toggle()
                return true
            case 36 where session.isCropping, 76 where session.isCropping: // Return / Enter — apply crop
                session.commitCrop()
                return true
            case 53 where session.isCropping: // Escape — cancel crop
                session.cancelCrop()
                return true
            case 7 where session.isCropping: // X — swap crop aspect orientation
                session.toggleCropAspectOrientation()
                return true
            case 31 where session.isCropping: // O — cycle crop grid overlay
                session.cropGrid = session.cropGrid.next
                return true
            default:
                return false
            }
        }
    }
}

/// Draggable left-edge resize handle for the inspector panel: visible hairline on hover, generous hit area,
/// keyboard arrow support, double-click to reset to default width, persisted only on commit.
private struct PanelResizeHandle: View {
    let width: CGFloat
    let onDrag: (CGFloat) -> Void
    let onCommit: (CGFloat) -> Void
    let onReset: () -> Void
    @State private var startWidth: CGFloat?
    @State private var hovering = false
    @State private var detentTrigger = 0

    var body: some View {
        let dragging = startWidth != nil
        Rectangle()
            .fill(.clear)
            .frame(width: Size.panelInset + 2)
            .overlay {
                Capsule()
                    .fill(Color.textPrimary.opacity(dragging ? 0.42 : 0.24))
                    .frame(width: dragging ? 3.5 : 3, height: dragging ? 48 : 40)
                    .opacity(hovering || dragging ? 1 : 0)
                    .animation(Motion.tactile, value: hovering)
                    .animation(Motion.tactile, value: dragging)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                if startWidth == nil { startWidth = width }
                let proposed = (startWidth ?? width) - drag.translation.width
                let clamped = min(max(proposed, Size.panelMinWidth), Size.panelMaxWidth)
                if clamped == Size.panelMinWidth && width > Size.panelMinWidth {
                    detentTrigger += 1
                }
                onDrag(clamped)
            }.onEnded { drag in
                let base = startWidth ?? width
                startWidth = nil
                let final = min(max(base - drag.translation.width, Size.panelMinWidth), Size.panelMaxWidth)
                onCommit(final)
            })
            .onTapGesture(count: 2) {
                if width != Size.panelMinWidth { detentTrigger += 1 }
                onReset()
            }
            .sensoryFeedback(.alignment, trigger: detentTrigger)
            .focusable(interactions: .activate)
            .onMoveCommand { direction in
                let delta: CGFloat = direction == .left ? 16 : (direction == .right ? -16 : 0)
                guard delta != 0 else { return }
                onCommit(min(max(width + delta, Size.panelMinWidth), Size.panelMaxWidth))
            }
            .help("Drag to resize panel (double-click to reset width)")
            .accessibilityLabel("Resize panel")
            .accessibilityValue("\(Int(width)) points")
    }
}

/// Hands over the window a view is in, once it is in one.
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindow?(window)
        }
    }
}
