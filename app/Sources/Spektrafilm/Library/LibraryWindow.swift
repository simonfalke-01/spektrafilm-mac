import SwiftUI
import ImageIO

struct LibraryWindow: View {
    let library: PhotoLibrary
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let session = library.session {
                PhotoWindow(session: session).id(ObjectIdentifier(session))
                    .toolbar {
                        ToolbarItemGroup(placement: .navigation) {
                            Button("Catalog", systemImage: "square.grid.2x2") { library.back() }
                                .keyboardShortcut("g", modifiers: [.command, .shift])
                                .disabled(session.activity != nil)
                            let index = library.index ?? 0
                            Button("Previous", systemImage: "chevron.left") { library.edit(library.tiles[index-1].photo) }
                                .keyboardShortcut(.leftArrow, modifiers: [.command])
                                .disabled(index == 0 || session.activity != nil)
                            Button("Next", systemImage: "chevron.right") { library.edit(library.tiles[index+1].photo) }
                                .keyboardShortcut(.rightArrow, modifiers: [.command])
                                .disabled(index+1 >= library.tiles.count || session.activity != nil)
                        }
                    }
            } else if !library.loaded {
                ProgressView()
            } else if !library.hasSourcePhotos {
                EmptyCatalog(library: library)
            } else {
                LibraryBrowser(library: library)
            }
        }
        .frame(minWidth: 1080, minHeight: 640)
        .task { await library.watch() }
        .onChange(of: library.data.isConfigured) { _, configured in
            if !configured {
                openWindow(id: "welcome")
                dismissWindow(id: "photo-catalog")
            }
        }
        .task { library.presets = await Task.detached(priority: .utility) { LightroomPreset.library() }.value }
        .onDisappear { library.back() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in library.session?.flushCatalog() }
        .alert("Catalog", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }
}

private struct CatalogMenu: View {
    let library: PhotoLibrary

    var body: some View {
        Menu {
            Button("All Photos") { library.source = nil }
            if let name = library.data.localName { Button(name) { library.source = "" } }
            if !library.data.sources.isEmpty {
                Section("Lightroom Classic") {
                    ForEach(library.data.sources, id: \.self) { source in
                        Button(URL(fileURLWithPath: source).deletingPathExtension().lastPathComponent) { library.source = source }
                            .help(source)
                    }
                }
                Button("Refresh Catalogs") { Task { await library.refresh(force: true) } }
                if let source = library.source, !source.isEmpty {
                    Button("Disconnect Catalog") { library.perform { try await library.store.disconnect(source) } }
                }
            }
        } label: { Label("Catalogs", systemImage: "books.vertical") }
        .help("Choose catalog")
        .disabled(library.busy)
    }
}

private struct EmptyCatalog: View {
    let library: PhotoLibrary
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if library.busy {
                ProgressView("Reading catalog…")
            } else if let path = library.source ?? library.data.sources.first, !path.isEmpty {
                ContentUnavailableView {
                    Label(library.offline[path] == nil ? "No Photos in This Catalog" : "Catalog Unavailable", systemImage: "books.vertical")
                } description: {
                    Text(library.offline[path] == nil
                         ? "Photos you import into Lightroom Classic will appear here automatically."
                         : "Check that the drive containing your Lightroom catalog is connected.")
                } actions: {
                    Button("Refresh Catalog") { Task { await library.refresh(force: true) } }
                    Button("Choose Another Catalog…") { library.choose(lightroom: true) }
                }
            } else {
                ContentUnavailableView {
                    Label(library.title, systemImage: "folder")
                } description: {
                    Text("Drag photos or folders here to add them to your catalog, or open a single photo without adding it.")
                } actions: {
                    Button("Add Photos or Folders…") { library.choose(lightroom: false) }.buttonStyle(.borderedProminent)
                    Button("Open Photo…") {
                        for url in PhotoDocument.choose() { openWindow(value: url.standardizedFileURL) }
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !library.busy else { return false }
                    library.add(urls)
                    return true
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(library.title)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if !library.data.sources.isEmpty {
                    CatalogMenu(library: library)
                } else {
                    Button("Connect Lightroom Catalog…", systemImage: "link") { library.choose(lightroom: true) }
                        .help("Connect a Lightroom Classic catalog")
                        .disabled(library.busy)
                }
            }
        }
    }
}

private struct LibraryBrowser: View {
    @Bindable var library: PhotoLibrary
    @AppStorage("catalog.thumbnailSize") private var size = 190.0
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if library.tiles.isEmpty {
                empty
            } else {
                grid
            }
            if !library.tiles.isEmpty || library.exportTask != nil {
                Divider()
                footer
            }
        }
        .navigationTitle(library.title)
        .navigationSubtitle("\(library.tiles.count.formatted()) visible · \(library.selection.count.formatted()) selected")
        .searchable(text: $library.search, prompt: "Filename or folder")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                CatalogMenu(library: library)
                Menu {
                    Button("Add Photos or Folders…") { library.choose(lightroom: false) }
                    Button("Connect Lightroom Catalog…") { library.choose(lightroom: true) }
                } label: { Label("Add", systemImage: "plus") }
                .help("Add photos or connect a catalog")
                .disabled(library.busy)
            }
            ToolbarItemGroup {
                Menu {
                    Toggle("Edited Only", isOn: $library.editedOnly)
                    Toggle("Expand All Stacks and Pairs", isOn: $library.expandAll)
                    Divider()
                    Button("Select All Visible") { selectAll() }
                    Button("Deselect All") { library.selection.removeAll() }
                } label: { Label("View", systemImage: "line.3.horizontal.decrease.circle") }
                .help("Filter and select photos")
                Menu { batchMenu } label: { Label("Apply", systemImage: "slider.horizontal.3") }
                    .disabled(library.selection.isEmpty || library.busy)
                    .help("Apply settings to selected photos")
                Button("Edit", systemImage: "pencil") { editSelected() }
                    .disabled(library.selection.count != 1 || library.busy)
                    .help("Develop selected photo")
                Button("Export", systemImage: "square.and.arrow.up") { library.export() }
                    .disabled(library.selection.isEmpty || library.busy || library.exportTask != nil)
                    .help("Export selected photos")
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !library.busy else { return false }
            library.add(urls)
            return true
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No Matching Photos", systemImage: "magnifyingglass")
        } actions: {
            Button("Clear Filters") { library.search = ""; library.editedOnly = false }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var grid: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: size), spacing: Space.m)], spacing: Space.m) {
                    ForEach(library.tiles) { tile in
                        LibraryCell(tile: tile, size: size, selected: library.selection.contains(tile.id)) {
                            library.toggle(tile.group)
                        }
                        .onTapGesture(count: 2) { library.edit(tile.photo) }
                        .onTapGesture {
                            focused = true
                            library.select(tile.id, flags: NSEvent.modifierFlags)
                        }
                        .contextMenu {
                            Button("Edit") { library.edit(tile.photo) }
                            if tile.count > 1 { Button("Toggle Stack or Pair") { library.toggle(tile.group) } }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([tile.photo.url]) }
                            if library.selection.contains(tile.id) {
                                Divider()
                                batchMenu
                            }
                        }
                        .accessibilityAction { library.edit(tile.photo) }
                    }
                }
                .padding(Space.l)
            }
            .background(Color.canvas)
            .focusable().focused($focused).focusEffectDisabled()
            .onAppear {
                focused = true
                if let id = library.current { reader.scrollTo(id, anchor: .center) }
            }
            .onKeyPress(.return) { editSelected(); return .handled }
            .onKeyPress(keys: ["a"]) { key in
                guard key.modifiers.contains(.command) else { return .ignored }
                selectAll()
                return .handled
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                let index = library.tiles.firstIndex { $0.id == library.anchor } ?? -1
                let next = max(0, min(library.tiles.count-1, index + (key.key == .rightArrow ? 1 : -1)))
                guard library.tiles.indices.contains(next) else { return .ignored }
                let id = library.tiles[next].id
                library.select(id, flags: [])
                reader.scrollTo(id)
                return .handled
            }
        }
    }

    func selectAll() { library.selection = Set(library.tiles.map(\.id)) }
    func editSelected() {
        if library.selection.count == 1, let photo = library.selected.first { library.edit(photo) }
    }

    @ViewBuilder var batchMenu: some View {
        Menu("Apply Look") {
            ForEach(LooksStore.shared.looks) { look in Button(look.name) { library.apply(.look(look)) } }
        }
        Menu("Choose Film") {
            ForEach(StockFamily.allCases) { family in
                Menu(family.label) {
                    ForEach(Catalog.bundled.films(in: family)) { film in
                        Button(film.displayName) { library.apply(.film(film)) }
                    }
                }
            }
        }
        Menu("Post-Develop Preset") {
            Button("None") { library.apply(.preset(PostDevelopSettings())) }
            Section("Built-in") {
                Button(BuiltInLooks.presetName) { library.apply(.preset(BuiltInLooks.preset)) }
            }
            if !library.presets.isEmpty {
                Section("Lightroom Classic") {
                    ForEach(library.presets) { preset in
                        Button(preset.settings.presetName ?? preset.id.lastPathComponent) { library.apply(.preset(preset.settings)) }
                    }
                }
            }
        }
        Divider()
        Button("Copy All Adjustments") {
            if let first = library.selected.first { library.copied = library.data.recipes[first.recipe] }
        }.disabled(library.selection.count != 1)
        Button("Paste All Adjustments") {
            if let copy = library.copied { library.apply(.settings(copy)) }
        }.disabled(library.copied == nil)
        Button("Reset to Default Look") { library.apply(.reset(library.initial)) }
        Divider()
        if library.selected.allSatisfy({ $0.source.isEmpty }) {
            Button("Group into Stack") {
                let selected = library.selected
                library.perform { try await library.store.group(selected, stacked: true) }
            }.disabled(library.selection.count < 2)
            Button("Unstack") {
                let stacks = Set(library.selected.map(\.stack).filter { !$0.isEmpty })
                let members = library.data.photos.filter { $0.source.isEmpty && stacks.contains($0.stack) }
                library.perform { try await library.store.group(members, stacked: false) }
            }.disabled(!library.selected.contains { !$0.stack.isEmpty })
            Button("Remove from Catalog") {
                let selected = library.selected
                library.perform { try await library.store.remove(selected) }
            }
        }
    }

    var footer: some View {
        HStack(spacing: Space.s) {
            if library.busy { ProgressView().controlSize(.small) }
            if !library.offline.isEmpty {
                Button("Catalog Offline", systemImage: "exclamationmark.triangle") { Task { await library.refresh(force: true) } }
                    .help("Showing the last synced photos. Click to reconnect.")
            }
            if let task = library.exportTask {
                ProgressView(value: Double(library.progress), total: Double(library.total)).frame(width: 140)
                Text("Exporting \(library.progress) of \(library.total)").monospacedDigit()
                Button("Cancel") { task.cancel() }
            } else {
                Text(library.status).foregroundStyle(.secondary)
            }
            Spacer()
            if !library.tiles.isEmpty {
                Image(systemName: "square.grid.3x3")
                Slider(value: $size, in: 145...340).frame(width: 130).accessibilityLabel("Thumbnail size")
                Image(systemName: "square.grid.2x2")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, Space.m)
        .frame(height: 36)
    }
}

private actor LibraryThumbnails {
    static let shared = LibraryThumbnails()
    private let cache = NSCache<NSString, CGImage>()
    init() { cache.totalCostLimit = 128 * 1024 * 1024 }

    func image(_ path: String) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let image = cache.object(forKey: path as NSString) { return image }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 640,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        cache.setObject(image, forKey: path as NSString, cost: image.bytesPerRow * image.height)
        return image
    }
}

private struct LibraryCell: View {
    let tile: LibraryTile
    let size: CGFloat
    let selected: Bool
    let toggle: () -> Void
    @State private var preview: CGImage?
    @State private var unavailable = false

    var body: some View {
        VStack(spacing: Space.xs) {
            ZStack {
                if let preview {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit()
                } else if unavailable {
                    Label("Unavailable", systemImage: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                } else { Color.thumbnailPlaceholder }
            }
            .frame(maxWidth: .infinity).frame(height: size * 0.76)
            HStack(spacing: Space.xxs) {
                if tile.count > 1 {
                    Button(action: toggle) {
                        HStack(spacing: Space.xxs) {
                            Image(systemName: tile.member ? "arrow.turn.down.right" : "square.stack")
                            if !tile.member { Text(tile.paired && tile.count == 2 ? "+JPG" : String(tile.count)) }
                        }
                    }.buttonStyle(.borderless).help("Expand or collapse related photos")
                }
                Text(tile.photo.copy.isEmpty ? tile.photo.name : tile.photo.name + " · " + tile.photo.copy)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if tile.photo.edited { Image(systemName: "slider.horizontal.3").accessibilityLabel("Edited") }
            }
            .font(.caption)
        }
        .padding(Space.xs)
        .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: Radius.tile))
        .overlay(RoundedRectangle(cornerRadius: Radius.tile).stroke(selected ? Color.selection : .clear, lineWidth: Size.selectionRing))
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(tile.photo.path)
        .task(id: tile.photo.path) {
            let image = await LibraryThumbnails.shared.image(tile.photo.path)
            guard !Task.isCancelled else { return }
            preview = image
            unavailable = image == nil
        }
    }
}
