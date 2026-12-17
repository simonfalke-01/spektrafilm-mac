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
