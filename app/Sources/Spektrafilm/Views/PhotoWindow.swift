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
            ToolbarItem(placement: .navigation) {
                RenderActivity(session: session)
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
            ToolbarItemGroup {
                Button { session.rotate(clockwise: false) } label: { Label("Rotate Left", systemImage: "rotate.left") }
                    .help("Rotate left (⌘[)")
                Toggle(isOn: $session.isSplitComparing) { Label("Compare", systemImage: "square.split.2x1") }
                    .help("Compare with the original. Hold \\ to see the whole original.")
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Button { session.isPresentingExport = true } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .help("Export at full resolution (⌘E)")
                Toggle(isOn: $session.showsPanel) { Label("Panel", systemImage: "sidebar.trailing") }
                    .help("Show or hide the panel")
            }
        }
        .sheet(isPresented: $session.isPresentingExport) { ExportSheet(session: session) }
        .focusedSceneValue(session)
        .background(OriginalPeekMonitor(session: session))
        .onAppear {
            session.undoManager = undoManager
            session.startRendering()
        }
        .onChange(of: undoManager) { _, manager in session.undoManager = manager }
    }
}

/// Render activity in the toolbar: a small spinner while work is running, a warning when the engine fails.
private struct RenderActivity: View {
    let session: PhotoSession
    @State private var showsError = false

    var body: some View {
        if let error = session.engineError {
            Button { showsError = true } label: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warning)
            }
            .help("Rendering failed")
            .popover(isPresented: $showsError) {
                Text(error).font(TypeStyle.label).padding(Space.m).frame(width: 280, alignment: .leading)
            }
        }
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

/// Full-resolution export through the engine, with progress.
struct ExportSheet: View {
    @Bindable var session: PhotoSession
    @Environment(\.dismiss) private var dismiss
    @AppStorage("export.format") private var format = ExportFormat.tiff16
    @AppStorage("export.colorSpace") private var colorSpace = ColorSpaceOption.displayP3
    @AppStorage("export.linear") private var linear = false
    @AppStorage("export.metadata") private var copiesMetadata = true
    @State private var phase: Phase = .options
    @State private var step = 0

    enum Phase: Equatable { case options, exporting, done(URL), failed(String) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Export").font(TypeStyle.panelTitle)
            switch phase {
            case .options:
                VStack(alignment: .leading, spacing: Space.s) {
                    MenuRow("Format", selection: $format)
                    MenuRow("Color space", selection: $colorSpace)
                    CheckRow(title: "Linear (no transfer curve)", isOn: $linear)
                        .disabled(!format.supportsLinear)
                    CheckRow(title: "Copy metadata from the original", isOn: $copiesMetadata)
                    if let width = session.info.pixelWidth, let height = session.info.pixelHeight {
                        let factor = session.scanSettings.resolution.rawValue
                        Text("\(Int(Double(width) * factor)) × \(Int(Double(height) * factor)) pixels with every effect.")
                            .font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                    }
                }
            case .exporting:
                VStack(alignment: .leading, spacing: Space.xs) {
                    ProgressView(value: Double(step), total: 9)
                    Text(step <= 1 ? "Developing at full resolution" : "Rendering film, print and scan")
                        .font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                }
            case .done(let url):
                Label("Saved \(url.lastPathComponent)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.warning)
            }
            HStack {
                Spacer()
                switch phase {
                case .options:
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    if let target = session.lightroomTarget {
                        Button("Save to Lightroom") {
                            let alert = NSAlert()
                            alert.messageText = "Replace " + target.lastPathComponent + " with the edited TIFF?"
                            alert.addButton(withTitle:"Replace")
                            alert.addButton(withTitle:"Cancel")
                            if alert.runModal() == .alertFirstButtonReturn { save(to: target, lightroom:true) }
                        }
                    }
                    Button("Export…") { chooseDestination() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                case .exporting:
                    EmptyView()
                case .done(let url):
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                case .failed:
                    Button("Close") { dismiss() }
                    Button("Try Again") { phase = .options }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(Space.l)
        .frame(width: 420)
        .interactiveDismissDisabled(phase == .exporting)
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = session.fileURL.deletingPathExtension().lastPathComponent + "-film." + format.fileExtension
        panel.directoryURL = session.fileURL.deletingLastPathComponent()
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        save(to:url, lightroom:false)
    }

    private func save(to url: URL, lightroom: Bool) {
        phase = .exporting
        step = 0
        Task {
            do {
                let saved = try await session.export(to: url, format: lightroom ? .tiff16 : format, colorSpace: lightroom ? .proPhoto : colorSpace, linear: !lightroom && linear && format.supportsLinear,
                                                     copyMetadata: lightroom || copiesMetadata, metadataSource: lightroom ? url : nil) { event in
                    Task { @MainActor in step = event.step }
                }
                phase = .done(saved)
                if lightroom { Lightroom.activate() }
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

enum ExportFormat: String, LabeledOption {
    case tiff16, tiff8, jpeg, png, exr
    var label: String {
        switch self {
        case .tiff16: "TIFF, 16-bit"
        case .tiff8: "TIFF, 8-bit"
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .exr: "OpenEXR"
        }
    }
    var fileExtension: String {
        switch self {
        case .tiff16, .tiff8: "tif"
        case .jpeg: "jpg"
        case .png: "png"
        case .exr: "exr"
        }
    }
    var supportsLinear: Bool { self == .tiff16 || self == .exr }
}

enum Lightroom {
    static let bundleIdentifier = "com.adobe.LightroomClassicCC7"
    static var presetFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Adobe/Lightroom/External Editor Presets/Spektrafilm.lrtemplate")
    }
    static func activate() {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first?.activate()
    }
}
