import Foundation

/// A choice with a stable stored value and a visible label. Views render
/// `label`, the engine receives `rawValue`.
protocol LabeledOption: CaseIterable, Identifiable, Hashable, Codable, Sendable where AllCases: RandomAccessCollection {
    var label: String { get }
}

extension LabeledOption where Self: RawRepresentable, RawValue == String {
    var id: String { rawValue }
}

enum WhiteBalance: String, LabeledOption {
    case asShot = "as_shot", daylight, tungsten, custom
    var label: String {
        switch self {
        case .asShot: "As Shot"
        case .daylight: "Daylight"
        case .tungsten: "Tungsten"
        case .custom: "Custom"
        }
    }
}

enum MeteringMethod: String, LabeledOption {
    case centerWeighted = "center_weighted", matrix, multiZone = "multi_zone", partial
    case highlightWeighted = "highlight_weighted", median, average
    var label: String {
        switch self {
        case .centerWeighted: "Center-weighted"
        case .matrix: "Matrix"
        case .multiZone: "Multi-zone"
        case .partial: "Partial"
        case .highlightWeighted: "Highlight-weighted"
        case .median: "Median"
        case .average: "Average"
        }
    }
}

/// Common film formats by the long edge of the frame.
enum FilmFormat: String, LabeledOption {
    case super8, sixteen, halfFrame, thirtyFive, sixFourFive, sixSix, sixSeven, sixNine, fourFive
    var label: String {
        switch self {
        case .super8: "Super 8"
        case .sixteen: "16 mm"
        case .halfFrame: "Half Frame"
        case .thirtyFive: "35 mm"
        case .sixFourFive: "6×4.5"
        case .sixSix: "6×6"
        case .sixSeven: "6×7"
        case .sixNine: "6×9"
        case .fourFive: "4×5 Inch"
        }
    }
    var longEdgeMM: Double {
        switch self {
        case .super8: 8
        case .sixteen: 12
        case .halfFrame: 24
        case .thirtyFive: 36
        case .sixFourFive: 56
        case .sixSix: 57
        case .sixSeven: 70
        case .sixNine: 84
        case .fourFive: 120
        }
    }
    static func matching(_ mm: Double) -> FilmFormat? {
        allCases.first { abs($0.longEdgeMM - mm) < 0.25 }
    }
}

enum DiffusionFilter: String, LabeledOption {
    case blackProMist = "black_pro_mist", proMist = "pro_mist", glimmerglass, cinebloom
    var label: String {
        switch self {
        case .blackProMist: "Black Pro-Mist"
        case .proMist: "Pro-Mist"
        case .glimmerglass: "Glimmerglass"
        case .cinebloom: "CineBloom"
        }
    }
}

/// Commercial diffusion filter grades.
enum DiffusionGrade: Double, CaseIterable, Identifiable, Sendable {
    case eighth = 0.125, quarter = 0.25, half = 0.5, one = 1, two = 2
    var id: Double { rawValue }
    var label: String {
        switch self {
        case .eighth: "1/8"
        case .quarter: "1/4"
        case .half: "1/2"
        case .one: "1"
        case .two: "2"
        }
    }
}

enum SpectralMethod: String, LabeledOption {
    case hanatos2025, arctic2026 = "arctic2026beta04", jakob2019, otsu2018, mallett2019, gaussLasers = "gauss-lasers"
    var label: String {
        switch self {
        case .hanatos2025: "Hanatos 2025"
        case .arctic2026: "Arctic 2026 (beta 4)"
        case .jakob2019: "Jakob 2019"
        case .otsu2018: "Otsu 2018"
        case .mallett2019: "Mallett 2019"
        case .gaussLasers: "Gaussian Lasers"
        }
    }
}

/// A colour filter on the camera's lens (`camera.color_filter`), multiplying the film's sensitivity.
enum CameraFilter: String, LabeledOption {
    case none, hoyaX0 = "hoya_x0", hoyaX1 = "hoya_x1", hoyaY2 = "hoya_y2", hoyaYA3 = "hoya_ya3", hoyaR1 = "hoya_r1"
    var label: String {
        switch self {
        case .none: "None"
        case .hoyaX0: "Hoya X0 (Light Green)"
        case .hoyaX1: "Hoya X1 (Green)"
        case .hoyaY2: "Hoya Y2 (Yellow)"
        case .hoyaYA3: "Hoya YA3 (Orange)"
        case .hoyaR1: "Hoya R1 (Red)"
        }
    }
}

/// The edge of the visible gamut the input compression keeps colours within.
enum GamutBoundary: String, LabeledOption {
    case inscribedHull = "inscribed_hull", locus
    var label: String { self == .locus ? "Spectral Locus" : "Smoothed Hull" }
}

/// The enlarger's lamp (`enlarger.illuminant`): a named source, or a black body at a temperature.
enum EnlargerLamp: String, LabeledOption {
    case halogen = "TH-KG3", halogenWithLens = "TH-KG3-L", incandescent = "T", kinoton = "K75P"
    case d50 = "D50", d65 = "D65", ledB1 = "LED-B1", ledRGB1 = "LED-RGB1", blackBody = "BB"
    var label: String {
        switch self {
        case .halogen: "Tungsten-Halogen (Heat Filter)"
        case .halogenWithLens: "Tungsten-Halogen (Heat Filter + Lens)"
        case .incandescent: "Incandescent"
        case .kinoton: "Kinoton 75P Projector"
        case .d50: "Daylight D50"
        case .d65: "Daylight D65"
        case .ledB1: "LED (Phosphor B1)"
        case .ledRGB1: "LED (RGB)"
        case .blackBody: "Black Body"
        }
    }
}

/// What the photo is: a scene, or a scan of a developed film that the engine turns back into
/// exposure on that film (`workflow.route` with `convert-film`).
enum SourceKind: String, LabeledOption {
    case scene, negativePrinted = "print", negativeScanned = "scan", negativeWithoutBase = "scan-minus-base"
    var label: String {
        switch self {
        case .scene: "Scene"
        case .negativePrinted: "Film Scan (Printed)"
        case .negativeScanned: "Film Scan (Inverted)"
        case .negativeWithoutBase: "Film Scan (Base Removed)"
        }
    }
    var route: String {
        switch self {
        case .scene: "input > film > print > scan"
        case .negativePrinted: "input > convert-film > print > scan"
        case .negativeScanned: "input > convert-film > scan"
        case .negativeWithoutBase: "input > convert-film > scan-minus-base"
        }
    }
}

/// The light a film scan was made under (`convert.scan_illuminant`).
enum ScanLight: String, LabeledOption {
    case d50 = "D50", d55 = "D55", d65 = "D65", ledB1 = "LED-B1", ledRGB1 = "LED-RGB1", incandescent = "T"
    var label: String {
        switch self {
        case .d50: "Daylight D50"
        case .d55: "Daylight D55"
        case .d65: "Daylight D65"
        case .ledB1: "LED Panel (B1)"
        case .ledRGB1: "LED (RGB)"
        case .incandescent: "Incandescent"
        }
    }
}

enum InputGamutAlgorithm: String, LabeledOption {
    case xy, oklch
    var label: String {
        switch self {
        case .xy: "CIE xy"
        case .oklch: "OKLCh"
        }
    }
}

enum OutputGamutAlgorithm: String, LabeledOption {
    case cam16ucs, oklch, acesRGC = "aces_rgc", oklrab, jzazbz, off
    var label: String {
        switch self {
        case .cam16ucs: "CAM16-UCS"
        case .oklch: "OKLCh"
        case .acesRGC: "ACES RGC"
        case .oklrab: "OKLrab"
        case .jzazbz: "Jzazbz"
        case .off: "Off"
        }
    }
}

/// Permutation of the three emulsion layers (experimental in spektrafilm).
enum ChannelOrder: String, LabeledOption {
    case rgb, rbg, grb, gbr, brg, bgr
    var label: String {
        switch self {
        case .rgb: "Normal (R, G, B)"
        case .rbg: "R, B, G"
        case .grb: "G, R, B"
        case .gbr: "G, B, R"
        case .brg: "B, R, G"
        case .bgr: "B, G, R"
        }
    }
    var indices: [Int] {
        rawValue.map { ["r": 0, "g": 1, "b": 2][$0]! }
    }
}

enum ScanResolution: Double, CaseIterable, Identifiable, Sendable, Codable {
    case native = 1, oneAndHalf = 1.5, double = 2, triple = 3
    var id: Double { rawValue }
    var label: String {
        switch self {
        case .native: "1×"
        case .oneAndHalf: "1.5×"
        case .double: "2×"
        case .triple: "3×"
        }
    }
}

enum ColorSpaceOption: String, LabeledOption {
    case sRGB = "sRGB", displayP3 = "Display P3", dciP3 = "DCI-P3", adobeRGB = "Adobe RGB (1998)"
    case proPhoto = "ProPhoto RGB", rec2020 = "ITU-R BT.2020", aces = "ACES2065-1"
    case davinci = "DaVinci Wide Gamut", vGamut = "V-Gamut"
    var label: String {
        switch self {
        case .rec2020: "Rec. 2020"
        case .aces: "ACES 2065-1"
        case .davinci: "DaVinci Wide Gamut / Intermediate"
        case .vGamut: "V-Gamut / V-Log"
        default: rawValue
        }
    }
    /// Encoded with a log curve, for grading: no ICC profile describes it.
    var isLog: Bool { self == .davinci || self == .vGamut }
}

enum InspectorStage: String, CaseIterable, Identifiable, Sendable {
    case source, camera, film, print, scan
    var id: String { rawValue }
    var label: String {
        switch self {
        case .source: "Source"
        case .camera: "Camera"
        case .film: "Film"
        case .print: "Print"
        case .scan: "Scan"
        }
    }
}

enum BrowserTab: String, CaseIterable, Identifiable, Sendable {
    case films, papers, looks
    var id: String { rawValue }
    var label: String {
        switch self {
        case .films: "Films"
        case .papers: "Papers"
        case .looks: "Looks"
        }
    }
}

enum Surround: String, LabeledOption {
    case dark, gray18
    var label: String {
        switch self {
        case .dark: "Dark"
        case .gray18: "18% Gray"
        }
    }
}

enum DiffusionPlace: String, CaseIterable { case lens, enlarger
    var label: String { self == .lens ? "Lens" : "Enlarger" } }
enum DiffusionPart: String, CaseIterable { case core, halo, bloom
    var label: String { rawValue.capitalized } }
enum DarkroomPart: String, CaseIterable { case preflash, chemistry, glare, lens
    var label: String { rawValue.capitalized } }
enum ColorSciencePart: String, CaseIterable { case input, output
    var label: String { rawValue.capitalized } }

/// Aspect ratios the crop can be set to, width over height as the photo is seen.
enum CropAspect: String, CaseIterable, Identifiable, Sendable {
    case original, free, threeTwo, fourThree, fiveFour, square, sixteenNine, xpan
    var id: String { rawValue }
    var ratio: Double? {
        switch self {
        case .original, .free: nil
        case .threeTwo: 3.0 / 2
        case .fourThree: 4.0 / 3
        case .fiveFour: 5.0 / 4
        case .square: 1
        case .sixteenNine: 16.0 / 9
        case .xpan: 65.0 / 24
        }
    }
    var label: String {
        switch self {
        case .original: "Original"
        case .free: "Free"
        case .threeTwo: "3:2"
        case .fourThree: "4:3"
        case .fiveFour: "5:4"
        case .square: "1:1"
        case .sixteenNine: "16:9"
        case .xpan: "65:24 (XPan)"
        }
    }
}

/// Composition guide drawn inside the interactive crop rectangle.
enum CropGrid: String, LabeledOption {
    case thirds, grid, golden, diagonal, off
    var label: String {
        switch self {
        case .thirds: "Thirds"
        case .grid: "Grid"
        case .golden: "Golden"
        case .diagonal: "Diagonal"
        case .off: "None"
        }
    }
    var next: Self {
        let all = Self.allCases
        guard let i = all.firstIndex(of: self) else { return .thirds }
        return all[(i + 1) % all.count]
    }
}
