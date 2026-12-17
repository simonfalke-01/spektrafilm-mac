import SwiftUI

/// Space previews the saved result without opening an editing session or changing the recipe.
struct CatalogPreview: View {
    let library: PhotoLibrary
    let photo: LibraryPhoto
    @State private var renderer = NativeRenderer(allowLightroom: false)
    @State private var frame: CGImage?
    @State private var issue: String?
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.canvas
            if let frame {
                Image(decorative: frame, scale: 1).resizable().scaledToFit().padding(Space.s)
            } else if let issue {
                ContentUnavailableView("Preview Unavailable", systemImage: "photo", description: Text(issue))
            } else {
                ProgressView()
            }
        }
        .accessibilityLabel(photo.name)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { library.edit(photo) }
        .focusable().focused($focused).focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.escape) { library.preview = nil; return .handled }
        .onKeyPress(.space) { library.preview = nil; return .handled }
        .onKeyPress(.return) { library.edit(photo); return .handled }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            let dx = key.key == .leftArrow ? -1 : 1
            if let id = library.layout.neighbor(of: photo.id, horizontal: dx, vertical: 0),
               let next = library.tiles.first(where: { $0.id == id }) {
                library.select(id, flags: [])
                library.preview = next.photo
            }
            return .handled
        }
        .task(id: photo.id + photo.previewKey) {
            issue = nil
            frame = nil
            guard let edits = library.data.recipes[photo.recipe] else {
                issue = "The catalog could not read this photo’s adjustments."
                return
            }
            let small = await LibraryThumbnails.shared.image(photo, edits: edits)
            guard !Task.isCancelled else { return }
            frame = small
            do {
                let result = try await renderer.catalogPreview(photo, edits: edits, edge: 2560)
                if !Task.isCancelled { frame = result }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}
