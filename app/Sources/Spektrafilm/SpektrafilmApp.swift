import SwiftUI
import UniformTypeIdentifiers

@main
struct SpektrafilmApp: App {
    @State private var library = PhotoLibrary()

    var body: some Scene {
        Window("Spektrafilm", id: "welcome") {
            WelcomeWindow(library: library)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .windowBackgroundDragBehavior(.enabled)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .commands {
            AppCommands(library: library)
            CatalogCommands()
        }


        // One window per photo, identified by the file it was opened with. Each window owns its
        // session, so opening another photo never changes what an existing window shows.
        WindowGroup(for: URL.self) { $file in
            PhotoWindowRoot(file: $file)
        }
        .handlesExternalEvents(matching: ["*"])
        .defaultSize(width: 1180, height: 760)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowToolbarStyle(.unified)


        Window("Catalog", id: "photo-catalog") {
            LibraryWindow(library: library)
                .background(WindowMaximizer())
        }
        .defaultSize(width: 1120, height: 740)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .windowToolbarStyle(.unified)

        Settings {
            SettingsView()
        }
    }
}

/// A window's content: its photo, or an invitation to open one.
struct PhotoWindowRoot: View {
    @Binding var file: URL?
    @State private var session: PhotoSession?
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let session {
                PhotoWindow(session: session).id(ObjectIdentifier(session))
            } else {
                ProgressView()
                .navigationTitle("Spektrafilm")
            }
        }
        .frame(minWidth: 1000, minHeight: 640)
        // Photos opened from Finder or Lightroom: a window takes its own photo again (and comes to
        // the front); an empty window takes any photo; anything else gets a new window.
        .handlesExternalEvents(preferring: file.map { [$0.absoluteString] } ?? [],
                               allowing: file.map { [$0.absoluteString] } ?? ["*"])
        .onOpenURL { url in
            guard url.isFileURL else { return }
            open([url])
        }
        .onChange(of: file, initial: true) { _, url in
            if session == nil, let url {
                dismissWindow(id: "welcome")
                session = PhotoDocument.makeSession(file: url)
            }
        }
        .task {
            if file == nil, let launch = PhotoDocument.takeLaunchPhoto() { file = launch }
        }
        .background(WindowMaximizer())
        .focusedSceneValue(\.openPhotos, OpenPhotosAction(perform: open))
    }

    /// Shows the photos: the first in this window if it is empty, each other in its own window
    /// (SwiftUI brings a window that already shows one of them to the front instead).
    private func open(_ urls: [URL]) {
        for url in urls.map(\.standardizedFileURL) {
            if file == nil {
                file = url
            } else if url != file {
                openWindow(value: url)
            }
        }
    }
}

/// Opens photos from the menu bar into the frontmost window, or new windows.
struct OpenPhotosAction {
    let perform: @MainActor ([URL]) -> Void
    @MainActor func callAsFunction(_ urls: [URL]) { perform(urls) }
}

extension FocusedValues {
    @Entry var openPhotos: OpenPhotosAction?
}

/// The menu bar. Every command acts on the frontmost photo window.
struct AppCommands: Commands {
    let library: PhotoLibrary
    @Environment(\.dismissWindow) private var dismissWindow
    @FocusedValue(PhotoSession.self) private var session
    @FocusedValue(PhotoLibrary.self) private var browser
    @FocusedValue(\.openPhotos) private var openPhotos
    @Environment(\.openWindow) private var openWindow
    @AppStorage("showsHistogram") private var showsHistogram = true

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") {
                let urls = PhotoDocument.choose()
                guard !urls.isEmpty else { return }
                dismissWindow(id: "welcome")
                if let openPhotos { openPhotos(urls) } else { urls.forEach { openWindow(value: $0.standardizedFileURL) } }
            }
            .keyboardShortcut("o")
            .disabled(!library.data.isConfigured)
            Button("Browse Catalog") {
                if library.data.isConfigured {
                    openWindow(id: "photo-catalog")
                    dismissWindow(id: "welcome")
                } else { openWindow(id: "welcome") }
            }
                .keyboardShortcut("l")
        }
        // after Close, which stays in this group
        CommandGroup(after: .saveItem) {
            Button(session?.isCatalogPhoto == true ? "Save Catalog Edits" : session?.lightroomTarget != nil ? "Save to Lightroom" : (session?.saveDestination != nil ? "Save" : "Save…")) {
                session?.save()
            }
            .keyboardShortcut("s")
            .disabled(session == nil || session?.activity != nil)
            Button("Export…") { if let browser { browser.export() } else { session?.presentExport() } }
                .keyboardShortcut("e")
                .disabled(browser.map { $0.selection.isEmpty || $0.exportTask != nil || $0.busy } ?? (session == nil || session?.activity != nil))
            Divider()
            Button("Show in Finder") {
                if let browser { browser.reveal(browser.selected); return }
                if let url = session?.lightroomTarget ?? session?.fileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(browser?.selection.isEmpty ?? (session == nil))
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy Settings") { if let browser { browser.copySettings(browser.selected) } else { session?.copyLook() } }
                .disabled(browser.map { $0.selection.count != 1 } ?? (session == nil))
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Paste Settings") { if let browser, let copy = browser.copied { browser.apply(.settings(copy)) } else { session?.pasteLook() } }
                .disabled(browser.map { $0.copied == nil || $0.selection.isEmpty } ?? (session == nil))
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Divider()
            Button("Reset \(session?.tool.title ?? "Tool")") { if let session { session.reset(tool: session.tool) } }
                .keyboardShortcut("r", modifiers: [.command, .control])
                .disabled(session.map { !$0.canReset(tool: $0.tool) } ?? true)
            Button("Reset All Adjustments") { session?.resetAll() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(session == nil)
        }

        CommandMenu("Image") {
            Button(session?.isCropping == true ? "Done Cropping" : "Crop & Straighten") {
                session?.toggleCrop()
            }
            .keyboardShortcut("k", modifiers: [.command, .option])
            .disabled(session == nil)
            Divider()
            Button("Rotate Left") { session?.rotate(clockwise: false) }
                .keyboardShortcut("[")
                .disabled(session == nil)
            Button("Rotate Right") { session?.rotate(clockwise: true) }
                .keyboardShortcut("]")
                .disabled(session == nil)
            Button("Flip Horizontally") {
                session?.flipHorizontal()
            }
            .keyboardShortcut("[", modifiers: [.command, .shift])
            .disabled(session == nil)
            Button("Flip Vertically") {
                session?.flipVertical()
            }
            .keyboardShortcut("]", modifiers: [.command, .shift])
            .disabled(session == nil)
            Divider()
            Picker("Source Input", selection: binding(\.sourceSettings.kind, default: .scene)) {
                ForEach(SourceKind.allCases) { Text($0.label).tag($0) }
            }
            .disabled(session?.hasFilm != true)
            Divider()
            Button("Increase Film Exposure") { stepExposure(by: 1.0 / 6) }
                .keyboardShortcut("=", modifiers: [.command, .option])
                .disabled(session?.hasFilm != true)
            Button("Decrease Film Exposure") { stepExposure(by: -1.0 / 6) }
                .keyboardShortcut("-", modifiers: [.command, .option])
                .disabled(session?.hasFilm != true)
            Toggle("Auto Film Exposure", isOn: binding(\.cameraSettings.autoExposure, default: false))
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(session?.hasFilm != true)
            Divider()
            Button("No Film") { session?.removeFilm() }
                .disabled(session?.hasFilm != true)
            Button("Next Film") { step(film: 1) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(session == nil)
            Button("Previous Film") { step(film: -1) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(session == nil)
            Button("Next Paper") { step(paper: 1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(session?.printApplies != true)
            Button("Previous Paper") { step(paper: -1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(session?.printApplies != true)
            Divider()
            Button("Save Look…") {
                if let session, session.isCropping { session.commitCrop() }
                session?.tool = .looks
                session?.showsPanel = true
                session?.isNamingLook = true
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(session == nil)
            if !LooksStore.shared.looks.isEmpty {
                Menu("Apply Look") {
                    ForEach(LooksStore.shared.looks) { saved in
                        Button(saved.name) { session?.apply(saved) }
                    }
                }
                .disabled(session == nil)
            }
        }

        CommandMenu("Tools") {
            ForEach(Tool.allCases) { tool in
                Button {
                    if let session, session.isCropping, tool != .develop { session.commitCrop() }
                    session?.tool = tool
                    session?.showsPanel = true
                } label: {
                    Label(tool.title, systemImage: tool.symbol)
                }
                .keyboardShortcut(tool.shortcut)
                .disabled(session?.allows(tool) != true)
            }
        }

        CommandGroup(after: .toolbar) {
            Button("Zoom In") { session?.zoom(.zoomIn) }.keyboardShortcut("=")
                .disabled(session == nil)
            Button("Zoom Out") { session?.zoom(.zoomOut) }.keyboardShortcut("-")
                .disabled(session == nil)
            Button("Zoom to Fit") { session?.zoom(.fit) }.keyboardShortcut("0")
                .disabled(session == nil)
            Button("Actual Pixels") { session?.zoom(.actualPixels) }.keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(session == nil)
            Button("Switch Between Fit and Actual Pixels") {
                if let session { session.zoom(session.isFitting ? .actualPixels : .fit) }
            }
            .keyboardShortcut("z", modifiers: [.command, .option])
            .disabled(session == nil)
            Divider()
            Toggle("Split Comparison", isOn: binding(\.isSplitComparing, default: false))
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(session == nil || session?.isCropping == true)
            Divider()
            Toggle("Show Panel", isOn: binding(\.showsPanel, default: true))
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(session == nil)
            Toggle("Show Histogram", isOn: $showsHistogram)
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(session == nil)
            Toggle("Show Clipping", isOn: binding(\.showsClipping, default: false))
                .keyboardShortcut("j", modifiers: [.command, .option])
                .disabled(session == nil || session?.isCropping == true)
            Toggle("Show Print Border", isOn: binding(\.showsPrintBorder, default: false))
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(session?.printApplies != true)
            Picker("Surround", selection: binding(\.surround, default: .dark)) {
                ForEach(Surround.allCases) { Text($0.label).tag($0) }
            }
            .disabled(session == nil)
            Divider()
        }
    }

    private func binding<Value>(_ path: ReferenceWritableKeyPath<PhotoSession, Value>, default fallback: Value) -> Binding<Value> {
        Binding { session?[keyPath: path] ?? fallback } set: { session?[keyPath: path] = $0 }
    }

    private func stepExposure(by stops: Double) {
        guard let session else { return }
        let exposure = session.exposureBinding
        exposure.wrappedValue = min(max(exposure.wrappedValue + stops, -5), 5)
        session.commitNow(named: "Change Film Exposure")
    }

    private func step(paper offset: Int) {
        guard let session else { return }
        let order = session.catalog.papers.map(\.id)
        guard let index = order.firstIndex(of: session.adjustments.look.print.paper) else { return }
        session.selectPaper(order[(index + offset + order.count) % order.count])
    }

    private func step(film offset: Int) {
        guard let session else { return }
        let order = [FilmSettings.none] + StockFamily.allCases.flatMap { session.catalog.films(in: $0).map(\.id) }
        guard let index = order.firstIndex(of: session.adjustments.look.film.stock) else { return }
        let id = order[(index + offset + order.count) % order.count]
        if id == FilmSettings.none { session.removeFilm() } else { session.selectFilm(id) }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettings()
                    .frame(width: 500)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Tab("Lightroom", systemImage: "camera.aperture") {
                LightroomSettings()
                    .frame(width: 500)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background {
            Button("") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .hidden()
        }
    }
}

private struct GeneralSettings: View {
    @AppStorage("exactRendering") private var exact = false
    @AppStorage("fullResPreview") private var fullResPreview = true
    @AppStorage("maximizeNewWindows") private var maximizeNewWindows = false
    @AppStorage("tiffCompression") private var tiffCompression = TIFFCompression.zip
    @State private var looks = LooksStore.shared
    @AppStorage("defaultSurround") private var surround = Surround.dark

    var body: some View {
        Form {
            Section("Workspace") {
                Picker("Default Look for Open Photo", selection: $looks.defaultLookID) {
                    Text("None").tag(UUID?.none)
                    if !looks.looks.isEmpty { Divider() }
                    ForEach(looks.looks) { Text($0.name).tag(Optional($0.id)) }
                }
                Picker("Surround", selection: $surround) {
                    ForEach(Surround.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Maximize new windows", isOn: $maximizeNewWindows)
            }
            Section {
                Toggle("Always load full-resolution preview", isOn: $fullResPreview)
                Toggle("Use full spectral integration", isOn: $exact)
            } header: {
                Text("Rendering")
            } footer: {
                Text("Full-resolution preview upgrades settled frames to 1:1 sensor pixels automatically. Full spectral integration uses direct spectral calculation for the enlarger and scanner in final renders.")
                    .foregroundStyle(Color.textMuted)
            }
            Section {
                Picker("TIFF Compression", selection: $tiffCompression) {
                    ForEach(TIFFCompression.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Output")
            } footer: {
                Text("ZIP and LZW are lossless. ZIP is recommended for 16-bit TIFFs; None is fastest to write.")
                    .foregroundStyle(Color.textMuted)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}

private struct LightroomSettings: View {
    @AppStorage("lightroom.prefersRaw") private var prefersRaw = true
    @AppStorage("lightroom.saveDepth") private var saveDepth = ExportDepth.eight
    @State private var presetTarget: String?
    @State private var pluginInstalled = false
    @State private var pluginReady = false
    @State private var scratchCatalog: URL?
    @State private var installationMessage: String?
    @State private var installationError: String?
    @AppStorage("postRenderMode") private var postRenderMode = PostRenderMode.automatic

    private var canSelectLightroom: Bool {
        pluginInstalled && scratchCatalog != nil
    }

    private var postDevelopFooter: String {
        if let installationMessage {
            return installationMessage
        }
        let base = "Automatic uses Lightroom Classic when the render catalog is connected, and Native otherwise."
        if !canSelectLightroom {
            return "\(base) Install the render plug-in and create a Lightroom Classic catalog named Spektrafilm Render inside the Render folder to enable Lightroom Classic rendering."
        }
        return base
    }

    var body: some View {
        Form {
            Section {
                Picker("Renderer", selection: $postRenderMode) {
                    ForEach(PostRenderMode.allCases) { mode in
                        Text(mode.label)
                            .tag(mode)
                            .disabled(mode == .lightroom && !canSelectLightroom)
                    }
                }
                LabeledContent("Render Plug-in") {
                    HStack(spacing: Space.s) {
                        SettingsStatusBadge(
                            text: pluginInstalled ? "Installed" : "Not installed",
                            isPositive: pluginInstalled
                        )
                        Button(pluginInstalled ? "Reinstall" : "Install") {
                            do {
                                try LightroomPostRenderer.installPlugin()
                                refreshStatus()
                                installationError = nil
                                installationMessage = "Render plug-in installed. Reopen Lightroom Classic to load it."
                            } catch {
                                installationMessage = nil
                                installationError = error.localizedDescription
                            }
                        }
                    }
                }
                LabeledContent("Render Catalog") {
                    HStack(spacing: Space.s) {
                        SettingsStatusBadge(
                            text: pluginReady ? "Connected" : (scratchCatalog != nil ? "Idle" : "Setup required"),
                            isPositive: pluginReady
                        )
                        if let catalog = scratchCatalog {
                            Button("Open") { NSWorkspace.shared.open(catalog) }
                        } else {
                            Button("Show Folder") {
                                Self.revealExisting(LightroomPostRenderer.folder)
                            }
                        }
                    }
                }
            } header: {
                Text("Post-Develop")
            } footer: {
                if let installationError {
                    Text(installationError).foregroundStyle(.red)
                } else {
                    Text(postDevelopFooter).foregroundStyle(Color.textMuted)
                }
            }

            Section {
                LabeledContent("External Editor Preset") {
                    HStack(spacing: Space.s) {
                        SettingsStatusBadge(
                            text: presetTarget != nil ? "Installed" : "Not installed",
                            isPositive: presetTarget != nil
                        )
                        .help(presetTarget.map { "Opens \($0)" } ?? "")
                        Button("Show Folder") {
                            Self.revealExisting(Lightroom.presetFile)
                        }
                    }
                }
                Toggle("Start from the original RAW", isOn: $prefersRaw)
                Picker("Save Bit Depth", selection: $saveDepth) {
                    Text("16 bits/channel").tag(ExportDepth.sixteen)
                    Text("8 bits/channel").tag(ExportDepth.eight)
                }
            } header: {
                Text("Edit In Lightroom")
            } footer: {
                Text("Edit In sends a ProPhoto TIFF. 16-bit preserves maximum grading headroom (~200 MB at 40 MP); 8-bit reduces file size by ~60% for finished photos.")
                    .foregroundStyle(Color.textMuted)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .task { refreshStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatus()
        }
    }

    private func refreshStatus() {
        presetTarget = Self.readPresetTarget()
        pluginInstalled = LightroomPostRenderer.pluginInstalled
        scratchCatalog = LightroomPostRenderer.scratchCatalog
        pluginReady = LightroomPostRenderer.isReady
        if postRenderMode == .lightroom && !canSelectLightroom {
            postRenderMode = .automatic
        }
    }

    private static func revealExisting(_ url: URL) {
        var current = url
        while !FileManager.default.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent == current { break }
            current = parent
        }
        NSWorkspace.shared.activateFileViewerSelecting([current])
    }

    private static func readPresetTarget() -> String? {
        guard let text = try? String(contentsOf: Lightroom.presetFile, encoding: .utf8),
              let range = text.range(of: #"externalEditorFullPath = "([^"]+)""#, options: .regularExpression)
        else { return nil }
        return String(text[range]).components(separatedBy: "\"").dropFirst().first
    }
}

private struct SettingsStatusBadge: View {
    let text: String
    let isPositive: Bool

    var body: some View {
        HStack(spacing: 4) {
            if isPositive {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }
            Text(text)
                .foregroundStyle(Color.textMuted)
        }
    }
}

@MainActor
enum PhotoDocument {
    /// File > Open: the standard app-modal open panel, as in every document app.
    static func choose() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .rawImage]
        panel.allowsMultipleSelection = true
        return panel.runModal() == .OK ? panel.urls : []
    }

    /// A photo named by the launch environment (for scripted runs), handed to the first window only.
    private static var launchPhoto = ProcessInfo.processInfo.environment["SPEKTRAFILM_PHOTO"].map { URL(fileURLWithPath: $0) }
    static func takeLaunchPhoto() -> URL? {
        defer { launchPhoto = nil }
        return launchPhoto
    }

    static func makeSession(file: URL) -> PhotoSession {
        let catalog = Catalog.bundled
        let stem = file.deletingPathExtension().lastPathComponent
        let original = stem.replacingOccurrences(of: #"-Edit(-[0-9]+)?$"#, with:"", options:[.regularExpression,.caseInsensitive])
        let lightroom = ["tiff","tif"].contains(file.pathExtension.lowercased()) && original != stem
        var url = file
        if lightroom && UserDefaults.standard.object(forKey: "lightroom.prefersRaw") as? Bool != false {
            let siblings = try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys:nil)
            url = siblings?.first { $0.isRawImage && $0.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(original) == .orderedSame } ?? file
        }
        let session = PhotoSession(catalog:catalog, fileURL:url, isLightroomSession:lightroom, isRaw:url.isRawImage)
        session.lightroomTarget = lightroom ? file : nil
        session.start(with: LooksStore.shared.defaultLook)
        session.surround = Surround(rawValue: UserDefaults.standard.string(forKey:"defaultSurround") ?? "") ?? .dark
        return session
    }
}

extension URL {
    var isRawImage: Bool {
        ["3fr", "arw", "cr2", "cr3", "crw", "dcr", "dng", "erf", "fff", "iiq", "kdc", "mef", "mos", "mrw", "nef", "nrw", "orf",
         "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "srw", "x3f"].contains(pathExtension.lowercased())
    }
}

/// Maximizes each newly spawned photo window once to fill the screen's visible frame
/// (maximized desktop window, NOT native macOS fullscreen Space), preserving manual user resizes afterward.
private struct WindowMaximizer: NSViewRepresentable {
    func makeNSView(context: Context) -> MaximizerView { MaximizerView() }
    func updateNSView(_ nsView: MaximizerView, context: Context) {}

    final class MaximizerView: NSView {
        @MainActor private static var maximizedWindows = Set<ObjectIdentifier>()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard UserDefaults.standard.bool(forKey: "maximizeNewWindows") else { return }
            guard let window else { return }
            let id = ObjectIdentifier(window)
            guard !Self.maximizedWindows.contains(id) else { return }
            Self.maximizedWindows.insert(id)
            DispatchQueue.main.async { [weak window] in
                guard let window,
                      !window.styleMask.contains(.fullScreen),
                      let frame = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
                window.setFrame(frame, display: true, animate: false)
            }
        }
    }
}
