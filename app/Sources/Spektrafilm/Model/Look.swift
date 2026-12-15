import Foundation

/// Three per-channel values (red, green, blue).
struct RGBValue: Codable, Equatable, Sendable {
    var r: Double
    var g: Double
    var b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(_ values: [Double]) { self.init(values[safe: 0] ?? 0, values[safe: 1] ?? 0, values[safe: 2] ?? 0) }
}

/// Two values that belong together, e.g. coupler inhibition onto two layers.
struct PairValue: Codable, Equatable, Sendable {
    var first: Double
    var second: Double
    init(_ first: Double, _ second: Double) { self.first = first; self.second = second }
    init(_ values: [Double]) { self.init(values[safe: 0] ?? 0, values[safe: 1] ?? 0) }
}

/// Reinhard knee used by gamut compression: threshold, limit, power.
struct KneeValue: Codable, Equatable, Sendable {
    var threshold: Double = 0
    var limit: Double = 1
    var power: Double = 6
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Photo-specific settings (never part of a look)

struct SourceSettings: Codable, Equatable, Sendable {
    var whiteBalance = WhiteBalance.asShot
    var temperature: Double = 5500
    var tint: Double = 1
    var lens = LensSettings()
    /// nil: use the profile embedded in the file.
    var inputColorSpace: ColorSpaceOption?
    /// nil: decide from the file (integer files are encoded, float files linear).
    var inputIsLinear: Bool?
    /// Clockwise quarter turns.
    var quarterTurns = 0

    /// Whether the RAW has to be developed again (rotation and colour profile don't need it).
    func needsDecode(from other: SourceSettings) -> Bool {
        whiteBalance != other.whiteBalance || temperature != other.temperature || tint != other.tint
            || lens != other.lens || inputColorSpace != other.inputColorSpace || inputIsLinear != other.inputIsLinear
    }
}

/// Lens profile correction (Lensfun), as in a RAW developer.
struct LensSettings: Codable, Equatable, Sendable {
    var enabled = false
    /// Use the profile matched from the file's camera and lens.
    var automatic = true
    var lensMaker: String?
    var lensModel: String?
    /// 0 to 2, where 1 is the profile's full correction.
    var distortion: Double = 1
    var vignetting: Double = 1
    var chromaticAberration = true
}

/// The part of lens correction a look carries: whether it's on and how strong. Which profile
/// corrects a photo belongs to that photo (its lens, matched or chosen), so a look never changes it.
struct LensCorrection: Codable, Equatable, Sendable {
    var enabled: Bool
    var distortion: Double
    var vignetting: Double
    var chromaticAberration: Bool
}

extension LensSettings {
    var correction: LensCorrection {
        get { LensCorrection(enabled: enabled, distortion: distortion, vignetting: vignetting, chromaticAberration: chromaticAberration) }
        set {
            enabled = newValue.enabled
            distortion = newValue.distortion
            vignetting = newValue.vignetting
            chromaticAberration = newValue.chromaticAberration
        }
    }
}

/// What the lens database knows about the open photo.
struct LensInfo: Decodable, Sendable, Equatable {
    struct Shot: Decodable, Sendable, Equatable {
        let make: String
        let model: String
        let lensMake: String
        let lensModel: String
        let focal: Double
        let aperture: Double
    }
    struct Camera: Decodable, Sendable, Equatable { let maker: String; let model: String; let mount: String }
    struct Profile: Decodable, Sendable, Hashable, Identifiable {
        let maker: String
        let model: String
        let label: String
        let distortion: Bool
        let vignetting: Bool
        let chromaticAberration: Bool
        var id: String { maker + "|" + model }
    }
    let shot: Shot
    let camera: Camera?
    let automatic: Profile?
    let lenses: [Profile]
}

// MARK: - The look: everything portable between photos

struct Look: Codable, Equatable, Sendable {
    var camera = CameraSettings()
    var film = FilmSettings()
    var print = PrintSettings()
    var scan = ScanSettings()
}

struct DiffusionSettings: Codable, Equatable, Sendable {
    var on = false
    var family = DiffusionFilter.blackProMist
    var strength: Double = 0.5
    var spatialScale: Double = 1
    var haloWarmth: Double = 0
    var coreIntensity: Double = 1
    var coreSize: Double = 1
    var haloIntensity: Double = 1
    var haloSize: Double = 1
    var bloomIntensity: Double = 1
    var bloomSize: Double = 1
}

struct CameraSettings: Codable, Equatable, Sendable {
    var autoExposure = true
    var metering = MeteringMethod.centerWeighted
    var compensationEV: Double = 0
    var formatMM: Double = 36
    var lensBlurUM: Double = 0
    var diffusion = DiffusionSettings()
    var spectralMethod = SpectralMethod.hanatos2025
    var adaptationWindow = true
    var adaptationSurface = false
    var spectralBlurNM: Double = 0
    var inputGamutOn = true
    var inputGamutAlgorithm = InputGamutAlgorithm.xy
    var inputGamutKnee = KneeValue()
}

struct FilmSettings: Codable, Equatable, Sendable {
    var stock = "kodak_portra_400"
    var gamma: Double = 1
    var grain = Grain()
    var halation = Halation()
    var couplers = Couplers()
    var channelOrder = ChannelOrder.rgb

    struct Grain: Codable, Equatable, Sendable {
        var on = true
        var sublayers = true
        var particleArea: Double = 0.2
        var particleScale = RGBValue(1.6, 1.6, 3.2)
        var sublayerScale = RGBValue(2.0, 1.0, 0.5)
        var densityMin = RGBValue(0.03, 0.03, 0.03)
        var uniformity = RGBValue(0.97, 0.99, 0.97)
        var blur: Double = 0.65
        var dyeCloudBlurUM: Double = 1
        var microStructure = PairValue(0.2, 30)
    }

    struct Halation: Codable, Equatable, Sendable {
        var on = true
        var scatterAmount: Double = 1
        var scatterScale: Double = 1
        var halationAmount: Double = 1
        var halationScale: Double = 1
        var boostEV: Double = 0
        var protectEV: Double = 4
        var boostRange: Double = 0.3
        var scatterCoreUM = RGBValue(2.2, 2.0, 1.6)
        var scatterTailUM = RGBValue(9.3, 9.7, 9.1)
        var scatterTailWeight = RGBValue(0.78, 0.65, 0.67)
        /// nil: the stock's default, which depends on its antihalation layer.
        var strength: RGBValue?
        var firstSigmaUM: RGBValue?
        var bounces = 3
        var bounceDecay: Double = 0.5
        var renormalize = true
    }

    struct Couplers: Codable, Equatable, Sendable {
        var on = true
        var amount: Double = 1
        var sameLayer: Double = 1
        var interLayer: Double = 1
        var diffusionUM: Double = 20
        /// nil: the stock's default (negative, slide and per-stock tunings differ).
        var gammaSameLayer: RGBValue?
        var redToGreenBlue: PairValue?
        var greenToRedBlue: PairValue?
        var blueToRedGreen: PairValue?
    }
}

struct PrintSettings: Codable, Equatable, Sendable {
    var paper = "kodak_portra_endura"
    var exposureStops: Double = 0
    /// Off: camera exposure brightens the print, as in a darkroom with a fixed enlarger time.
    var followsCamera = false
    var filterY: Double = 0
    var filterM: Double = 0
    var preflashEV: Double = 0
    var preflashY: Double = 0
    var preflashM: Double = 0
    var lensBlur: Double = 0
    var diffusion = DiffusionSettings()
    var chemistry = Chemistry()
    var glare = Glare()
    var channelOrder = ChannelOrder.rgb

    struct Chemistry: Codable, Equatable, Sendable {
        var on = false
        var gamma: Double = 1
        var fastLayer: Double = 1
        var slowLayers: Double = 1
        var channelGamma = RGBValue(1, 1, 1)
        var exhaustion: Double = 0
    }

    struct Glare: Codable, Equatable, Sendable {
        var on = true
        var amount: Double = 0.03
        var roughness: Double = 0.7
        var blur: Double = 0.5
    }
}

struct ScanSettings: Codable, Equatable, Sendable {
    var scansNegative = false
    var whitePointOn = false
    var whiteLevel: Double = 0.98
    var blackPointOn = false
    var blackLevel: Double = 0.01
    var sharpenRadius: Double = 0.7
    var sharpenAmount: Double = 0.7
    var lensBlur: Double = 0
    var resolution = ScanResolution.native
    var outputGamut = OutputGamutAlgorithm.cam16ucs
    var outputGamutKnee = KneeValue()
}

/// Everything about one photo's rendering.
struct Adjustments: Codable, Equatable, Sendable {
    var source = SourceSettings()
    var look = Look()
}
