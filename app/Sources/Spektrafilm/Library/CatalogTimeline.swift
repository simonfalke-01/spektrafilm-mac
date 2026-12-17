import Foundation

struct CatalogDay: Identifiable, Sendable {
    let id: String
    let title: String
    let day: String
    let month: String
    let tiles: [LibraryTile]

    init(id: String, tiles: [LibraryTile]) {
        self.id = id
        self.tiles = tiles
        let parts = id.split(separator: "-").compactMap { Int($0) }
        if parts.count == 3, let date = Calendar(identifier: .gregorian).date(from:
            DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)) {
            title = date.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
            day = date.formatted(.dateTime.weekday(.abbreviated).day())
            month = date.formatted(.dateTime.month(.wide))
        } else {
            title = "Unknown Date"
            day = title
            month = title
        }
    }
}

struct CatalogPeriod: Identifiable, Sendable {
    let id: String
    let title: String
    let count: Int
    let children: [CatalogPeriod]

    static func years(_ days: [CatalogDay]) -> [Self] {
        let grouped = Dictionary(grouping: days) { String($0.id.prefix(4)) }
        return grouped.keys.sorted(by: >).map { year in
            let dates = grouped[year] ?? []
            let months = Dictionary(grouping: dates) { String($0.id.prefix(7)) }
            let rows = months.keys.sorted(by: >).map { month in
                let entries = months[month] ?? []
                return Self(id: month, title: entries.first?.month ?? month, count: entries.reduce(0) { $0 + $1.tiles.count },
                    children: entries.map { Self(id: $0.id, title: $0.day, count: $0.tiles.count, children: []) })
            }
            return Self(id: year, title: year == "?" ? "Unknown Date" : year,
                        count: rows.reduce(0) { $0 + $1.count }, children: year == "?" ? [] : rows)
        }
    }
}

extension LibrarySnapshot {
    /// Keep the stack cover and order from Lightroom, but file the whole stack under its original.
    mutating func orderByCapture() {
        let stacks = Dictionary(grouping: photos.indices.filter { !photos[$0].stack.isEmpty }) {
            photos[$0].source + "|" + photos[$0].stack
        }
        for indexes in stacks.values {
            let dated = indexes.filter { !photos[$0].captured.isEmpty }
            let raw = dated.filter { photos[$0].url.isRawImage && photos[$0].copy.isEmpty }
            guard let stamp = (raw.isEmpty ? dated : raw).map({ photos[$0].captured }).min() else { continue }
            for index in indexes { photos[index].captured = stamp }
        }
        photos.sort { $0.captured > $1.captured }
    }
}

extension Array where Element == LibraryTile {
    func captureDays(newestFirst: Bool) -> [CatalogDay] {
        let grouped = Dictionary(grouping: self) { tile in
            tile.capture.count >= 10 ? String(tile.capture.prefix(10)) : "?"
        }
        let sorted = grouped.keys.sorted {
            if $0 == "?" { return false }
            if $1 == "?" { return true }
            return newestFirst ? $0 > $1 : $0 < $1
        }
        return sorted.map { day in
            var items = grouped[day] ?? []
            if !newestFirst { items.sort { $0.capture < $1.capture } }
            return CatalogDay(id: day, tiles: items)
        }
    }
}

/// Fit each row to the available width without trimming an image or stretching a short final row.
struct CatalogLayout {
    struct Item: Identifiable {
        var id: String { tile.id }
        let tile: LibraryTile
        let width: CGFloat
        let center: CGFloat
    }
    struct Row: Identifiable {
        let id: String
        let items: [Item]
        let height: CGFloat
    }
    struct Section: Identifiable {
        var id: String { day.id }
        let day: CatalogDay
        let rows: ArraySlice<Row>
    }

    private(set) var sections = [Section]()
    private(set) var rows = [Row]()
    private var locations = [String: (row: Int, column: Int)]()

    init(days: [CatalogDay] = [], width: CGFloat = 0, target: CGFloat = 0) {
        guard width > 0, target > 0 else { return }
        let gap = Space.xs
        var sectionsToBuild = [(CatalogDay, Range<Int>)]()
        for day in days {
            let first = rows.count
            var start = 0
            while start < day.tiles.count {
                var end = start
                var ratio: CGFloat = 0
                while end < day.tiles.count {
                    let candidate = ratio + day.tiles[end].aspect
                    let nextHeight = (width - CGFloat(end-start) * gap) / candidate
                    if ratio > 0 && nextHeight < target {
                        let previous = (width - CGFloat(end-start-1) * gap) / ratio
                        if previous - target < target - nextHeight { break }
                    }
                    end += 1
                    ratio = candidate
                    if nextHeight <= target { break }
                }
                let fit = (width - CGFloat(end-start-1) * gap) / ratio
                let height = end == day.tiles.count ? min(fit, target * 1.12) : fit
                var x: CGFloat = 0
                var items = [Item]()
                for tile in day.tiles[start..<end] {
                    let w = height * tile.aspect
                    locations[tile.id] = (rows.count, items.count)
                    items.append(Item(tile: tile, width: w, center: x + w / 2))
                    x += w + gap
                }
                rows.append(Row(id: items[0].id, items: items, height: height))
                start = end
            }
            sectionsToBuild.append((day, first..<rows.count))
        }
        sections = sectionsToBuild.map { Section(day: $0.0, rows: rows[$0.1]) }
    }

    func rowID(for id: String) -> String? {
        locations[id].map { rows[$0.row].id }
    }

    func neighbor(of id: String, horizontal: Int, vertical: Int) -> String? {
        guard let point = locations[id] else { return nil }
        let row = rows[point.row]
        if vertical != 0 {
            guard let adjacent = rows[safe: point.row + vertical] else { return nil }
            let x = row.items[point.column].center
            return adjacent.items.min { abs($0.center - x) < abs($1.center - x) }?.id
        }
        if let item = row.items[safe: point.column + horizontal] { return item.id }
        return horizontal < 0 ? rows[safe: point.row-1]?.items.last?.id : rows[safe: point.row+1]?.items.first?.id
    }
}
