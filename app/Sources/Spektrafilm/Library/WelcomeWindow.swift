import SwiftUI

struct WelcomeWindow: View {
    let library: PhotoLibrary
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var step = Step.start
    @State private var name = "My Catalog"
    @State private var detected: URL?
    @State private var working: String?
    @State private var failure: String?
    @FocusState private var naming: Bool

    private enum Step { case start, create, connect }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: Space.xs) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 108, height: 108)
                    .accessibilityHidden(true)
                Text("Spektrafilm").font(.largeTitle.weight(.semibold))
            }
            .padding(.top, Space.xl)
            Spacer()
            if let working {
                ProgressView(working)
            } else if !library.loaded {
                if failure == nil { ProgressView() }
                else { Button("Try Again") { Task { await load() } } }
            } else {
                switch step {
                case .start:
                    if library.data.isConfigured { returning } else { setup }
                case .create: create
                case .connect: connect
                }
            }
            Spacer()
        }
        .frame(width: 344, height: 474)
        .padding(.horizontal, 48)
        .padding(.bottom, Space.l)
        .containerBackground(.thinMaterial, for: .window)
        .task {
            if let url = PhotoDocument.takeLaunchPhoto() {
                openWindow(value: url)
                dismissWindow(id: "welcome")
                return
            }
            await load()
        }
        .alert("Catalog Setup", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private var setup: some View {
        VStack(spacing: Space.l) {
            Text("How would you like to set up your catalog?")
                .font(.headline)
            VStack(spacing: Space.xs) {
                action("Create a Spektrafilm Catalog", symbol: "folder.badge.plus") { step = .create }
                detail("Choose which photos and folders to include in a new catalog on this Mac.")
            }
            VStack(spacing: Space.xs) {
                action("Connect Lightroom Classic…", symbol: "link") {
                    detected = PhotoLibrary.defaultCatalog()
                    step = .connect
                }
                detail("Follow new imports and stacks in an existing Lightroom catalog while keeping your edits separate.")
            }
        }
    }

    private var create: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Create a Spektrafilm Catalog").font(.title3.weight(.semibold))
            Text("You can add photos after you name the catalog. Spektrafilm will save your edits on this Mac without copying the original files.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Catalog name")
                TextField("Catalog name", text: $name).labelsHidden().controlSize(.large)
                    .focused($naming).onAppear { naming = true }
            }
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
            }.controlSize(.large)
        }
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Connect Lightroom Classic").font(.title3.weight(.semibold))
            if let detected {
                Label(detected.lastPathComponent, systemImage: "doc")
                    .lineLimit(1).truncationMode(.middle).help(detected.path)
                Text(detected.deletingLastPathComponent().path(percentEncoded: false))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            } else {
                Text("Select the .lrcat file you use in Lightroom Classic. You can also choose a catalog on an external drive.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Spektrafilm reads the catalog without changing your Lightroom edits or writing to the original photos.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                back
                Spacer()
                Button(detected == nil ? "Choose Catalog…" : "Choose Another…") {
                    if let url = PhotoLibrary.chooseCatalog() { sync(url) }
                }
                if let detected {
                    Button("Connect") { sync(detected) }.keyboardShortcut(.defaultAction)
                }
            }.controlSize(.large)
        }
    }

    private var returning: some View {
        VStack(spacing: Space.s) {
            action("Browse Catalog", symbol: "square.grid.2x2") { browse() }
                .keyboardShortcut(.defaultAction)
            action("Open Photo…", symbol: "photo") {
                let urls = PhotoDocument.choose()
                guard !urls.isEmpty else { return }
                for url in urls { openWindow(value: url.standardizedFileURL) }
                dismissWindow(id: "welcome")
            }
            detail("Open a photo directly to edit it without adding it to your catalog.")
        }
    }

    private var back: some View {
        Button("Back") { step = .start }.keyboardShortcut(.cancelAction)
    }

    private func detail(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func action(_ title: String, symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }

    private func load() async {
        guard !library.loaded else { return }
        do { try await library.reload() } catch { failure = error.localizedDescription }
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
}
