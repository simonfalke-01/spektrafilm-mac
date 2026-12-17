import SwiftUI

struct CatalogRemoval: Identifiable {
    let id = UUID()
    let photos: [LibraryPhoto]
    let trash: Bool
    var count: Int { trash ? Set(photos.map(\.path)).count : photos.count }
    var title: String {
        if trash { return count == 1 ? "Move “\(photos[0].name)” to the Trash?" : "Move \(count) original files to the Trash?" }
        return count == 1 ? "Remove “\(photos[0].name)” from Spektrafilm?" : "Remove \(count) photos from Spektrafilm?"
    }
    var message: String {
        trash ? "Other catalogs, including Lightroom, will lose access to these originals. Only the selected files will be moved."
              : "The files and Lightroom catalog will stay unchanged. You can restore the selection from the Catalog menu."
    }
}

struct CatalogImport: Identifiable {
    let id = UUID()
    let files: [URL]
}

extension PhotoLibrary {
    func requestRemoval(_ photos: [LibraryPhoto], trash: Bool) {
        guard !busy, !photos.isEmpty, exportTask == nil else { return }
        guard !trash || !photos.contains(where: { !$0.copy.isEmpty }) else { return }
        removal = CatalogRemoval(photos: photos, trash: trash)
    }

    func remove(_ request: CatalogRemoval) {
        perform {
            if request.trash {
                let failures = try await self.store.trash(request.photos)
                if !failures.isEmpty { self.error = failures.prefix(6).joined(separator: "\n") }
            } else {
                try await self.store.remove(request.photos)
                self.lastRemoved = request.photos
            }
        }
    }

    func restoreRemoved() {
        perform {
            try await self.store.restore(self.lastRemoved)
            self.lastRemoved.removeAll()
        }
    }

    func group(_ photos: [LibraryPhoto], stack: Bool) {
        let keys = Set(photos.map(\.stack).filter { !$0.isEmpty })
        let targets = stack ? photos : data.photos.filter { $0.source.isEmpty && keys.contains($0.stack) }
        perform { try await self.store.group(targets, stacked: stack) }
    }

    func reveal(_ photos: [LibraryPhoto]) {
        NSWorkspace.shared.activateFileViewerSelecting(photos.map(\.url))
    }

    func copySettings(_ photos: [LibraryPhoto]) {
        if let first = photos.first { copied = data.recipes[first.recipe] }
    }
}

extension PhotoCatalogStore {
    func trash(_ photos: [LibraryPhoto]) throws -> [String] {
        var moved = Set<String>()
        var failures = [String]()
        for url in Set(photos.map(\.url)) {
            do {
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                moved.insert(url.path)
            } catch { failures.append(url.lastPathComponent + " — " + error.localizedDescription) }
        }
        try remove(photos.filter { moved.contains($0.path) })
        return failures
    }
}

struct CatalogImportSheet: View {
    let request: CatalogImport
    let library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var copyFiles = false
    @State private var destination: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text("Import Photos").font(.title2.bold())
            Form {
                LabeledContent("From") {
                    Text(request.files.count == 1 ? request.files[0].lastPathComponent : "\(request.files.count) items")
                        .lineLimit(1).truncationMode(.middle)
                }
                Picker("Files", selection: $copyFiles) {
                    Text("Keep in current location").tag(false)
                    Text("Copy to folder").tag(true)
                }
                LabeledContent("Destination") {
                    Button(destination?.lastPathComponent ?? "Choose Folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.canCreateDirectories = true
                        panel.prompt = "Choose"
                        if panel.runModal() == .OK { destination = panel.url }
                    }.disabled(!copyFiles).help(destination?.path ?? "Choose a folder for the copies")
                }
                LabeledContent("Catalog", value: library.data.localName ?? "Spektrafilm")
            }.formStyle(.columns)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import") {
                    library.add(request.files, destination: copyFiles ? destination : nil)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(copyFiles && destination == nil)
            }
        }
        .frame(width: 380).padding(Space.l)
    }
}

struct CatalogCommands: Commands {
    @FocusedValue(PhotoLibrary.self) private var browser

    var body: some Commands {
        CommandMenu("Catalog") {
            if let browser {
                Button("Import Photos…") { browser.choose(lightroom: false) }.keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(browser.busy)
                Button("Connect Lightroom Catalog…") { browser.choose(lightroom: true) }.disabled(browser.busy)
                Button("Refresh Catalogs") { Task { await browser.refresh(force: true) } }.keyboardShortcut("r")
                    .disabled(browser.data.sources.isEmpty || browser.busy)
                Divider()
                Button("Select All Photos") { browser.selection = Set(browser.tiles.map(\.id)) }
                    .keyboardShortcut("a").disabled(browser.typing || browser.tiles.isEmpty || browser.preview != nil)
                Button("Deselect All") { browser.deselect() }.keyboardShortcut("d").disabled(browser.selection.isEmpty || browser.typing)
                Button(browser.preview == nil ? "Preview Photo" : "Back to Grid") {
                    browser.preview = browser.preview == nil ? browser.focusedPhoto : nil
                }
                .keyboardShortcut(.space, modifiers: []).disabled(browser.typing || browser.selection.count != 1)
                Button("Edit Photo") { if let photo = browser.focusedPhoto { browser.edit(photo) } }
                    .keyboardShortcut(.return, modifiers: [.command]).disabled(browser.selection.count != 1 || browser.busy || browser.typing)
                Button("Group into Stack") { browser.group(browser.selected, stack: true) }
                    .keyboardShortcut("g").disabled(browser.busy || browser.selection.count < 2 || browser.selected.contains { !$0.source.isEmpty })
                Button("Unstack") { browser.group(browser.selected, stack: false) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(browser.busy || !browser.selected.contains { $0.source.isEmpty && !$0.stack.isEmpty })
                Divider()
                Button("Remove from Catalog…") { browser.requestRemoval(browser.selected, trash: false) }
                    .keyboardShortcut(.delete, modifiers: []).disabled(browser.busy || browser.typing || browser.selection.isEmpty || browser.exportTask != nil)
                Button("Move Originals to Trash…") { browser.requestRemoval(browser.selected, trash: true) }
                    .keyboardShortcut(.delete, modifiers: [.command]).disabled(browser.busy || browser.typing || browser.selection.isEmpty || browser.exportTask != nil || browser.selected.contains { !$0.copy.isEmpty })
                Button("Restore Last Removal") { browser.restoreRemoved() }.disabled(browser.lastRemoved.isEmpty || browser.busy)
            } else {
                Text("No Catalog Open")
            }
        }
    }
}
