import SwiftUI
import UniformTypeIdentifiers

@main
struct SpektrafilmApp: App {
    var body: some Scene {
        // One window per photo, identified by the file it was opened with. Each window owns its
        // session, so opening another photo never changes what an existing window shows.
        WindowGroup(for: URL.self) { $file in
            PhotoWindowRoot(file: $file)
        }
        .defaultSize(width: 1480, height: 940)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .windowToolbarStyle(.unified)
        .commands { AppCommands() }

        Settings {
            SettingsView()
        }
    }
}

/// A window's content: its photo, or an invitation to open one.
struct PhotoWindowRoot: View {
    @Binding var file: URL?
    @State private var session: PhotoSession?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let session {
                PhotoWindow(session: session).id(ObjectIdentifier(session))
            } else {
                ContentUnavailableView {
                    Label("Spektrafilm", systemImage: "camera.aperture")
                } description: {
                    Text("Open a photo to develop it.")
                } actions: {
                    Button("Open Photo…") { open(PhotoDocument.choose()) }.buttonStyle(.borderedProminent)
                }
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
            if session == nil, let url { session = PhotoDocument.makeSession(file: url) }
        }
        .task {
            if file == nil, let launch = PhotoDocument.takeLaunchPhoto() { file = launch }
        }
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
    @FocusedValue(PhotoSession.self) private var session
    @FocusedValue(\.openPhotos) private var openPhotos
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") {
                let urls = PhotoDocument.choose()
                if let openPhotos { openPhotos(urls) } else { urls.forEach { openWindow(value: $0.standardizedFileURL) } }
            }
            .keyboardShortcut("o")
        }
        // after Close, which stays in this group
        CommandGroup(after: .saveItem) {
            Button(session?.lightroomTarget != nil ? "Save to Lightroom" : (session?.saveDestination != nil ? "Save" : "Save…")) {
                session?.save()
            }
            .keyboardShortcut("s")
            .disabled(session == nil || session?.activity != nil)
            Button("Export…") { session?.presentExport() }
                .keyboardShortcut("e")
                .disabled(session == nil || session?.activity != nil)
            Divider()
            Button("Show in Finder") {
                if let url = session?.lightroomTarget ?? session?.fileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(session == nil)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy Settings") { session?.copyLook() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Paste Settings") { session?.pasteLook() }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Divider()
            Button("Reset \(session?.tool.title ?? "Tool")") { if let session { session.reset(tool: session.tool) } }
                .disabled(session.map { !$0.canReset(tool: $0.tool) } ?? true)
            Button("Reset All Adjustments") { session?.resetAll() }
                .keyboardShortcut("r", modifiers: [.command, .option])
        }

        CommandMenu("Image") {
            Button("Rotate Left") { session?.rotate(clockwise: false) }
                .keyboardShortcut("[")
            Button("Rotate Right") { session?.rotate(clockwise: true) }
                .keyboardShortcut("]")
            Divider()
            Button("Next Film") { step(film: 1) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Previous Film") { step(film: -1) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Next Paper") { step(paper: 1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(session?.printApplies != true)
            Button("Previous Paper") { step(paper: -1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(session?.printApplies != true)
            Divider()
            Button("Save Look…") {
                session?.tool = .looks
                session?.showsPanel = true
                session?.isNamingLook = true
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            if !LooksStore.shared.looks.isEmpty {
                Menu("Apply Look") {
                    ForEach(LooksStore.shared.looks) { saved in
                        Button(saved.name) { session?.apply(saved) }
                    }
                }
            }
        }

        CommandMenu("Tools") {
            ForEach(Tool.allCases) { tool in
                Button {
                    session?.tool = tool
                    session?.showsPanel = true
                } label: {
                    Label(tool.title, systemImage: tool.symbol)
                }
                .keyboardShortcut(tool.shortcut)
            }
        }

        CommandGroup(after: .toolbar) {
            Button("Zoom In") { session?.zoom(.zoomIn) }.keyboardShortcut("=")
            Button("Zoom Out") { session?.zoom(.zoomOut) }.keyboardShortcut("-")
            Button("Zoom to Fit") { session?.zoom(.fit) }.keyboardShortcut("0")
            Button("Actual Pixels") { session?.zoom(.actualPixels) }.keyboardShortcut("0", modifiers: [.command, .option])
            Divider()
            Toggle("Split Comparison", isOn: binding(\.isSplitComparing, default: false))
                .keyboardShortcut("c", modifiers: [.command, .option])
            Divider()
            Toggle("Show Panel", isOn: binding(\.showsPanel, default: true))
                .keyboardShortcut("i", modifiers: [.command, .option])
            Toggle("Show Clipping", isOn: binding(\.showsClipping, default: false))
                .keyboardShortcut("j", modifiers: [.command, .option])
            Toggle("Show Print Border", isOn: binding(\.showsPrintBorder, default: false))
            Picker("Surround", selection: binding(\.surround, default: .dark)) {
                ForEach(Surround.allCases) { Text($0.label).tag($0) }
            }
            Divider()
        }
    }

    private func binding<Value>(_ path: ReferenceWritableKeyPath<PhotoSession, Value>, default fallback: Value) -> Binding<Value> {
        Binding { session?[keyPath: path] ?? fallback } set: { session?[keyPath: path] = $0 }
    }

    private func step(paper offset: Int) {
        guard let session else { return }
        let order = session.catalog.papers.map(\.id)
        guard let index = order.firstIndex(of: session.adjustments.look.print.paper) else { return }
        session.selectPaper(order[(index + offset + order.count) % order.count])
    }

    private func step(film offset: Int) {
        guard let session else { return }
        let order = StockFamily.allCases.flatMap { session.catalog.films(in: $0).map(\.id) }
        guard let index = order.firstIndex(of: session.adjustments.look.film.stock) else { return }
        session.selectFilm(order[(index + offset + order.count) % order.count])
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Lightroom", systemImage: "camera.aperture") { LightroomSettings() }
        }
        .frame(width: 520)
        .scenePadding()
    }
}

private struct GeneralSettings: View {
    @AppStorage("exactRendering") private var exact = false
    @State private var looks = LooksStore.shared
    @AppStorage("defaultSurround") private var surround = Surround.dark

    var body: some View {
        Form {
            Picker("Default look", selection: $looks.defaultLookID) {
                Text("None").tag(UUID?.none)
                if !looks.looks.isEmpty { Divider() }
                ForEach(looks.looks) { Text($0.name).tag(Optional($0.id)) }
            }
            Toggle("Use full spectral integration", isOn: $exact)
            Picker("Surround", selection: $surround) {
                ForEach(Surround.allCases) { Text($0.label).tag($0) }
            }
        }
        .formStyle(.grouped)
    }
}

private struct LightroomSettings: View {
    @AppStorage("lightroom.prefersRaw") private var prefersRaw = true
    @State private var presetTarget: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("Edit In entry") {
                    if let presetTarget {
                        Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).help("Opens \(presetTarget)")
                    } else {
                        Text("Not installed").foregroundStyle(Color.textMuted)
                    }
                }
                Toggle("Start from the original RAW", isOn: $prefersRaw)
            } footer: {
                Text("Photo > Edit In > Spektrafilm in Lightroom Classic sends a 16-bit ProPhoto TIFF. With this on, the app develops the original RAW instead and saves the result back to that TIFF.")
                    .foregroundStyle(Color.textMuted)
            }
            Section {
                Button("Show Presets Folder in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Lightroom.presetFile]) }
            }
        }
        .formStyle(.grouped)
        .task { presetTarget = Self.readPresetTarget() }
    }

    private static func readPresetTarget() -> String? {
        guard let text = try? String(contentsOf: Lightroom.presetFile, encoding: .utf8),
              let range = text.range(of: #"externalEditorFullPath = "([^"]+)""#, options: .regularExpression)
        else { return nil }
        return String(text[range]).components(separatedBy: "\"").dropFirst().first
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
        let catalogData = (try? Data(contentsOf: Bundle.main.resourceURL!.appendingPathComponent("catalog.json"))) ?? Data()
        let catalog = (try? JSONDecoder().decode(Catalog.self, from: catalogData)) ?? Catalog(films: [], papers: [], diffusionFilters: [])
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
        if let saved = LooksStore.shared.defaultLook { session.start(with: saved) }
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
