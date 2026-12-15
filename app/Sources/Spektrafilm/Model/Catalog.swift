import Foundation

/// A film or paper as described by the engine (`hello` reply).
struct Stock: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let type: String  // "negative" | "positive"
    let support: String  // "film" | "paper"
    let use: String  // "still" | "cine"
    let targetPrint: String?
    let speed: Int?
    /// Stock-specific physics the Advanced controls show when not overridden (films only).
    let defaults: StockDefaults?

    var isSlide: Bool { type == "positive" }
    var isCine: Bool { use == "cine" }

    var family: StockFamily {
        if isSlide { return .slide }
        if isCine { return .motionPicture }
        return .colorNegative
    }

    /// Name without the manufacturer, for compact places such as the film strip.
    var shortName: String {
        var text = name
        for prefix in ["Kodak Professional ", "Kodak ", "Fujifilm "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        return text.replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
    }

    /// Full name for menus, without marketing qualifiers.
    var displayName: String {
        name.replacingOccurrences(of: "Professional ", with: "")
    }

    var summary: String {
        switch family {
        case .slide: speed.map { "Slide film, ISO \($0)" } ?? "Slide film"
        case .motionPicture: "Motion picture negative"
        case .colorNegative: speed.map { "Color negative, ISO \($0)" } ?? "Color negative"
        }
    }
}

struct StockDefaults: Codable, Hashable, Sendable {
    let halationStrength: [Double]
    let halationFirstSigma: [Double]
    let couplerGammaSame: [Double]
    let couplerRToGB: [Double]
    let couplerGToRB: [Double]
    let couplerBToRG: [Double]
}

enum StockFamily: String, CaseIterable, Identifiable, Sendable {
    case colorNegative, slide, motionPicture
    var id: String { rawValue }
    var label: String {
        switch self {
        case .colorNegative: "Color negative"
        case .slide: "Slide"
        case .motionPicture: "Motion picture"
        }
    }
    var shortLabel: String {
        switch self {
        case .colorNegative: "Negative"
        case .slide: "Slide"
        case .motionPicture: "Motion picture"
        }
    }
}

struct Catalog: Codable, Sendable {
    let films: [Stock]
    let papers: [Stock]
    let diffusionFilters: [String]

    func film(_ id: String) -> Stock? { films.first { $0.id == id } }
    func paper(_ id: String) -> Stock? { papers.first { $0.id == id } }

    func films(in family: StockFamily) -> [Stock] { films.filter { $0.family == family } }
}
