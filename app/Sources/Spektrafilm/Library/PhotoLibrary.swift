import SwiftUI
import UniformTypeIdentifiers

struct LibraryTile: Identifiable, Sendable {
    var photo: LibraryPhoto
    var id: String { photo.id }
    var capture = ""
    var group: String = ""
    var count = 1
    var paired = false
    var member = false
    var aspect = 1.0
}

extension LibrarySnapshot {
    func tiles(source: String?, search: String, editedOnly: Bool, expanded: Set<String>, expandAll: Bool, minimumRating: Int = 0) -> [LibraryTile] {
        let filtered = photos.filter {
            (source == nil || $0.source == source) && $0.rating >= minimumRating && (!editedOnly || $0.edited) &&
            (search.isEmpty || $0.path.localizedCaseInsensitiveContains(search) || $0.copy.localizedCaseInsensitiveContains(search))
        }
        var pairs = [String:LibraryPhoto]()
        for p in filtered where p.jpeg && p.copy.isEmpty && p.stack.isEmpty {
            pairs[p.source + "|" + p.stem] = p
        }
        var paired = [String:LibraryPhoto]()
        var hidden = Set<String>()
        for p in filtered where p.copy.isEmpty && !p.jpeg {
            if let jpeg = pairs[p.source + "|" + p.stem], p.url.isRawImage, hidden.insert(jpeg.id).inserted {
                paired[p.id] = jpeg
            }
        }
        let stacks = Dictionary(grouping: filtered.filter { !$0.stack.isEmpty }) { $0.source + "|" + $0.stack }
        var seen = Set<String>()
        var tiles = [LibraryTile]()
        for p in filtered where !hidden.contains(p.id) {
            let key = p.stack.isEmpty ? p.id : p.source + "|" + p.stack
            guard seen.insert(key).inserted else { continue }
            let members = (stacks[key] ?? [p]).sorted { $0.position < $1.position }
            let group = members.flatMap { item in [item] + (paired[item.id].map { [$0] } ?? []) }
            let open = expandAll != expanded.contains(key)
            for (i,item) in group.prefix(open ? group.count : 1).enumerated() {
                var aspect = item.aspect
                if item.edited, let frame = recipes[item.recipe]?.source {
                    if frame.transform.crop {
                        aspect *= frame.transform.cropSize.first / max(0.001, frame.transform.cropSize.second)
                    }
                    if !frame.quarterTurns.isMultiple(of: 2) { aspect = 1 / aspect }
                }
                tiles.append(LibraryTile(photo: item, capture: p.captured, group: key, count: group.count,
                    paired: paired[item.id] != nil, member: i > 0, aspect: min(4, max(0.25, aspect))))
            }
        }
        return tiles
    }
}

@MainActor @Observable
final class PhotoLibrary {
    let store: PhotoCatalogStore
    init(store: PhotoCatalogStore = PhotoCatalogStore()) { self.store = store }

    var loaded = false
    var hasSourcePhotos = false
    var data = LibrarySnapshot()
    var tiles = [LibraryTile]()
    var allDays = [CatalogDay]()
    var days = [CatalogDay]()
    var layout = CatalogLayout()
    private var gridWidth = CGFloat.zero
    private var targetHeight = CGFloat.zero

    func resizeGrid(width: CGFloat, target: CGFloat) {
        guard width > 0, target > 0, width != gridWidth || targetHeight != target else { return }
        gridWidth = width
        targetHeight = target
        layout = CatalogLayout(days: days, width: width, target: target)
    }
    var years = [CatalogPeriod]()
    var dayFilter = "" { didSet { if dayFilter != oldValue { filterDates() } } }
    var newestFirst = true { didSet { rebuild() } }
    var minimumRating = 0 { didSet { rebuild() } }
    var source: String? {
        didSet {
            guard source != oldValue else { return }
            dayFilter = ""
            current = nil
            selection.removeAll()
            rebuild()
        }
    }
    var search = "" { didSet { rebuild() } }
    var editedOnly = false { didSet { rebuild() } }
    var expanded = Set<String>()
    var expandAll = false { didSet { expanded.removeAll(); rebuild() } }
    var selection = Set<String>()
    var anchor: String?
    var session: PhotoSession?
    var current: String?
    var preview: LibraryPhoto?
    var typing = false
    @ObservationIgnored weak var undoManager: UndoManager?
    var copied: Adjustments?
    var busy = false
    var error: String?
    var offline = [String:String]()
    var presets = [LightroomPreset]()
    var exportTask: Task<Void,Never>?
    var progress = 0
    var total = 0
    var status = ""
    var removal: CatalogRemoval?
    var lastRemoved = [LibraryPhoto]()
    var importRequest: CatalogImport?
    var selectionCursor: String?
    var focusedPhoto: LibraryPhoto? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return tiles.first { $0.id == id }?.photo
    }
    private var signatures = [String:String]()
    private var pending = [String:Adjustments]()
    var initial: Adjustments { .original }
    var selected: [LibraryPhoto] { tiles.compactMap { selection.contains($0.id) ? $0.photo : nil } }
    var index: Int? { tiles.firstIndex { $0.id == current } }
    var title: String {
        guard let source else { return data.sources.isEmpty ? (data.localName ?? "All Photos") : "All Photos" }
        return source.isEmpty ? (data.localName ?? "Spektrafilm") : URL(fileURLWithPath: source).deletingPathExtension().lastPathComponent
    }

    func rebuild() {
        hasSourcePhotos = data.photos.contains { source == nil || $0.source == source }
        let visible = data.tiles(source: source, search: search, editedOnly: editedOnly, expanded: expanded,
                                 expandAll: expandAll, minimumRating: minimumRating)
        allDays = visible.captureDays(newestFirst: newestFirst)
        years = CatalogPeriod.years(allDays)
        filterDates()
    }

    private func filterDates() {
        days = dayFilter.isEmpty ? allDays : allDays.filter { $0.id.hasPrefix(dayFilter) }
        tiles = days.flatMap(\.tiles)
        if gridWidth > 0 { layout = CatalogLayout(days: days, width: gridWidth, target: targetHeight) }
        let visible = Set(tiles.map(\.id))
        selection.formIntersection(visible)
        if let selectionCursor, !visible.contains(selectionCursor) { self.selectionCursor = nil }
        if let anchor, !visible.contains(anchor) { self.anchor = nil }
        if let current, !visible.contains(current) { self.current = nil }
        if let preview {
            self.preview = tiles.first { $0.id == preview.id && selection.contains($0.id) }?.photo
        }
    }

    func clearFilters() {
        dayFilter = ""
        if !search.isEmpty { search = "" }
        if editedOnly { editedOnly = false }
        if minimumRating != 0 { minimumRating = 0 }
    }

    func deselect() {
        preview = nil
        anchor = nil
        selectionCursor = nil
        selection.removeAll()
    }

    func selectDay(_ day: CatalogDay) {
        let ids = Set(day.tiles.map(\.id))
        if ids.isSubset(of: selection) { selection.subtract(ids) }
        else { selection.formUnion(ids) }
    }

    func toggle(_ group: String) {
        if !expanded.insert(group).inserted { expanded.remove(group) }
        rebuild()
    }

    func select(_ id: String, flags: NSEvent.ModifierFlags) {
        selectionCursor = id
        if flags.contains(.shift), let a = tiles.firstIndex(where: { $0.id == anchor }),
           let b = tiles.firstIndex(where: { $0.id == id }) {
            let range = tiles[min(a,b)...max(a,b)].map(\.id)
            if flags.contains(.command) { selection.formUnion(range) } else { selection = Set(range) }
        } else {
            anchor = id
            if flags.contains(.command) {
                if !selection.insert(id).inserted { selection.remove(id) }
            } else { selection = [id] }
        }
    }

    func reload() async throws {
        data = try await store.snapshot()
        loaded = true
        if let source, !source.isEmpty, !data.sources.contains(source) { self.source = nil }
        pending.removeAll()
        rebuild()
    }

    func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        status = ""
        Task {
            defer { busy = false }
            do { try await action(); try await reload() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func signature(_ path: String) -> String {
        [path, path + "-wal"].map {
            guard let a = try? FileManager.default.attributesOfItem(atPath: $0) else { return "-" }
            return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\(a[.size] ?? 0)/\(a[.systemFileNumber] ?? 0)"
        }.joined(separator: "|")
    }

    func watch() async {
        if !loaded && !busy {
            busy = true
            do { try await reload() } catch { self.error = error.localizedDescription }
            busy = false
        }
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    func refresh(force: Bool = false) async {
        guard !busy, session == nil, importRequest == nil, removal == nil else { return }
        let changed = data.sources.filter { force || signatures[$0] != signature($0) }
        guard !changed.isEmpty else { return }
        busy = true
        defer { busy = false }
        var didSync = false
        for path in changed {
            let stamp = signature(path)
            do {
                try await store.sync(URL(fileURLWithPath: path), initial: initial)
                signatures[path] = stamp
                didSync = true
                offline[path] = nil
            } catch {
                offline[path] = error.localizedDescription
                if force { self.error = error.localizedDescription }
            }
        }
        if didSync {
            do { try await reload() } catch { self.error = error.localizedDescription }
        }
    }

    func add(_ files: [URL], destination: URL? = nil) {
        perform {
            try await self.store.add(files, initial: self.initial, destination: destination)
            self.clearFilters()
            self.source = ""
        }
    }

    static var pictures: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Pictures")
    }

    nonisolated static func catalogDirectory(pictures: URL, home: URL) -> URL {
        for folder in [pictures.appending(path: "Lightroom"), pictures] {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory),
               directory.boolValue, FileManager.default.isReadableFile(atPath: folder.path) { return folder }
        }
        return home
    }

    static func defaultCatalog() -> URL? {
        let folder = pictures.appending(path: "Lightroom")
        let candidate = folder.appending(path: "Lightroom Catalog.lrcat")
        if FileManager.default.isReadableFile(atPath: candidate.path) { return candidate }
        let catalogs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]))?.filter { $0.pathExtension.lowercased() == "lrcat" }
        return catalogs?.count == 1 ? catalogs?.first : nil
    }

    static func chooseCatalog() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Connect Lightroom Classic Catalog"
        panel.prompt = "Connect"
        panel.directoryURL = catalogDirectory(pictures: pictures, home: FileManager.default.homeDirectoryForCurrentUser)
        if let type = UTType(filenameExtension: "lrcat") { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    func connect(_ url: URL) async throws {
        guard url.pathExtension.lowercased() == "lrcat" else {
            throw LibraryError(message: "Choose a Lightroom Classic catalog with the .lrcat extension.")
        }
        let path = url.standardizedFileURL.path
        let stamp = signature(path)
        try await store.sync(url, initial: initial)
        signatures[path] = stamp
        offline[path] = nil
        clearFilters()
        source = path
    }

    func choose(lightroom: Bool) {
        if lightroom {
            if let url = Self.chooseCatalog() { perform { try await self.connect(url) } }
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.allowedContentTypes = [.image, .rawImage, .folder]
        if panel.runModal() == .OK { importRequest = CatalogImport(files: panel.urls) }
    }

    func apply(to targets: [LibraryPhoto]? = nil, _ change: LibraryChange) {
        let photos = targets ?? selected
        guard !photos.isEmpty else { return }
        perform {
            let batch = try await self.store.apply(change, to: photos, recipes: self.data.recipes)
            if !batch.groups.isEmpty {
                self.register(batch, undo: true)
                self.status = "Updated \(photos.count.formatted())"
            }
        }
    }

    private func register(_ batch: CatalogBatch, undo: Bool) {
        undoManager?.registerUndo(withTarget: self) { library in
            MainActor.assumeIsolated {
                // Register the inverse while UndoManager is still undoing or redoing.
                library.register(batch, undo: !undo)
                library.perform { try await library.store.write(batch, undo: undo) }
            }
        }
        undoManager?.setActionName("Catalog Adjustments")
    }

    func edit(_ photo: LibraryPhoto) {
        guard !busy, session?.activity == nil, session?.flushCatalog() != false else { return }
        guard FileManager.default.isReadableFile(atPath: photo.path) else {
            error = "Original unavailable. Reconnect the drive or restore \(photo.path)."
            return
        }
        guard let edits = pending[photo.id] ?? data.recipes[photo.recipe] else { return }
        undoManager?.removeAllActions(withTarget: self)
        session?.leaveCatalogPhoto()
        let next = PhotoSession(catalog: .bundled, fileURL: photo.url, isLightroomSession: false, isRaw: photo.url.isRawImage, catalogOnly: true, orientation: photo.orientation)
        next.startCatalog(edits) { [weak self, store] value in
            try store.save(value, id: photo.id)
            self?.pending[photo.id] = value
        }
        next.surround = Surround(rawValue: UserDefaults.standard.string(forKey:"defaultSurround") ?? "") ?? .dark
        current = photo.id
        preview = nil
        if !selection.contains(photo.id) { selection = [photo.id] }
        anchor = photo.id
        selectionCursor = photo.id
        session = next
    }

    func back() {
        guard session?.flushCatalog() != false else { return }
        session?.leaveCatalogPhoto()
        session = nil
        if !pending.isEmpty { perform {} }
    }

    func export(_ targets: [LibraryPhoto]? = nil) {
        let photos = targets ?? selected
        guard !photos.isEmpty, exportTask == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = "Export \(photos.count.formatted()) selected photos"
        let options = ExportOptions(settings: .remembered)
        panel.accessoryView = NSHostingView(rootView: ExportOptionsForm(options: options, pixelSize: nil))
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let settings = options.settings
        settings.remember()
        let recipes = data.recipes
        total = photos.count
        progress = 0
        status = ""
        exportTask = Task {
            let renderer = NativeRenderer(allowLightroom: false)
            var failures = [String]()
            for photo in photos {
                if Task.isCancelled { break }
                do {
                    guard let edits = recipes[photo.recipe] else { throw LibraryError(message: "Missing settings") }
                    try await CatalogExport.write(photo.url, edits: edits, folder: folder, settings: settings, renderer: renderer, orientation: photo.orientation)
                } catch is CancellationError { break }
                catch { failures.append(photo.name + " — " + error.localizedDescription) }
                progress += 1
            }
            status = (Task.isCancelled ? "Canceled · " : "") + "Exported \(progress - failures.count) of \(total)"
            if !failures.isEmpty { error = "\(failures.count) failed\n" + failures.prefix(8).joined(separator: "\n") }
            exportTask = nil
        }
    }
}

enum CatalogExport {
    static func write(_ input: URL, edits: Adjustments, folder: URL, settings: ExportSettings, renderer: NativeRenderer, orientation: String = "") async throws {
        let ext = settings.format.fileExtension
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await renderer.export(temporary, input: input, edits: edits, exact: UserDefaults.standard.bool(forKey: "exactRendering"),
            format: settings.format, compression: settings.compression, space: settings.colorSpace, linear: settings.isLinear,
            metadata: settings.includesMetadata ? input : nil, orientation: orientation)
        try Task.checkCancellation()
        let stem = input.deletingPathExtension().lastPathComponent + "-film"
        var version = 1
        while true {
            let suffix = version == 1 ? "" : "-\(version)"
            let target = folder.appendingPathComponent(stem + suffix + "." + ext)
            do { try FileManager.default.moveItem(at: temporary, to: target); return }
            catch CocoaError.fileWriteFileExists { version += 1 }
        }
    }
}
