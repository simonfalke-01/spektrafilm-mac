import SwiftUI
import ImageIO
import CoreImage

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
                NavigationSplitView {
                    CatalogSidebar(library: library).navigationTitle("Catalog")
                } detail: {
                    EmptyCatalog(library: library)
                }
                .focusedSceneValue(library)
            } else {
                LibraryBrowser(library: library).focusedSceneValue(library)
            }
        }
        .frame(minWidth: 1000, minHeight: 640)
        .sheet(item: Binding(get: { library.importRequest }, set: { library.importRequest = $0 })) { request in
            CatalogImportSheet(request: request, library: library)
        }
        .alert(library.removal?.title ?? "", isPresented: Binding(get: { library.removal != nil },
               set: { if !$0 { library.removal = nil } }), presenting: library.removal) { request in
            Button(request.trash ? "Move to Trash" : "Remove from Catalog", role: .destructive) { library.remove(request) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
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

private struct EmptyCatalog: View {
    let library: PhotoLibrary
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
                VStack(spacing: Space.l) {
                    Image(systemName: "folder").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text(library.title).font(.title.weight(.semibold))
                    VStack(spacing: Space.xs) {
                        Button { library.choose(lightroom: false) } label: {
                            Label("Import photos or folders…", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        }
                        Button { library.choose(lightroom: true) } label: {
                            Label("Connect a Lightroom catalog…", systemImage: "link")
                                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        }
                    }.controlSize(.large).frame(width: 276)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .dropDestination(for: URL.self) { urls, _ in
                    guard !library.busy else { return false }
                    library.importRequest = CatalogImport(files: urls)
                    return true
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(library.title)

    }
}

private struct LibraryBrowser: View {
    @Bindable var library: PhotoLibrary
    @AppStorage("catalog.thumbnailSize") private var size = 190.0
    @FocusState private var focused: Bool
    @AppStorage("catalog.showFilenames") private var filenames = false
    @State private var columns = 1

    var body: some View {
        NavigationSplitView {
            CatalogSidebar(library: library)
                .navigationTitle("Catalog")
        } detail: {
            VStack(spacing: 0) {
                if library.tiles.isEmpty { empty } else { grid }
                if !library.tiles.isEmpty || library.exportTask != nil {
                    Divider()
                    footer
                }
            }
            .navigationTitle(library.title)
            .navigationSubtitle(library.selection.isEmpty ? "\(library.tiles.count.formatted()) photos" :
                "\(library.selection.count.formatted()) of \(library.tiles.count.formatted()) selected")
        }
        .searchable(text: $library.search, prompt: "Filename or folder")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Import", systemImage: "square.and.arrow.down") { library.choose(lightroom: false) }
                    .help("Import photos or folders (⇧⌘I)").disabled(library.busy)
            }
            ToolbarItemGroup {
                Menu {
                    Picker("Capture Time", selection: $library.newestFirst) {
                        Text("Newest First").tag(true)
                        Text("Oldest First").tag(false)
                    }
                    Picker("Rating", selection: $library.minimumRating) {
                        Text("Any Rating").tag(0)
                        ForEach(1...5, id: \.self) { value in Text(String(repeating: "★", count: value) + (value < 5 ? " and Up" : "")).tag(value) }
                    }
                    Toggle("Show Filenames", isOn: $filenames)
                    Toggle("Edited Only", isOn: $library.editedOnly)
                    Toggle("Expand All Stacks and Pairs", isOn: $library.expandAll)
                    Divider()
                    Button("Select All Visible") { selectAll() }
                    Button("Deselect All") { library.selection.removeAll() }
                } label: { Label("View", systemImage: "line.3.horizontal.decrease.circle") }
                .help("Filter and select photos")
                Menu { batchMenu(library.selected, includeFiles: false) } label: { Label("Apply", systemImage: "slider.horizontal.3") }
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
            library.importRequest = CatalogImport(files: urls)
            return true
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No Matching Photos", systemImage: "magnifyingglass")
        } actions: {
            Button("Clear Filters") { library.clearFilters() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        ScrollViewReader { reader in
            GeometryReader { geometry in
                let width = geometry.size.width - 2 * Space.m
                let count = max(1, Int((width + Space.xs) / (size + Space.xs)))
                let edge = max(1, (width - CGFloat(count - 1) * Space.xs) / CGFloat(count))
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.xs), count: count),
                              spacing: Space.xs, pinnedViews: [.sectionHeaders]) {
                        ForEach(library.days) { day in
                            Section {
                                ForEach(day.tiles) { tile in
                                    cell(tile, width: edge)
                                }
                            } header: {
                                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                                    Text(day.title).font(.title3.weight(.semibold))
                                    Text(day.tiles.count.formatted()).foregroundStyle(.secondary).monospacedDigit()
                                    Spacer()
                                    Button(day.tiles.allSatisfy { library.selection.contains($0.id) } ? "Deselect" : "Select") {
                                        library.selectDay(day)
                                    }.buttonStyle(.borderless).help("Toggle selection for this day")
                                }
                                .padding(.vertical, Space.s)
                                .background(Color.canvas)
                                .id("day-" + day.id)
                            }
                        }
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.bottom, Space.m)
                }
                .onChange(of: count, initial: true) { _, value in columns = value }
            }
            .background(Color.canvas)
            .focusable().focused($focused).focusEffectDisabled()
            .onAppear {
                focused = true
                if let id = library.current { reader.scrollTo(id, anchor: .center) }
            }
            .onChange(of: library.dayFilter) { _, _ in
                if let id = library.days.first?.id { reader.scrollTo("day-" + id, anchor: .top) }
            }
            .onKeyPress(.return) { editSelected(); return .handled }
            .onKeyPress(.escape) { library.selection.removeAll(); return .handled }
            .onKeyPress(keys: ["a"]) { key in
                guard key.modifiers.contains(.command) else { return .ignored }
                selectAll()
                return .handled
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
                let offset = key.key == .leftArrow ? -1 : key.key == .rightArrow ? 1 : key.key == .upArrow ? -columns : columns
                let next = library.neighbor(offset: offset, columns: columns)
                guard let next else { return .ignored }
                library.select(next, flags: key.modifiers.contains(.shift) ? [.shift] : [])
                reader.scrollTo(next, anchor: .center)
                return .handled
            }
        }
    }

    private func cell(_ tile: LibraryTile, width: CGFloat) -> some View {
        let selected = library.selection.contains(tile.id)
        return LibraryCell(tile: tile, size: width, selected: selected, filenames: filenames,
                           edits: library.data.recipes[tile.photo.recipe] ?? .original) {
            library.toggle(tile.group)
        }
        .id(tile.id)
        .onTapGesture {
            focused = true
            library.select(tile.id, flags: NSEvent.modifierFlags)
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded { library.edit(tile.photo) })
        .contextMenu {
            let targets = selected ? library.selected : [tile.photo]
            Button("Edit", systemImage: "pencil") { library.edit(tile.photo) }
            Button("Export…", systemImage: "square.and.arrow.up") { library.export(targets) }
                .disabled(library.exportTask != nil)
            Button("Show in Finder", systemImage: "folder") { library.reveal(targets) }
            if tile.count > 1 { Button("Expand or Collapse Group") { library.toggle(tile.group) } }
            Divider()
            batchMenu(targets)
        }
        .accessibilityAction { library.edit(tile.photo) }
    }

    func selectAll() { library.selection = Set(library.tiles.map(\.id)) }
    func editSelected() {
        if library.selection.count == 1, let photo = library.selected.first { library.edit(photo) }
    }

    @ViewBuilder func batchMenu(_ targets: [LibraryPhoto], includeFiles: Bool = true) -> some View {
        Menu("Apply Look") {
            ForEach(LooksStore.shared.looks) { look in Button(look.name) { library.apply(to: targets, .look(look)) } }
        }
        Menu("Choose Film") {
            Button("No Film") { library.apply(to: targets, .noFilm) }
            Divider()
            ForEach(StockFamily.allCases) { family in
                Menu(family.label) {
                    ForEach(Catalog.bundled.films(in: family)) { film in
                        Button(film.displayName) { library.apply(to: targets, .film(film)) }
                    }
                }
            }
        }
        Menu("Post-Develop Preset") {
            Button("None") { library.apply(to: targets, .preset(PostDevelopSettings())) }
            Section("Built-in") {
                Button(BuiltInLooks.presetName) { library.apply(to: targets, .preset(BuiltInLooks.preset)) }
            }
            if !library.presets.isEmpty {
                Section("Lightroom Classic") {
                    ForEach(library.presets) { preset in
                        Button(preset.settings.presetName ?? preset.id.lastPathComponent) { library.apply(to: targets, .preset(preset.settings)) }
                    }
                }
            }
        }
        Divider()
        Button("Copy All Adjustments") {
            if let first = targets.first { library.copied = library.data.recipes[first.recipe] }
        }.disabled(targets.count != 1)
        Button("Paste All Adjustments") {
            if let copy = library.copied { library.apply(to: targets, .settings(copy)) }
        }.disabled(library.copied == nil)
        Button("Reset All Adjustments") { library.apply(to: targets, .reset(library.initial)) }
        if includeFiles {
            Divider()
            if targets.allSatisfy({ $0.source.isEmpty }) {
                Button("Group into Stack") { library.group(targets, stack: true) }.disabled(targets.count < 2)
                Button("Unstack") { library.group(targets, stack: false) }.disabled(!targets.contains { !$0.stack.isEmpty })
                Divider()
            }
            Button("Remove from Catalog…", systemImage: "minus.circle") { library.requestRemoval(targets, trash: false) }
                .disabled(library.exportTask != nil)
            Button("Move Originals to Trash…", systemImage: "trash", role: .destructive) {
                library.requestRemoval(targets, trash: true)
            }.disabled(library.exportTask != nil || targets.contains { !$0.copy.isEmpty })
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
                if let photo = library.focusedPhoto {
                    Text(photo.name).lineLimit(1).truncationMode(.middle)
                    Text(photo.folder).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                } else { Text(library.status).foregroundStyle(.secondary) }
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

actor LibraryThumbnails {
    static let shared = LibraryThumbnails()
    private let cache = NSCache<NSString, CGImage>()
    private lazy var renderer = NativeRenderer(allowLightroom: false)
    private let context = CIContext(options: [.cacheIntermediates: false])
    init() { cache.totalCostLimit = 192 * 1024 * 1024 }

    func image(_ photo: LibraryPhoto, edits: Adjustments) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = photo.previewKey as NSString
        if let image = cache.object(forKey: key) { return image }
        if photo.edited, let image = try? await renderer.catalogPreview(photo, edits: edits) {
            cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
            return image
        }
        guard !Task.isCancelled, let input = CGImageSourceCreateWithURL(photo.url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640,
            kCGImageSourceShouldCacheImmediately: true
        ]
        let target = CatalogMetadata.orientation(photo.orientation)
        let embedded = CatalogMetadata.embedded(input)
        let original: CIImage
        if let thumbnail = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary) {
            original = CIImage(cgImage: thumbnail)
        } else if let decoded = CIImage(contentsOf: photo.url, options: [.applyOrientationProperty: true]) {
            let scale = min(1, 640 / max(decoded.extent.width, decoded.extent.height))
            original = decoded.transformed(by: .init(scaleX: scale, y: scale))
        } else { return nil }
        let oriented = CatalogMetadata.oriented(original, from: embedded, to: target)
        let framed = edits.source.framed(oriented)
        guard !Task.isCancelled, let image = context.createCGImage(framed, from: framed.extent) else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

private extension LibraryPhoto {
    var previewKey: String { "\(path)|\(orientation)|\(recipe)" }
}

private struct LibraryCell: View {
    let tile: LibraryTile
    let size: CGFloat
    let selected: Bool
    let filenames: Bool
    let edits: Adjustments
    let toggle: () -> Void
    @State private var preview: CGImage?
    @State private var unavailable = false
    @State private var hovered = false

    var body: some View {
        let photo = tile.photo
        let shape = RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
        VStack(spacing: Space.xs) {
            ZStack {
                if let preview {
                    Image(decorative: preview, scale: 1).resizable().interpolation(.high).scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: Radius.tile, style: .continuous))
                } else if unavailable {
                    Label("Unavailable", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else {
                    Color.thumbnailPlaceholder.clipShape(RoundedRectangle(cornerRadius: Radius.tile))
                }
            }
            .frame(maxWidth: .infinity).frame(height: (size - Space.m) * 0.76)
            HStack(spacing: Space.xs) {
                if tile.count > 1 {
                    Button(action: toggle) {
                        HStack(spacing: Space.xxs) {
                            Image(systemName: tile.member ? "arrow.turn.down.right" : "square.stack")
                            if !tile.member { Text(tile.paired && tile.count == 2 ? "RAW + JPG" : String(tile.count)) }
                        }
                    }.buttonStyle(.borderless).help("Expand or collapse related photos")
                }
                if filenames || !photo.copy.isEmpty {
                    Text(photo.copy.isEmpty ? photo.name : photo.copy).lineLimit(1).truncationMode(.middle)
                } else if !tile.paired || tile.count > 2 {
                    Text(photo.ext.uppercased())
                }
                Spacer(minLength: 0)
                if photo.edited { Image(systemName: "slider.horizontal.3").accessibilityLabel("Edited") }
                if !filenames && tile.capture.count >= 16 {
                    Text(String(tile.capture.dropFirst(11).prefix(5))).monospacedDigit()
                }
            }
            .font(.caption).foregroundStyle(selected ? .primary : .secondary).frame(height: 14)
        }
        .padding(Space.xs)
        .background(selected ? Color.selection.opacity(0.15) : hovered ? Color.controlHover : Color.support, in: shape)
        .overlay(shape.strokeBorder(selected ? Color.selection : .clear, lineWidth: Size.selectionRing))
        .contentShape(shape)
        .onHover { hovered = $0 }
        .accessibilityLabel(photo.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(photo.path)
        .task(id: photo.previewKey) {
            let image = await LibraryThumbnails.shared.image(photo, edits: edits)
            guard !Task.isCancelled else { return }
            preview = image
            unavailable = image == nil
        }
    }
}
