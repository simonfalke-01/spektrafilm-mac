import SwiftUI

struct CatalogSidebar: View {
    @Bindable var library: PhotoLibrary
    @State private var expanded = Set<String>()
    @State private var initialized = false

    var body: some View {
        List(selection: Binding<String?>(
            get: { library.dayFilter.isEmpty ? "source:" + (library.source ?? "*") : library.dayFilter },
            set: { value in
                guard let value else { return }
                if value.hasPrefix("source:") {
                    let path = String(value.dropFirst(7))
                    library.source = path == "*" ? nil : path
                    library.clearFilters()
                } else {
                    library.dayFilter = value
                }
            }
        )) {
            Section("Catalogs") {
                Label("All Photos", systemImage: "photo.on.rectangle").tag("source:*")
                if let name = library.data.localName {
                    Label(name, systemImage: "folder").tag("source:")
                }
                ForEach(library.data.sources, id: \.self) { path in
                    Label(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
                          systemImage: library.offline[path] == nil ? "link" : "exclamationmark.triangle")
                        .lineLimit(1).help(path).tag("source:" + path)
                        .contextMenu {
                            Button("Refresh Catalog") { Task { await library.refresh(force: true) } }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                            Divider()
                            Button("Disconnect Catalog") { library.perform { try await library.store.disconnect(path) } }
                        }
                }
            }
            if library.hasSourcePhotos {
                Section("Capture Date") {

                    ForEach(library.years) { year in
                        if year.children.isEmpty {
                            Text(year.title).badge(year.count).tag(year.id)
                        } else {
                            DisclosureGroup(isExpanded: disclosure(year.id)) {
                                ForEach(year.children) { month in
                                    DisclosureGroup(isExpanded: disclosure(month.id)) {
                                        ForEach(month.children) { day in
                                            Text(day.title).badge(day.count).tag(day.id)
                                        }
                                    } label: { Text(month.title).badge(month.count) }
                                    .tag(month.id)
                                }
                            } label: { Text(year.title).fontWeight(.medium).badge(year.count) }
                            .tag(year.id)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 196, ideal: 224, max: 320)
        .onChange(of: library.years.first?.id, initial: true) { _, _ in
            guard !initialized, let year = library.years.first else { return }
            initialized = true
            let key = library.dayFilter.isEmpty ? (year.children.first?.id ?? year.id) : library.dayFilter
            expanded = [String(key.prefix(4)), String(key.prefix(7))]
        }
    }

    private func disclosure(_ id: String) -> Binding<Bool> {
        Binding { expanded.contains(id) } set: { value in
            if value { expanded.insert(id) } else { expanded.remove(id) }
        }
    }
}
