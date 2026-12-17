import CoreImage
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

    init(threshold: Double = 0, limit: Double = 1, power: Double = 6) {
        self.threshold = threshold; self.limit = limit; self.power = power
    }
    /// The engine's input gamut knee (`InputGamutCompressSpec.knee`) and output chroma and lightness knee.
    static let input = KneeValue(threshold: 0.815, limit: 1, power: 1.2)
    static let output = KneeValue(threshold: 0.95, limit: 1, power: 1.6)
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
    /// Straightening, flips and crop in source space, before the quarter turns.
    var transform = Transform()
    /// A scene, or a scan of developed film for the engine to convert.
    var kind = SourceKind.scene
    var filmScan = FilmScan()

    struct Transform: Codable, Equatable, Sendable {
        /// Degrees, counter-clockwise; the frame shrinks to the largest upright rectangle inside.
        var straighten: Double = 0
        var flipHorizontal = false
        var flipVertical = false
        var crop = false
        /// The crop's centre and size, as fractions of the straightened frame.
        var cropCenter = PairValue(0.5, 0.5)
        var cropSize = PairValue(1, 1)

        var isIdentity: Bool { straighten == 0 && !flipHorizontal && !flipVertical && !crop }
    }

    /// `ConvertFilmParams`: how the film scan was made.
    struct FilmScan: Codable, Equatable, Sendable {
        var light = ScanLight.d55
        var exposureEV: Double = 0
        /// Row-major 3×3 matrix applied to the scan's RGB before the conversion.
        var calibration = "1 0 0  0 1 0  0 0 1"
    }

    /// Whether the RAW/source file must be re-decoded from disk (WB, lens, input color profile).
    func needsRawDecode(from other: SourceSettings) -> Bool {
        whiteBalance != other.whiteBalance || temperature != other.temperature || tint != other.tint
            || lens != other.lens || inputColorSpace != other.inputColorSpace || inputIsLinear != other.inputIsLinear
    }

    /// Whether only geometric framing (crop, straighten, flip, quarter-turns) changed.
    func needsReframe(from other: SourceSettings) -> Bool {
        transform != other.transform || quarterTurns != other.quarterTurns
    }

    /// Whether the renderer needs to prepare a new source frame.
    func needsDecode(from other: SourceSettings) -> Bool {
        needsRawDecode(from: other) || needsReframe(from: other)
    }

    /// The frame sent to the film engine. Keep crop coordinates in source space for saved edits.
    func framed(_ image: CIImage) -> CIImage {
        let cropped = transform.applied(to: image)
        switch (quarterTurns % 4 + 4) % 4 {
        case 1: return cropped.oriented(.right)
        case 2: return cropped.oriented(.down)
        case 3: return cropped.oriented(.left)
        default: return cropped
        }
    }

    mutating func setCropAspect(_ ratio: Double, sourceSize: CGSize) {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return }
        let sourceRatio = quarterTurns % 2 == 0 ? ratio : 1 / ratio
        let frameRatio = sourceSize.width / sourceSize.height
        let width = min(transform.cropSize.first, sourceRatio / frameRatio)
        transform.cropSize = PairValue(width, width * frameRatio / sourceRatio)
    }

    /// Scale factor of the largest upright rectangle inscribed inside a frame rotated by `degrees`.
    static func inscribedScale(degrees: Double, sourceSize: CGSize) -> Double {
        guard degrees != 0, sourceSize.width > 0, sourceSize.height > 0 else { return 1 }
        let w = Double(sourceSize.width), h = Double(sourceSize.height)
        let angle = degrees * .pi / 180
        let c = abs(cos(angle)), s = abs(sin(angle))
        return min(w / (w * c + h * s), h / (w * s + h * c))
    }

    /// Normalised crop rectangle in displayed orientation (top-left origin, 0...1).
    static func displayCropRect(from transform: Transform, quarterTurns: Int) -> CGRect {
        guard transform.crop else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let sw = min(max(transform.cropSize.first, 0.02), 1)
        let sh = min(max(transform.cropSize.second, 0.02), 1)
        let sx0 = min(max(transform.cropCenter.first - sw / 2, 0), 1 - sw)
        let sy0 = min(max(transform.cropCenter.second - sh / 2, 0), 1 - sh)
        let sx1 = sx0 + sw, sy1 = sy0 + sh
        switch (quarterTurns % 4 + 4) % 4 {
        case 1: return CGRect(x: 1 - sy1, y: sx0, width: sh, height: sw)
        case 2: return CGRect(x: 1 - sx1, y: 1 - sy1, width: sw, height: sh)
        case 3: return CGRect(x: sy0, y: 1 - sx1, width: sh, height: sw)
        default: return CGRect(x: sx0, y: sy0, width: sw, height: sh)
        }
    }

    /// Writes a normalised displayed crop rectangle (top-left origin, 0...1) back into source space.
    static func setDisplayCropRect(_ rect: CGRect, on transform: inout Transform, quarterTurns: Int) {
        let dw = min(max(Double(rect.width), 0.02), 1)
        let dh = min(max(Double(rect.height), 0.02), 1)
        let dx0 = min(max(Double(rect.minX), 0), 1 - dw)
        let dy0 = min(max(Double(rect.minY), 0), 1 - dh)
        let dx1 = dx0 + dw, dy1 = dy0 + dh
        let sx0, sy0, sw, sh: Double
        switch (quarterTurns % 4 + 4) % 4 {
        case 1: (sx0, sy0, sw, sh) = (dy0, 1 - dx1, dh, dw)
        case 2: (sx0, sy0, sw, sh) = (1 - dx1, 1 - dy1, dw, dh)
        case 3: (sx0, sy0, sw, sh) = (1 - dy1, dx0, dh, dw)
        default: (sx0, sy0, sw, sh) = (dx0, dy0, dw, dh)
        }
        let isFull = sw >= 0.999 && sh >= 0.999 && sx0 <= 0.001 && sy0 <= 0.001
        transform.crop = !isFull
        transform.cropSize = PairValue(isFull ? 1 : sw, isFull ? 1 : sh)
        transform.cropCenter = PairValue(isFull ? 0.5 : sx0 + sw / 2, isFull ? 0.5 : sy0 + sh / 2)
    }

    /// Size of the straightened, quarter-turned frame in displayed pixels.
    static func displayedFrameSize(sourceSize: CGSize, straighten: Double, quarterTurns: Int) -> CGSize {
        let scale = inscribedScale(degrees: straighten, sourceSize: sourceSize)
        let w = sourceSize.width * scale
        let h = sourceSize.height * scale
        return (quarterTurns % 2 == 0) ? CGSize(width: w, height: h) : CGSize(width: h, height: w)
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
    var hasFilm: Bool { film.stock != FilmSettings.none }
    var camera = CameraSettings()
    var film = FilmSettings()
    var print = PrintSettings()
    var scan = ScanSettings()
    var post = PostDevelopSettings()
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
    var colorFilter = CameraFilter.none
    var spectralMethod = SpectralMethod.hanatos2025
    var adaptationWindow = true
    var adaptationSurface = false
    var spectralBlurNM: Double = 0
    var inputGamutOn = true
    var inputGamutAlgorithm = InputGamutAlgorithm.xy
    var inputGamutBoundary = GamutBoundary.inscribedHull
    var inputGamutHullDetail: Double = 5
    var inputGamutKnee = KneeValue.input
}

/// `PrintCurvesMorph` / `FilmChemistryParams`: development, reshaping the density curves.
struct Chemistry: Codable, Equatable, Sendable {
    var on = false
    /// Contrast: the slopes of every layer.
    var gamma: Double = 1
    var fastLayer: Double = 1
    var slowLayers: Double = 1
    var channelGamma = RGBValue(1, 1, 1)
    var exhaustion: Double = 0
}

/// Base density tuning (`FilmBaseParams`, `PrintBaseParams`): the unexposed density's level and colour.
struct BaseTuning: Codable, Equatable, Sendable {
    var on = true
    var scale: Double = 1
    var cyan: Double = 1
    var magenta: Double = 1
    var yellow: Double = 1
    /// Film only: tilts the base's spectrum from blue to red.
    var tilt: Double = 0
}

struct FilmSettings: Codable, Equatable, Sendable {
    static let none = "none"
    var stock = "kodak_portra_400"
    /// Always developed through the chemistry, as experimental does (identity at its defaults).
    var chemistry = Chemistry(on: true)
    var base = BaseTuning()
    var grain = Grain()
    var halation = Halation()
    var couplers = Couplers()
    var channelOrder = ChannelOrder.rgb

    struct Grain: Codable, Equatable, Sendable {
        var on = true
        var sublayers = true
        var particleArea: Double = 0.2
        var particleScale = RGBValue(1.6, 1.6, 3.2)
        /// nil: the stock's, from its grain preset (``StockDefaults``).
        var rmsGranularity: RGBValue?
        var sublayerScale: RGBValue?
        var densityMin: RGBValue?
        var uniformity: RGBValue?
        var blur: Double?
        var dyeCloudBlurUM: Double?
        var microStructure = PairValue(0.2, 30)
        /// The sharpening that keeps the grain's mass (`mult_usm_sigma`, `mult_usm_amount`).
        var sharpenSigma: Double = 0.7
        var sharpenAmount: Double = 1.5

        init() {}

        private enum CodingKeys: String, CodingKey {
            case on, sublayers, particleArea, particleScale, rmsGranularity, sublayerScale, densityMin, uniformity, blur,
                 dyeCloudBlurUM, microStructure, sharpenSigma, sharpenAmount
        }

        /// Looks saved before the engine's grain presets stored these values: the defaults of then
        /// read as the stock's own.
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            on = try c.decode(Bool.self, forKey: .on)
            sublayers = try c.decode(Bool.self, forKey: .sublayers)
            particleArea = try c.decode(Double.self, forKey: .particleArea)
            particleScale = try c.decode(RGBValue.self, forKey: .particleScale)
            microStructure = try c.decode(PairValue.self, forKey: .microStructure)
            rmsGranularity = try c.decodeIfPresent(RGBValue.self, forKey: .rmsGranularity)
            sharpenSigma = try c.decodeIfPresent(Double.self, forKey: .sharpenSigma) ?? 0.7
            sharpenAmount = try c.decodeIfPresent(Double.self, forKey: .sharpenAmount) ?? 1.5
            func value<T: Decodable & Equatable>(_ key: CodingKeys, unless old: T) throws -> T? {
                let value = try c.decodeIfPresent(T.self, forKey: key)
                return value == old ? nil : value
            }
            sublayerScale = try value(.sublayerScale, unless: RGBValue(2.0, 1.0, 0.5))
            densityMin = try value(.densityMin, unless: RGBValue(0.03, 0.03, 0.03))
            uniformity = try value(.uniformity, unless: RGBValue(0.97, 0.99, 0.97))
            blur = try value(.blur, unless: 0.65)
            dyeCloudBlurUM = try value(.dyeCloudBlurUM, unless: 1.0)
        }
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
        var diffusionTailUM: Double = 200
        var diffusionTailWeight: Double = 0.03
        /// Langmuir saturation of the inhibitors each layer releases and takes up (1: the model's).
        var donorSaturation = RGBValue(1, 1, 1)
        var receiverSaturation = RGBValue(1, 1, 1)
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
    var base = BaseTuning()
    var lamp = EnlargerLamp.halogen
    /// The lamp's temperature when it's a black body.
    var lampKelvin: Double = 3200
    var glare = Glare()
    var channelOrder = ChannelOrder.rgb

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
    var outputGamut = OutputGamutAlgorithm.oklch
    var outputGamutKnee = KneeValue.output
    /// Compresses lightness above the white too (`lightness_compression`).
    var outputLightnessOn = true
    var outputLightnessKnee = KneeValue.output
}

/// Everything about one photo's rendering.
struct Adjustments: Codable, Equatable, Sendable {
    var source = SourceSettings()
    var look = Look()

    static let original: Adjustments = {
        var edits = Adjustments()
        edits.look.film.stock = FilmSettings.none
        return edits
    }()
}

extension SourceSettings.Transform {
    /// The photo flipped, straightened (rotated, then cut to the largest rectangle of its shape
    /// inside) and cropped, with its origin at zero.
    func applied(to image: CIImage) -> CIImage {
        guard !isIdentity else { return image }
        var out = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
        switch (flipHorizontal, flipVertical) {
        case (true, true): out = out.oriented(.down)
        case (true, false): out = out.oriented(.upMirrored)
        case (false, true): out = out.oriented(.downMirrored)
        case (false, false): break
        }
        out = out.transformed(by: .init(translationX: -out.extent.minX, y: -out.extent.minY))
        var frame = out.extent
        if straighten != 0 {
            let (w, h) = (frame.width, frame.height)
            let angle = straighten * .pi / 180
            let (c, s) = (abs(cos(angle)), abs(sin(angle)))
            let scale = min(w / (w * c + h * s), h / (w * s + h * c))
            let rotation = CGAffineTransform(translationX: w / 2, y: h / 2).rotated(by: angle).translatedBy(x: -w / 2, y: -h / 2)
            out = out.clampedToExtent().transformed(by: rotation)
            frame = CGRect(x: w * (1 - scale) / 2, y: h * (1 - scale) / 2, width: w * scale, height: h * scale)
        }
        if crop {
            // The centre is measured from the top left, as the photo is seen.
            let size = CGSize(width: frame.width * min(max(cropSize.first, 0.02), 1), height: frame.height * min(max(cropSize.second, 0.02), 1))
            let x = min(max(frame.minX + frame.width * cropCenter.first - size.width / 2, frame.minX), frame.maxX - size.width)
            let y = min(max(frame.maxY - frame.height * cropCenter.second - size.height / 2, frame.minY), frame.maxY - size.height)
            frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        }
        frame = frame.integral.intersection(out.extent.isInfinite ? frame.integral : out.extent.integral)
        return out.cropped(to: frame).transformed(by: .init(translationX: -frame.minX, y: -frame.minY))
    }
}
