import CoreImage
import Foundation
import Testing
import ImageIO
@testable import Spektrafilm

@Test func photoCatalogPersistence() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let urls = ["one.RAF","one.jpg","two.tif","one.xmp"].map { dir.appending(path: $0) }
    for url in urls { try Data("original".utf8).write(to: url) }
    let store = PhotoCatalogStore(location: dir.appending(path: "test.sqlite"))
    let base = Adjustments()
    try await store.add([dir], initial: base)
    let before = try await store.snapshot()
    #expect(before.photos.count == 3)
    #expect(before.tiles(source: nil, search: "", editedOnly: false, expanded: [], expandAll: false).count == 2)
    try await store.apply(.look(BuiltInLooks.look), to: before.photos, recipes: before.recipes)
    let after = try await store.snapshot()
    #expect(after.recipes.count == 1)
    #expect(after.photos.allSatisfy { $0.edited })
    let originals = after.photos.filter { !$0.jpeg }
    try await store.group(originals, stacked: true)
    var edits = base
    edits.source.quarterTurns = 1
    try store.save(edits, id: originals[0].id)
    try await store.add(urls, initial: base)
    let reopened = try await PhotoCatalogStore(location: store.location).snapshot()
    #expect(reopened.photos.count == 3)
    #expect(reopened.tiles(source: nil, search: "", editedOnly: false, expanded: [], expandAll: false).count == 1)
    #expect(reopened.tiles(source: nil, search: "", editedOnly: false, expanded: [], expandAll: true).count == 3)
    let changed = try #require(reopened.photos.first { $0.id == originals[0].id })
    #expect(reopened.recipes[changed.recipe] == edits)
    for url in urls { #expect(try Data(contentsOf: url) == Data("original".utf8)) }
}

@Test func photoCatalogLightroom() async throws {
    guard let path = ProcessInfo.processInfo.environment["SFM_TEST_LRCAT"] else { try Test.cancel("No Lightroom fixture") }
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = PhotoCatalogStore(location: dir.appending(path: "test.sqlite"))
    let url = URL(fileURLWithPath: path)
    try await store.sync(url, initial: Adjustments())
    let data = try await store.snapshot()
    let grid = data.tiles(source: nil, search: "", editedOnly: false, expanded: [], expandAll: false)
    print("Catalog references", data.photos.count, "visible", grid.count, "pairs", grid.filter(\.paired).count,
          "stack members", data.photos.filter { !$0.stack.isEmpty }.count)
    let photo = try #require(grid.first(where: { $0.paired })?.photo)
    #expect(data.photos.contains { !$0.stack.isEmpty })
    #expect(data.photos.contains { FileManager.default.isReadableFile(atPath: $0.path) })
    try store.save(BuiltInLooks.look.applied(to: Adjustments()), id: photo.id)
    try await store.sync(url, initial: Adjustments())
    let refreshed = try await store.snapshot()
    #expect(refreshed.photos.count == data.photos.count)
    #expect(refreshed.photos.first { $0.id == photo.id }?.edited == true)
    try await store.remove([photo])
    try await store.sync(url, initial: .original)
    let hidden = try await store.snapshot()
    #expect(!hidden.photos.contains { $0.id == photo.id })
    try await store.restore([photo])
    if let sample = refreshed.photos.first(where: { $0.name == "20261214_untitled_-27.tif" }) {
        let preview = try #require(await LibraryThumbnails.shared.image(sample, edits: .original))
        #expect(preview.height > preview.width)
    }
    try await store.disconnect(path)
    #expect(try await store.snapshot().photos.isEmpty)
}

@Test func photoCatalogExport() async throws {
    guard let path = ProcessInfo.processInfo.environment["SFM_STANDALONE_DIR"] else { try Test.cancel("No RAW fixture") }
    let input = URL(fileURLWithPath: path).appending(path: "source.RAF")
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = PhotoCatalogStore(location: dir.appending(path: "photos.sqlite"))
    try await store.add([input], initial: .original)
    let data = try await store.snapshot()
    try await store.apply(.preset(BuiltInLooks.preset), to: data.photos, recipes: data.recipes)
    let edited = try await store.snapshot()
    let edits = try #require(edited.recipes.values.first)
    #expect(edits.look.post == BuiltInLooks.preset)
    #expect(!edits.look.hasFilm)
    let item = try #require(edited.photos.first)
    let preview = try await NativeRenderer(allowLightroom: false).catalogPreview(item, edits: edits)
    #expect(max(preview.width, preview.height) <= 640)
    let existing = dir.appending(path: "source-film.tif")
    try Data("keep".utf8).write(to: existing)
    let renderer = NativeRenderer(allowLightroom: false)
    try await CatalogExport.write(input, edits: edits, folder: dir, settings: ExportSettings(), renderer: renderer)
    #expect(try Data(contentsOf: existing) == Data("keep".utf8))
    let result = dir.appending(path: "source-film-2.tif")
    let source = try #require(CGImageSourceCreateWithURL(result as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width > 1000 && image.height > 1000)
    print("Catalog TIFF", image.width, image.height)
}

@Test func setupDoesNotCreateACatalogUntilChosen() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "Photos.sqlite")
    let store = PhotoCatalogStore(location: url)
    let empty = try await store.snapshot()
    #expect(!empty.isConfigured)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    await #expect(throws: LibraryError.self) { try await store.createLocal(named: "  ") }
    try await store.createLocal(named: "  Personal Photos ")
    let reopened = try await PhotoCatalogStore(location: url).snapshot()
    #expect(reopened.isConfigured)
    #expect(reopened.localName == "Personal Photos")
    #expect(reopened.photos.isEmpty)
}

@Test func catalogFolderFallbacks() throws {
    let fm = FileManager.default
    let home = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? fm.removeItem(at: home) }
    let pictures = home.appending(path: "Pictures", directoryHint: .isDirectory)
    let lr = pictures.appending(path: "Lightroom", directoryHint: .isDirectory)
    func folder() -> String { PhotoLibrary.catalogDirectory(pictures: pictures, home: home).path }
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    #expect(folder() == home.path)
    try fm.createDirectory(at: pictures, withIntermediateDirectories: true)
    #expect(folder() == pictures.path)
    try fm.createDirectory(at: lr, withIntermediateDirectories: true)
    #expect(folder() == lr.path)
}

@MainActor @Test func noFilmPreservesPostAndSource() throws {
    let resources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: resources.appending(path: "Resources/catalog.json")))
    let photo = PhotoSession(catalog: catalog, fileURL: URL(fileURLWithPath: "/nonexistent.tif"),
                             isLightroomSession: false, isRaw: false, catalogOnly: true)
    var changes = [Adjustments]()
    photo.startCatalog(.original) { changes.append($0) }
    #expect(!photo.hasFilm && !photo.postDevelop.isActive)
    #expect(!photo.allows(.print) && !photo.allows(.scan) && !photo.allows(.science))
    #expect(photo.allows(.develop) && photo.allows(.film) && photo.allows(.looks))
    photo.flushCatalog()
    #expect(changes.isEmpty)
    photo.postDevelop = BuiltInLooks.preset
    photo.sourceSettings.quarterTurns = 1
    photo.selectFilm("kodak_portra_800")
    #expect(photo.hasFilm && photo.allows(.print))
    photo.removeFilm()
    #expect(photo.postDevelop == BuiltInLooks.preset && photo.sourceSettings.quarterTurns == 1)
    #expect(!photo.hasFilm)
    #expect(changes.last == photo.adjustments)
    let first = try #require(changes.first)
    #expect(LibraryChange.noFilm.applying(to: first) == photo.adjustments)
}

@Test func catalogOrientationReplacesEmbeddedTurn() {
    #expect(CatalogMetadata.orientation("DA") == .left)
    let horizontal = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 4))
    let vertical = CatalogMetadata.oriented(horizontal, from: .up, to: .left)
    #expect(vertical.extent.size == CGSize(width: 4, height: 8))
    #expect(CatalogMetadata.oriented(vertical, from: .left, to: .left).extent.size == vertical.extent.size)
    #expect(CatalogMetadata.oriented(vertical, from: .left, to: .up).extent.size == horizontal.extent.size)
}

@MainActor @Test func timelineUsesRawCaptureAndPreservesCover() throws {
    let library = PhotoLibrary()
    library.data.photos = [
        LibraryPhoto(id: "tif", source: "lr", path: "/photos/edit.tif", stack: "1", position: 1, captured: "2026-12-15T15:04:51"),
        LibraryPhoto(id: "raw", source: "lr", path: "/photos/original.RAF", stack: "1", position: 2, captured: "2026-11-29T23:14:19-07:00"),
        LibraryPhoto(id: "jpg", source: "lr", path: "/photos/original.JPG", captured: "2026-11-29T23:14:19-07:00"),
        LibraryPhoto(id: "new", source: "lr", path: "/photos/new.jpg", captured: "2026-12-02T12:00:00")
    ]
    library.data.orderByCapture()
    library.rebuild()
    #expect(library.days.map(\.id) == ["2026-12-02", "2026-11-29"])
    #expect(library.years.first?.count == 2)
    #expect(library.tiles.map(\.id) == ["new", "tif"])
    library.select("new", flags: [])
    library.resizeGrid(width: 800, target: 160)
    #expect(library.layout.neighbor(of: "new", horizontal: 0, vertical: 1) == "tif")
    library.dayFilter = "2026-11"
    #expect(library.selection.isEmpty)
    #expect(library.tiles.first?.count == 3)
    library.expandAll = true
    #expect(library.tiles.map(\.id) == ["tif", "raw", "jpg"])
    let day = try #require(library.days.first)
    library.selectDay(day)
    #expect(library.selected.count == 3)
    library.dayFilter = "2026-12-02"
    #expect(library.tiles.map(\.id) == ["new"])
    library.clearFilters()
    #expect(library.tiles.count == 4)
}

@Test func copyImportAndRemoveAreNondestructive() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let input = dir.appending(path: "card/roll/one.jpg")
    let destination = dir.appending(path: "album")
    let target = destination.appending(path: "card/roll/one.jpg")
    let store = PhotoCatalogStore(location: dir.appending(path: "catalog.sqlite"))
    try FileManager.default.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let bytes = Data("test".utf8)
    try bytes.write(to: input)
    try await store.add([dir.appending(path: "card")], initial: .original, destination: destination)
    let photos = try await store.snapshot().photos
    let photo = try #require(photos.first)
    #expect(photo.path == target.path)
    #expect(!photo.captured.isEmpty)
    try store.save(BuiltInLooks.look.applied(to: .original), id: photo.id)
    try await store.remove(photos)
    #expect(try await store.snapshot().photos.isEmpty)
    #expect(try Data(contentsOf: target) == bytes)
    #expect(try Data(contentsOf: input) == bytes)
    try await store.restore(photos)
    #expect(try await store.snapshot().photos.first?.edited == true)
    await #expect(throws: (any Error).self) {
        try await store.add([dir.appending(path: "card")], initial: .original, destination: destination)
    }
    #expect(try Data(contentsOf: target) == bytes)
}

@Test func liveRawBalanceChangesPreview() async throws {
    guard let path = ProcessInfo.processInfo.environment["SFM_STANDALONE_DIR"] else { try Test.cancel("No RAW fixture") }
    let input = URL(fileURLWithPath: path).appending(path: "source.RAF")
    let renderer = NativeRenderer(allowLightroom: false)
    var source = SourceSettings()
    source.whiteBalance = .custom
    source.temperature = 3200
    let cool = try await renderer.whiteBalancePreview(input, source: source, look: Adjustments.original.look)
    source.temperature = 7800
    let warm = try await renderer.whiteBalancePreview(input, source: source, look: Adjustments.original.look)
    #expect(cool.width == warm.width)
    let first = try #require(cool.dataProvider?.data) as Data
    let second = try #require(warm.dataProvider?.data) as Data
    #expect(first != second)
}

@Test func contactSheetPreservesAspectAndNavigation() throws {
    let ratios = [1.5, 0.67, 1.5, 0.8, 1.5, 0.66, 0.66, 2.6, 0.5, 1.0, 0.7, 1.7]
    let tiles = ratios.enumerated().map { i, aspect in
        LibraryTile(photo: LibraryPhoto(id: String(i), source: "", path: "image-\(i).jpg"), aspect: aspect)
    }
    let days = [CatalogDay(id: "2026-11-18", tiles: tiles)]
    for width in [480.0, 872, 1400] {
        let layout = CatalogLayout(days: days, width: width, target: 180)
        let items = layout.rows.flatMap(\.items)
        #expect(items.map(\.id) == tiles.map(\.id))
        for row in layout.rows {
            let total = row.items.reduce(0.0) { $0 + $1.width } + Space.xs * CGFloat(row.items.count-1)
            #expect(total <= width + 0.01)
            for item in row.items {
                #expect(abs(item.width / row.height - item.tile.aspect) < 0.0001)
                #expect(layout.rowID(for: item.id) == row.id)
            }
        }
        for (a,b) in zip(items, items.dropFirst()) {
            #expect(layout.neighbor(of: a.id, horizontal: 1, vertical: 0) == b.id)
            #expect(layout.neighbor(of: b.id, horizontal: -1, vertical: 0) == a.id)
        }
    }
}

@Test func batchHistoryRestoresDifferentOriginalSettings() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = PhotoCatalogStore(location: dir.appending(path: "catalog.sqlite"))
    let inputs = ["one.tif", "two.tif"].map { dir.appending(path: $0) }
    for file in inputs { try Data("fixture".utf8).write(to: file) }
    try await store.add(inputs, initial: .original)
    let id = try #require(try await store.snapshot().photos.first?.id)
    var cropped = Adjustments.original
    cropped.source.quarterTurns = 1
    try store.save(cropped, id: id)
    let first = try await store.snapshot()
    let batch = try await store.apply(.look(BuiltInLooks.look), to: first.photos, recipes: first.recipes)
    let changed = try await store.snapshot()
    #expect(changed.photos.allSatisfy { changed.recipes[$0.recipe]?.look == BuiltInLooks.look.look })
    try await store.write(batch, undo: true)
    let restored = try await store.snapshot()
    for photo in restored.photos {
        #expect(restored.recipes[photo.recipe] == (photo.id == id ? cropped : .original))
        #expect(photo.edited == (photo.id == id))
    }
    try await store.write(batch, undo: false)
    let redone = try await store.snapshot()
    for photo in redone.photos {
        #expect(redone.recipes[photo.recipe]?.look == BuiltInLooks.look.look)
        #expect(redone.recipes[photo.recipe]?.source.quarterTurns == (photo.id == id ? 1 : 0))
    }
}

@MainActor @Test func lightroomEditInTargetsTheSuppliedTIFF() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tiff = dir.appending(path: "DSC_0034-Edit-2.tif")
    let ordinary = dir.appending(path: "DSC_0034.tif")
    let roundTrip = PhotoDocument.makeSession(file: tiff)
    #expect(roundTrip.isLightroomSession && roundTrip.lightroomTarget == tiff)
    #expect(!roundTrip.isCatalogPhoto)
    #expect(PhotoDocument.makeSession(file: ordinary).lightroomTarget == nil)
}
