import AppKit
import SwiftUI

struct PhotoWindow: View {
    @Bindable var session: PhotoSession
    @Environment(\.undoManager) private var undoManager
    @AppStorage("postRenderMode") private var postRenderMode = PostRenderMode.automatic
    @AppStorage("panelWidth") private var savedPanelWidth: Double = Double(Size.panelWidth)
    @State private var livePanelWidth: CGFloat?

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
            ToolbarItemGroup {
                Toggle(isOn: Binding { session.isCropping } set: { $0 ? session.beginCrop() : session.commitCrop() }) {
                    Label("Crop", systemImage: "crop")
                }
                .help("Crop & Straighten (R)")
                Toggle(isOn: $session.isSplitComparing) { Label("Compare", systemImage: "square.split.2x1") }
                    .help("Compare with the original. Hold \\ to see the whole original.")
                    .disabled(session.isCropping)
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Button { session.presentExport() } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .help("Export a copy at full resolution (⌘E)")
                    .disabled(session.activity != nil)
                Toggle(isOn: $session.showsPanel) { Label("Panel", systemImage: "sidebar.trailing") }
                    .help("Show or hide the panel")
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
private struct WindowReader: NSViewRepresentable {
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
