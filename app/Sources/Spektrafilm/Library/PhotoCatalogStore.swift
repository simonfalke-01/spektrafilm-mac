import Foundation
import SQLite3

struct LibraryPhoto: Identifiable, Sendable {
    let id: String
    let source: String
    let path: String
    var stack = ""
    var position = 0.0
    var copy = ""
    var captured = ""
    var orientation = ""
    var rating = 0
    var recipe = 0
    var edited = false
    var aspect = 1.0
    var previewRevision = 0
    var url: URL { URL(fileURLWithPath: path) }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var ext: String { (path as NSString).pathExtension.lowercased() }
    var stem: String { (path as NSString).deletingPathExtension }
    var jpeg: Bool { ext == "jpg" || ext == "jpeg" }
}

struct LibrarySnapshot: Sendable {
    var photos: [LibraryPhoto] = []
    var recipes: [Int: Adjustments] = [:]
    var sources: [String] = []
    var localName: String?
    var isConfigured: Bool { localName != nil || !sources.isEmpty }
}

struct LibraryError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Connections are confined to one synchronous operation. Only the private database can be writable.
private final class Database {
    let db: OpaquePointer
    init(_ url: URL, readOnly: Bool = false) throws {
        var handle: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw LibraryError(message: "Couldn’t open \(url.lastPathComponent). Check the file location and permissions.")
        }
        db = handle
        sqlite3_busy_timeout(db, 2500)
        if readOnly {
            try run("PRAGMA query_only=ON")
            try run("PRAGMA trusted_schema=OFF")
        }
    }
    deinit { sqlite3_close(db) }

    func statement(_ sql: String) throws -> Statement { try Statement(self, sql) }
    func run(_ sql: String, _ args: [String] = []) throws {
        try statement(sql).run(args)
    }
    func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do { try body(); try run("COMMIT") }
        catch { try? run("ROLLBACK"); throw error }
    }
    var error: LibraryError { LibraryError(message: String(cString: sqlite3_errmsg(db))) }

    final class Statement {
        let database: Database
        let pointer: OpaquePointer
        init(_ database: Database, _ sql: String) throws {
            self.database = database
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(database.db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw database.error }
            pointer = stmt
        }
        deinit { sqlite3_finalize(pointer) }
        func run(_ values: [String] = [], row: ((Statement) throws -> Void)? = nil) throws {
            defer { sqlite3_reset(pointer); sqlite3_clear_bindings(pointer) }
            for (i, value) in values.enumerated() {
                guard sqlite3_bind_text(pointer, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw database.error }
            }
            while true {
                switch sqlite3_step(pointer) {
                case SQLITE_ROW: try row?(self)
                case SQLITE_DONE: return
                default: throw database.error
                }
            }
        }
        subscript(_ index: Int32) -> String {
            sqlite3_column_text(pointer, index).map { String(cString: $0) } ?? ""
        }
        func int(_ index: Int32) -> Int { Int(sqlite3_column_int64(pointer, index)) }
    }
}

enum LibraryChange: Sendable {
    case noFilm, film(Stock), look(SavedLook), preset(PostDevelopSettings), settings(Adjustments), reset(Adjustments)
    func applying(to old: Adjustments) -> Adjustments {
        switch self {
        case .noFilm:
            var next = old
            next.look.film.stock = FilmSettings.none
            return next
        case .film(let stock):
            var next = old
            next.look.film.stock = stock.id
            if stock.isBlackAndWhite, Catalog.bundled.paper(old.look.print.paper)?.isBlackAndWhite != true,
               let paper = stock.targetPrint, Catalog.bundled.paper(paper) != nil { next.look.print.paper = paper }
            return next
        case .look(let saved): return saved.applied(to: old)
        case .preset(let post):
            var next = old
            next.look.post = post
            return next
        case .settings(let edits), .reset(let edits): return edits
        }
    }
}

/// One before/after pair per distinct adjustment recipe, even for a large selection.
struct CatalogBatch: Sendable {
    struct Group: Sendable {
        let ids: [String]
        let before: Adjustments
        let wasEdited: Bool
        let after: Adjustments
        let isEdited: Bool
    }

    let groups: [Group]
    init(_ change: LibraryChange, photos: [LibraryPhoto], recipes: [Int: Adjustments]) throws {
        struct Key: Hashable { let recipe: Int; let edited: Bool }
        let grouped = Dictionary(grouping: photos) { Key(recipe: $0.recipe, edited: $0.edited) }
        groups = try grouped.compactMap { key, photos in
            guard let before = recipes[key.recipe] else { throw LibraryError(message: "Missing photo settings.") }
            let after = change.applying(to: before)
            let edited = after != .original
            guard before != after || key.edited != edited else { return nil }
            return Group(ids: photos.map(\.id), before: before, wasEdited: key.edited, after: after, isEdited: edited)
        }
    }
}

actor PhotoCatalogStore {
    let location: URL
    init(location: URL = URL.applicationSupportDirectory.appending(path: "Spektrafilm/Photos.sqlite")) {
        self.location = location
    }

    private func open() throws -> Database {
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try Database(location)
        try db.run("PRAGMA journal_mode=WAL")
        try db.run("CREATE TABLE IF NOT EXISTS local_catalog(id INTEGER PRIMARY KEY CHECK(id=1), name TEXT NOT NULL)")
        try db.run("CREATE TABLE IF NOT EXISTS sources(path TEXT PRIMARY KEY, connected INTEGER NOT NULL)")
        try db.run("CREATE TABLE IF NOT EXISTS recipes(id INTEGER PRIMARY KEY, json TEXT UNIQUE NOT NULL)")
        try db.run("""
            CREATE TABLE IF NOT EXISTS photos(
                id TEXT PRIMARY KEY, source TEXT NOT NULL, path TEXT NOT NULL, stack TEXT, position REAL,
                copy TEXT, captured TEXT, rating INTEGER, recipe INTEGER NOT NULL, edited INTEGER DEFAULT 0,
                visible INTEGER DEFAULT 1)
            """)
        var columns = Set<String>()
        try db.statement("PRAGMA table_info(photos)").run { columns.insert($0[1]) }
        if !columns.contains("aspect") { try db.run("ALTER TABLE photos ADD COLUMN aspect REAL") }
        if !columns.contains("orientation") {
            try db.run("ALTER TABLE photos ADD COLUMN orientation TEXT NOT NULL DEFAULT ''")
        }
        try db.run("CREATE TABLE IF NOT EXISTS excluded(id TEXT PRIMARY KEY)")
        try db.run("CREATE INDEX IF NOT EXISTS photo_source ON photos(source,visible)")
        try db.run("CREATE INDEX IF NOT EXISTS photo_recipe ON photos(recipe)")
        // Early catalogs seeded every import with a look. Only explicit changes set edited.
        var version = 0
        try db.statement("PRAGMA user_version").run { version = $0.int(0) }
        if version == 0 {
            try db.transaction {
                let original = try Self.recipe(.original, db: db)
                try db.run("UPDATE photos SET recipe=? WHERE edited=0", [String(original)])
                try db.run("PRAGMA user_version=1")
            }
        }
        return db
    }

    private nonisolated static func recipe(_ edits: Adjustments, db: Database) throws -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(edits), as: UTF8.self)
        try db.run("INSERT OR IGNORE INTO recipes(json) VALUES(?)", [json])
        var id = 0
        try db.statement("SELECT id FROM recipes WHERE json=?").run([json]) { id = $0.int(0) }
        return id
    }

    func createLocal(named name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LibraryError(message: "Enter a name for the catalog.") }
        try open().run("INSERT INTO local_catalog(id,name) VALUES(1,?)", [trimmed])
    }

    func snapshot() throws -> LibrarySnapshot {
        guard FileManager.default.fileExists(atPath: location.path) else { return LibrarySnapshot() }
        let db = try open()
        // Backfill standalone entries imported before capture dates were recorded.
        var undated = [String]()
        try db.statement("SELECT path FROM photos WHERE source='' AND visible=1 AND (captured IS NULL OR aspect IS NULL)").run { undated.append($0[0]) }
        if !undated.isEmpty {
            let dates = undated.map { CatalogMetadata.metadata(URL(fileURLWithPath: $0)) }
            try db.transaction {
                let update = try db.statement("UPDATE photos SET captured=?,aspect=? WHERE id=?")
                for (path, date) in zip(undated, dates) { try update.run([date.stamp, String(date.aspect), "file:" + path]) }
            }
        }
        var result = LibrarySnapshot()
        try db.statement("SELECT name FROM local_catalog WHERE id=1").run { result.localName = $0[0] }
        // Existing installations already have a local catalog if any local photos were added.
        if result.localName == nil {
            try db.statement("SELECT 1 FROM photos WHERE source='' LIMIT 1").run { _ in result.localName = "Spektrafilm" }
        }
        try db.statement("SELECT path FROM sources WHERE connected=1 ORDER BY path").run { result.sources.append($0[0]) }
        try db.statement("""
            SELECT id,source,path,stack,position,copy,captured,rating,recipe,edited,orientation,aspect FROM photos
            WHERE visible=1 AND id NOT IN (SELECT id FROM excluded) AND (source='' OR source IN (SELECT path FROM sources WHERE connected=1))
            ORDER BY captured DESC, path COLLATE NOCASE, copy, id
            """).run { row in
            result.photos.append(LibraryPhoto(id: row[0], source: row[1], path: row[2], stack: row[3],
                position: Double(row[4]) ?? 0, copy: row[5], captured: row[6], orientation: row[10], rating: row.int(7),
                recipe: row.int(8), edited: row.int(9) != 0, aspect: Double(row[11]) ?? 1))
        }
        var fingerprints = [Int: Int]()
        try db.statement("SELECT id,json FROM recipes WHERE id IN (SELECT DISTINCT recipe FROM photos)").run { row in
            let data = Data(row[1].utf8)
            result.recipes[row.int(0)] = try JSONDecoder().decode(Adjustments.self, from: data)
            fingerprints[row.int(0)] = data.hashValue
        }
        // An SQLite row ID may be reused after an old recipe is pruned.
        for i in result.photos.indices where result.photos[i].edited {
            result.photos[i].previewRevision = fingerprints[result.photos[i].recipe] ?? 0
        }
        result.orderByCapture()
        return result
    }

    /// A single short write at the end of a gesture. Closing the window cannot drop queued edits.
    nonisolated func save(_ edits: Adjustments, id: String) throws {
        let db = try Database(location)
        try db.transaction {
            let new = try Self.recipe(edits, db: db)
            try db.run("UPDATE photos SET recipe=?,edited=? WHERE id=?", [String(new), edits == .original ? "0" : "1", id])
            guard sqlite3_changes(db.db) == 1 else { throw LibraryError(message: "The photo is no longer in the catalog.") }
            try db.run("DELETE FROM recipes WHERE NOT EXISTS (SELECT 1 FROM photos WHERE recipe=recipes.id)")
        }
    }

    @discardableResult
    func apply(_ change: LibraryChange, to photos: [LibraryPhoto], recipes: [Int: Adjustments]) throws -> CatalogBatch {
        let batch = try CatalogBatch(change, photos: photos, recipes: recipes)
        try write(batch, undo: false)
        return batch
    }

    func write(_ batch: CatalogBatch, undo: Bool) throws {
        guard !batch.groups.isEmpty else { return }
        let db = try open()
        try db.transaction {
            let update = try db.statement("UPDATE photos SET recipe=?,edited=? WHERE id=?")
            for group in batch.groups {
                let new = try Self.recipe(undo ? group.before : group.after, db: db)
                let edited = undo ? group.wasEdited : group.isEdited
                for id in group.ids { try update.run([String(new), edited ? "1" : "0", id]) }
            }
            try db.run("DELETE FROM recipes WHERE NOT EXISTS (SELECT 1 FROM photos WHERE recipe=recipes.id)")
        }
    }

    func add(_ urls: [URL], initial: Adjustments, destination: URL? = nil) throws {
        let fm = FileManager.default
        var files = Set<String>()
        func collect(_ file: URL) {
            guard file.isRawImage || ["jpg","jpeg","tif","tiff","png","heic","heif","avif","exr","webp","bmp"].contains(file.pathExtension.lowercased()) else { return }
            files.insert(file.standardizedFileURL.path)
        }
        for url in urls {
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                var failure: Error?
                guard let contents = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, error in failure = error; return false })
                else { throw CocoaError(.fileReadNoPermission) }
                for case let file as URL in contents where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { collect(file) }
                if let failure { throw failure }
            } else { collect(url) }
        }
        guard !files.isEmpty else { throw LibraryError(message: "No supported photos were found.") }
        var copies = [URL]()
        var committed = false
        defer {
            if !committed { for copy in copies { try? fm.removeItem(at: copy) } }
        }
        if let destination {
            // Preserve each selected directory tree. Never replace an existing file.
            for path in files.sorted() {
                let original = URL(fileURLWithPath: path)
                let root = urls.first { path.hasPrefix($0.standardizedFileURL.path + "/") }
                let relative = root.map { String(path.dropFirst($0.standardizedFileURL.deletingLastPathComponent().path.count + 1)) } ?? original.lastPathComponent
                let target = destination.appendingPathComponent(relative)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: original, to: target)
                copies.append(target)
            }
            files = Set(copies.map(\.path))
        }
        let dated = files.map { ($0, CatalogMetadata.metadata(URL(fileURLWithPath: $0))) }
        let db = try open()
        try db.transaction {
            let recipe = String(try Self.recipe(initial, db: db))
            let insert = try db.statement("""
                INSERT INTO photos(id,source,path,recipe,captured,aspect) VALUES(?,'',?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET visible=1,captured=excluded.captured,aspect=excluded.aspect
                """)
            for (path,date) in dated { try insert.run(["file:" + path, path, recipe, date.stamp, String(date.aspect)]) }
        }
        committed = true
    }

    func group(_ photos: [LibraryPhoto], stacked: Bool) throws {
        let db = try open()
        let stack = stacked ? UUID().uuidString : ""
        try db.transaction {
            let update = try db.statement("UPDATE photos SET stack=?,position=? WHERE id=? AND source=''")
            for (i, photo) in photos.enumerated() { try update.run([stack, String(i+1), photo.id]) }
        }
    }

    func remove(_ photos: [LibraryPhoto]) throws {
        let db = try open()
        try db.transaction {
            let hide = try db.statement("UPDATE photos SET visible=0 WHERE id=? AND source=''")
            let exclude = try db.statement("INSERT OR IGNORE INTO excluded(id) VALUES(?)")
            for photo in photos { try (photo.source.isEmpty ? hide : exclude).run([photo.id]) }
        }
    }

    func restore(_ photos: [LibraryPhoto]) throws {
        let db = try open()
        try db.transaction {
            let show = try db.statement("UPDATE photos SET visible=1 WHERE id=? AND source=''")
            let include = try db.statement("DELETE FROM excluded WHERE id=?")
            for photo in photos { try (photo.source.isEmpty ? show : include).run([photo.id]) }
        }
    }

    func disconnect(_ path: String) throws {
        try open().run("UPDATE sources SET connected=0 WHERE path=?", [path])
    }

    /// Lightroom is solely a source of membership and file metadata. Its develop tables are never read.
    func sync(_ url: URL, initial: Adjustments) throws {
        let source = url.standardizedFileURL.path
        let lr = try Database(url, readOnly: true)
        var rows = [LibraryPhoto]()
        var companions = [LibraryPhoto]()
        var jpegStems = Set<String>()
        try lr.statement("""
            SELECT i.id_global,r.absolutePath,d.pathFromRoot,f.baseName,f.extension,
                   st.id_global,si.position,i.copyName,i.captureTime,i.rating,f.sidecarExtensions,i.masterImage,i.orientation,i.fileWidth,i.fileHeight
            FROM Adobe_images i
            JOIN AgLibraryFile f ON f.id_local=i.rootFile
            JOIN AgLibraryFolder d ON d.id_local=f.folder
            JOIN AgLibraryRootFolder r ON r.id_local=d.rootFolder
            LEFT JOIN AgLibraryFolderStackImage si ON si.image=i.id_local
            LEFT JOIN AgLibraryFolderStack st ON st.id_local=si.stack
            WHERE upper(i.fileFormat) <> 'VIDEO'
            """).run { row in
            guard !row[0].isEmpty, !row[1].isEmpty, !row[3].isEmpty else {
                throw LibraryError(message: "This Lightroom catalog contains incomplete file references.")
            }
            let stem = ((row[1] as NSString).appendingPathComponent(row[2]) as NSString).appendingPathComponent(row[3])
            let id = source + "|" + row[0]
            let photo = LibraryPhoto(id: id, source: source, path: stem + "." + row[4], stack: row[5],
                position: Double(row[6]) ?? 0, copy: row[11].isEmpty ? "" : (row[7].isEmpty ? "Virtual Copy" : row[7]),
                captured: row[8], orientation: row[12], rating: row.int(9),
                aspect: CatalogMetadata.aspect(width: row.int(13), height: row.int(14), orientation: CatalogMetadata.orientation(row[12])))
            rows.append(photo)
            if photo.jpeg { jpegStems.insert(stem) }
            guard photo.copy.isEmpty, photo.url.isRawImage,
                let ext = row[10].split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) })
                    .first(where: { ["jpg","jpeg"].contains($0.lowercased()) }) else { return }
            companions.append(LibraryPhoto(id: id + "|jpeg", source: source, path: stem + "." + ext, captured: photo.captured, aspect: photo.aspect))
        }
        for photo in companions where jpegStems.insert(photo.stem).inserted { rows.append(photo) }
        let db = try open()
        try db.transaction {
            try db.run("INSERT OR REPLACE INTO sources(path,connected) VALUES(?,1)", [source])
            let recipe = String(try Self.recipe(initial, db: db))
            try db.run("CREATE TEMP TABLE seen(id TEXT PRIMARY KEY)")
            let seen = try db.statement("INSERT INTO seen VALUES(?)")
            let upsert = try db.statement("""
                INSERT INTO photos(id,source,path,stack,position,copy,captured,rating,recipe,orientation,aspect)
                VALUES(?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET path=excluded.path,stack=excluded.stack,position=excluded.position,
                    copy=excluded.copy,captured=excluded.captured,rating=excluded.rating,orientation=excluded.orientation,aspect=excluded.aspect,visible=1
                WHERE visible=0 OR aspect IS NOT excluded.aspect OR orientation IS NOT excluded.orientation OR (path,stack,position,copy,captured,rating) IS NOT
                    (excluded.path,excluded.stack,excluded.position,excluded.copy,excluded.captured,excluded.rating)
                """)
            for photo in rows {
                try seen.run([photo.id])
                try upsert.run([photo.id,source,photo.path,photo.stack,String(photo.position),photo.copy,photo.captured,String(photo.rating),recipe,photo.orientation,String(photo.aspect)])
            }
            try db.run("UPDATE photos SET visible=0 WHERE source=? AND visible=1 AND id NOT IN (SELECT id FROM seen)", [source])
        }
    }
}
