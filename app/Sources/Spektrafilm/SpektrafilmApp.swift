import SwiftUI

@main
struct SpektrafilmApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var session = DemoContent.makeSession()

    var body: some Scene {
        WindowGroup {
            PhotoWindow(session: session)
                .frame(minWidth: 1000, minHeight: 640)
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

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        EngineLocation.removeStaleWorkdirs()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // the engines see their input close and free their shared memory themselves
        EngineLocation.removeWorkdir()
    }
}

/// The menu bar. Every command acts on the frontmost photo window.
struct AppCommands: Commands {
    @FocusedValue(PhotoSession.self) private var session

    var body: some Commands {
        CommandGroup(replacing: .saveItem) {
            Button("Export…") { session?.isPresentingExport = true }
                .keyboardShortcut("e")
                .disabled(session == nil)
            Button("Show in Finder") {
                if let url = session?.fileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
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
                        Button(saved.name) { session?.apply(saved.look, named: "Apply Look") }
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
    @State private var looks = LooksStore.shared
    @AppStorage("defaultSurround") private var surround = Surround.dark

    var body: some View {
        Form {
            Picker("New photos start with", selection: $looks.defaultLookID) {
                Text("Default settings").tag(UUID?.none)
                if !looks.looks.isEmpty { Divider() }
                ForEach(looks.looks) { Text($0.name).tag(Optional($0.id)) }
            }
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

/// Opens one of the user's photos until the document architecture lands.
enum DemoContent {
    @MainActor
    static func makeSession() -> PhotoSession {
        let catalogData = (try? Data(contentsOf: Bundle.main.resourceURL!.appendingPathComponent("catalog.json"))) ?? Data()
        let catalog = (try? JSONDecoder().decode(Catalog.self, from: catalogData)) ?? Catalog(films: [], papers: [], diffusionFilters: [])
        let environment = ProcessInfo.processInfo.environment
        let path = environment["SPEKTRAFILM_PHOTO"]
            ?? NSHomeDirectory() + "/Pictures/Photography/2026/2026-11-18/20261118_untitled_5374.RAF"
        let url = URL(fileURLWithPath: path)
        let session = PhotoSession(catalog: catalog, fileURL: url, isLightroomSession: false, isRaw: url.isRawImage)
        session.surround = Surround(rawValue: UserDefaults.standard.string(forKey: "defaultSurround") ?? "") ?? .dark
        if let tool = environment["SPEKTRAFILM_DEMO_TOOL"].flatMap(Tool.init(rawValue:)) { session.tool = tool }
        if let ev = environment["SPEKTRAFILM_DEMO_EV"].flatMap(Double.init) { session.adjustments.look.camera.compensationEV = ev }
        // scripted scrub, as a pointer would: SPEKTRAFILM_DEMO_SCRUB=<target EV>, after the photo opens
        if let target = environment["SPEKTRAFILM_DEMO_SCRUB"].flatMap(Double.init) {
            Task { @MainActor [weak session] in
                try? await Task.sleep(for: .seconds(12))
                guard let session else { return }
                let start = session.adjustments.look.camera.compensationEV
                let began = Date(), framesBefore = session.previewFrames
                let steps = Int(ProcessInfo.processInfo.environment["SPEKTRAFILM_DEMO_SCRUB_STEPS"] ?? "90") ?? 90
                for step in 1...steps {
                    // every step a distinct value, as a pointer moving a pixel at a time produces
                    let value = start + (target - start) * Double(step) / Double(steps)
                    if ProcessInfo.processInfo.environment["SPEKTRAFILM_DEMO_SCRUB_WHAT"] == "filter" {
                        session.dragRanges = [-50...50, -50...50]  // as the print colour pad reports it
                        session.printSettings.filterY = value * 10  // a diagonal across the pad
                        session.printSettings.filterM = value * 5
                    } else if ProcessInfo.processInfo.environment["SPEKTRAFILM_DEMO_SCRUB_WHAT"] == "contrast" {
                        session.dragRanges = [0.5...1.5]  // as the contrast slider reports it
                        session.adjustments.look.film.gamma = 1 + value / 10  // 0.8 to 1.2 for -2 to +2
                    } else {
                        session.exposureBinding.wrappedValue = value
                    }
                    try? await Task.sleep(for: .microseconds(Int(ProcessInfo.processInfo.environment["SPEKTRAFILM_DEMO_SCRUB_INTERVAL_US"] ?? "16000") ?? 16000))
                }
                let seconds = Date().timeIntervalSince(began)
                let frames = session.previewFrames - framesBefore
                let report = String(format: "%d steps in %.2f s (%.0f steps/s), %d preview frames (%.0f fps)\n",
                                    steps, seconds, Double(steps) / seconds, frames, Double(frames) / seconds)
                try? report.write(toFile: "/tmp/spk_t/scrub_stats.txt", atomically: true, encoding: .utf8)
                session.commitNow(named: nil)
            }
        }
        if let brightness = environment["SPEKTRAFILM_DEMO_PRINT"].flatMap(Double.init) {
            session.adjustments.look.print.exposureStops = -brightness
        }
        if let y = environment["SPEKTRAFILM_DEMO_Y"].flatMap(Double.init) { session.adjustments.look.print.filterY = y }
        if let film = environment["SPEKTRAFILM_DEMO_FILM"] { session.selectFilm(film) }
        if environment["SPEKTRAFILM_DEMO_EXPAND"] == "1" {
            for id in ["film.format", "film.couplers", "film.grain", "film.halation"] { session.cardExpansion[id] = true }
        }
        if environment["SPEKTRAFILM_DEMO_ADVANCED"] == "1" { session.expandedGroups = ["grain", "halation", "couplers"] }
        if environment["SPEKTRAFILM_DEMO_APPEARANCE"] == "light" { NSApplication.shared.appearance = NSAppearance(named: .aqua) }
        return session
    }
}

extension URL {
    var isRawImage: Bool {
        ["3fr", "arw", "cr2", "cr3", "crw", "dcr", "dng", "erf", "fff", "iiq", "kdc", "mef", "mos", "mrw", "nef", "nrw", "orf",
         "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "srw", "x3f"].contains(pathExtension.lowercased())
    }
}
