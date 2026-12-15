import CoreTransferable
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// A saved look. Declared in Info.plist as an exported type conforming to public.json.
    static let spektrafilmLook = UTType(exportedAs: "com.simonfalke.spektrafilm.look", conformingTo: .json)
}

/// A named, reusable look.
struct SavedLook: Codable, Identifiable, Equatable, Sendable, Transferable {
    var id = UUID()
    var name: String
    var look: Look
    var created = Date()

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .spektrafilmLook)
        FileRepresentation(exportedContentType: .spektrafilmLook) { saved in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(saved.name).spektrafilm-look")
            try JSONEncoder().encode(saved).write(to: url)
            return SentTransferredFile(url)
        }
    }
}

extension Look: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .spektrafilmLook)
    }
}

/// The user's looks library, persisted in Application Support.
@MainActor
@Observable
final class LooksStore {
    static let shared = LooksStore()

    private(set) var looks: [SavedLook] = []
    var defaultLookID: UUID? {
        didSet { UserDefaults.standard.set(defaultLookID?.uuidString, forKey: "defaultLookID") }
    }

    private let fileURL: URL = {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Spektrafilm", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("Looks.json")
    }()

    private init() {
        if let data = try? Data(contentsOf: fileURL), let decoded = try? JSONDecoder().decode([SavedLook].self, from: data) {
            looks = decoded
        }
        defaultLookID = UserDefaults.standard.string(forKey: "defaultLookID").flatMap(UUID.init(uuidString:))
    }

    var defaultLook: SavedLook? { looks.first { $0.id == defaultLookID } }

    @discardableResult
    func save(_ look: Look, named name: String) -> SavedLook {
        let saved = SavedLook(name: uniqueName(name), look: look)
        looks.append(saved)
        persist()
        return saved
    }

    func add(_ imported: SavedLook) {
        var copy = imported
        copy.id = UUID()
        copy.name = uniqueName(imported.name)
        looks.append(copy)
        persist()
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = looks.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        looks[index].name = trimmed
        persist()
    }

    func delete(_ id: UUID) {
        looks.removeAll { $0.id == id }
        if defaultLookID == id { defaultLookID = nil }
        persist()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        looks.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    private func uniqueName(_ name: String) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled Look" : name
        var candidate = base
        var counter = 2
        while looks.contains(where: { $0.name == candidate }) {
            candidate = "\(base) \(counter)"
            counter += 1
        }
        return candidate
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(looks) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
