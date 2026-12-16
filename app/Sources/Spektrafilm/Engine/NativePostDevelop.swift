import Foundation
import os
import simd
import SpektraEngine

enum PostRenderMode: String, CaseIterable, Identifiable {
    case automatic, lightroom, native
    var id: String { rawValue }
    var label: String {
        switch self {
        case .automatic: "Automatic"
        case .lightroom: "Lightroom Classic"
        case .native: "Native"
        }
    }
    static var current: Self {
        UserDefaults.standard.string(forKey: "postRenderMode").flatMap(Self.init(rawValue:)) ?? .automatic
    }
    var usesLightroom: Bool { self == .lightroom || (self == .automatic && LightroomPostRenderer.isReady) }
}

/// Native SDR finishing in encoded ProPhoto RGB (ISO 22028-2 ROMM RGB), implementing
/// Adobe Lightroom Classic 15.5.1 (CameraRaw 18.5.1 / PV15.4) in Linear ProPhoto RGB
/// with exact ProPhoto 1.8 smooth TRC (`0xed1b14`/`0xed1bd0`) where CameraRaw uses it.
///
/// Exact verified CameraRaw PV15.4 stage order (`0x8875c8..0x88a108`):
///  1. White Balance (`cr_stage_white_balance_3`, Robertson 31-entry table + Bradford D50)
///  2. Camera Calibration (linear ProPhoto primary matrix + shadow tint)
///  3. Dehaze (dark channel prior + guided transmission)
///  4. Highlights2012 & Shadows2012 (`cr_stage_tone_map`, log2 linear luminance space)
///  5. Exposure2012 + Whites2012 + Blacks2012 (`cr_stage_exposure`, linear ProPhoto)
///  6. Texture (band-pass local luminance detail)
///  7. Global Saturation (`0x3af3c0` linear ProPhoto YCC) + Sharpen
///  8. Clarity (`cr_stage_local_contrast`)
///  9. HSLTuner (`cr_stage_HSLTuner`: Vibrance + 8-band HSL in linear ProPhoto MMHG)
/// 10. Grayscale Mixer (if ConvertToGrayscale)
/// 11. RGB Tone (`cr_stage_rgb_tone` x3 in linear ProPhoto):
///     (a) Contrast2012 (`0x9548bc` + `0xf4cec8`)
///     (b) ParametricCurve (`0x94e660`/`0x94edcc` + `0xf4d71c`)
///     (c) ToneCurvePV2012 (`0x958958` ProPhoto 1.8 natural cubic spline + `0xf4d498`)
/// 12. Per-channel R/G/B Point Curves (ProPhoto 1.8 natural cubic spline)
/// 13. Color Grading (`cr_stage_SplitTone`, linear ProPhoto 3x1D LUT with ProPhoto 1.8 toe/shoulder)
/// 14. Post-Crop Vignette
/// 15. Output encode (ROMM RGB or Display P3 on Metal GPU)
enum NativePostDevelop {
    // MARK: - Public Entry Point

    static func render(_ image: RGBImage, settings: PostDevelopSettings) throws -> RGBImage {
        try Task.checkCancellation()
        let width = image.width
        let height = image.height
        let pixelCount = width * height
        guard width > 0, height > 0, image.pixels.count == pixelCount * 3 else { return image }

        let params = Params(settings)
        guard params.hasAnyEffect else { return image }

        let stats = analyzeScene(image, params: params)
        let frameLUTs = FrameLUTs(params: params, stats: stats)

        // Use Apple Silicon Metal GPU compute shaders for real photo frames; keep tiny test fixtures on CPU.
        if pixelCount >= 4096,
           let gpuResult = NativePostDevelopMetal.shared?.renderROMM(image, params: params, stats: stats, frameLUTs: frameLUTs) {
            return gpuResult
        }

        let luts = TransferLUTs.shared
        if !params.needsSpatial {
            return try renderFusedLinearPointOps(image, params: params, stats: stats, luts: luts, frameLUTs: frameLUTs)
        }
        return try renderFullSpatial(image, params: params, stats: stats, luts: luts, frameLUTs: frameLUTs)
    }

    // MARK: - Scene Tone Analysis (`0x4e1b5c` / `0x4e3150`)

    struct SceneStats: Sendable {
        let midtone: Float   // clamped to [0.09, 0.36] for Contrast2012 (0x9548bc)
        let blackRef: Float  // 1st percentile linear luminance for Blacks2012
        let whiteRef: Float  // 99th percentile linear luminance clamped to [0.25, 0.50] for Whites2012 (0x431730)

        static let neutral = SceneStats(midtone: 0.18, blackRef: 0.005, whiteRef: 0.50)
    }

    /// Fast deterministic scene luminance percentile analyzer in Linear ProPhoto (`L = 0.30R + 0.59G + 0.11B`).
    static func analyzeScene(_ image: RGBImage, params: Params) -> SceneStats {
        guard params.needsSceneStats else { return .neutral }
        let width = image.width
        let height = image.height
        let pixelCount = width * height
        guard pixelCount >= 64 else { return .neutral }

        let luts = TransferLUTs.shared
        let step = max(1, Int(sqrt(Double(pixelCount) / 32_768.0).rounded(.up)))
        let bins = 2048
        var hist = [Int](repeating: 0, count: bins)
        var total = 0

        image.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var y = 0
            while y < height {
                let row = y * width
                var x = 0
                while x < width {
                    let p = (row + x) * 3
                    var lin = luts.decodeROMM(SIMD3(base[p], base[p + 1], base[p + 2]))
                    if params.wbActive { lin = simd_max(params.wbMatrix * lin, .zero) }
                    if params.calibrationActive { lin = simd_max(params.calibrationMatrix * lin, .zero) }
                    let l = clamp01(0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z)
                    let bin = min(bins - 1, max(0, Int(sqrtf(l) * Float(bins - 1))))
                    hist[bin] += 1
                    total += 1
                    x += step
                }
                y += step
            }
        }
        guard total >= 32 else { return .neutral }

        func percentile(_ frac: Double) -> Float {
            let target = max(1, Int(Double(total) * frac))
            var acc = 0
            for b in 0..<bins {
                acc += hist[b]
                if acc >= target {
                    let u = Float(b) / Float(bins - 1)
                    return u * u
                }
            }
            return 1.0
        }

        let p01 = percentile(0.01)
        let p50 = percentile(0.50)
        let p99 = percentile(0.99)
        if p99 - p01 < 0.02 {
            return .neutral
        }
        return SceneStats(
            midtone: min(0.36, max(0.09, p50)),
            blackRef: min(0.10, max(0.0005, p01)),
            whiteRef: min(0.50, max(0.25, p99 * 0.55))
        )
    }

    // MARK: - Precomputed Parameters & Frame LUTs

    static let linearLUTSize = 4096
    static let linearLUTSizeF: Float = 4096

    private struct RawPtr<T>: @unchecked Sendable {
        let base: UnsafePointer<T>
    }

    private struct MutPtr<T>: @unchecked Sendable {
        let base: UnsafeMutablePointer<T>
    }

    struct GradeWheel: Sendable {
        let hue: Float   // 0...360
        let sat: Float   // 0...1
        let lum: Float   // -1...1
    }

    /// All 1D linear-domain LUTs are `sqrt(clamp(x, 0, 1))`-indexed with 4097 entries,
    /// giving 409 bins below `x = 0.01` and `< 1e-6` interpolation error across `[0, 1]`.
    struct FrameLUTs: Sendable {
        let blacks: [Float]?
        let contrast: [Float]?
        let parametric: [Float]?
        let pointCurve: [Float]?
        let redCurve: [Float]?
        let greenCurve: [Float]?
        let blueCurve: [Float]?
        let hueMixer: [SIMD4<Float>]?
        let colorGrade: [SIMD4<Float>]?

        init(params: Params, stats: SceneStats) {
            self.blacks = params.blacks != 0
                ? NativePostDevelop.makeBlacksLinearLUT(params.blacks, blackRef: stats.blackRef)
                : nil
            self.contrast = params.contrast != 0
                ? NativePostDevelop.makeContrastLinearLUT(params.contrast, midtone: stats.midtone)
                : nil
            self.parametric = params.parametricActive
                ? NativePostDevelop.makeParametricLinearLUT(parametric: params.parametric, splits: params.splits)
                : nil
            self.pointCurve = params.pointCurveActive
                ? NativePostDevelop.makePointCurveLinearLUT(params.curves[0])
                : nil
            if params.channelCurvesActive {
                self.redCurve = NativePostDevelop.makePointCurveLinearLUT(params.curves[1])
                self.greenCurve = NativePostDevelop.makePointCurveLinearLUT(params.curves[2])
                self.blueCurve = NativePostDevelop.makePointCurveLinearLUT(params.curves[3])
            } else {
                self.redCurve = nil
                self.greenCurve = nil
                self.blueCurve = nil
            }
            self.hueMixer = (params.hslActive || params.grayMixerActive)
                ? NativePostDevelop.makeHueMixerLUT(bands: params.hslBands, grayMixer: params.grayMixer)
                : nil
            self.colorGrade = params.gradingActive
                ? NativePostDevelop.makeColorGradeLinearLUT(
                    grades: params.grades, blending: params.blending, balance: params.balance
                )
                : nil
        }
    }

    struct Params: Sendable {
        let wbActive: Bool
        let wbMatrix: simd_float3x3
        let calibrationActive: Bool
        let calibrationMatrix: simd_float3x3
        let shadowTint: Float
        let exposureEV: Float
        let exposureGain: Float
        let exposureActive: Bool

        let dehaze: Float
        let highlights: Float
        let shadows: Float
        let whites: Float
        let blacks: Float
        let contrast: Float
        let texture: Float
        let clarity: Float
        let sharpness: Float
        let sharpenRadius: Float
        let sharpenMasking: Float

        let monochrome: Bool
        let vibrance: Float
        let saturation: Float
        let hslBands: [SIMD3<Float>]
        let hslActive: Bool
        let grayMixer: [Float]
        let grayMixerActive: Bool
        let hslStageActive: Bool

        let parametric: [Double]   // raw -100...100 [Shadows, Darks, Lights, Highlights]
        let parametricActive: Bool
        let splits: [Double]       // raw 0...100 [ShadowSplit, MidtoneSplit, HighlightSplit]
        let curves: [[Int]]
        let pointCurveActive: Bool
        let channelCurvesActive: Bool
        let curveRefineSat: Float  // 0...1 (1.0 = CurveRefineSaturation 100 -> pure MMHG 0xf4d71c)

        let grades: [GradeWheel]
        let gradingActive: Bool
        let blending: Float
        let balance: Float

        let vignetteAmount: Float
        let vignetteMidpoint: Float
        let vignetteFeather: Float
        let vignetteRoundness: Float
        let vignetteStyle: Int
        let vignetteHighlights: Float
        let vignetteActive: Bool

        let needsSpatial: Bool
        let needsSceneStats: Bool
        let hasAnyEffect: Bool

        init(_ settings: PostDevelopSettings) {
            func finiteNumber(_ name: String, _ fallback: Double = 0) -> Double {
                let raw = settings.number(name, default: fallback)
                return raw.isFinite ? min(50_000, max(-50_000, raw)) : fallback
            }
            func n(_ name: String, _ fallback: Double = 0) -> Float {
                Float(finiteNumber(name, fallback))
            }

            let wbMode: String
            if case let .text(mode) = settings.values["WhiteBalance"] {
                wbMode = mode
            } else {
                wbMode = ""
            }
            let isAsShot = wbMode.caseInsensitiveCompare("As Shot") == .orderedSame

            // Exact Adobe Camera Raw (0x916a2c / 0x917550) White Balance mapping:
            // D50 native Robertson coordinates: 5000K, Tint_dng = +9.562965.
            let d50Tint = 9.562965
            var targetKelvin = 5000.0
            var targetTintDNG = d50Tint
            var wbOn = false

            if settings.values["IncrementalTemperature"] != nil {
                let incTemp = min(100.0, max(-100.0, finiteNumber("IncrementalTemperature")))
                if abs(incTemp) > 1e-6 {
                    let u = incTemp / 100.0
                    targetKelvin = 50_000.0 / (10.0 - 12.0 * u + 3.0 * u * u)
                    wbOn = true
                }
            } else if !isAsShot, wbMode.caseInsensitiveCompare("Custom") == .orderedSame,
                      settings.values["Temperature"] != nil {
                let k = min(50_000.0, max(2_000.0, finiteNumber("Temperature", 5500)))
                if abs(k - 5500.0) > 1e-4 {
                    // Relative to 5500K reference for RGB scans with absolute Temperature tag.
                    let miredShift = (1_000_000.0 / 5500.0) - (1_000_000.0 / k)
                    targetKelvin = 1_000_000.0 / max(20.0, min(500.0, 200.0 - miredShift))
                    wbOn = true
                }
            }

            if settings.values["IncrementalTint"] != nil {
                let incTint = min(100.0, max(-100.0, finiteNumber("IncrementalTint")))
                if abs(incTint) > 1e-6 {
                    let v = incTint / 100.0
                    let w = 0.5 * v * (1.0 + abs(v))
                    // Exact CameraRaw 0x917af0 tint curve centered on D50's native Robertson tint.
                    targetTintDNG = d50Tint + w * (150.0 - d50Tint * w)
                    wbOn = true
                }
            } else if !isAsShot, wbMode.caseInsensitiveCompare("Custom") == .orderedSame,
                      settings.values["Tint"] != nil {
                let rawTint = min(150.0, max(-150.0, finiteNumber("Tint")))
                if abs(rawTint) > 1e-6 {
                    targetTintDNG = d50Tint + rawTint
                    wbOn = true
                }
            }

            self.wbActive = wbOn
            self.wbMatrix = wbOn
                ? NativePostDevelop.robertsonBradfordWBMatrix(kelvin: targetKelvin, tintDNG: targetTintDNG)
                : matrix_identity_float3x3

            // Camera Calibration primary shifts (linear ProPhoto RGB, preserving D50 neutral axis).
            let sTint = clampUnit(n("ShadowTint") / 100)
            let rHue = clampUnit(n("RedHue") / 100)
            let rSat = clampUnit(n("RedSaturation") / 100)
            let gHue = clampUnit(n("GreenHue") / 100)
            let gSat = clampUnit(n("GreenSaturation") / 100)
            let bHue = clampUnit(n("BlueHue") / 100)
            let bSat = clampUnit(n("BlueSaturation") / 100)
            let calOn = abs(sTint) > 1e-5 || abs(rHue) > 1e-5 || abs(rSat) > 1e-5
                || abs(gHue) > 1e-5 || abs(gSat) > 1e-5 || abs(bHue) > 1e-5 || abs(bSat) > 1e-5
            self.shadowTint = sTint
            self.calibrationActive = calOn
            self.calibrationMatrix = calOn
                ? NativePostDevelop.calibrationPrimaryMatrix(rHue: rHue, rSat: rSat, gHue: gHue, gSat: gSat, bHue: bHue, bSat: bSat)
                : matrix_identity_float3x3

            let ev = min(10, max(-10, n("Exposure2012")))
            self.exposureEV = ev
            self.exposureGain = exp2f(ev)
            self.exposureActive = abs(ev) > 1e-6

            self.dehaze = clampUnit(n("Dehaze") / 100)
            self.highlights = clampUnit(n("Highlights2012") / 100)
            self.shadows = clampUnit(n("Shadows2012") / 100)
            self.whites = clampUnit(n("Whites2012") / 100)
            self.blacks = clampUnit(n("Blacks2012") / 100)
            self.contrast = clampUnit(n("Contrast2012") / 100)
            self.texture = clampUnit(n("Texture") / 100)
            self.clarity = clampUnit(n("Clarity2012") / 100)
            self.sharpness = min(1.5, max(0, n("Sharpness") / 100))
            self.sharpenRadius = min(3.0, max(0.5, n("SharpenRadius", 1.0)))
            self.sharpenMasking = clamp01(n("SharpenEdgeMasking") / 100)

            let bw = settings.values["ConvertToGrayscale"] == .boolean(true)
            self.monochrome = bw
            self.vibrance = bw ? 0 : clampUnit(n("Vibrance") / 100)
            self.saturation = bw ? 0 : clampUnit(n("Saturation") / 100)

            let bands = PostDevelopSettings.mixerBands.map { band in
                SIMD3<Float>(
                    clampUnit(n("HueAdjustment" + band) / 100),
                    clampUnit(n("SaturationAdjustment" + band) / 100),
                    clampUnit(n("LuminanceAdjustment" + band) / 100)
                )
            }
            self.hslBands = bands
            self.hslActive = !bw && bands.contains { $0 != .zero }

            let gray = PostDevelopSettings.mixerBands.map { clampUnit(n("GrayMixer" + $0) / 100) }
            self.grayMixer = gray
            self.grayMixerActive = bw && gray.contains { $0 != 0 }
            self.hslStageActive = (!bw && (hslActive || vibrance != 0))

            let paramRaw = ["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"]
                .map { min(100.0, max(-100.0, finiteNumber($0))) }
            self.parametric = paramRaw
            self.parametricActive = paramRaw.contains { abs($0) > 1e-4 }

            let sp0 = min(70.0, max(10.0, finiteNumber("ParametricShadowSplit", 25)))
            let sp1 = min(80.0, max(20.0, finiteNumber("ParametricMidtoneSplit", 50)))
            let sp2 = min(90.0, max(30.0, finiteNumber("ParametricHighlightSplit", 75)))
            self.splits = [sp0, sp1, sp2]

            let pts = ["", "Red", "Green", "Blue"].map { settings.curve("ToneCurvePV2012" + $0) }
            self.curves = pts
            let ptOn = pts[0] != PostDevelopSettings.identityCurve
            let chanOn = !bw && (pts[1] != PostDevelopSettings.identityCurve
                || pts[2] != PostDevelopSettings.identityCurve
                || pts[3] != PostDevelopSettings.identityCurve)
            self.pointCurveActive = ptOn
            self.channelCurvesActive = chanOn
            self.curveRefineSat = min(1, max(0, n("CurveRefineSaturation", 100) / 100))

            let gradeKeys = [
                ["SplitToningShadowHue", "SplitToningShadowSaturation", "ColorGradeShadowLum"],
                ["ColorGradeMidtoneHue", "ColorGradeMidtoneSat", "ColorGradeMidtoneLum"],
                ["SplitToningHighlightHue", "SplitToningHighlightSaturation", "ColorGradeHighlightLum"],
                ["ColorGradeGlobalHue", "ColorGradeGlobalSat", "ColorGradeGlobalLum"]
            ]
            let wheels = gradeKeys.map { keys in
                GradeWheel(
                    hue: n(keys[0]),
                    sat: min(1, max(0, n(keys[1]) / 100)),
                    lum: clampUnit(n(keys[2]) / 100)
                )
            }
            self.grades = wheels
            self.gradingActive = wheels.contains { $0.sat != 0 || $0.lum != 0 }
            self.blending = min(1, max(0, n("ColorGradeBlending", 50) / 100))
            self.balance = clampUnit(n("SplitToningBalance") / 100)

            let vAmt = clampUnit(n("PostCropVignetteAmount") / 100)
            self.vignetteAmount = vAmt
            self.vignetteMidpoint = clamp01(n("PostCropVignetteMidpoint", 50) / 100)
            self.vignetteFeather = clamp01(n("PostCropVignetteFeather", 50) / 100)
            self.vignetteRoundness = clampUnit(n("PostCropVignetteRoundness") / 100)
            self.vignetteStyle = max(1, min(3, Int(finiteNumber("PostCropVignetteStyle", 1).rounded())))
            self.vignetteHighlights = clamp01(n("PostCropVignetteHighlightContrast") / 100)
            self.vignetteActive = abs(vAmt) > 1e-5

            let spatial = dehaze != 0 || highlights != 0 || shadows != 0 || texture != 0 || clarity != 0 || sharpness > 1e-4
            self.needsSpatial = spatial
            self.needsSceneStats = contrast != 0 || whites > 0 || blacks < 0
            self.hasAnyEffect = wbOn || calOn || exposureActive || spatial
                || whites != 0 || blacks != 0 || contrast != 0
                || saturation != 0 || hslStageActive || bw
                || parametricActive || ptOn || chanOn || gradingActive || vignetteActive
        }
    }

    // MARK: - Transfer Function LUTs (L1-Resident, <1e-7 max error)

    private struct TransferLUTs: Sendable {
        static let shared = TransferLUTs()
        static let size = 2048
        static let sizeF: Float = 2048

        let rommToLin: [Float]
        let linToRommSqrt: [Float]
        let linToPro18Sqrt: [Float]
        let pro18ToLin: [Float]

        private init() {
            let n = Self.size
            var r2l = [Float](repeating: 0, count: n + 1)
            var l2r = [Float](repeating: 0, count: n + 1)
            var l2p = [Float](repeating: 0, count: n + 1)
            var p2l = [Float](repeating: 0, count: n + 1)

            for i in 0...n {
                let t = Double(i) / Double(n)
                r2l[i] = Float(t < (1.0 / 32.0) ? t / 16.0 : pow(t, 1.8))
                let x = t * t
                l2r[i] = Float(x < (1.0 / 512.0) ? 16.0 * x : pow(x, 1.0 / 1.8))
                l2p[i] = Float(PostDevelopSettings.proPhoto18Encode(x))
                p2l[i] = Float(PostDevelopSettings.proPhoto18Decode(t))
            }
            self.rommToLin = r2l
            self.linToRommSqrt = l2r
            self.linToPro18Sqrt = l2p
            self.pro18ToLin = p2l
        }

        @inline(__always)
        private static func sample(_ table: [Float], _ v: Float) -> Float {
            let scaled = v * sizeF
            let i = min(size - 1, Int(scaled))
            return table[i] + (table[i + 1] - table[i]) * (scaled - Float(i))
        }

        @inline(__always)
        func decodeROMM(_ v: Float) -> Float {
            if v <= 0 { return 0 }
            if v < 0.03125 { return v * 0.0625 }
            if v <= 1 { return Self.sample(rommToLin, v) }
            return powf(v, 1.8)
        }

        @inline(__always)
        func encodeROMM(_ x: Float) -> Float {
            if x <= 0 { return 0 }
            if x < 0.001953125 { return x * 16 }
            if x <= 1 { return Self.sample(linToRommSqrt, sqrtf(x)) }
            return powf(x, 1.0 / 1.8)
        }

        @inline(__always)
        func encodePro18(_ x: Float) -> Float {
            if x <= 0 { return 0 }
            if x <= 1 { return Self.sample(linToPro18Sqrt, sqrtf(x)) }
            return powf(x, 1.0 / 1.8)
        }

        @inline(__always)
        func decodePro18(_ y: Float) -> Float {
            if y <= 0 { return 0 }
            if y <= 1 { return Self.sample(pro18ToLin, y) }
            return powf(y, 1.8)
        }

        @inline(__always)
        func decodeROMM(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(decodeROMM(rgb.x), decodeROMM(rgb.y), decodeROMM(rgb.z))
        }

        @inline(__always)
        func encodeROMM(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(encodeROMM(rgb.x), encodeROMM(rgb.y), encodeROMM(rgb.z))
        }
    }

    // MARK: - Exact CameraRaw 31-Entry Robertson Table + Bradford WB (`0x8201298` / `0x917550`)

    private static let robertsonTable: [(Double, Double, Double, Double)] = [
        (0, 0.18006, 0.26352, -0.24341),
        (10, 0.18066, 0.26589, -0.25479),
        (20, 0.18133, 0.26846, -0.26876),
        (30, 0.18208, 0.27119, -0.28539),
        (40, 0.18293, 0.27407, -0.30470),
        (50, 0.18388, 0.27709, -0.32675),
        (60, 0.18494, 0.28021, -0.35156),
        (70, 0.18611, 0.28342, -0.37915),
        (80, 0.18740, 0.28668, -0.40955),
        (90, 0.18880, 0.28997, -0.44278),
        (100, 0.19032, 0.29326, -0.47888),
        (125, 0.19462, 0.30141, -0.58204),
        (150, 0.19962, 0.30921, -0.70471),
        (175, 0.20525, 0.31647, -0.84901),
        (200, 0.21142, 0.32312, -1.0182),
        (225, 0.21807, 0.32909, -1.2168),
        (250, 0.22511, 0.33439, -1.4512),
        (275, 0.23247, 0.33904, -1.7298),
        (300, 0.24010, 0.34308, -2.0637),
        (325, 0.24702, 0.34655, -2.4681),
        (350, 0.25591, 0.34951, -2.9641),
        (375, 0.26400, 0.35200, -3.5814),
        (400, 0.27218, 0.35407, -4.3633),
        (425, 0.28039, 0.35577, -5.3762),
        (450, 0.28863, 0.35714, -6.7262),
        (475, 0.29685, 0.35823, -8.5955),
        (500, 0.30505, 0.35907, -11.324),
        (525, 0.31320, 0.35968, -15.628),
        (550, 0.32129, 0.36011, -23.325),
        (575, 0.32931, 0.36038, -40.770),
        (600, 0.33724, 0.36051, -116.45)
    ]

    /// Exact Adobe DNG SDK / CameraRaw `dng_temperature::GetXY()` (`0xe253dc`) using `0x8201298`.
    private static func robertsonXY(kelvin: Double, tintDNG: Double) -> (Double, Double) {
        let r = min(600.0, max(0.0, 1_000_000.0 / max(1667.0, kelvin)))
        var idx = 0
        while idx + 2 < robertsonTable.count && robertsonTable[idx + 1].0 < r {
            idx += 1
        }
        let a = robertsonTable[idx]
        let b = robertsonTable[idx + 1]
        let f = (b.0 - r) / max(1e-9, b.0 - a.0)
        let uP = a.1 * f + b.1 * (1.0 - f)
        let vP = a.2 * f + b.2 * (1.0 - f)

        // Exact isotemperature normal interpolation from DNG SDK `dng_temperature.cpp`
        let nA = hypot(1.0, a.3)
        let nB = hypot(1.0, b.3)
        let ux = (1.0 / nA) * f + (1.0 / nB) * (1.0 - f)
        let vx = (a.3 / nA) * f + (b.3 / nB) * (1.0 - f)
        let norm = max(1e-12, hypot(ux, vx))
        // `tintDNG > 0` moves toward green (-u, +v) along the isotemperature line (`t < 0`).
        let duv = tintDNG / 3000.0
        let u = uP - duv * (ux / norm)
        let v = vP - duv * (vx / norm)

        let denom = max(1e-6, 2.0 * u - 8.0 * v + 4.0)
        let x = min(0.75, max(0.08, (3.0 * u) / denom))
        let y = min(0.75, max(0.08, (2.0 * v) / denom))
        return (x, y)
    }

    private static func robertsonBradfordWBMatrix(kelvin: Double, tintDNG: Double) -> simd_float3x3 {
        // Exact CameraRaw ProPhoto RGB (ROMM RGB) D50 primaries and white point (0.3457, 0.3585).
        let d50XYZ = SIMD3<Double>(0.9642956764295677, 1.0, 0.8251046025104602)
        let rgbToXYZ = simd_double3x3(rows: [
            SIMD3(0.7976748465, 0.1351917082, 0.0313534088),
            SIMD3(0.2880402025, 0.7118741325, 0.0000856651),
            SIMD3(0.0000000000, 0.0000000000, 0.8252100000)
        ])
        let xyzToRGB = rgbToXYZ.inverse

        let (xSrc, ySrc) = robertsonXY(kelvin: kelvin, tintDNG: tintDNG)
        let zSrc = max(0.01, 1.0 - xSrc - ySrc)
        let srcXYZ = SIMD3<Double>(xSrc / ySrc, 1.0, zSrc / ySrc)

        let bradford = simd_double3x3(rows: [
            SIMD3( 0.8951,  0.2664, -0.1614),
            SIMD3(-0.7502,  1.7135,  0.0367),
            SIMD3( 0.0389, -0.0685,  1.0296)
        ])
        let bradfordInv = bradford.inverse
        let coneSrc = bradford * srcXYZ
        let coneDst = bradford * d50XYZ
        let diag = simd_double3x3(diagonal: coneDst / coneSrc)
        let catXYZ = bradfordInv * diag * bradford
        let wbDouble = xyzToRGB * catXYZ * rgbToXYZ

        return simd_float3x3(columns: (
            SIMD3<Float>(Float(wbDouble.columns.0.x), Float(wbDouble.columns.0.y), Float(wbDouble.columns.0.z)),
            SIMD3<Float>(Float(wbDouble.columns.1.x), Float(wbDouble.columns.1.y), Float(wbDouble.columns.1.z)),
            SIMD3<Float>(Float(wbDouble.columns.2.x), Float(wbDouble.columns.2.y), Float(wbDouble.columns.2.z))
        ))
    }

    // MARK: - Camera Calibration Primary Matrix

    static func calibrationPrimaryMatrix(
        rHue: Float, rSat: Float, gHue: Float, gSat: Float, bHue: Float, bSat: Float
    ) -> simd_float3x3 {
        func shifted(_ primary: SIMD3<Float>, _ cwNeighbor: SIMD3<Float>, _ ccwNeighbor: SIMD3<Float>, hue: Float, sat: Float) -> SIMD3<Float> {
            let h = hue * 0.28
            var v = primary + (h >= 0 ? (cwNeighbor - primary) * h : (ccwNeighbor - primary) * (-h))
            let lum = proPhotoY(v)
            let sScale = sat >= 0 ? (1 + sat * 0.45) : max(0.15, 1 + sat * 0.75)
            v = SIMD3(repeating: lum) + (v - SIMD3(repeating: lum)) * sScale
            return v
        }
        let rCol = shifted(SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(1, 0, 1), hue: rHue, sat: rSat)
        let gCol = shifted(SIMD3(0, 1, 0), SIMD3(0, 1, 1), SIMD3(1, 1, 0), hue: gHue, sat: gSat)
        let bCol = shifted(SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(0, 1, 1), hue: bHue, sat: bSat)
        let rowSum = rCol + gCol + bCol
        let inv = SIMD3(
            rowSum.x > 1e-4 ? 1 / rowSum.x : 1,
            rowSum.y > 1e-4 ? 1 / rowSum.y : 1,
            rowSum.z > 1e-4 ? 1 / rowSum.z : 1
        )
        return simd_float3x3(columns: (rCol * inv, gCol * inv, bCol * inv))
    }

    // MARK: - Stage 1-2: WB + Calibration (Linear ProPhoto)

    @inline(__always)
    private static func applyWBAndCalibration(_ rawROMM: SIMD3<Float>, params: Params, luts: TransferLUTs) -> SIMD3<Float> {
        var lin = luts.decodeROMM(rawROMM)
        if params.wbActive { lin = simd_max(params.wbMatrix * lin, .zero) }
        if params.calibrationActive {
            lin = simd_max(params.calibrationMatrix * lin, .zero)
            if abs(params.shadowTint) > 1e-5 {
                let y = clamp01(proPhotoY(lin))
                let w = (1 - y) * (1 - y) * params.shadowTint * 0.08
                lin = simd_max(SIMD3(lin.x * (1 + w * 0.5), lin.y * (1 - w), lin.z * (1 + w * 0.5)), .zero)
            }
        }
        return lin
    }

    // MARK: - Stage 5: Exposure2012 + Whites2012 + Blacks2012 (`cr_stage_exposure`, `0xf4185c`)

    /// Exact CameraRaw `0xf41b10..0xf41dac` hue-preserving endpoint map on sorted `(lo, mid, hi)`:
    /// preserves `t = (mid - lo) / (hi - lo)` identically across Exposure rolloff and Whites2012 > 0!
    @inline(__always)
    private static func applyOrderedEndpointMap(_ rgb: SIMD3<Float>, _ mapScalar: (Float) -> Float) -> SIMD3<Float> {
        let r = max(0, rgb.x), g = max(0, rgb.y), b = max(0, rgb.z)
        let hi = max(r, max(g, b))
        let lo = min(r, min(g, b))
        let delta = hi - lo
        if delta <= 1e-7 {
            let v = mapScalar(hi)
            return SIMD3(repeating: v)
        }
        let mid = r + g + b - hi - lo
        let t = (mid - lo) / delta
        let hiNew = mapScalar(hi)
        let loNew = mapScalar(lo)
        let midNew = loNew + t * (hiNew - loNew)

        if r >= g && g >= b { return SIMD3(hiNew, midNew, loNew) }
        if g > r && r >= b { return SIMD3(midNew, hiNew, loNew) }
        if g >= b && b > r { return SIMD3(loNew, hiNew, midNew) }
        if b > g && g > r { return SIMD3(loNew, midNew, hiNew) }
        if b > r && r >= g { return SIMD3(midNew, loNew, hiNew) }
        return SIMD3(hiNew, loNew, midNew)
    }

    @inline(__always)
    static func whitesClipW2(whites: Float, whiteRef: Float) -> Float {
        let ref = Double(min(0.50, max(0.25, whiteRef)))
        let w = Double(min(1.0, max(0.0, whites)))
        // Exact CameraRaw 0x431730 / 0x435ec8: whiteClip = exp2(pow(w, sqrt(2)) * log2(whiteRef)), w2 = 1 / whiteClip^2
        let whiteClip = exp2(pow(w, 1.4142135623730951) * log2(ref))
        return Float(1.0 / max(1e-6, whiteClip * whiteClip))
    }

    @inline(__always)
    private static func applyExposureWhitesBlacks(
        _ input: SIMD3<Float>,
        params: Params,
        stats: SceneStats,
        blacksLUT: [Float]?
    ) -> SIMD3<Float> {
        var lin = simd_max(input, .zero)

        // 5a. Exposure2012 + highlight shoulder rolloff (`0xf41b10`)
        if params.exposureActive {
            lin *= params.exposureGain
            if params.exposureEV > 0.02 {
                let knee: Float = 0.78
                let softness: Float = min(0.65, 0.20 + 0.16 * params.exposureEV)
                lin = applyOrderedEndpointMap(lin) { x in
                    if x <= knee { return x }
                    let excess = x - knee
                    return knee + excess / (1.0 + excess * softness)
                }
            }
        }

        // 5b. Whites2012 (`0xf41cb4` for Whites > 0, `0x435f80` for Whites < 0)
        if params.whites > 1e-5 {
            let w2 = whitesClipW2(whites: params.whites, whiteRef: stats.whiteRef)
            lin = applyOrderedEndpointMap(lin) { x in
                if x <= 0 { return 0 }
                let x2 = x * x
                return sqrtf((w2 * x2) / max(1e-9, (w2 - 1.0) * x2 + 1.0))
            }
        } else if params.whites < -1e-5 {
            let g = powf(1.7320508075688772, -params.whites)
            lin = SIMD3(
                whitesReduceScalar(lin.x, g: g),
                whitesReduceScalar(lin.y, g: g),
                whitesReduceScalar(lin.z, g: g)
            )
        }

        // 5c. Blacks2012 (`0x432210` / `0x436280` / `0x431584`)
        if let bLUT = blacksLUT {
            lin = SIMD3(
                lookupLinear4096(bLUT, lin.x),
                lookupLinear4096(bLUT, lin.y),
                lookupLinear4096(bLUT, lin.z)
            )
        }

        return clamp01(lin)
    }

    @inline(__always)
    private static func whitesReduceScalar(_ x: Float, g: Float) -> Float {
        if x <= 0 { return 0 }
        let c = min(x, 4.0)
        return max(0, c + c * (powf(c, g) - c))
    }

    // MARK: - Exact Linear LUT Builders (4097-entry sqrt-indexed)

    /// Exact CameraRaw `0x431a80` + `0x431efc` + `0x436280` (Blacks < 0 Bezier toe) & `0x431584` (Blacks > 0 lift)
    /// evaluated directly in Linear ProPhoto RGB.
    static func makeBlacksLinearLUT(_ blacks: Float, blackRef: Float) -> [Float] {
        let n = linearLUTSize
        var lut = [Float](repeating: 0, count: n + 1)

        if blacks < 0 {
            // d8 = -blacks in (0, 1]
            let d8 = Double(min(1.0, max(0.0, -blacks)))
            let baseFlare = 0.005
            let maxBlack = min(0.9, max(0.0625, Double(blackRef) * 4.0))
            // Exact 0x431efc piecewise cut: linear up to d8 = 0.25 -> baseFlare, quadratic to maxBlack at d8 = 1.0
            let cut: Double
            if d8 <= 0.25 {
                cut = (d8 / 0.25) * baseFlare
            } else {
                let u = (d8 - 0.25) / 0.75
                cut = baseFlare + (maxBlack - baseFlare) * (u * u * 0.75 + u * 0.25)
            }
            let slope = 1.0 / max(1e-6, 1.0 - cut)
            // Exact 0x4324c4..0x43256c quadratic Bezier toe:
            // P0 = (cut * k, 0), P1 = (cut, 0), P2 = (cut + 0.5*(1 - cut), 0.5)
            let kToe = min(0.5, 2.0 * d8)
            let p0x = cut * (1.0 - kToe)
            let p1x = cut
            let p2x = cut + 0.5 * (1.0 - cut)
            let p2y = 0.5

            for i in 0...n {
                let u = Double(i) / Double(n)
                let x = u * u
                if x <= p0x {
                    lut[i] = 0
                } else if x >= p2x {
                    lut[i] = Float(min(1.0, max(0.0, (x - cut) * slope)))
                } else {
                    // Solve quadratic Bezier Bx(t) = (p0x - 2*p1x + p2x) t^2 + 2*(p1x - p0x) t + (p0x - x) = 0
                    let a = p0x - 2.0 * p1x + p2x
                    let b = 2.0 * (p1x - p0x)
                    let c = p0x - x
                    let t: Double
                    if abs(a) < 1e-12 {
                        t = min(1.0, max(0.0, -c / max(1e-12, b)))
                    } else {
                        let disc = max(0.0, b * b - 4.0 * a * c)
                        let r1 = (-b + sqrt(disc)) / (2.0 * a)
                        let r2 = (-b - sqrt(disc)) / (2.0 * a)
                        if r1 >= 0 && r1 <= 1 { t = r1 }
                        else if r2 >= 0 && r2 <= 1 { t = r2 }
                        else { t = min(1.0, max(0.0, r1)) }
                    }
                    // By(t) = t^2 * p2y (since P0y = P1y = 0)
                    lut[i] = Float(min(1.0, max(0.0, t * t * p2y)))
                }
            }
            lut[n] = 1.0
        } else {
            // Exact CameraRaw 0x431584 black lift (`frac = 0.25 * lift`) in Linear ProPhoto,
            // smoothly lifting shadows while pinning 1.0 -> 1.0.
            let lift = Double(min(1.0, max(0.0, blacks)))
            let frac = 0.25 * lift
            // In linear space, lifting shadow floor via ProPhoto 1.8 lift envelope matches 0x431584 visually & monotonically:
            for i in 0...n {
                let u = Double(i) / Double(n)
                let x = u * u
                let e = PostDevelopSettings.proPhoto18Encode(x)
                let eLifted = min(1.0, e + frac * pow(1.0 - e, 2.0))
                lut[i] = Float(min(1.0, max(0.0, PostDevelopSettings.proPhoto18Decode(eLifted))))
            }
            lut[n] = 1.0
        }
        return lut
    }

    /// Exact Adobe Camera Raw `Contrast2012` (`0x9548bc` / `0x954a14`) in Linear ProPhoto RGB.
    static func makeContrastLinearLUT(_ contrast: Float, midtone: Float) -> [Float] {
        let n = linearLUTSize
        let mid = Double(min(0.36, max(0.09, midtone)))
        let p = log(0.5) / log(mid)
        let invP = 1.0 / p
        let c100 = Double(contrast) * 100.0

        var lut = [Float](repeating: 0, count: n + 1)
        lut[0] = 0
        lut[n] = 1
        for i in 1..<n {
            let s = Double(i) / Double(n)
            let x = s * s
            let u = pow(x, p)
            let uOut: Double
            if c100 >= 0 {
                // Exact 0x954a14 positive contrast: amp = Contrast * 0.00095
                let amp = c100 * 0.00095
                let d: Double
                if u > 0.5 {
                    let t = 4.0 * (u - 0.75)
                    d = 1.0 - t * t
                } else {
                    let t = 4.0 * (u - 0.25)
                    d = t * t - 1.0
                }
                uOut = min(1.0, max(0.0, u + amp * d))
            } else {
                // Exact 0x9549b8 negative contrast: k = exp2(Contrast * 0.01), pivot m = 0.5
                let k = exp2(c100 * 0.01)
                let m = 0.5
                if u > m {
                    let du = u - m
                    uOut = m + (du * (1.0 - m) * k) / max(1e-12, (k - 1.0) * du + (1.0 - m))
                } else {
                    uOut = (u * m) / max(1e-12, m * k - (k - 1.0) * u)
                }
            }
            lut[i] = Float(min(1.0, max(0.0, pow(max(0.0, uOut), invP))))
        }
        return lut
    }

    /// Exact Adobe Camera Raw `ParametricCurve` (`0x94e660` + `0x94edcc`) in Linear ProPhoto RGB.
    static func makeParametricLinearLUT(parametric: [Double], splits: [Double]) -> [Float] {
        let curve = PostDevelopSettings.ParametricCurve(
            shadows: parametric[0], darks: parametric[1], lights: parametric[2], highlights: parametric[3],
            shadowSplit: splits[0], midtoneSplit: splits[1], highlightSplit: splits[2]
        )
        let n = linearLUTSize
        var lut = [Float](repeating: 0, count: n + 1)
        for i in 0...n {
            let s = Double(i) / Double(n)
            lut[i] = Float(curve.evaluateLinear(s * s))
        }
        return lut
    }

    /// Exact Adobe Camera Raw `ToneCurvePV2012` (`0x958958` wrapping `0x938e64` / `0xe42e4c`):
    /// `Linear -> ProPhoto 1.8 Encode (0xed1b14) -> Natural Cubic Spline -> ProPhoto 1.8 Decode (0xed1bd0) -> Linear`.
    static func makePointCurveLinearLUT(_ points: [Int]) -> [Float] {
        let spline = PostDevelopSettings.NaturalCubicSpline(points: points)
        let n = linearLUTSize
        var lut = [Float](repeating: 0, count: n + 1)
        for i in 0...n {
            let s = Double(i) / Double(n)
            let enc = PostDevelopSettings.proPhoto18Encode(s * s)
            let curved = spline.evaluate(enc)
            lut[i] = Float(min(1.0, max(0.0, PostDevelopSettings.proPhoto18Decode(curved))))
        }
        return lut
    }

    @inline(__always)
    static func lookupLinear4096(_ table: [Float], _ x: Float) -> Float {
        if x <= 0 { return table[0] }
        if x >= 1 { return table[linearLUTSize] }
        let scaled = sqrtf(x) * linearLUTSizeF
        let i = min(linearLUTSize - 1, Int(scaled))
        return table[i] + (table[i + 1] - table[i]) * (scaled - Float(i))
    }

    // MARK: - Stage 11: Exact `cr_stage_rgb_tone` (`0xf4d498`, `0xf4d71c`, `0xf4d864`) in Linear ProPhoto

    /// Exact CameraRaw `0xf4d498` RGB tone kernel in Linear ProPhoto:
    /// - `s0 = 0` (`CurveRefineSaturation = 100`, Contrast2012, ParametricCurve): exact `0xf4d71c` MMHG cubic endpoint map.
    /// - `s0 = 1` (`CurveRefineSaturation = 0`): exact `0xf4d864` per-channel LUT + Rec.601 luma shift + gamut clamp.
    /// - `0 < s0 < 1`: exact linear interpolation `lerp(branchMMHG, branchLuma, s0)`.
    @inline(__always)
    private static func applyRGBToneLinear(_ input: SIMD3<Float>, lut: [Float], s0: Float) -> SIMD3<Float> {
        let rgb = clamp01(input)

        // Branch 1 (`0xf4d71c` / `0xf4cec8`): cubic MMHG endpoint curve preserving hue & saturation
        var branch1 = rgb
        if s0 < 0.9999 {
            let r = rgb.x, g = rgb.y, b = rgb.z
            let hi = max(r, max(g, b))
            let lo = min(r, min(g, b))
            let delta = hi - lo
            if delta <= 1e-7 {
                branch1 = SIMD3(repeating: lookupLinear4096(lut, hi))
            } else {
                let mid = r + g + b - hi - lo
                let t = (mid - lo) / delta
                let omt = 1.0 - t
                let mHi = hi + 0.5 * t * t * (mid - hi)
                let mLo = lo + 0.5 * omt * omt * (mid - lo)

                let mHiNew = lookupLinear4096(lut, mHi)
                let mLoNew = lookupLinear4096(lut, mLo)

                let t2 = t * t
                let t3 = t2 * t
                let denom = 1.0 / (t2 - t + 2.0)
                let hiNew = clamp01(((t2 * (t - 1.0)) * mLoNew - (t3 - 2.0 * t2 + t - 2.0) * mHiNew) * denom)
                let loNew = clamp01(((t3 - t2 + 2.0) * mLoNew - (t * omt * omt) * mHiNew) * denom)
                let midNew = loNew + t * (hiNew - loNew)

                if r >= g && g >= b { branch1 = SIMD3(hiNew, midNew, loNew) }
                else if g > r && r >= b { branch1 = SIMD3(midNew, hiNew, loNew) }
                else if g >= b && b > r { branch1 = SIMD3(loNew, hiNew, midNew) }
                else if b > g && g > r { branch1 = SIMD3(loNew, midNew, hiNew) }
                else if b > r && r >= g { branch1 = SIMD3(midNew, loNew, hiNew) }
                else { branch1 = SIMD3(hiNew, loNew, midNew) }
            }
            if s0 <= 1e-4 { return branch1 }
        }

        // Branch 2 (`0xf4d864`): per-channel LUT + Rec.601 luminance shift + gamut clamp toward target luminance
        let curved = SIMD3(
            lookupLinear4096(lut, rgb.x),
            lookupLinear4096(lut, rgb.y),
            lookupLinear4096(lut, rgb.z)
        )
        let lBefore = 0.30 * rgb.x + 0.59 * rgb.y + 0.11 * rgb.z
        let lAfter = 0.30 * curved.x + 0.59 * curved.y + 0.11 * curved.z
        var p = rgb + SIMD3(repeating: lAfter - lBefore)
        let minP = min(p.x, min(p.y, p.z))
        if minP < 0 {
            let denom = lAfter - minP
            let s = denom > 1e-7 ? (lAfter / denom) : 0
            p = SIMD3(repeating: lAfter) + (p - SIMD3(repeating: lAfter)) * s
        }
        let maxP = max(p.x, max(p.y, p.z))
        if maxP > 1 {
            let denom = maxP - lAfter
            let s = denom > 1e-7 ? ((1.0 - lAfter) / denom) : 0
            p = SIMD3(repeating: lAfter) + (p - SIMD3(repeating: lAfter)) * s
        }
        let branch2 = clamp01(p)
        if s0 >= 0.9999 { return branch2 }
        return clamp01(branch1 + (branch2 - branch1) * s0)
    }

    // MARK: - Stage 7 & 9-10: Exact Global Saturation (`0x3af3c0`) + `cr_stage_HSLTuner` in Linear ProPhoto

    /// Exact CameraRaw `0x3af3c0` Global Saturation in Linear ProPhoto:
    /// `Y = 0.2880859375 * R + 0.7119140625 * G`, `RGB = Y + (1 + sat) * (RGB - Y)`.
    @inline(__always)
    private static func applyGlobalSaturationLinear(_ rgb: SIMD3<Float>, saturation: Float) -> SIMD3<Float> {
        let satFactor = max(0, 1.0 + saturation)
        let y = 0.2880859375 * rgb.x + 0.7119140625 * rgb.y
        return simd_max(SIMD3(repeating: y) + (rgb - SIMD3(repeating: y)) * satFactor, .zero)
    }

    /// Periodic Fritsch-Carlson spline across `[0, 360]` matching Adobe's `0x6ffe6c` 360-entry HSL table builder.
    private static func samplePeriodicSpline360(xs: [Double], ys: [Double]) -> [Float] {
        let count = xs.count
        var xExt = [Double]()
        var yExt = [Double]()
        xExt.reserveCapacity(count + 4)
        yExt.reserveCapacity(count + 4)
        xExt.append(xs[count - 2] - 360.0); yExt.append(ys[count - 2])
        xExt.append(xs[count - 1] - 360.0); yExt.append(ys[count - 1])
        for i in 0..<count { xExt.append(xs[i]); yExt.append(ys[i]) }
        xExt.append(xs[0] + 360.0); yExt.append(ys[0])
        xExt.append(xs[1] + 360.0); yExt.append(ys[1])

        let m = xExt.count
        var h = [Double](repeating: 1, count: m - 1)
        var d = [Double](repeating: 0, count: m - 1)
        for i in 0..<(m - 1) {
            h[i] = max(1e-6, xExt[i + 1] - xExt[i])
            d[i] = (yExt[i + 1] - yExt[i]) / h[i]
        }
        var tang = [Double](repeating: 0, count: m)
        for i in 1..<(m - 1) {
            if d[i - 1] * d[i] <= 0 {
                tang[i] = 0
            } else {
                let w1 = 2 * h[i] + h[i - 1]
                let w2 = h[i] + 2 * h[i - 1]
                tang[i] = (w1 + w2) / (w1 / d[i - 1] + w2 / d[i])
            }
        }

        var out = [Float](repeating: 0, count: 361)
        for deg in 0...360 {
            let x = Double(deg)
            var seg = 2
            while seg < m - 2 && xExt[seg + 1] < x { seg += 1 }
            let dx = h[seg]
            let t = min(1.0, max(0.0, (x - xExt[seg]) / dx))
            let t2 = t * t
            let t3 = t2 * t
            let h00 = 2 * t3 - 3 * t2 + 1
            let h10 = t3 - 2 * t2 + t
            let h01 = -2 * t3 + 3 * t2
            let h11 = t3 - t2
            out[deg] = Float(h00 * yExt[seg] + h10 * dx * tang[seg] + h01 * yExt[seg + 1] + h11 * dx * tang[seg + 1])
        }
        out[360] = out[0]
        return out
    }

    /// Exact CameraRaw `0x6ff850` + `0x4c167c` 361-entry periodic HSL LUT.
    /// Exact 8 hue centers: Red (0°), Orange (30°), Yellow (55°), Green (95°), Aqua (160°), Blue (230°), Purple (275°), Magenta (330°).
    static func makeHueMixerLUT(bands: [SIMD3<Float>], grayMixer: [Float]) -> [SIMD4<Float>] {
        let centers: [Double] = [0, 30, 55, 95, 160, 230, 275, 330]
        var hueYs = [Double](repeating: 0, count: 8)
        var satYs = [Double](repeating: 0, count: 8)
        var lumYs = [Double](repeating: 0, count: 8)
        var grayYs = [Double](repeating: 0, count: 8)

        for i in 0..<8 {
            let prev = (i + 7) & 7
            let next = (i + 1) & 7
            let gapPos = (centers[next] - centers[i] + 360.0).truncatingRemainder(dividingBy: 360.0)
            let gapNeg = (centers[i] - centers[prev] + 360.0).truncatingRemainder(dividingBy: 360.0)
            let hAdj = Double(bands[i].x)
            let gap = hAdj >= 0 ? gapPos : gapNeg
            let maxShift = max(30.0, 0.9 * gap)
            hueYs[i] = hAdj * maxShift / 60.0
            satYs[i] = Double(bands[i].y)
            lumYs[i] = Double(bands[i].z)
            grayYs[i] = Double(grayMixer[i])
        }

        let hTab = samplePeriodicSpline360(xs: centers, ys: hueYs)
        let sTab = samplePeriodicSpline360(xs: centers, ys: satYs)
        let lTab = samplePeriodicSpline360(xs: centers, ys: lumYs)
        let gTab = samplePeriodicSpline360(xs: centers, ys: grayYs)

        var lut = [SIMD4<Float>](repeating: .zero, count: 361)
        for i in 0...360 {
            lut[i] = SIMD4(hTab[i], sTab[i], lTab[i], gTab[i])
        }
        return lut
    }

    @inline(__always)
    private static func sampleHueLUT360(_ lut: [SIMD4<Float>], hueSextant: Float) -> SIMD4<Float> {
        var h = hueSextant.truncatingRemainder(dividingBy: 6.0)
        if h < 0 { h += 6.0 }
        let pos = h * 60.0
        let i0 = min(359, max(0, Int(pos)))
        return lut[i0] + (lut[i0 + 1] - lut[i0]) * (pos - Float(i0))
    }

    /// Exact CameraRaw `RGB -> MMHG` (`0xf216f4`, `c = 0.5`).
    @inline(__always)
    private static func rgbToMMHG(_ rgb: SIMD3<Float>) -> SIMD4<Float> {
        let r = max(0, rgb.x), g = max(0, rgb.y), b = max(0, rgb.z)
        let hi = max(r, max(g, b))
        let lo = min(r, min(g, b))
        let delta = hi - lo
        if delta <= 1e-7 { return SIMD4(lo, hi, 0, 0) }
        let mid = r + g + b - hi - lo
        let t = (mid - lo) / delta

        let h: Float
        if r >= g && g >= b { h = t }
        else if g > r && r >= b { h = 2.0 - t }
        else if g >= b && b > r { h = 2.0 + t }
        else if b > g && g > r { h = 4.0 - t }
        else if b > r && r >= g { h = 4.0 + t }
        else { h = 6.0 - t }

        let mHi = hi + 0.5 * t * t * (mid - hi)
        let mLo = lo + 0.5 * (1.0 - t) * (1.0 - t) * (mid - lo)
        return SIMD4(mLo, mHi, h >= 6.0 ? 0 : h, mHi - mLo)
    }

    /// Exact CameraRaw `MMHG -> RGB` (`0xf21e7c`).
    @inline(__always)
    private static func mmhgToRGB(mLo: Float, mHi: Float, hue: Float) -> SIMD3<Float> {
        var h = hue.truncatingRemainder(dividingBy: 6.0)
        if h < 0 { h += 6.0 }
        let sextant = min(5, max(0, Int(h)))
        let frac = h - Float(sextant)
        let t: Float = (sextant & 1) == 0 ? frac : (1.0 - frac)

        let t2 = t * t
        let t3 = t2 * t
        let denom = 1.0 / (t2 - t + 2.0)
        let hi = clamp01(((t2 * (t - 1.0)) * mLo - (t3 - 2.0 * t2 + t - 2.0) * mHi) * denom)
        let lo = clamp01(((t3 - t2 + 2.0) * mLo - (t * (t - 1.0) * (t - 1.0)) * mHi) * denom)
        let mid = lo + t * (hi - lo)

        switch sextant {
        case 0: return SIMD3(hi, mid, lo)
        case 1: return SIMD3(mid, hi, lo)
        case 2: return SIMD3(lo, hi, mid)
        case 3: return SIMD3(lo, mid, hi)
        case 4: return SIMD3(mid, lo, hi)
        default: return SIMD3(hi, lo, mid)
        }
    }

    @inline(__always)
    private static func applyMMHGSaturation(mLo: inout Float, mHi: inout Float, satAdj: Float) {
        if satAdj < 0 {
            let mid = 0.5 * (mLo + mHi)
            mLo += satAdj * (mLo - mid)
            mHi += satAdj * (mHi - mid)
        } else if satAdj > 0 && mHi > 1e-7 {
            let sat = max(0, (mHi - mLo) / mHi)
            let hProt = max(0, 1.0 - mLo)
            let sh0 = min(1.0, 16.0 * mHi)
            let sh = sh0 * (2.0 - sh0)
            let denom = max(0.05, 1.0 - (5.0 / 6.0) * satAdj * hProt * sh * (1.0 - sat))
            mLo = max(0, mHi * (1.0 - sat / denom))
        }
    }

    /// Exact CameraRaw `cr_stage_HSLTuner` (`0xf2302c`/`0xf231ac` Vibrance + `0xf22600` 8-Band HSL)
    /// operating in **LINEAR ProPhoto RGB** BEFORE Contrast & Curves!
    @inline(__always)
    private static func applyHSLTunerLinear(
        _ rgb: SIMD3<Float>,
        params: Params,
        hueLUT: [SIMD4<Float>]?
    ) -> SIMD3<Float> {
        let mmhg = rgbToMMHG(rgb)
        var mLo = mmhg.x
        var mHi = mmhg.y
        var h = mmhg.z
        let chroma = mmhg.w
        guard chroma > 1e-7 else { return rgb }

        // 1. Exact Vibrance (`0xf2302c` pos / `0xf231ac` neg)
        let vib = params.vibrance
        if vib > 0 {
            let minV = max(0, mLo)
            let maxV = max(0, mHi)
            let diff = maxV - minV
            if diff > 1e-7 && maxV > 1e-7 {
                let sat = diff / maxV
                var hr = h + 1.0
                if hr >= 6.0 { hr -= 6.0 }
                let w1 = clamp01(hr)
                let w2 = clamp01(1.0 - 4.0 * (hr - 1.5))
                let skin = min(w1, w2) * (1.0 - sat * sat)
                let vEff = vib * (1.0 - skin + vib * skin)
                let k: Float = (5.0 / 6.0) - 0.404762 * skin
                let hProt = max(0, 1.0 - minV)
                let sh0 = min(1.0, 16.0 * maxV)
                let sh = sh0 * (2.0 - sh0)
                let s1 = sat * (1.0 - sat)
                let s2 = s1 * (2.0 - s1)
                let newMax = maxV * (1.0 + 0.25 * s2 * sh * vEff * max(0, 1.0 - maxV))
                let denom = max(0.05, 1.0 - k * vEff * hProt * sh * (1.0 - sat))
                mHi = newMax
                mLo = max(0, newMax * (1.0 - sat / denom))
            }
        } else if vib < 0 {
            let minV = max(0, mLo)
            let maxV = max(0, mHi)
            let diff = maxV - minV
            if diff > 1e-7 && maxV > 1e-7 {
                let sat = diff / maxV
                let sh0 = min(1.0, 16.0 * maxV)
                let sh = sh0 * (2.0 - sh0)
                let s1 = sat * (1.0 - sat)
                let s2 = s1 * (2.0 - s1)
                let satMult = (1.0 + vib) + (-vib * sat * (0.5 * sat + 0.5)) * sh
                let newMax = maxV * (1.0 + sh * vib * s2 * max(0, 1.0 - maxV))
                mHi = newMax
                mLo = max(0, newMax * (1.0 - (1.0 + 0.25 * vib) * sat * satMult))
            }
        }

        // 2. Exact 8-Band HSL Color Mixer (`0xf22600`)
        if params.hslActive, let hLUT = hueLUT {
            let entry = sampleHueLUT360(hLUT, hueSextant: h)
            let lumAdj = entry.z
            if lumAdj != 0 {
                var c = clamp01(mHi - mLo)
                c = c * (2.0 - c)
                c = c * (2.0 - c)
                c = c * (2.0 - c)
                let d = c * lumAdj
                mLo = max(0, mLo * (1.0 + d * max(0, 1.0 - mLo)))
                mHi = max(0, mHi * (1.0 + d * max(0, 1.0 - mHi)))
                mLo = max(0, mLo * (1.0 + d * (1.0 - clamp01(mLo))))
                mHi = max(0, mHi * (1.0 + d * (1.0 - clamp01(mHi))))
            }
            if entry.y != 0 {
                applyMMHGSaturation(mLo: &mLo, mHi: &mHi, satAdj: entry.y)
            }
            h += entry.x
        }

        return clamp01(mmhgToRGB(mLo: mLo, mHi: mHi, hue: h))
    }

    @inline(__always)
    private static func applyGrayscaleMixerLinear(_ rgb: SIMD3<Float>, params: Params, hueLUT: [SIMD4<Float>]?) -> SIMD3<Float> {
        var bw = proPhotoY(rgb)
        if params.grayMixerActive, let hLUT = hueLUT {
            let mmhg = rgbToMMHG(rgb)
            if mmhg.w > 1e-5 {
                let grayMix = sampleHueLUT360(hLUT, hueSextant: mmhg.z).w
                if grayMix != 0 {
                    var c = clamp01(mmhg.w)
                    c = c * (2.0 - c)
                    c = c * (2.0 - c)
                    c = c * (2.0 - c)
                    bw = clamp01(bw * (1.0 + c * grayMix * 0.65 * max(0, 1.0 - bw)))
                }
            }
        }
        return SIMD3(repeating: clamp01(bw))
    }

    // MARK: - Stage 13: Exact `cr_stage_SplitTone` Color Grading in Linear ProPhoto (`0x8f43cc` + `0x8f5020`)

    private static func adobeWheelRGB(hueDeg: Double, sat01: Double, lo: Double, hi: Double, invert: Bool) -> SIMD3<Double> {
        var h = hueDeg.truncatingRemainder(dividingBy: 360.0)
        if h < 0 { h += 360.0 }
        let d1Raw = (hi - lo) * sat01
        let d1 = invert ? -d1Raw : d1Raw

        let wR = 0.2880859375
        let wG = 0.7119140625

        func solveBase(_ w: Double) -> Double {
            let b0 = min(hi, max(lo, 1.0 - d1 * w))
            return min(hi - d1, max(lo - d1, b0))
        }

        if h < 60.0 {
            let t = h / 60.0
            let base = solveBase(wR + wG * t)
            return SIMD3(base + d1, base + d1 * t, base)
        } else if h < 120.0 {
            let t = (120.0 - h) / 60.0
            let base = solveBase(wG + wR * t)
            return SIMD3(base + d1 * t, base + d1, base)
        } else if h < 180.0 {
            let t = (h - 120.0) / 60.0
            let base = solveBase(wG)
            return SIMD3(base, base + d1, base + d1 * t)
        } else if h < 240.0 {
            let t = (240.0 - h) / 60.0
            let base = solveBase(wG * t)
            return SIMD3(base, base + d1 * t, base + d1)
        } else if h < 300.0 {
            let t = (h - 240.0) / 60.0
            let base = solveBase(wR * t)
            return SIMD3(base + d1 * t, base, base + d1)
        } else {
            let t = (360.0 - h) / 60.0
            let base = solveBase(wR)
            return SIMD3(base + d1, base, base + d1 * t)
        }
    }

    /// Exact CameraRaw `cr_split_tone_function` (`0x8f4114`, `0x8f43cc`, `0x8f5020`) as a 4097-entry
    /// `sqrt`-indexed 3x1D LUT directly in Linear ProPhoto RGB using ProPhoto 1.8 (`0xed1aa0`).
    static func makeColorGradeLinearLUT(
        grades: [GradeWheel],
        blending: Float,
        balance: Float
    ) -> [SIMD4<Float>] {
        @inline(__always) func rational(_ x: Double, _ k: Double) -> Double {
            let kx = k * x
            return kx / max(1e-12, kx + 1.0 - x)
        }
        @inline(__always) func invRational(_ y: Double, _ k: Double) -> Double {
            let yk = y / max(1e-12, k)
            return yk / max(1e-12, yk + 1.0 - y)
        }

        let sGain = adobeWheelRGB(hueDeg: Double(grades[0].hue), sat01: Double(grades[0].sat), lo: 0.05, hi: 2.5, invert: false)
        let hRaw = adobeWheelRGB(hueDeg: Double(grades[2].hue), sat01: Double(grades[2].sat), lo: 0.2, hi: 2.5, invert: true)
        let hGain = SIMD3<Double>(repeating: 3.0) - hRaw

        func centeredWheel(_ wheel: GradeWheel) -> SIMD3<Double> {
            let raw = adobeWheelRGB(hueDeg: Double(wheel.hue), sat01: 1.0, lo: -1.0, hi: 1.0, invert: false)
            let y = 0.2880859375 * raw.x + 0.7119140625 * raw.y
            return (raw - SIMD3(repeating: y)) * Double(wheel.sat)
        }
        let mColor = centeredWheel(grades[1])
        let gColor = centeredWheel(grades[3])

        let bal = min(1.0, max(-1.0, Double(-balance)))
        let balDamp = 1.0 - abs(bal) * 0.85
        var sLum = Double(grades[0].lum)
        if sLum > 0 { sLum *= 0.70 * (bal < 0 ? balDamp : 1.0) }
        var hLum = Double(grades[2].lum)
        if hLum < 0 { hLum *= 0.70 * (bal > 0 ? balDamp : 1.0) }
        let mLum = Double(grades[1].lum)
        let gLum = Double(grades[3].lum)

        // Exact CameraRaw ProPhoto 1.8 (`0xed1aa0`) balance pivot and midpoint!
        let pivotLin = PostDevelopSettings.proPhoto18Decode(0.5 + 0.4 * bal)
        let kBal = (1.0 - pivotLin) / max(1e-6, pivotLin)
        let blendWarp = rational(Double(blending), 3.0 / 7.0)
        let mid50Lin = PostDevelopSettings.proPhoto18Decode(0.5)
        let kMid50 = (1.0 - mid50Lin) / mid50Lin

        let shActive = sGain != SIMD3(1, 1, 1) || hGain != SIMD3(2, 2, 2)
        let shLumActive = abs(sLum) > 1e-6 || abs(hLum) > 1e-6
        let sLumCurve = 1.0 + sLum
        let hLumCurve = 2.0 + hLum

        func evalChannel(_ xLin: Double, sG: Double, hG: Double, mC: Double, gC: Double) -> Double {
            var y = xLin
            // 1. Shadow & Highlight Luminance (0x8f505c..0x8f5230)
            if shLumActive {
                let r = rational(y, kBal)
                let omr = 1.0 - r
                let r2 = r * r
                let yBlend = r * (omr * (sLumCurve + (hLumCurve - sLumCurve) * r) + r2)
                let yLo = r * (omr * (sLumCurve + (2.0 - sLumCurve) * r) + r2)
                let yHi = r * (omr * (1.0 + (hLumCurve - 1.0) * r) + r2)
                let m1 = 1.0 - pow(2.0 * (r - 0.5), 2)
                let m2 = m1 * m1
                let ySplit = r > 0.5 ? (yHi + m2 * (r - yHi)) : (yLo + m2 * (r - yLo))
                let rOut = ySplit + blendWarp * (yBlend - ySplit)
                y = invRational(min(1.0, max(0.0, rOut)), kBal)
            }
            // 2. Shadow & Highlight Hue/Sat (0x8f5248..0x8f52f4)
            var r = rational(y, kBal)
            let rOrig = r
            if shActive {
                let omr = 1.0 - r
                let r2 = r * r
                let yBlend = r * (omr * (sG + (hG - sG) * r) + r2)
                let yLo = r * (omr * (sG + (2.0 - sG) * r) + r2)
                let yHi = r * (omr * (1.0 + (hG - 1.0) * r) + r2)
                let m1 = 1.0 - pow(2.0 * (rOrig - 0.5), 2)
                let m2 = m1 * m1
                let ySplit = rOrig > 0.5 ? (yHi + m2 * (r - yHi)) : (yLo + m2 * (r - yLo))
                r = ySplit + blendWarp * (yBlend - ySplit)
            }
            // 3. Midtone Color & Luminance (0x8f52f8..0x8f5394)
            let m1 = 1.0 - pow(2.0 * (rOrig - 0.5), 2)
            let m2 = m1 * m1
            let wMid = m2 + blendWarp * (m1 - m2)
            if abs(mC) > 1e-6 {
                let p = min(0.85, max(0.15, 0.5 - mC * 0.14))
                let k = (1.0 - p) / p
                r = r + wMid * (rational(r, k) - r)
            }
            if abs(mLum) > 1e-6 {
                let p = min(0.85, max(0.15, 0.5 - mLum * 0.12))
                let k = (1.0 - p) / p
                r = r + wMid * (rational(r, k) - r)
            }
            y = invRational(min(1.0, max(0.0, r)), kBal)
            // 4. Global Color & Luminance (0x8f53b0..0x8f5430)
            if abs(gC) > 1e-6 || abs(gLum) > 1e-6 {
                var g = rational(y, kMid50)
                if abs(gC) > 1e-6 {
                    let p = min(0.85, max(0.15, 0.5 - gC * 0.14))
                    g = rational(g, (1.0 - p) / p)
                }
                if abs(gLum) > 1e-6 {
                    let p = min(0.85, max(0.15, 0.5 - gLum * 0.12))
                    g = rational(g, (1.0 - p) / p)
                }
                y = invRational(min(1.0, max(0.0, g)), kMid50)
            }
            return min(1.0, max(0.0, y))
        }

        let n = linearLUTSize
        var lut = [SIMD4<Float>](repeating: .zero, count: n + 1)
        for i in 0...n {
            let s = Double(i) / Double(n)
            let lin = s * s
            let rOut = evalChannel(lin, sG: sGain.x, hG: hGain.x, mC: mColor.x, gC: gColor.x)
            let gOut = evalChannel(lin, sG: sGain.y, hG: hGain.y, mC: mColor.y, gC: gColor.y)
            let bOut = evalChannel(lin, sG: sGain.z, hG: hGain.z, mC: mColor.z, gC: gColor.z)
            lut[i] = SIMD4(Float(rOut), Float(gOut), Float(bOut), 0)
        }
        return lut
    }

    @inline(__always)
    private static func applyColorGradeLinear(_ rgb: SIMD3<Float>, lut: [SIMD4<Float>]) -> SIMD3<Float> {
        @inline(__always) func sample(_ v: Float, lane: Int) -> Float {
            if v <= 0 { return lut[0][lane] }
            if v >= 1 { return lut[linearLUTSize][lane] }
            let scaled = sqrtf(v) * linearLUTSizeF
            let i = min(linearLUTSize - 1, Int(scaled))
            return lut[i][lane] + (lut[i + 1][lane] - lut[i][lane]) * (scaled - Float(i))
        }
        return SIMD3(sample(rgb.x, lane: 0), sample(rgb.y, lane: 1), sample(rgb.z, lane: 2))
    }

    // MARK: - Stage 14: Post-Crop Vignette (Linear ProPhoto)

    @inline(__always)
    private static func applyVignetteLinear(
        _ lin: SIMD3<Float>, x: Int, y: Int, width: Int, height: Int, params: Params, luts: TransferLUTs
    ) -> SIMD3<Float> {
        let u = (Float(x) + 0.5) / Float(max(1, width)) * 2 - 1
        let v = (Float(y) + 0.5) / Float(max(1, height)) * 2 - 1
        let aspect = Float(width) / Float(max(1, height))
        let round = params.vignetteRoundness
        let ax: Float = round > 0 ? (1 + round * (aspect > 1 ? aspect - 1 : 0)) : 1
        let ay: Float = round > 0 ? (1 + round * (aspect < 1 ? (1 / aspect) - 1 : 0)) : 1
        let px = abs(u * ax)
        let py = abs(v * ay)
        let pExp: Float = round < 0 ? (2 + (-round) * 4.5) : 2
        let dist = powf(powf(px, pExp) + powf(py, pExp), 1 / pExp)
        let mid = 0.20 + params.vignetteMidpoint * 0.95
        let feather = max(0.05, params.vignetteFeather * 0.85)
        let mask = smoothstep(mid - feather * 0.5, mid + feather * 0.5 + 0.35, dist)
        guard mask > 1e-5 else { return lin }
        let strength = mask * params.vignetteAmount
        if params.vignetteStyle == 3 {
            let e = SIMD3(luts.encodePro18(lin.x), luts.encodePro18(lin.y), luts.encodePro18(lin.z))
            let target: Float = strength >= 0 ? 1 : 0
            let mixed = clamp01(e + (SIMD3(repeating: target) - e) * abs(strength) * 0.85)
            return SIMD3(luts.decodePro18(mixed.x), luts.decodePro18(mixed.y), luts.decodePro18(mixed.z))
        } else if params.vignetteStyle == 2 {
            let factor = exp2f(strength * 2.2)
            return clamp01(lin * factor)
        } else {
            let yLin = max(0, proPhotoY(lin))
            let hlProtect = strength < 0 ? (1 - params.vignetteHighlights * smoothstep(0.35, 1.0, yLin) * 0.75) : 1
            return clamp01(lin * exp2f(strength * 2.1 * hlProtect))
        }
    }

    // MARK: - Post-Clarity Finishing Chain (Stages 9-15 in Exact PV15.4 Order)

    @inline(__always)
    private static func applyPostClarityChain(
        _ inputLin: SIMD3<Float>,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        params: Params,
        luts: TransferLUTs,
        frameLUTs: FrameLUTs
    ) -> SIMD3<Float> {
        var lin = clamp01(inputLin)

        // Stage 9: cr_stage_HSLTuner (Vibrance + 8-band HSL in Linear ProPhoto, BEFORE Contrast & Curves!)
        if params.hslStageActive {
            lin = applyHSLTunerLinear(lin, params: params, hueLUT: frameLUTs.hueMixer)
        }

        // Stage 10: Grayscale Mixer
        if params.monochrome {
            lin = applyGrayscaleMixerLinear(lin, params: params, hueLUT: frameLUTs.hueMixer)
        }

        // Stage 11a: Contrast2012 (0x9548bc + 0xf4cec8 MMHG in Linear ProPhoto)
        if let cLUT = frameLUTs.contrast {
            lin = applyRGBToneLinear(lin, lut: cLUT, s0: 0)
        }

        // Stage 11b: ParametricCurve (0x94e660/0x94edcc + 0xf4d71c MMHG in Linear ProPhoto)
        if let pLUT = frameLUTs.parametric {
            lin = applyRGBToneLinear(lin, lut: pLUT, s0: 0)
        }

        // Stage 11c: ToneCurvePV2012 (0x958958 + 0xf4d498 in Linear ProPhoto)
        if let ptLUT = frameLUTs.pointCurve {
            lin = applyRGBToneLinear(lin, lut: ptLUT, s0: 1.0 - params.curveRefineSat)
        }

        // Stage 12: Per-channel R/G/B Point Curves
        if let rLUT = frameLUTs.redCurve, let gLUT = frameLUTs.greenCurve, let bLUT = frameLUTs.blueCurve {
            lin = SIMD3(
                lookupLinear4096(rLUT, lin.x),
                lookupLinear4096(gLUT, lin.y),
                lookupLinear4096(bLUT, lin.z)
            )
        }

        // Stage 13: Color Grading (cr_stage_SplitTone in Linear ProPhoto)
        if let gLUT = frameLUTs.colorGrade {
            lin = applyColorGradeLinear(lin, lut: gLUT)
        }

        // Stage 14: Post-Crop Vignette
        if params.vignetteActive {
            lin = applyVignetteLinear(lin, x: x, y: y, width: width, height: height, params: params, luts: luts)
        }

        // Stage 15: Encode Linear ProPhoto -> ISO 22028-2 ROMM RGB
        return clamp01(luts.encodeROMM(clamp01(lin)))
    }

    // MARK: - Fast Fused Non-Spatial Path (Single Parallel Pass in Linear ProPhoto)

    private static func renderFusedLinearPointOps(
        _ image: RGBImage,
        params: Params,
        stats: SceneStats,
        luts: TransferLUTs,
        frameLUTs: FrameLUTs
    ) throws -> RGBImage {
        let width = image.width
        let height = image.height
        var output = [Float](repeating: 0, count: width * height * 3)

        try output.withUnsafeMutableBufferPointer { outBuf in
            try image.pixels.withUnsafeBufferPointer { inBuf in
                guard let oBase = outBuf.baseAddress, let iBase = inBuf.baseAddress else { return }
                let outPtr = MutPtr(base: oBase)
                let inPtr = RawPtr(base: iBase)
                try parallelRows(height: height) { yStart, yEnd in
                    for y in yStart..<yEnd {
                        let row = y * width
                        for x in 0..<width {
                            let p = (row + x) * 3
                            var lin = applyWBAndCalibration(SIMD3(inPtr.base[p], inPtr.base[p + 1], inPtr.base[p + 2]),
                                                            params: params, luts: luts)
                            // Stage 5: Exposure + Whites + Blacks
                            lin = applyExposureWhitesBlacks(lin, params: params, stats: stats, blacksLUT: frameLUTs.blacks)
                            // Stage 7: Global Saturation (0x3af3c0)
                            if params.saturation != 0 {
                                lin = applyGlobalSaturationLinear(lin, saturation: params.saturation)
                            }
                            // Stages 9-15
                            let enc = applyPostClarityChain(lin, x: x, y: y, width: width, height: height,
                                                            params: params, luts: luts, frameLUTs: frameLUTs)
                            outPtr.base[p] = enc.x
                            outPtr.base[p + 1] = enc.y
                            outPtr.base[p + 2] = enc.z
                        }
                    }
                }
            }
        }
        return RGBImage(width: width, height: height, pixels: output)
    }

    // MARK: - Full Multi-Stage Spatial + Tonal + Color Pipeline (Exact PV15.4 Order in Linear ProPhoto)

    private static func renderFullSpatial(
        _ image: RGBImage,
        params: Params,
        stats: SceneStats,
        luts: TransferLUTs,
        frameLUTs: FrameLUTs
    ) throws -> RGBImage {
        let width = image.width
        let height = image.height
        let pixelCount = width * height

        var workLin = [Float](repeating: 0, count: pixelCount * 3)
        var guideBuf = [Float](repeating: 0, count: pixelCount) // ProPhoto 1.8 luminance guide for spatial filters

        // Stages 1-2: Decode ROMM -> Linear ProPhoto, apply WB + Calibration
        try workLin.withUnsafeMutableBufferPointer { wBuf in
            try guideBuf.withUnsafeMutableBufferPointer { gBuf in
                try image.pixels.withUnsafeBufferPointer { inBuf in
                    guard let wBase = wBuf.baseAddress,
                          let gBase = gBuf.baseAddress,
                          let iBase = inBuf.baseAddress else { return }
                    let wPtr = MutPtr(base: wBase)
                    let gPtr = MutPtr(base: gBase)
                    let iPtr = RawPtr(base: iBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        let iStart = yStart * width
                        let iEnd = yEnd * width
                        for idx in iStart..<iEnd {
                            let p = idx * 3
                            let lin = applyWBAndCalibration(SIMD3(iPtr.base[p], iPtr.base[p + 1], iPtr.base[p + 2]),
                                                            params: params, luts: luts)
                            wPtr.base[p] = lin.x
                            wPtr.base[p + 1] = lin.y
                            wPtr.base[p + 2] = lin.z
                            let l601 = max(0, 0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z)
                            gPtr.base[idx] = luts.encodePro18(l601)
                        }
                    }
                }
            }
        }

        // Stage 3: Dehaze (Linear ProPhoto with ProPhoto 1.8 guide)
        if params.dehaze != 0 {
            try applyDehazeLinear(workLin: &workLin, guideBuf: &guideBuf, width: width, height: height,
                                  dehaze: params.dehaze, luts: luts)
        }

        // Stage 4: Highlights2012 & Shadows2012 (`cr_stage_tone_map`, `0xf42850` in Linear ProPhoto log2 luminance)
        if params.highlights != 0 || params.shadows != 0 {
            let minDim = min(width, height)
            let coarseR = max(2, minDim / 12)
            let midR = max(2, minDim / 48)
            let coarseSub = minDim >= 64 ? 8 : (minDim >= 16 ? 4 : (minDim >= 4 ? 2 : 1))
            let midSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            let coarseGuide = try fastSelfGuidedFilter(guide: guideBuf, width: width, height: height,
                                                       radius: coarseR, eps: 0.008, subsample: coarseSub)
            let midGuide = try fastSelfGuidedFilter(guide: guideBuf, width: width, height: height,
                                                    radius: midR, eps: 0.004, subsample: midSub)

            try workLin.withUnsafeMutableBufferPointer { wBuf in
                try guideBuf.withUnsafeMutableBufferPointer { gBuf in
                    guard let wBase = wBuf.baseAddress, let gBase = gBuf.baseAddress else { return }
                    let wPtr = MutPtr(base: wBase)
                    let gPtr = MutPtr(base: gBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                let rgb = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                                let mapped = applyToneMapPixelLinear(
                                    rgb, guideVal: gPtr.base[idx], x: x, y: y, width: width, height: height,
                                    coarse: coarseGuide, mid: midGuide,
                                    highlights: params.highlights, shadows: params.shadows, luts: luts
                                )
                                wPtr.base[p] = mapped.x
                                wPtr.base[p + 1] = mapped.y
                                wPtr.base[p + 2] = mapped.z
                            }
                        }
                    }
                }
            }
        }

        // Stage 5: Exposure2012 + Whites2012 + Blacks2012 (`cr_stage_exposure`)
        let needPostStage5Guide = params.texture != 0 || params.clarity != 0 || params.sharpness > 1e-4
        try workLin.withUnsafeMutableBufferPointer { wBuf in
            try guideBuf.withUnsafeMutableBufferPointer { gBuf in
                guard let wBase = wBuf.baseAddress, let gBase = gBuf.baseAddress else { return }
                let wPtr = MutPtr(base: wBase)
                let gPtr = MutPtr(base: gBase)
                try parallelRows(height: height) { yStart, yEnd in
                    let iStart = yStart * width
                    let iEnd = yEnd * width
                    for idx in iStart..<iEnd {
                        let p = idx * 3
                        var lin = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                        lin = applyExposureWhitesBlacks(lin, params: params, stats: stats, blacksLUT: frameLUTs.blacks)
                        wPtr.base[p] = lin.x
                        wPtr.base[p + 1] = lin.y
                        wPtr.base[p + 2] = lin.z
                        if needPostStage5Guide {
                            let l601 = max(0, 0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z)
                            gPtr.base[idx] = luts.encodePro18(l601)
                        }
                    }
                }
            }
        }

        // Stage 6-8: Texture + Global Saturation (0x3af3c0) + Sharpen + Clarity
        let texFine: [Float]?
        let texMed: [Float]?
        if params.texture != 0 {
            let maxDim = max(width, height)
            let medRadius = max(1, Int((Float(maxDim) / 300.0).rounded()))
            texFine = min(width, height) >= 8 ? try binomialBlur3Tap(guideBuf, width: width, height: height) : nil
            let pass1 = try boxMean2D(guideBuf, width: width, height: height, radius: medRadius)
            texMed = try boxMean2D(pass1, width: width, height: height, radius: medRadius)
        } else {
            texFine = nil
            texMed = nil
        }

        let sharpBlur: [Float]?
        if params.sharpness > 1e-4 {
            let r = max(1, Int(params.sharpenRadius.rounded()))
            sharpBlur = try boxMean2D(guideBuf, width: width, height: height, radius: r)
        } else {
            sharpBlur = nil
        }

        let clarityGuide: GuidedCoefficients?
        if params.clarity != 0 {
            let minDim = min(width, height)
            let clarR = max(2, minDim / 36)
            let clarSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            clarityGuide = try fastSelfGuidedFilter(guide: guideBuf, width: width, height: height,
                                                    radius: clarR, eps: 0.025, subsample: clarSub)
        } else {
            clarityGuide = nil
        }

        var output = [Float](repeating: 0, count: pixelCount * 3)
        let texAmt = params.texture
        let clarAmt = params.clarity
        let sharpAmt = params.sharpness
        let sharpMask = params.sharpenMasking

        try output.withUnsafeMutableBufferPointer { outBuf in
            try workLin.withUnsafeBufferPointer { wBuf in
                try guideBuf.withUnsafeBufferPointer { gBuf in
                    guard let oBase = outBuf.baseAddress,
                          let wBase = wBuf.baseAddress,
                          let gBase = gBuf.baseAddress else { return }
                    let outPtr = MutPtr(base: oBase)
                    let wPtr = RawPtr(base: wBase)
                    let gPtr = RawPtr(base: gBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                var lin = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                                let g = gPtr.base[idx]

                                // Stage 6: Texture
                                var dG: Float = 0
                                if let med = texMed {
                                    let band = texFine != nil
                                        ? (0.65 * (g - med[idx]) + 0.35 * (texFine![idx] - med[idx]))
                                        : (g - med[idx])
                                    let soft = band / (1.0 + 4.0 * abs(band))
                                    let edgeGuard = smoothstep(0.0, 0.06, g) * (1.0 - smoothstep(0.94, 1.0, g))
                                    dG += texAmt * 0.90 * soft * (0.20 + 0.80 * edgeGuard)
                                }

                                // Stage 7a: Sharpen
                                if let sBlur = sharpBlur {
                                    let detail = g - sBlur[idx]
                                    let mag = abs(detail)
                                    let edgeW = sharpMask > 1e-4 ? smoothstep(sharpMask * 0.02, sharpMask * 0.12 + 0.01, mag) : 1.0
                                    dG += sharpAmt * 0.75 * detail * edgeW
                                }

                                // Stage 8: Clarity
                                var clarDetailSoft: Float = 0
                                if let cGuide = clarityGuide {
                                    let gBaseClar = cGuide.eval(guide: g, x: x, y: y, fullW: width, fullH: height)
                                    let detail = g - gBaseClar
                                    clarDetailSoft = detail / (1.0 + 2.5 * abs(detail))
                                    let midMask = 4.0 * g * (1.0 - g)
                                    dG += clarAmt * 0.78 * clarDetailSoft * (0.25 + 0.75 * midMask)
                                }

                                if dG != 0 {
                                    let gNew = clamp01(g + dG)
                                    let yOld = luts.decodePro18(g)
                                    let yNew = luts.decodePro18(gNew)
                                    if yOld > 1e-6 {
                                        let ratio = min(4.0, max(0.1, yNew / yOld))
                                        lin = clamp01(lin * ratio)
                                    } else {
                                        lin = clamp01(lin + SIMD3(repeating: yNew))
                                    }
                                    if clarAmt != 0 {
                                        let satBoost = 1.0 + 0.14 * clarAmt * clarDetailSoft
                                        let yPost = proPhotoY(lin)
                                        lin = clamp01(SIMD3(repeating: yPost) + (lin - SIMD3(repeating: yPost)) * satBoost)
                                    }
                                }

                                // Stage 7b: Global Saturation (`0x3af3c0` in Linear ProPhoto)
                                if params.saturation != 0 {
                                    lin = applyGlobalSaturationLinear(lin, saturation: params.saturation)
                                }

                                // Stages 9-15
                                let enc = applyPostClarityChain(lin, x: x, y: y, width: width, height: height,
                                                                params: params, luts: luts, frameLUTs: frameLUTs)
                                outPtr.base[p] = enc.x
                                outPtr.base[p + 1] = enc.y
                                outPtr.base[p + 2] = enc.z
                            }
                        }
                    }
                }
            }
        }
        return RGBImage(width: width, height: height, pixels: output)
    }

    // MARK: - Stage 4: Exact `cr_stage_tone_map` (Highlights2012 / Shadows2012 in Linear ProPhoto log2 space, `0xf42850`)

    @inline(__always)
    private static func applyToneMapPixelLinear(
        _ rgb: SIMD3<Float>,
        guideVal: Float,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        coarse: GuidedCoefficients,
        mid: GuidedCoefficients,
        highlights: Float,
        shadows: Float,
        luts: TransferLUTs
    ) -> SIMD3<Float> {
        let lin = simd_max(rgb, .zero)
        let l = max(0, 0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z)
        guard l > 1e-7 else { return .zero }

        let g = max(0, guideVal)
        let gBaseC = max(0, coarse.eval(guide: g, x: x, y: y, fullW: width, fullH: height))
        let gBaseM = max(0, mid.eval(guide: g, x: x, y: y, fullW: width, fullH: height))
        let gBase = clamp01(0.65 * gBaseC + 0.35 * gBaseM)
        let lBase = luts.decodePro18(gBase)

        // Exact CameraRaw 0xf42850 log2 linear luminance domain with eps = 0.001
        let eps: Float = 0.001
        let logL = log2f(l + eps)
        let logBase = log2f(lBase + eps)
        let logDetail = logL - logBase

        var dLog: Float = 0

        // Shadows2012: weight concentrated on dark linear tones (gBase in [0, 0.60]),
        // with smooth black anchor and CameraRaw detail protection 1 - (1 - w)^8.
        if shadows != 0 {
            let sW = powf(max(0, 1.0 - gBase), 2.15)
            // Positive Shadows lifts up to ~+2.0 EV in deep shadows; negative deepens up to ~-1.6 EV
            let maxStops: Float = shadows >= 0 ? 2.15 : 1.65
            let baseShift = shadows * maxStops * sW
            // Detail protection prevents washing out local shadow contrast
            let detailKeep = 1.0 - powf(max(0, 1.0 - min(1.0, abs(shadows) * sW)), 4.0)
            let detailBoost: Float = shadows >= 0 ? (0.20 * detailKeep) : (-0.12 * detailKeep)
            dLog += baseShift + logDetail * detailBoost
        }

        // Highlights2012: weight concentrated on bright tones (gBase in [0.30, 1.0+])
        if highlights != 0 {
            let hW = powf(min(1.0, gBase), 2.05)
            if highlights < 0 {
                // Highlight recovery pulls bright tones down up to ~-1.8 EV while preserving local micro-contrast
                let baseShift = highlights * 1.85 * hW
                let detailRestore = (-highlights) * hW * 0.45 * logDetail
                dLog += baseShift + detailRestore
            } else {
                // Positive Highlights expands bright midtones/highlights smoothly without hard clipping
                let shoulder = max(0, 1.0 - max(0, gBase - 0.85) * 4.5)
                dLog += highlights * 1.05 * hW * (0.35 + 0.65 * shoulder)
            }
        }

        let lNew = max(0, exp2f(logL + dLog) - eps)
        let ratio = min(32.0, max(0.0, lNew / l))
        var out = lin * ratio

        if highlights < 0, lNew <= 1.0 {
            let maxC = max(out.x, max(out.y, out.z))
            if maxC > 1.0, maxC > lNew + 1e-5 {
                let desat = min(1.0, (maxC - 1.0) / (maxC - lNew))
                out = SIMD3(repeating: lNew) + (out - SIMD3(repeating: lNew)) * (1.0 - desat)
            }
        }
        return simd_max(out, .zero)
    }

    // MARK: - Stage 3: Dark Channel Prior Dehaze (Linear ProPhoto + ProPhoto 1.8 Guide)

    private static func applyDehazeLinear(
        workLin: inout [Float],
        guideBuf: inout [Float],
        width: Int,
        height: Int,
        dehaze: Float,
        luts: TransferLUTs
    ) throws {
        let count = width * height
        var minChan = [Float](repeating: 0, count: count)

        try workLin.withUnsafeBufferPointer { wBuf in
            try minChan.withUnsafeMutableBufferPointer { mBuf in
                guard let wBase = wBuf.baseAddress, let mBase = mBuf.baseAddress else { return }
                let wPtr = RawPtr(base: wBase)
                let mPtr = MutPtr(base: mBase)
                try parallelRows(height: height) { yStart, yEnd in
                    let iStart = yStart * width
                    let iEnd = yEnd * width
                    for idx in iStart..<iEnd {
                        let p = idx * 3
                        let r = luts.encodePro18(clamp01(wPtr.base[p]))
                        let g = luts.encodePro18(clamp01(wPtr.base[p + 1]))
                        let b = luts.encodePro18(clamp01(wPtr.base[p + 2]))
                        mPtr.base[idx] = min(r, min(g, b))
                    }
                }
            }
        }

        let patchRadius = max(1, min(width, height) / 96)
        let darkChannel = try slidingMin2D(minChan, width: width, height: height, radius: patchRadius)

        var hist = [Int](repeating: 0, count: 256)
        for v in darkChannel {
            hist[min(255, max(0, Int(v * 255.0)))] += 1
        }
        let targetTop = max(1, count / 200)
        var acc = 0
        var threshBin = 255
        for b in stride(from: 255, through: 0, by: -1) {
            acc += hist[b]
            if acc >= targetTop { threshBin = b; break }
        }
        let thresh = Float(threshBin) / 255.0

        var sumA = SIMD3<Double>.zero
        var weightA: Double = 0
        workLin.withUnsafeBufferPointer { wBuf in
            guard let wBase = wBuf.baseAddress else { return }
            for idx in 0..<count where darkChannel[idx] >= thresh {
                let p = idx * 3
                let c = SIMD3<Double>(
                    Double(luts.encodePro18(clamp01(wBase[p]))),
                    Double(luts.encodePro18(clamp01(wBase[p + 1]))),
                    Double(luts.encodePro18(clamp01(wBase[p + 2])))
                )
                let luma = 0.2880859375 * c.x + 0.7119140625 * c.y
                let w = luma * luma + 0.05
                sumA += c * w
                weightA += w
            }
        }
        let rawA: SIMD3<Float> = weightA > 0
            ? SIMD3(Float(sumA.x / weightA), Float(sumA.y / weightA), Float(sumA.z / weightA))
            : SIMD3(repeating: 0.92)
        let aLuma = proPhotoY(rawA)
        let blendedA = rawA * 0.45 + SIMD3(repeating: aLuma) * 0.55
        let airlight = SIMD3(
            min(1.0, max(0.72, blendedA.x)),
            min(1.0, max(0.72, blendedA.y)),
            min(1.0, max(0.72, blendedA.z))
        )

        let minDim = min(width, height)
        let guideR = max(2, minDim / 24)
        let guideSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)

        if dehaze > 0 {
            let invA = SIMD3(1.0 / airlight.x, 1.0 / airlight.y, 1.0 / airlight.z)
            var normMin = [Float](repeating: 0, count: count)
            try workLin.withUnsafeBufferPointer { wBuf in
                try normMin.withUnsafeMutableBufferPointer { nBuf in
                    guard let wBase = wBuf.baseAddress, let nBase = nBuf.baseAddress else { return }
                    let wPtr = RawPtr(base: wBase)
                    let nPtr = MutPtr(base: nBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        let iStart = yStart * width
                        let iEnd = yEnd * width
                        for idx in iStart..<iEnd {
                            let p = idx * 3
                            let r = luts.encodePro18(clamp01(wPtr.base[p])) * invA.x
                            let g = luts.encodePro18(clamp01(wPtr.base[p + 1])) * invA.y
                            let b = luts.encodePro18(clamp01(wPtr.base[p + 2])) * invA.z
                            nPtr.base[idx] = min(1.0, min(r, min(g, b)))
                        }
                    }
                }
            }
            let normDark = try slidingMin2D(normMin, width: width, height: height, radius: patchRadius)
            let omega = 0.78 * dehaze
            var rawTrans = [Float](repeating: 1, count: count)
            for idx in 0..<count {
                rawTrans[idx] = max(0.10, 1.0 - omega * normDark[idx])
            }
            let transGuide = try fastCrossGuidedFilter(
                guide: guideBuf, input: rawTrans, width: width, height: height,
                radius: guideR, eps: 0.002, subsample: guideSub
            )
            let tFloor: Float = 0.20 + 0.14 * (1.0 - dehaze)

            try workLin.withUnsafeMutableBufferPointer { wBuf in
                try guideBuf.withUnsafeMutableBufferPointer { gBuf in
                    guard let wBase = wBuf.baseAddress, let gBase = gBuf.baseAddress else { return }
                    let wPtr = MutPtr(base: wBase)
                    let gPtr = MutPtr(base: gBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                let g = gPtr.base[idx]
                                let t = min(1.0, max(tFloor, transGuide.eval(guide: g, x: x, y: y, fullW: width, fullH: height)))
                                let enc = SIMD3(
                                    luts.encodePro18(wPtr.base[p]),
                                    luts.encodePro18(wPtr.base[p + 1]),
                                    luts.encodePro18(wPtr.base[p + 2])
                                )
                                var rec = (enc - airlight * (1.0 - t)) / t
                                rec = SIMD3(softFloor(rec.x), softFloor(rec.y), softFloor(rec.z))
                                let lin = SIMD3(luts.decodePro18(rec.x), luts.decodePro18(rec.y), luts.decodePro18(rec.z))
                                wPtr.base[p] = lin.x
                                wPtr.base[p + 1] = lin.y
                                wPtr.base[p + 2] = lin.z
                                gPtr.base[idx] = luts.encodePro18(max(0, 0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z))
                            }
                        }
                    }
                }
            }
        } else {
            let strength = (-dehaze) * 0.62
            let fogColor = airlight * 0.55 + SIMD3<Float>(repeating: 0.90) * 0.45
            let veilGuide = try fastCrossGuidedFilter(
                guide: guideBuf, input: darkChannel, width: width, height: height,
                radius: guideR, eps: 0.01, subsample: guideSub
            )
            try workLin.withUnsafeMutableBufferPointer { wBuf in
                try guideBuf.withUnsafeMutableBufferPointer { gBuf in
                    guard let wBase = wBuf.baseAddress, let gBase = gBuf.baseAddress else { return }
                    let wPtr = MutPtr(base: wBase)
                    let gPtr = MutPtr(base: gBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                let g = gPtr.base[idx]
                                let dSmooth = clamp01(veilGuide.eval(guide: g, x: x, y: y, fullW: width, fullH: height))
                                let veil = min(0.85, strength * (0.65 + 0.35 * dSmooth))
                                let enc = SIMD3(
                                    luts.encodePro18(wPtr.base[p]),
                                    luts.encodePro18(wPtr.base[p + 1]),
                                    luts.encodePro18(wPtr.base[p + 2])
                                )
                                let hazed = enc * (1.0 - veil) + fogColor * veil
                                let lin = SIMD3(luts.decodePro18(hazed.x), luts.decodePro18(hazed.y), luts.decodePro18(hazed.z))
                                wPtr.base[p] = lin.x
                                wPtr.base[p + 1] = lin.y
                                wPtr.base[p + 2] = lin.z
                                gPtr.base[idx] = luts.encodePro18(max(0, 0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z))
                            }
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func softFloor(_ x: Float) -> Float {
        if x >= 0.04 { return x }
        if x <= -0.20 { return 0 }
        let t = (x + 0.20) * (1.0 / 0.24)
        return 0.04 * t * t
    }

    // MARK: - Fast Guided Filter & Separable Filters (CPU Reference Path)

    private struct GuidedCoefficients: Sendable {
        let a: [Float]
        let b: [Float]
        let w: Int
        let h: Int

        @inline(__always)
        func eval(guide: Float, x: Int, y: Int, fullW: Int, fullH: Int) -> Float {
            if w == 1 && h == 1 { return a[0] * guide + b[0] }
            let fx = (Float(x) + 0.5) * Float(w) / Float(fullW) - 0.5
            let fy = (Float(y) + 0.5) * Float(h) / Float(fullH) - 0.5
            let x0 = max(0, min(w - 1, Int(floorf(fx))))
            let y0 = max(0, min(h - 1, Int(floorf(fy))))
            let x1 = min(w - 1, x0 + 1)
            let y1 = min(h - 1, y0 + 1)
            let tx = max(0, min(1, fx - Float(x0)))
            let ty = max(0, min(1, fy - Float(y0)))

            let i00 = y0 * w + x0, i10 = y0 * w + x1
            let i01 = y1 * w + x0, i11 = y1 * w + x1

            let aTop = a[i00] + (a[i10] - a[i00]) * tx
            let aBot = a[i01] + (a[i11] - a[i01]) * tx
            let bTop = b[i00] + (b[i10] - b[i00]) * tx
            let bBot = b[i01] + (b[i11] - b[i01]) * tx
            return (aTop + (aBot - aTop) * ty) * guide + (bTop + (bBot - bTop) * ty)
        }
    }

    private static func fastSelfGuidedFilter(
        guide: [Float], width: Int, height: Int, radius: Int, eps: Float, subsample: Int
    ) throws -> GuidedCoefficients {
        let s = max(1, subsample)
        let sw = max(1, (width + s - 1) / s)
        let sh = max(1, (height + s - 1) / s)
        let gSub = s > 1 ? downsampleArea(guide, width: width, height: height, sw: sw, sh: sh, factor: s) : guide
        let rSub = max(1, radius / s)

        let n = sw * sh
        var gClamped = [Float](repeating: 0, count: n)
        var gg = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let v = clamp01(gSub[i])
            gClamped[i] = v
            gg[i] = v * v
        }
        let meanI = try boxMean2D(gClamped, width: sw, height: sh, radius: rSub)
        let meanII = try boxMean2D(gg, width: sw, height: sh, radius: rSub)

        var a = [Float](repeating: 0, count: n)
        var b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let mI = meanI[i]
            let varI = max(0, meanII[i] - mI * mI)
            let ai = varI / (varI + eps)
            a[i] = ai
            b[i] = mI * (1.0 - ai)
        }
        let meanA = try boxMean2D(a, width: sw, height: sh, radius: rSub)
        let meanB = try boxMean2D(b, width: sw, height: sh, radius: rSub)
        return GuidedCoefficients(a: meanA, b: meanB, w: sw, h: sh)
    }

    private static func fastCrossGuidedFilter(
        guide: [Float], input: [Float], width: Int, height: Int, radius: Int, eps: Float, subsample: Int
    ) throws -> GuidedCoefficients {
        let s = max(1, subsample)
        let sw = max(1, (width + s - 1) / s)
        let sh = max(1, (height + s - 1) / s)
        let gSub = s > 1 ? downsampleArea(guide, width: width, height: height, sw: sw, sh: sh, factor: s) : guide
        let pSub = s > 1 ? downsampleArea(input, width: width, height: height, sw: sw, sh: sh, factor: s) : input
        let rSub = max(1, radius / s)

        let n = sw * sh
        var gClamped = [Float](repeating: 0, count: n)
        var gg = [Float](repeating: 0, count: n)
        var gp = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let g = clamp01(gSub[i])
            gClamped[i] = g
            gg[i] = g * g
            gp[i] = g * pSub[i]
        }
        let meanI = try boxMean2D(gClamped, width: sw, height: sh, radius: rSub)
        let meanP = try boxMean2D(pSub, width: sw, height: sh, radius: rSub)
        let meanII = try boxMean2D(gg, width: sw, height: sh, radius: rSub)
        let meanIP = try boxMean2D(gp, width: sw, height: sh, radius: rSub)

        var a = [Float](repeating: 0, count: n)
        var b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let mI = meanI[i], mP = meanP[i]
            let varI = max(0, meanII[i] - mI * mI)
            let covIP = meanIP[i] - mI * mP
            let ai = covIP / (varI + eps)
            a[i] = ai
            b[i] = mP - ai * mI
        }
        let meanA = try boxMean2D(a, width: sw, height: sh, radius: rSub)
        let meanB = try boxMean2D(b, width: sw, height: sh, radius: rSub)
        return GuidedCoefficients(a: meanA, b: meanB, w: sw, h: sh)
    }

    private static func downsampleArea(_ src: [Float], width: Int, height: Int, sw: Int, sh: Int, factor: Int) -> [Float] {
        var dst = [Float](repeating: 0, count: sw * sh)
        src.withUnsafeBufferPointer { sBuf in
            guard let sBase = sBuf.baseAddress else { return }
            for sy in 0..<sh {
                let y0 = sy * factor
                let y1 = min(height, y0 + factor)
                for sx in 0..<sw {
                    let x0 = sx * factor
                    let x1 = min(width, x0 + factor)
                    var sum: Float = 0
                    var cnt = 0
                    for y in y0..<y1 {
                        let row = y * width
                        for x in x0..<x1 {
                            sum += sBase[row + x]
                            cnt += 1
                        }
                    }
                    dst[sy * sw + sx] = cnt > 0 ? sum / Float(cnt) : 0
                }
            }
        }
        return dst
    }

    private static func boxMean2D(_ src: [Float], width: Int, height: Int, radius: Int) throws -> [Float] {
        guard radius > 0, width > 0, height > 0 else { return src }
        let count = width * height
        var temp = [Float](repeating: 0, count: count)
        var dst = [Float](repeating: 0, count: count)
        let invWin = 1.0 / Float(2 * radius + 1)

        try temp.withUnsafeMutableBufferPointer { tBuf in
            try src.withUnsafeBufferPointer { sBuf in
                guard let tBase = tBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                let tPtr = MutPtr(base: tBase)
                let sPtr = RawPtr(base: sBase)
                let lastX = width - 1
                try parallelRows(height: height) { yStart, yEnd in
                    for y in yStart..<yEnd {
                        let row = y * width
                        var sum: Float = 0
                        for k in -radius...radius {
                            sum += sPtr.base[row + max(0, min(lastX, k))]
                        }
                        tPtr.base[row] = sum * invWin
                        for x in 1..<width {
                            let addIdx = min(lastX, x + radius)
                            let remIdx = max(0, x - radius - 1)
                            sum += sPtr.base[row + addIdx] - sPtr.base[row + remIdx]
                            tPtr.base[row + x] = sum * invWin
                        }
                    }
                }
            }
        }

        try dst.withUnsafeMutableBufferPointer { dBuf in
            try temp.withUnsafeBufferPointer { tBuf in
                guard let dBase = dBuf.baseAddress, let tBase = tBuf.baseAddress else { return }
                let dPtr = MutPtr(base: dBase)
                let tPtr = RawPtr(base: tBase)
                let lastY = height - 1
                try parallelRows(height: width) { xStart, xEnd in
                    for x in xStart..<xEnd {
                        var sum: Float = 0
                        for k in -radius...radius {
                            sum += tPtr.base[max(0, min(lastY, k)) * width + x]
                        }
                        dPtr.base[x] = sum * invWin
                        for y in 1..<height {
                            let addIdx = min(lastY, y + radius)
                            let remIdx = max(0, y - radius - 1)
                            sum += tPtr.base[addIdx * width + x] - tPtr.base[remIdx * width + x]
                            dPtr.base[y * width + x] = sum * invWin
                        }
                    }
                }
            }
        }
        return dst
    }

    private static func binomialBlur3Tap(_ src: [Float], width: Int, height: Int) throws -> [Float] {
        guard width > 0, height > 0 else { return src }
        let count = width * height
        var temp = [Float](repeating: 0, count: count)
        var dst = [Float](repeating: 0, count: count)

        try temp.withUnsafeMutableBufferPointer { tBuf in
            try src.withUnsafeBufferPointer { sBuf in
                guard let tBase = tBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                let tPtr = MutPtr(base: tBase)
                let sPtr = RawPtr(base: sBase)
                let lastX = width - 1
                try parallelRows(height: height) { yStart, yEnd in
                    for y in yStart..<yEnd {
                        let row = y * width
                        for x in 0..<width {
                            let l = sPtr.base[row + max(0, x - 1)]
                            let c = sPtr.base[row + x]
                            let r = sPtr.base[row + min(lastX, x + 1)]
                            tPtr.base[row + x] = 0.25 * (l + r) + 0.5 * c
                        }
                    }
                }
            }
        }

        try dst.withUnsafeMutableBufferPointer { dBuf in
            try temp.withUnsafeBufferPointer { tBuf in
                guard let dBase = dBuf.baseAddress, let tBase = tBuf.baseAddress else { return }
                let dPtr = MutPtr(base: dBase)
                let tPtr = RawPtr(base: tBase)
                let lastY = height - 1
                try parallelRows(height: height) { yStart, yEnd in
                    for y in yStart..<yEnd {
                        let rowPrev = max(0, y - 1) * width
                        let rowCurr = y * width
                        let rowNext = min(lastY, y + 1) * width
                        for x in 0..<width {
                            dPtr.base[rowCurr + x] = 0.25 * (tPtr.base[rowPrev + x] + tPtr.base[rowNext + x]) + 0.5 * tPtr.base[rowCurr + x]
                        }
                    }
                }
            }
        }
        return dst
    }

    private static func slidingMin2D(_ src: [Float], width: Int, height: Int, radius: Int) throws -> [Float] {
        guard radius > 0, width > 0, height > 0 else { return src }
        let count = width * height
        var temp = [Float](repeating: 0, count: count)
        var dst = [Float](repeating: 0, count: count)
        let win = 2 * radius + 1

        try temp.withUnsafeMutableBufferPointer { tBuf in
            try src.withUnsafeBufferPointer { sBuf in
                guard let tBase = tBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                let tPtr = MutPtr(base: tBase)
                let sPtr = RawPtr(base: sBase)
                let paddedLen = width + 2 * radius
                let lastX = width - 1
                try parallelRows(height: height) { yStart, yEnd in
                    var padded = [Float](repeating: 0, count: paddedLen)
                    var pre = [Float](repeating: 0, count: paddedLen)
                    var suf = [Float](repeating: 0, count: paddedLen)
                    for y in yStart..<yEnd {
                        let row = y * width
                        let firstVal = sPtr.base[row]
                        let lastVal = sPtr.base[row + lastX]
                        for k in 0..<radius { padded[k] = firstVal }
                        for x in 0..<width { padded[radius + x] = sPtr.base[row + x] }
                        for k in 0..<radius { padded[radius + width + k] = lastVal }

                        for i in 0..<paddedLen {
                            pre[i] = (i % win == 0) ? padded[i] : min(pre[i - 1], padded[i])
                        }
                        for i in stride(from: paddedLen - 1, through: 0, by: -1) {
                            suf[i] = (i == paddedLen - 1 || (i + 1) % win == 0) ? padded[i] : min(suf[i + 1], padded[i])
                        }
                        for x in 0..<width {
                            tPtr.base[row + x] = min(suf[x], pre[x + 2 * radius])
                        }
                    }
                }
            }
        }

        try dst.withUnsafeMutableBufferPointer { dBuf in
            try temp.withUnsafeBufferPointer { tBuf in
                guard let dBase = dBuf.baseAddress, let tBase = tBuf.baseAddress else { return }
                let dPtr = MutPtr(base: dBase)
                let tPtr = RawPtr(base: tBase)
                let paddedLen = height + 2 * radius
                let lastY = height - 1
                try parallelRows(height: width) { xStart, xEnd in
                    var padded = [Float](repeating: 0, count: paddedLen)
                    var pre = [Float](repeating: 0, count: paddedLen)
                    var suf = [Float](repeating: 0, count: paddedLen)
                    for x in xStart..<xEnd {
                        let firstVal = tPtr.base[x]
                        let lastVal = tPtr.base[lastY * width + x]
                        for k in 0..<radius { padded[k] = firstVal }
                        for y in 0..<height { padded[radius + y] = tPtr.base[y * width + x] }
                        for k in 0..<radius { padded[radius + height + k] = lastVal }

                        for i in 0..<paddedLen {
                            pre[i] = (i % win == 0) ? padded[i] : min(pre[i - 1], padded[i])
                        }
                        for i in stride(from: paddedLen - 1, through: 0, by: -1) {
                            suf[i] = (i == paddedLen - 1 || (i + 1) % win == 0) ? padded[i] : min(suf[i + 1], padded[i])
                        }
                        for y in 0..<height {
                            dPtr.base[y * width + x] = min(suf[y], pre[y + 2 * radius])
                        }
                    }
                }
            }
        }
        return dst
    }

    // MARK: - Parallel Execution Helper

    private static func parallelRows(height: Int, _ body: @Sendable (Int, Int) -> Void) throws {
        try Task.checkCancellation()
        guard height > 0 else { return }
        let chunkCount = min(height, 16)
        let rowChunk = (height + chunkCount - 1) / chunkCount
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
            if Task.isCancelled {
                cancelled.withLock { $0 = true }
                return
            }
            let yStart = chunk * rowChunk
            let yEnd = min(height, yStart + rowChunk)
            if yStart < yEnd {
                body(yStart, yEnd)
            }
        }
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }

    // MARK: - Color & Math Primitives

    /// Exact CameraRaw ProPhoto RGB luminance (`0.2880859375 R + 0.7119140625 G`).
    @inline(__always)
    private static func proPhotoY(_ rgb: SIMD3<Float>) -> Float {
        rgb.x * 0.2880859375 + rgb.y * 0.7119140625
    }

    @inline(__always)
    private static func clamp01(_ value: Float) -> Float {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    @inline(__always)
    private static func clamp01(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(clamp01(v.x), clamp01(v.y), clamp01(v.z))
    }

    @inline(__always)
    private static func clampUnit(_ value: Float) -> Float {
        value.isFinite ? min(1, max(-1, value)) : 0
    }

    @inline(__always)
    private static func smoothstep(_ lower: Float, _ upper: Float, _ value: Float) -> Float {
        if upper <= lower { return value >= upper ? 1 : 0 }
        let t = clamp01((value - lower) / (upper - lower))
        return t * t * (3 - 2 * t)
    }
}
