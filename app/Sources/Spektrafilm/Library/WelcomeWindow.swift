import SwiftUI

struct WelcomeWindow: View {
    let library: PhotoLibrary
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.colorScheme) private var appearance
    @State private var step = Step.start
    @State private var name = "My Catalog"
    @State private var working: String?
    @State private var failure: String?
    @FocusState private var naming: Bool

    private enum Step { case start, create, connect(URL) }

    var body: some View {
        VStack(spacing: Space.l) {
            brand
            actions
                .frame(minHeight: 80)
        }
        .frame(width: 276)
        // The hidden title bar supplies the top margin. Only the close control enters it.
        .padding([.horizontal, .bottom], Space.xl)
        .overlay(alignment: .topLeading) {
            Button { dismissWindow(id: "welcome") } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("Close")
            .disabled(working != nil)
            .padding(Space.s)
            .frame(maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea(edges: .top)
        }
        .containerBackground(.thinMaterial, for: .window)
        .background(WindowReader { window in
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window?.standardWindowButton(button)?.isHidden = true
            }
        })
        .onOpenURL { url in
            if url.isFileURL { openPhotos([url]) }
        }
        .task {
            if let url = PhotoDocument.takeLaunchPhoto() {
                openPhotos([url])
                return
            }
            await load()
        }
        .alert("Spektrafilm", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var brand: some View {
        VStack(spacing: 0) {
            let resource = appearance == .dark ? "Welcome-Dark" : "Welcome-Default"
            let image = Bundle.main.url(forResource: resource, withExtension: "png").flatMap(NSImage.init(contentsOf:))
            Image(nsImage: image ?? NSApplication.shared.applicationIconImage)
                .resizable().interpolation(.high)
                .frame(width: 92, height: 92)
                .accessibilityHidden(true)
            Text("Spektrafilm")
                .font(.system(size: 32, weight: .heavy))
                .padding(.top, Space.s)
        }
    }

    @ViewBuilder private var actions: some View {
        if let working {
            ProgressView(working)
        } else if !library.loaded {
            if failure == nil { ProgressView() }
            else { Button("Try Again") { Task { await load() } } }
        } else {
            switch step {
            case .start:
                VStack(spacing: Space.xs) {
                    if library.data.isConfigured {
                        action("Browse catalog", symbol: "square.grid.2x2", perform: browse)
                        action("Open a photo…", symbol: "folder") { openPhotos(PhotoDocument.choose()) }
                    } else {
                        action("Create a Spektrafilm catalog", symbol: "plus.square") { step = .create }
                        action("Connect a Lightroom catalog…", symbol: "link") {
                            if let url = PhotoLibrary.defaultCatalog() { step = .connect(url) }
                            else { chooseCatalog() }
                        }
                    }
                }
            case .create:
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Catalog name").font(.headline)
                    TextField("Catalog name", text: $name).labelsHidden().controlSize(.large)
                        .focused($naming).onAppear { naming = true }
                    HStack {
                        back
                        Spacer()
                        Button("Create Catalog") {
                            complete("Creating catalog…") {
                                try await library.store.createLocal(named: name)
                                library.source = ""
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            case .connect(let url):
                VStack(alignment: .leading, spacing: Space.m) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Label(url.lastPathComponent, systemImage: "doc").font(.headline)
                        Text(url.deletingLastPathComponent().path(percentEncoded: false)).foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.middle).help(url.path)
                    HStack {
                        back
                        Spacer()
                        Button("Choose Another…", action: chooseCatalog)
                        Button("Connect") { sync(url) }.keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
    }

    private var back: some View {
        Button("Back") { step = .start }.keyboardShortcut(.cancelAction)
    }

    private func action(_ title: String, symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: Space.xs) {
                Image(systemName: symbol).font(.system(size: 16)).frame(width: 22)
                Text(title).font(.body.weight(.semibold))
            }
            .padding(.leading, Space.xxs)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        }
        .controlSize(.large)
    }

    private func load() async {
        guard !library.loaded else { return }
        do { try await library.reload() } catch { failure = error.localizedDescription }
    }

    private func chooseCatalog() {
        if let url = PhotoLibrary.chooseCatalog() { sync(url) }
    }

    private func sync(_ url: URL) {
        complete("Reading \(url.lastPathComponent)…") { try await library.connect(url) }
    }

    private func complete(_ message: String, perform: @escaping @MainActor () async throws -> Void) {
        working = message
        Task {
            defer { working = nil }
            do {
                try await perform()
                try await library.reload()
                step = .start
                browse()
            } catch { failure = error.localizedDescription }
        }
    }

    private func browse() {
        openWindow(id: "photo-catalog")
        dismissWindow(id: "welcome")
    }

    private func openPhotos(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls { openWindow(value: url.standardizedFileURL) }
        dismissWindow(id: "welcome")
    }
}
