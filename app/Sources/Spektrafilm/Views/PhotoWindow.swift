import AppKit
import SwiftUI

struct PhotoWindow: View {
    @Bindable var session: PhotoSession
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        HStack(alignment: .top, spacing: Size.panelInset) {
            CanvasView(session: session)
            if session.showsPanel {
                ToolPanel(session: session)
                    .padding(.vertical, Size.panelInset)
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
                Button { session.rotate(clockwise: false) } label: { Label("Rotate Left", systemImage: "rotate.left") }
                    .help("Rotate left (⌘[)")
                Toggle(isOn: $session.isSplitComparing) { Label("Compare", systemImage: "square.split.2x1") }
                    .help("Compare with the original. Hold \\ to see the whole original.")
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
            let backslash: UInt16 = 42
            guard keyCode == backslash, flags.isEmpty,
                  let window = view?.window, window.windowNumber == windowNumber,
                  !(window.firstResponder is NSText) else { return false }
            session.isPeekingOriginal = isDown
            return true
        }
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
