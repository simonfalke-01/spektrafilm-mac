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

extension PhotoLibrary {
    func neighbor(offset: Int, columns: Int) -> String? {
        guard let cursor = selectionCursor ?? anchor,
              let index = tiles.firstIndex(where: { $0.id == cursor }) else { return tiles.first?.id }
        if abs(offset) == 1 { return tiles[safe: index + offset]?.id }
        var rows = 0
        for (i, day) in days.enumerated() {
            let count = day.tiles.count
            defer { rows += count }
            guard index < rows + count else { continue }
            let local = index - rows
            if offset < 0 && local < columns {
                guard let previous = days[safe: i-1]?.tiles else { return nil }
                return previous[min(previous.count - 1, ((previous.count - 1) / columns) * columns + local)].id
            }
            if offset > 0 && local / columns == (count - 1) / columns {
                guard let next = days[safe: i+1]?.tiles else { return nil }
                return next[min(next.count-1, local % columns)].id
            }
            return day.tiles[min(count-1, local + offset)].id
        }
        return nil
    }
}
