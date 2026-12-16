import Foundation
import SpektraEngine

/// A film or paper as described by the engine (`hello` reply).
struct Stock: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let type: String  // "negative" | "positive"
    let support: String  // "film" | "paper"
    let use: String  // "still" | "cine"
    let targetPrint: String?
    let speed: Int?
    /// "color" or "bw" (`channel_model`).
    var channelModel: String? = "color"
    /// Stock-specific physics the Advanced controls show when not overridden (films only): what the
    /// engine's presets give the stock (``Catalog/bundled``), not stored in catalog.json.
    var defaults: StockDefaults?

    var isSlide: Bool { type == "positive" }
    var isCine: Bool { use == "cine" }
    var isBlackAndWhite: Bool { channelModel == "bw" }

    var family: StockFamily {
        if isBlackAndWhite { return .blackAndWhite }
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
        case .blackAndWhite: (isSlide ? "Black-and-white reversal" : "Black-and-white negative") + (speed.map { ", ISO \($0)" } ?? "")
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
    let grainRMS: [Double]
    let grainSublayerScale: [Double]
    let grainUniformity: [Double]
    let grainDensityMin: [Double]
    let grainBlur: Double
    let grainDyeCloudBlur: Double

    /// The film settings the engine digests for `film`: its halation, grain and DIR coupler presets.
    init(film: Profile) {
        var p = Parameters()
        p.applyFilmSpecifics(film)
        self.init(render: p.filmRender)
    }

    /// The engine's settings before any stock's presets.
    static let engine = StockDefaults(render: Parameters().filmRender)

    private init(render f: Parameters.FilmRender) {
        halationStrength = f.halation.halationStrength
        halationFirstSigma = f.halation.halationFirstSigmaUm
        couplerGammaSame = f.dirCouplers.gammaSamelayerRgb
        couplerRToGB = f.dirCouplers.gammaInterlayerRToGb
        couplerGToRB = f.dirCouplers.gammaInterlayerGToRb
        couplerBToRG = f.dirCouplers.gammaInterlayerBToRg
        grainRMS = f.grain.rmsGranularity
        grainSublayerScale = f.grain.particleScaleSublayers
        grainUniformity = f.grain.uniformity
        grainDensityMin = f.grain.densityMin
        grainBlur = f.grain.blur
        grainDyeCloudBlur = f.grain.blurDyeCloudsUm
    }
}

enum StockFamily: String, CaseIterable, Identifiable, Sendable {
    case colorNegative, slide, motionPicture, blackAndWhite
    var id: String { rawValue }
    var label: String {
        switch self {
        case .colorNegative: "Color negative"
        case .slide: "Slide"
        case .motionPicture: "Motion picture"
        case .blackAndWhite: "Black and white"
        }
    }
    var shortLabel: String {
        switch self {
        case .colorNegative: "Negative"
        case .slide: "Slide"
        case .motionPicture: "Cine"
        case .blackAndWhite: "B&W"
        }
    }
}

struct Catalog: Codable, Sendable {
    var films: [Stock]
    let papers: [Stock]
    let diffusionFilters: [String]

    /// catalog.json from the app's resources, each film with the engine's defaults for it.
    static let bundled: Catalog = {
        let url = Bundle.main.resourceURL!.appendingPathComponent("catalog.json")
        guard let data = try? Data(contentsOf: url), var catalog = try? JSONDecoder().decode(Catalog.self, from: data)
        else { return Catalog(films: [], papers: [], diffusionFilters: []) }
        catalog.loadDefaults()
        return catalog
    }()

    /// Fills in each film's ``Stock/defaults`` from its profile.
    mutating func loadDefaults() {
        for i in films.indices {
            films[i].defaults = (try? Profile.load(films[i].id)).map(StockDefaults.init(film:))
        }
    }

    func film(_ id: String) -> Stock? { films.first { $0.id == id } }
    func paper(_ id: String) -> Stock? { papers.first { $0.id == id } }

    func films(in family: StockFamily) -> [Stock] { films.filter { $0.family == family } }
}
