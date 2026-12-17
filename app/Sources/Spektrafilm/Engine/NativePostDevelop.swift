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
/// adjustments for Lightroom Classic 15.5.1 (CameraRaw 18.5.1 / PV15.4) in Linear ProPhoto RGB
/// with exact ProPhoto 1.8 smooth TRC (`0xed1b14`/`0xed1bd0`) where CameraRaw uses it.
///
/// Non-raw scans use the inverse ACR 3 baseline before white balance and
/// the forward baseline after the color mixer. PV15.4 processing stages:
///  1. White Balance (`cr_stage_white_balance_3`, Robertson neutral and quantized RGB gains)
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
///     (c) ToneCurvePV2012 (`0x958958` sRGB-encoded natural cubic spline + `0xf4d498`)
/// 12. Per-channel R/G/B Point Curves (sRGB-encoded natural cubic spline)
/// 13. Color Grading (`cr_stage_SplitTone`, linear ProPhoto 3x1D LUT with sRGB midpoint)
/// 14. Post-Crop Vignette
/// 15. Output encode (ROMM RGB or Display P3 on Metal GPU)
enum NativePostDevelop {
    struct ToneProxy: Sendable {
        let samples: [Float]
        let width: Int
        let height: Int
    }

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

    // MARK: - Scene Tone Analysis (`0x4e1b5c` / `0x4e3150` / `0x431730` / `0x431a80`)

    struct SceneStats: Sendable {
        let minimumLuminance: Float
        let eps: Float           // min(1/4096, (1/4096)*exp2(-exposureEV)) (0x4ea4ec)
        let midtone: Float       // clamped to [0.09, 0.36] for Contrast2012 (0x9548bc)
        var blackMaxCut: Float   // Exposure-mapped p0.01% / sqrt(2) black clip ceiling (0x4323d0)
        var maxBlack: Float      // Exposure-mapped black threshold from p0.01% and p99.99% (0x431d90)
        var whiteRef: Float      // min(0.50, exp2(whiteRefLog)) for Whites2012 (0x431730)
        var exposureGain: Float  // exp2(d0), the linear portion of Exposure2012
        var exposureShoulderEV: Float // d1, the highlight-shoulder portion of Exposure2012
        let logP0001: Float      // stats + 0x68 (p0.01% of log2(L + eps))
        let logP9999: Float      // stats + 0xa0 (p99.99% of log2(L + eps))
        let logMax: Float        // stats + 0xa8 (max of log2(L + eps))
        let logMean: Float       // stats + 0xb0 (mean of log2(L + eps))
        let midLog: Float        // stats + 0x10 (sRGB-encoded trimmed mean expressed as log2(L + eps), 0x4e3180..0x4e3344)
        let logSkew: Float       // stats + 0xd0 (skewness of log2(L + eps))
        let p01, p99: Float
        let toneProxy: ToneProxy?

        init(
            minimumLuminance: Float = 0x1p-19, eps: Float, midtone: Float, blackMaxCut: Float, maxBlack: Float, whiteRef: Float,
            exposureGain: Float = 1.0, exposureShoulderEV: Float = 0.0,
            logP0001: Float, logP9999: Float, logMax: Float, logMean: Float, midLog: Float, logSkew: Float,
            toneProxy: ToneProxy? = nil, p01: Float = 0, p99: Float = 0
        ) {
            self.minimumLuminance = minimumLuminance
            self.eps = eps
            self.midtone = midtone
            self.blackMaxCut = blackMaxCut
            self.maxBlack = maxBlack
            self.whiteRef = whiteRef
            self.exposureGain = exposureGain
            self.exposureShoulderEV = exposureShoulderEV
            self.logP0001 = logP0001
            self.logP9999 = logP9999
            self.logMax = logMax
            self.logMean = logMean
            self.midLog = midLog
            self.logSkew = logSkew
            self.p01 = p01
            self.p99 = p99
            self.toneProxy = toneProxy
        }

        static let neutral = SceneStats(
            eps: 1.0 / 4096.0,
            midtone: 0.18,
            blackMaxCut: 0.0035,
            maxBlack: 0.25,
            whiteRef: 0.50,
            logP0001: -10.0,
            logP9999: 0.0,
            logMax: 0.0,
            logMean: -3.0,
            midLog: -2.47,
            logSkew: 0.0
        )
    }

    /// Exact CameraRaw 18.5.1 (`0x4e1b5c` + `0x4e3150..0x4e3904` + `0x431730` + `0x431a80`)
    /// log2 linear luminance analyzer (`L = 0.30*R + 0.59*G + 0.11*B`, `eps = min(1/4096, (1/4096)*exp2(-exposureEV))`).
    static func analyzeScene(_ image: RGBImage, params: Params) -> SceneStats {
        guard params.needsSceneStats else { return .neutral }
        let width = image.width
        let height = image.height
        let pixelCount = width * height
        guard pixelCount > 0 else { return .neutral }

        let baseEps = 1.0 / 4096.0
        let epsD = params.exposureEV > 0 ? min(baseEps, baseEps * exp2(Double(-params.exposureEV))) : baseEps
        let eps = Float(epsD)

        // Measure the same log-luminance pyramid level as the local tone map.
        var (samples, w, h) = logLuminanceProxy(image: image, params: params, eps: eps)
        let toneProxy = ToneProxy(samples: samples, width: w, height: h)
        while max(w, h) > 127 { (samples, w, h) = reducePyramid(samples, w: w, h: h) }
        let logs = filteredLogSamples(samples, eps: eps)
        let n = logs.count
        let bounds = toneBounds(logs, eps: eps)
        let logP0001 = Double(bounds.low)
        let logP9999 = Double(bounds.high)
        let logP01 = logs[n / 100]
        let logP99 = logs[n * 99 / 100]
        let logMax = Double(logs[n - 1])
        let midLog = bounds.mid
        let midLin = max(0, exp2(midLog) - epsD)

        // Keep the original log samples for moments, without a float exp/log round trip.
        let logMean = logs.reduce(0.0) { $0 + Double($1) } / Double(n)
        var m2 = 0.0
        var m3 = 0.0
        for value in logs {
            let d = Double(value) - logMean
            m2 += d * d
            m3 += d * d * d
        }
        let variance = m2 / Double(n)
        let logSkew = variance > 1e-12 ? (m3 / Double(n)) / pow(variance, 1.5) : 0.0

        let levels = exposureLevels(params, low: logP0001, high: logP9999,
                                    p01: Double(logP01), p99: Double(logP99))
        return SceneStats(
            minimumLuminance: min(0x1p-16, max(0x1p-120, exp2f(-19 - params.exposureEV))),
            eps: eps,
            midtone: Float(min(0.36, max(0.09, midLin))),
            blackMaxCut: levels.cut,
            maxBlack: levels.black,
            whiteRef: levels.white,
            exposureGain: levels.gain,
            exposureShoulderEV: levels.shoulder,
            logP0001: Float(logP0001),
            logP9999: Float(logP9999),
            logMax: Float(logMax),
            logMean: Float(logMean),
            midLog: Float(midLog),
            logSkew: Float(logSkew),
            toneProxy: toneProxy, p01: logP01, p99: logP99
        )
    }

    // Whites changes the exposure split, but never the underlying histogram or tone field.
    static func adjustingWhites(_ stats: SceneStats, params: Params) -> SceneStats {
        let levels = exposureLevels(params, low: Double(stats.logP0001), high: Double(stats.logP9999),
                                    p01: Double(stats.p01), p99: Double(stats.p99))
        var adjusted = stats
        adjusted.blackMaxCut = levels.cut
        adjusted.maxBlack = levels.black
        adjusted.whiteRef = levels.white
        adjusted.exposureGain = levels.gain
        adjusted.exposureShoulderEV = levels.shoulder
        return adjusted
    }

    private static func exposureLevels(_ params: Params, low logP0001: Double, high logP9999: Double,
                                       p01 logP01: Double, p99 logP99: Double)
        -> (cut: Float, black: Float, white: Float, gain: Float, shoulder: Float) {
        // Exact 0x432770 exposure split. Positive Whites transfers up to 2*Whites
        // stops from the shoulder into the linear exposure component.
        var d0 = Double(params.exposureEV)
        var d1 = 0.0
        if d0 > 0 {
            d0 = min(d0, max(0.0, -logP9999 - 1.0))
            d1 = max(0.0, Double(params.exposureEV) - d0)
        }
        let whitesStops = 2.0 * Double(params.whites)
        if whitesStops > 0 {
            let transfer = min(d1, whitesStops)
            d1 -= transfer
            d0 += transfer
        } else if whitesStops < 0 {
            let transfer = max(0, min(d0, -whitesStops))
            d0 -= transfer
            d1 += transfer
        }
        let exposureGain = exp2(d0)

        // Exact 0x431730..0x4318d8 whiteRef:
        // whiteRefLog = max(p99% - clamp((p99% - p1%)/5, 0, 1), p1% + 0.75*(p99% - p1%))
        // whiteRef = min(0.5, exposureMapped(exp2(whiteRefLog)))
        let deltaW = logP99 - logP01
        let whiteRefLog = max(logP99 - min(1.0, max(0.0, deltaW / 5.0)), logP01 + 0.75 * deltaW)
        let whiteRefLin = min(1.0, max(0.0, exp2(whiteRefLog) * exposureGain))
        let whiteRef = Float(min(0.50, max(0.000001, exposureShoulderScalar(Float(whiteRefLin), ev: Float(d1)))))

        // Exact 0x4323d0 uses the p0.01% statistic and the same exposure map.
        func exposureMapped(_ x: Double) -> Double {
            let v = min(1.0, max(0.0, x * exposureGain))
            return Double(exposureShoulderScalar(Float(v), ev: Float(d1)))
        }
        let blackMaxCut = Float(min(0.5, max(0.0, exposureMapped(exp2(logP0001) / 1.4142135623730951))))
        let maxBlackLog = min(logP0001 + 2.0, logP0001 + 0.5 * (logP9999 - logP0001))
        let maxBlack = Float(min(0.90, max(0.0625, exposureMapped(exp2(maxBlackLog)))))

        return (blackMaxCut, maxBlack, whiteRef, Float(exposureGain), Float(d1))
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
        let inverseShoulder: [Float]?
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
            self.inverseShoulder = params.exposureEV < 0
                ? NativePostDevelop.makeInverseShoulder(ev: min(1, -params.exposureEV)) : nil
            self.blacks = params.blacks != 0
                ? NativePostDevelop.makeBlacksLinearLUT(params.blacks, stats: stats)
                : nil
            self.contrast = params.contrast != 0
                ? NativePostDevelop.makeContrastLinearLUT(params.contrast, midtone: stats.midtone)
                : nil
            // Exact CameraRaw 0x952d90 / 0x953a60 / 0x953b4c / 0xf4d498:
            // Parametric and point curves use distinct transfer functions.
            self.parametric = params.parametricActive
                ? NativePostDevelop.makeParametricPro18LUT(parametric: params.parametric, splits: params.splits)
                : nil
            self.pointCurve = params.pointCurveActive
                ? NativePostDevelop.makePointCurveLUT(params.curves[0])
                : nil
            if params.channelCurvesActive {
                self.redCurve = NativePostDevelop.makePointCurveLUT(params.curves[1])
                self.greenCurve = NativePostDevelop.makePointCurveLUT(params.curves[2])
                self.blueCurve = NativePostDevelop.makePointCurveLUT(params.curves[3])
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
        let usesBaselineTone: Bool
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
            let (wb, headroom) = wbOn
                ? NativePostDevelop.whiteBalance(kelvin: targetKelvin, tintDNG: targetTintDNG)
                : (matrix_identity_float3x3, Float(0))
            self.wbMatrix = wb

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

            let ev = min(10, max(-10, n("Exposure2012"))) + headroom
            self.exposureEV = ev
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
            self.needsSceneStats = exposureActive || highlights != 0 || shadows != 0 || contrast != 0 || whites > 0 || blacks < 0
            self.usesBaselineTone = wbOn || calOn || exposureActive || spatial || whites != 0
                || blacks != 0 || saturation != 0 || hslStageActive || bw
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

    private static func whiteBalance(kelvin: Double, tintDNG: Double) -> (simd_float3x3, Float) {
        let rgbToXYZ = simd_double3x3(rows: [
            SIMD3(0.7976748465, 0.1351917082, 0.0313534088),
            SIMD3(0.2880402025, 0.7118741325, 0.0000856651),
            SIMD3(0.0000000000, 0.0000000000, 0.8252100000)
        ])
        let xyzToRGB = rgbToXYZ.inverse

        let (xSrc, ySrc) = robertsonXY(kelvin: kelvin, tintDNG: tintDNG)
        let zSrc = max(0.01, 1.0 - xSrc - ySrc)
        let srcXYZ = SIMD3<Double>(xSrc / ySrc, 1.0, zSrc / ySrc)

        // Non-raw WB quantizes reciprocal neutral gains at 12 fractional bits.
        // Reserve headroom before the tone map and restore it through exposure.
        let neutral = xyzToRGB * srcXYZ
        let peak = max(neutral.x, neutral.y, neutral.z)
        func gain(_ channel: Double) -> Float {
            let fixed = (4096 * peak / max(channel, 1e-12)).rounded()
            return Float(min(65535, fixed) / 4096)
        }
        let gains = SIMD3(gain(neutral.x), gain(neutral.y), gain(neutral.z))
        let scale = max(gains.x, gains.y, gains.z)
        // DNG SetWhiteXY scales the camera-to-PCS transform by the largest
        // neutral component. The quantized gains set exposure headroom only.
        let bradford = simd_double3x3(rows: [
            SIMD3(0.8951, 0.2664, -0.1614),
            SIMD3(-0.7502, 1.7135, 0.0367),
            SIMD3(0.0389, -0.0685, 1.0296)
        ])
        let d50: SIMD3<Double> = rgbToXYZ * SIMD3<Double>(repeating: 1)
        let coneRatio: SIMD3<Double> = (bradford * d50) / (bradford * srcXYZ)
        let adaptation: simd_double3x3 = bradford.inverse * simd_double3x3(diagonal: coneRatio) * bradford
        let wb: simd_double3x3 = xyzToRGB * adaptation * rgbToXYZ
        let transform: simd_double3x3 = wb * (peak / Double(scale))
        let matrix = simd_float3x3(columns: (
            SIMD3<Float>(transform.columns.0), SIMD3<Float>(transform.columns.1), SIMD3<Float>(transform.columns.2)
        ))
        return (matrix, log2f(scale))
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
        if params.usesBaselineTone {
            lin = applyRGBTone(lin, lut: BaselineTone.inverse, s0: 0, sqrtIndexed: false)
        }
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
        let ref = Double(min(0.50, max(0.01, whiteRef)))
        let w = Double(min(1.0, max(0.0, whites)))
        // Exact CameraRaw 0x431730..0x4318d8:
        // t = pow(whites, sqrt(2.0)), whiteClip = exp2(t * log2(whiteRef)), invWhiteClip2 = 1 / whiteClip^2
        let whiteClip = exp2(pow(w, 1.4142135623730951) * log2(ref))
        return Float(1.0 / max(1e-6, whiteClip * whiteClip))
    }

    /// CameraRaw's segmented exposure shoulder (`0x955d24..0x956300`).
    @inline(__always)
    private static func exposureShoulderScalar(_ x: Float, ev: Float) -> Float {
        guard ev > 1e-7 else { return x }
        var y = powf(clamp01(x), 1.0 / 2.2)
        let base = powf(2.0, 1.0 / 2.2)
        var remaining = ev
        for _ in 0..<4 {
            let segment = min(remaining, 2.0)
            if segment <= 1e-7 { break }
            let gain = powf(base, segment)
            let endSlope = max(0.1, 1.0 / (1.0 + 12.0 * (gain - 1.0)))
            let knee = 0.5 / gain
            if y < knee {
                y *= gain
            } else {
                let span = 1.0 - knee
                let t = clamp01((y - knee) / span)
                let omt = 1.0 - t
                y = (0.5 * (1.0 + 2.0 * t) + t * span * gain) * omt * omt
                    + ((3.0 - 2.0 * t) - omt * span * endSlope) * t * t
            }
            remaining -= segment
        }
        return powf(clamp01(y), 2.2)
    }

    // The first stop of negative exposure inverts the positive shoulder.
    // Invert the monotonic samples once per frame, outside the pixel loop.
    private static func makeInverseShoulder(ev: Float) -> [Float] {
        let n = linearLUTSize
        let scale = Float(n)
        let forward = (0...n).map { exposureShoulderScalar(Float($0) / scale, ev: ev) }
        var inverse = [Float](repeating: 0, count: n + 1)
        var j = 0
        for i in 1..<n {
            let target = Float(i) / scale
            while j < n - 1 && forward[j + 1] < target { j += 1 }
            let t = (target - forward[j]) / (forward[j + 1] - forward[j])
            inverse[i] = (Float(j) + t) / scale
        }
        inverse[n] = 1
        return inverse
    }

    /// Exact CameraRaw `0x955cd8` hue-preserving clip to `1.0` on sorted `(lo, mid, hi)`.
    @inline(__always)
    private static func applyOrderedEndpointMapClipped(_ rgb: SIMD3<Float>, _ mapScalar: (Float) -> Float) -> SIMD3<Float> {
        let r = max(0, rgb.x), g = max(0, rgb.y), b = max(0, rgb.z)
        let hi = max(r, max(g, b))
        let lo = min(r, min(g, b))
        let delta = hi - lo
        if delta <= 1e-7 {
            return SIMD3(repeating: clamp01(mapScalar(hi)))
        }
        let mid = r + g + b - hi - lo
        let t = (mid - lo) / delta
        var hiNew = mapScalar(hi)
        var loNew = mapScalar(lo)
        if hiNew > 1.0 {
            hiNew = 1.0
            loNew = min(loNew, 1.0)
        }
        hiNew = max(0, hiNew)
        loNew = max(0, loNew)
        let midNew = loNew + t * (hiNew - loNew)

        if r >= g && g >= b { return SIMD3(hiNew, midNew, loNew) }
        if g > r && r >= b { return SIMD3(midNew, hiNew, loNew) }
        if g >= b && b > r { return SIMD3(loNew, hiNew, midNew) }
        if b > g && g > r { return SIMD3(loNew, midNew, hiNew) }
        if b > r && r >= g { return SIMD3(midNew, loNew, hiNew) }
        return SIMD3(hiNew, loNew, midNew)
    }

    @inline(__always)
    private static func applyExposureWhitesBlacks(
        _ input: SIMD3<Float>,
        params: Params,
        stats: SceneStats,
        frameLUTs: FrameLUTs
    ) -> SIMD3<Float> {
        var lin = simd_max(input, .zero)

        // 5a. Linear portion of Exposure2012. The exact shoulder follows Whites.
        if let inverse = frameLUTs.inverseShoulder {
            lin *= exp2f(min(0, params.exposureEV + 1))
            lin = applyRGBTone(lin, lut: inverse, s0: 0, sqrtIndexed: false)
        } else {
            lin *= stats.exposureGain
        }

        // 5b. Exact CameraRaw `Whites2012` (`0xf41b04..0xf41c94` + `0x955cd8` for > 0, `0x435e50` + `0x955c30` for < 0)
        if params.whites > 1e-5 {
            let invW2 = whitesClipW2(whites: params.whites, whiteRef: stats.whiteRef)
            let s3: Float = max(1.0, exp2f(stats.exposureShoulderEV))
            let invS3: Float = 1.0 / s3
            lin = applyOrderedEndpointMapClipped(lin) { x in
                if x <= 0 { return 0 }
                let u = x * s3
                return ((u / (u + 1.0)) * (1.0 + u * invW2)) * invS3
            }
        } else if params.whites < -1e-5 {
            // Exact 0x435e50: g = pow(sqrt(3), -2*whites) = pow(3, -whites), saturation-preserving 0x955c30
            let g = powf(3.0, -params.whites)
            lin = applyOrderedEndpointMap(lin) { whitesReduceScalar($0, g: g) }
        }

        if stats.exposureShoulderEV > 1e-7 {
            lin = applyOrderedEndpointMapClipped(lin) {
                exposureShoulderScalar($0, ev: stats.exposureShoulderEV)
            }
        }

        // 5c. Blacks2012 (`0x431a80` / `0x4323d0` / `0x436240` / `0x436280` / `0x431584`)
        if let bLUT = frameLUTs.blacks {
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

    // MARK: - Exact Linear & ProPhoto 1.8 LUT Builders (4097-entry)

    // RGB MapParamToFlare (0x431efc). The first quarter is linear. Above
    // the knot, the two endpoint tangents locate the quadratic control point.
    private static func blackCut(_ amount: Double, limit: Double) -> Double {
        let knot = 0.25, flare = 0.005
        let slope = flare / knot
        if amount <= knot { return slope * amount }
        let rise = limit - flare
        let secant = rise / (1 - knot)
        guard secant > slope else { return flare + secant * (amount - knot) }
        let endSlope = 1.5 * tan(2 * atan(secant) - atan(slope))
        let epsilon = 1e-8
        let intersection = (knot * slope + rise - endSlope + epsilon) / (slope - endSlope + epsilon)
        let x = min(1 - 1e-6, max(knot + epsilon, intersection))
        let y = flare + slope * (x - knot)
        let a = knot - 2 * x + 1
        let b = 2 * (x - knot)
        // Rationalized positive root, including the linear case a == 0.
        let t = min(1, 2 * (amount - knot) / (b + sqrt(max(0, b * b + 4 * a * (amount - knot)))))
        let u = 1 - t
        return u * u * flare + 2 * u * t * y + t * t * limit
    }

    /// Exact CameraRaw `0x431a80` + `0x431efc` + `0x4323d0` + `0x436240` (linear black clip `d10`)
    /// + `0x436280` (quadratic Bezier toe on `d11 = max(0, cut - d10)` with `p0x = d11 * kToe`)
    /// & `0x431584` (Blacks > 0 lift) evaluated directly in Linear ProPhoto RGB.
    static func makeBlacksLinearLUT(_ blacks: Float, stats: SceneStats) -> [Float] {
        let n = linearLUTSize
        var lut = [Float](repeating: 0, count: n + 1)

        if blacks < 0 {
            let d8 = Double(min(1.0, max(0.0, -blacks)))
            let maxBlack = Double(min(0.90, max(0.0625, stats.maxBlack)))
            let cut = blackCut(d8, limit: maxBlack)

            // Exact 0x4323d0..0x43256c split:
            // d10 = min(cut, blackMaxCut) -> pure linear subtraction 0x436240
            // d11 = max(0, cut - d10)           -> quadratic Bezier toe 0x436280 with p0x = d11 * clamp(2*d8, 0, 0.5)
            let d10 = min(cut, Double(stats.blackMaxCut))
            let d11 = max(0.0, cut - d10)
            let invOneMinusD10 = 1.0 / max(1e-6, 1.0 - d10)

            let kToe = min(0.5, 2.0 * d8)
            let p0x = d11 * kToe
            let p1x = d11
            let p2x = d11 + 0.5 * (1.0 - d11)
            let p2y = 0.5
            let slope11 = 1.0 / max(1e-6, 1.0 - d11)

            for i in 0...n {
                let u = Double(i) / Double(n)
                let x0 = u * u
                // Step 1: exact 0x436240 linear black subtraction
                let x = d10 > 1e-9 ? min(1.0, max(0.0, (x0 - d10) * invOneMinusD10)) : x0
                if d11 <= 1e-9 {
                    lut[i] = Float(x)
                } else if x <= p0x {
                    lut[i] = 0
                } else if x >= p2x {
                    lut[i] = Float(min(1.0, max(0.0, (x - d11) * slope11)))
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
                    lut[i] = Float(min(1.0, max(0.0, t * t * p2y)))
                }
            }
            lut[n] = 1.0
        } else {
            // Exact CameraRaw 0x431584 black lift (`frac = 0.25 * lift`) in Linear ProPhoto
            let lift = Double(min(1.0, max(0.0, blacks)))
            let frac = 0.25 * lift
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

    /// Exact Adobe Camera Raw `ParametricCurve` (`0x94e660` + `0x94edcc`) in ProPhoto 1.8 (`0xed1aa0`) space
    /// for `cr_stage_rgb_tone` (`0x953a60` -> `0xf4d498`).
    static func makeParametricPro18LUT(parametric: [Double], splits: [Double]) -> [Float] {
        let curve = PostDevelopSettings.ParametricCurve(
            shadows: parametric[0], darks: parametric[1], lights: parametric[2], highlights: parametric[3],
            shadowSplit: splits[0], midtoneSplit: splits[1], highlightSplit: splits[2]
        )
        let n = linearLUTSize
        var lut = [Float](repeating: 0, count: n + 1)
        for i in 0...n {
            let enc = Double(i) / Double(n)
            lut[i] = Float(min(1.0, max(0.0, curve.evaluateEncoded(enc))))
        }
        return lut
    }

    /// Exact Adobe Camera Raw `ToneCurvePV2012` (`0x958958` + `0x953b4c` -> `0xf4d498`):
    /// Natural cubic spline evaluated in sRGB-encoded ProPhoto coordinates.
    static func makePointCurveLUT(_ points: [Int]) -> [Float] {
        let spline = PostDevelopSettings.NaturalCubicSpline(points: points)
        let n = linearLUTSize
        var lut = [Float](repeating: 0, count: n + 1)
        for i in 0...n {
            let enc = Double(i) / Double(n)
            lut[i] = Float(min(1.0, max(0.0, spline.evaluate(enc))))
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

    @inline(__always)
    static func lookupUniform4096(_ table: [Float], _ x: Float) -> Float {
        if x <= 0 { return table[0] }
        if x >= 1 { return table[linearLUTSize] }
        let scaled = x * linearLUTSizeF
        let i = min(linearLUTSize - 1, Int(scaled))
        return table[i] + (table[i + 1] - table[i]) * (scaled - Float(i))
    }

    // MARK: - Stage 11: Exact `cr_stage_rgb_tone` (`0xf4cec8` Linear Contrast + `0xf4d498`/`0xf4d71c`/`0xf4d864` ProPhoto 1.8 Curves)

    /// Exact CameraRaw `0xf4d498` RGB tone kernel (parametrized by LUT lookup so Linear Contrast uses `sqrt`-indexed
    /// LUT and the baseline, parametric and point curves use uniform LUTs):
    /// - `s0 = 0` (`CurveRefineSaturation = 100`, Contrast2012, ParametricCurve): exact `0xf4d71c` MMHG cubic endpoint map.
    /// - `s0 = 1` (`CurveRefineSaturation = 0`): exact `0xf4d864` per-channel LUT + Rec.601 luma shift + gamut clamp.
    /// - `0 < s0 < 1`: exact linear interpolation `lerp(branchMMHG, branchLuma, s0)`.
    @inline(__always)
    private static func applyRGBTone(
        _ input: SIMD3<Float>,
        lut: [Float],
        s0: Float,
        sqrtIndexed: Bool
    ) -> SIMD3<Float> {
        @inline(__always) func sample(_ v: Float) -> Float {
            sqrtIndexed ? lookupLinear4096(lut, v) : lookupUniform4096(lut, v)
        }
        let rgb = clamp01(input)

        // Branch 1 (`0xf4d71c` / `0xf4cec8`): cubic MMHG endpoint curve preserving hue & saturation
        var branch1 = rgb
        if s0 < 0.9999 {
            let r = rgb.x, g = rgb.y, b = rgb.z
            let hi = max(r, max(g, b))
            let lo = min(r, min(g, b))
            let delta = hi - lo
            if delta <= 1e-7 {
                branch1 = SIMD3(repeating: sample(hi))
            } else {
                let mid = r + g + b - hi - lo
                let t = (mid - lo) / delta
                let omt = 1.0 - t
                let mHi = hi + 0.5 * t * t * (mid - hi)
                let mLo = lo + 0.5 * omt * omt * (mid - lo)

                let mHiNew = sample(mHi)
                let mLoNew = sample(mLo)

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
        let curved = SIMD3(sample(rgb.x), sample(rgb.y), sample(rgb.z))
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
        // Solve the natural spline over five periods before limiting slopes.
        // This keeps the red/magenta seam away from both boundary conditions.
        let xExt = (-2...2).flatMap { cycle in xs.map { $0 + Double(cycle) * 360 } }
        let yExt = Array(repeating: ys, count: 5).flatMap { $0 }
        let m = xExt.count
        let h = (0..<(m - 1)).map { xExt[$0 + 1] - xExt[$0] }
        let d = (0..<(m - 1)).map { (yExt[$0 + 1] - yExt[$0]) / h[$0] }
        var upper = [Double](repeating: 0, count: m)
        var tang = [Double](repeating: 0, count: m)
        upper[0] = 0.5
        tang[0] = 1.5 * d[0]
        for i in 1..<m {
            let last = i == m - 1
            let lower = last ? 0.5 : 0.5 * h[i] / (h[i - 1] + h[i])
            let rhs = last ? 1.5 * d[i - 1] : 3 * (lower * d[i - 1] + (0.5 - lower) * d[i])
            let pivot = 1 - lower * upper[i - 1]
            upper[i] = (0.5 - lower) / pivot
            tang[i] = (rhs - lower * tang[i - 1]) / pivot
        }
        for i in stride(from: m - 2, through: 0, by: -1) {
            tang[i] -= upper[i] * tang[i + 1]
        }
        for i in d.indices {
            if tang[i] * d[i] <= 0 { tang[i] = 0 }
            if tang[i + 1] * d[i] <= 0 { tang[i + 1] = 0 }
            let magnitude = hypot(tang[i], tang[i + 1])
            if magnitude > 3 * abs(d[i]) {
                let scale = 3 * abs(d[i]) / magnitude
                tang[i] *= scale
                tang[i + 1] *= scale
            }
        }

        var out = [Float](repeating: 0, count: 361)
        for deg in 0...360 {
            let x = Double(deg)
            var seg = 2 * xs.count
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

        func scaledWheel(_ wheel: GradeWheel) -> SIMD3<Double> {
            let raw = adobeWheelRGB(hueDeg: Double(wheel.hue), sat01: 1.0, lo: -1.0, hi: 1.0, invert: false)
            // 0x8f41e8 and 0x8f422c scale the wheel components directly.
            return raw * Double(wheel.sat)
        }
        let mColor = scaledWheel(grades[1])
        let gColor = scaledWheel(grades[3])

        let bal = min(1.0, max(-1.0, Double(-balance)))
        let balDamp = 1.0 - abs(bal) * 0.85
        var sLum = Double(grades[0].lum)
        if sLum > 0 { sLum *= 0.70 * (bal < 0 ? balDamp : 1.0) }
        var hLum = Double(grades[2].lum)
        if hLum < 0 { hLum *= 0.70 * (bal > 0 ? balDamp : 1.0) }
        let mLum = Double(grades[1].lum)
        let gLum = Double(grades[3].lum)

        // Color grading uses the same perceptual midpoint as the point curve.
        let pivotLin = PostDevelopSettings.curveDecode(0.5 + 0.4 * bal)
        let kBal = (1.0 - pivotLin) / max(1e-6, pivotLin)
        let blendWarp = rational(Double(blending), 3.0 / 7.0)
        let mid50Lin = PostDevelopSettings.curveDecode(0.5)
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

        if params.usesBaselineTone {
            lin = applyRGBTone(lin, lut: BaselineTone.forward, s0: 0, sqrtIndexed: false)
        }

        // Stage 11a: Contrast2012 (0x9548bc + 0xf4cec8 MMHG in Linear ProPhoto)
        if let cLUT = frameLUTs.contrast {
            lin = applyRGBTone(lin, lut: cLUT, s0: 0, sqrtIndexed: true)
        }

        if let pLUT = frameLUTs.parametric {
            let value = SIMD3(luts.encodePro18(lin.x), luts.encodePro18(lin.y), luts.encodePro18(lin.z))
            let enc = applyRGBTone(value, lut: pLUT, s0: 0, sqrtIndexed: false)
            lin = SIMD3(luts.decodePro18(enc.x), luts.decodePro18(enc.y), luts.decodePro18(enc.z))
        }
        if frameLUTs.pointCurve != nil || frameLUTs.redCurve != nil {
            func encode(_ x: Float) -> Float { Float(PostDevelopSettings.curveEncode(Double(x))) }
            func decode(_ y: Float) -> Float { Float(PostDevelopSettings.curveDecode(Double(y))) }
            var enc = SIMD3(encode(lin.x), encode(lin.y), encode(lin.z))
            if let ptLUT = frameLUTs.pointCurve {
                enc = applyRGBTone(enc, lut: ptLUT, s0: 1 - params.curveRefineSat, sqrtIndexed: false)
            }
            if let rLUT = frameLUTs.redCurve, let gLUT = frameLUTs.greenCurve, let bLUT = frameLUTs.blueCurve {
                enc = SIMD3(lookupUniform4096(rLUT, enc.x), lookupUniform4096(gLUT, enc.y),
                            lookupUniform4096(bLUT, enc.z))
            }
            lin = SIMD3(decode(enc.x), decode(enc.y), decode(enc.z))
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
                            lin = applyExposureWhitesBlacks(lin, params: params, stats: stats, frameLUTs: frameLUTs)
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

        // Stage 4: Highlights2012 & Shadows2012 (`cr_stage_tone_map`, PV15.4 Fast Local Laplacian + `0x945ea8` + `0xf42850`/`0xf430c0`)
        if params.highlights != 0 || params.shadows != 0 {
            let field = computeToneMapField(workLin: workLin, width: width, height: height, stats: stats)
            try workLin.withUnsafeMutableBufferPointer { wBuf in
                guard let wBase = wBuf.baseAddress else { return }
                let wPtr = MutPtr(base: wBase)
                try parallelRows(height: height) { yStart, yEnd in
                    for y in yStart..<yEnd {
                        for x in 0..<width {
                            let idx = y * width + x
                            let p = idx * 3
                            let rgb = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                            let mapped = applyToneMapPixelLinear(
                                rgb, x: x, y: y, width: width, height: height,
                                field: field, highlights: params.highlights, shadows: params.shadows
                            )
                            wPtr.base[p] = mapped.x
                            wPtr.base[p + 1] = mapped.y
                            wPtr.base[p + 2] = mapped.z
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
                        lin = applyExposureWhitesBlacks(lin, params: params, stats: stats, frameLUTs: frameLUTs)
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

    // MARK: - Stage 4: Exact PV15.4 `cr_stage_tone_map` (Fast Local Laplacian `0x517ed8`/`0x5194c4` + `0x93eb60` + `0x945ea8` + `0xf42850`/`0xf430c0`)

    struct ToneMapField: Sendable {
        let width: Int
        let height: Int
        /// Packed `(s11 = baseMap - logL, logL)` at proxy resolution for edge-preserving joint-bilateral upsampling
        /// (directly uploadable to Metal `.rg32Float` for 100% CPU/GPU parity).
        let packedRG: [SIMD2<Float>]
        let minimumLuminance: Float
        let eps: Float
        let logEps: Float
        let invRangeSigma2: Float
        let mid: Float
        let rampLoSlope: Float
        let rampLoInt: Float
        let rampHiSlope: Float
        let rampHiInt: Float
        let midShift: Float
        let rangeW: Float

        @inline(__always)
        func evalDelta(logL: Float, x: Int, y: Int, fullW: Int, fullH: Int) -> Float {
            if width == 1 && height == 1 { return packedRG[0].x }
            let fx = (Float(x) + 0.5) * Float(width) / Float(max(1, fullW)) - 0.5
            let fy = (Float(y) + 0.5) * Float(height) / Float(max(1, fullH)) - 0.5
            let x0 = max(0, min(width - 1, Int(floorf(fx))))
            let y0 = max(0, min(height - 1, Int(floorf(fy))))
            let x1 = min(width - 1, x0 + 1)
            let y1 = min(height - 1, y0 + 1)
            let tx = max(0, min(1, fx - Float(x0)))
            let ty = max(0, min(1, fy - Float(y0)))

            let s00 = packedRG[y0 * width + x0]
            let s10 = packedRG[y0 * width + x1]
            let s01 = packedRG[y1 * width + x0]
            let s11 = packedRG[y1 * width + x1]

            let d00 = logL - s00.y
            let d10 = logL - s10.y
            let d01 = logL - s01.y
            let d11 = logL - s11.y

            let w00 = (1.0 - tx) * (1.0 - ty) * expf(-d00 * d00 * invRangeSigma2)
            let w10 = tx * (1.0 - ty) * expf(-d10 * d10 * invRangeSigma2)
            let w01 = (1.0 - tx) * ty * expf(-d01 * d01 * invRangeSigma2)
            let w11 = tx * ty * expf(-d11 * d11 * invRangeSigma2)
            let wSum = w00 + w10 + w01 + w11
            if wSum > 1e-7 {
                return (w00 * s00.x + w10 * s10.x + w01 * s01.x + w11 * s11.x) / wSum
            }
            let top = s00.x + (s10.x - s00.x) * tx
            let bot = s01.x + (s11.x - s01.x) * tx
            return top + (bot - top) * ty
        }
    }

    // GP-Reduce and Expand use edge_repeat. Keep the complete Gaussian
    // support, clamping source addresses only after calculating the weights.
    static func resamplePyramid(_ source: [Float], sw: Int, sh: Int, tw: Int, th: Int) -> [Float] {
        func taps(from count: Int, to target: Int) -> [[(Int, Float)]] {
            let scale = Double(count) / Double(target)
            let radius = max(1.0, scale)
            return (0..<target).map { i in
                let center = (Double(i) + 0.5) * scale - 0.5
                let start = Int(floor(center - 2 * radius)) + 1
                let end = Int(ceil(center + 2 * radius))
                let weights = (start..<end).map { j in
                    let x = (Double(j) - center) / radius
                    return exp(-2 * x * x)
                }
                let sum = weights.reduce(0, +)
                return weights.enumerated().map { offset, weight in
                    (min(count - 1, max(0, start + offset)), Float(weight / sum))
                }
            }
        }
        var rows = source
        if sw != tw {
            let horizontal = taps(from: sw, to: tw)
            rows = [Float](repeating: 0, count: tw * sh)
            for y in 0..<sh {
                for x in 0..<tw {
                    var sum: Float = 0
                    for (i, weight) in horizontal[x] { sum += weight * source[y * sw + i] }
                    rows[y * tw + x] = sum
                }
            }
        }
        guard sh != th else { return rows }
        let vertical = taps(from: sh, to: th)
        var result = [Float](repeating: 0, count: tw * th)
        for y in 0..<th {
            for (i, weight) in vertical[y] {
                for x in 0..<tw { result[y * tw + x] += weight * rows[i * tw + x] }
            }
        }
        return result
    }

    private static func reducePyramid(_ src: [Float], w: Int, h: Int) -> ([Float], Int, Int) {
        let dw = (w + 1) / 2, dh = (h + 1) / 2
        return (resamplePyramid(src, sw: w, sh: h, tw: dw, th: dh), dw, dh)
    }

    /// Exact CameraRaw 18.5.1 `0x93eb60` piecewise-linear `sigma_lin(range)` + `log2(eps + sigma_lin)`.
    private static func cameraRawToneMapSigma(range: Float, eps: Float) -> Float {
        let xs: [Float] = [2.0, 3.5, 5.0, 6.5, 12.0, 14.0]
        let ys: [Float] = [1.4, 1.6, 2.3, 2.5, 2.5, 2.0]
        let sigmaLin: Float
        if range <= xs[0] {
            sigmaLin = ys[0]
        } else if range >= xs[xs.count - 1] {
            sigmaLin = ys[ys.count - 1]
        } else {
            var res = ys[0]
            for i in 0..<(xs.count - 1) {
                if range <= xs[i + 1] {
                    let t = (range - xs[i]) / (xs[i + 1] - xs[i])
                    res = ys[i] + (ys[i + 1] - ys[i]) * t
                    break
                }
            }
            sigmaLin = res
        }
        return log2f(eps + sigmaLin)
    }

    // The statistics routine at 0x4e3180 uses the sRGB transfer functions
    // at 0xed19a0 / 0xed1a28 for both the original and collapsed pyramid.
    static func toneBounds(_ sortedLogs: [Float], eps: Float) -> (low: Float, high: Float, mid: Double) {
        let count = sortedLogs.count
        let first = count / 10_000
        let last = count * 9_999 / 10_000
        let low = sortedLogs[first], high = sortedLogs[last]
        guard high > low else { return (low, high, Double(low)) }
        let minimum = max(0, exp2(Double(low)) - Double(eps))
        let maximum = max(0, exp2(Double(high)) - Double(eps))
        let span = maximum - minimum
        guard span > 0 else { return (low, high, Double(low)) }
        var sum = 0.0
        for logValue in sortedLogs[first...last] {
            let linear = max(0, exp2(Double(logValue)) - Double(eps))
            sum += PostDevelopSettings.curveEncode((linear - minimum) / span)
        }
        let average = sum / Double(last - first + 1)
        let midpoint = minimum + span * PostDevelopSettings.curveDecode(average)
        return (low, high, log2(midpoint + Double(eps)))
    }

    private static func filteredLogSamples(_ samples: [Float], eps: Float) -> [Float] {
        let sortedBase = samples.sorted()
        let rawCount = sortedBase.count
        let rawP01 = sortedBase[min(rawCount - 1, Int(floor(Double(rawCount) * 0.01)))]
        let rawP99 = sortedBase[min(rawCount - 1, Int(floor(Double(rawCount) * 0.99)))]
        let floorValue = log2f(eps) + 1.0
        let duplicateThreshold = max(rawP99 - 0.5, 0.5 * (rawP01 + rawP99))
        var filteredBase = [Float]()
        filteredBase.reserveCapacity(rawCount)
        for value in sortedBase where value >= floorValue {
            if let previous = filteredBase.last, value == previous, value >= duplicateThreshold { continue }
            filteredBase.append(value)
        }
        return filteredBase.isEmpty ? sortedBase : filteredBase
    }

    /// Computes CameraRaw 18.5.1's exact Fast Local Laplacian base tone map (`0x517ed8` + `0x5194c4`)
    /// and PV15.4 `0x945ea8` statistics from a downsampled `log2(L + eps)` proxy (`maxDim <= 512`).
    private static func buildToneMapField(logLProxy: [Float], pw: Int, ph: Int, stats: SceneStats) -> ToneMapField {
        let n = pw * ph
        let eps = stats.eps
        let logEps = log2f(eps)
        let sigma = cameraRawToneMapSigma(range: stats.logP9999 - stats.logP0001, eps: eps)

        // Build Gaussian pyramid of logLProxy
        var gPyr: [([Float], Int, Int)] = [(logLProxy, pw, ph)]
        while (gPyr.last!.1 > 1 || gPyr.last!.2 > 1) && gPyr.count < 16 {
            let last = gPyr.last!
            gPyr.append(reducePyramid(last.0, w: last.1, h: last.2))
        }
        let nLevels = gPyr.count
        let statsLevel = gPyr.firstIndex { max($0.1, $0.2) <= 127 } ?? 0

        // `0x518e58` samples the trimmed statistics interval at one-stop spacing.
        // The endpoints are constrained to twenty stops around the perceptual midpoint.
        let gMin = max(stats.logP0001, stats.midLog - 20.0)
        let gMax = min(stats.logP9999, stats.midLog + 20.0)

        // Exact CameraRaw 0x5194c4 Fast Local Laplacian (`alpha = 1.0, beta = 0.0`):
        // R_k(x) = clamp(logL(x), g_k - sigma, g_k + sigma)
        let numIntervals = max(1, Int(ceilf(gMax - gMin)))
        let step = (gMax - gMin) / Float(numIntervals)
        let invStep = 1.0 / max(step, 1e-6)
        var outLap = gPyr.map { [Float](repeating: 0, count: $0.0.count) }
        outLap[nLevels - 1] = gPyr[nLevels - 1].0

        if gMax - gMin > 1e-4 && nLevels > 1 {
            // The remapped pyramids are independent. Compute them concurrently
            // and add bands in the same order as the serial implementation.
            let guidePyramid = gPyr
            var contributions = [[[Float]]](repeating: [], count: numIntervals + 1)
            contributions.withUnsafeMutableBufferPointer { buffer in
                let results = MutPtr(base: buffer.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: numIntervals + 1) { k in
                    let gk = gMin + Float(k) * step
                    let lo = gk - sigma
                    let hi = gk + sigma
                    var remapped = [Float](repeating: 0, count: n)
                    for i in 0..<n {
                        remapped[i] = min(hi, max(lo, logLProxy[i]))
                    }
                    var rPyr: [([Float], Int, Int)] = [(remapped, pw, ph)]
                    for _ in 1..<nLevels {
                        let last = rPyr.last!
                        rPyr.append(reducePyramid(last.0, w: last.1, h: last.2))
                    }
                    var bands = guidePyramid.dropLast().map { [Float](repeating: 0, count: $0.0.count) }
                    for l in 0..<(nLevels - 1) {
                        let cur = rPyr[l]
                        let nxt = rPyr[l + 1]
                        let up = resamplePyramid(nxt.0, sw: nxt.1, sh: nxt.2, tw: cur.1, th: cur.2)
                        let gLvl = guidePyramid[l].0
                        let countL = cur.0.count
                        for i in 0..<countL {
                            // `0x51b4b0` assigns samples outside the trimmed range to
                            // the first/last endpoint instead of allowing their weights to vanish.
                            let guide = min(gMax, max(gMin, gLvl[i]))
                            let w = max(0, 1.0 - abs(guide - gk) * invStep)
                            if w > 0 {
                                bands[l][i] = w * (cur.0[i] - up[i])
                            }
                        }
                    }
                    results.base[k] = bands
                }
            }
            for bands in contributions {
                for level in bands.indices {
                    let band = bands[level]
                    for i in band.indices { outLap[level][i] += band[i] }
                }
            }
        }

        // Collapse output Laplacian pyramid -> baseMap (`logL + s11`)
        var baseMap = outLap[nLevels - 1]
        var baseAtStatsLevel: [Float]? = statsLevel == nLevels - 1 ? baseMap : nil
        for l in stride(from: nLevels - 2, through: 0, by: -1) {
            let nxt = gPyr[l + 1]
            let cur = gPyr[l]
            let up = resamplePyramid(baseMap, sw: nxt.1, sh: nxt.2, tw: cur.1, th: cur.2)
            var merged = [Float](repeating: 0, count: cur.0.count)
            for i in 0..<cur.0.count {
                merged[i] = outLap[l][i] + up[i]
            }
            baseMap = merged
            if l == statsLevel { baseAtStatsLevel = merged }
        }

        // Exact `stats2` (`p0.01%`, `p99.99%`) of baseMap and exact `0x945ea8..0x946008` PV15.4 scalars.
        // CameraRaw recenters the collapsed pyramid so its perceptual midpoint matches stats1,
        // then caps positive delta at four stops before the per-pixel kernel consumes it.
        let filteredBase = filteredLogSamples(baseAtStatsLevel ?? baseMap, eps: eps)
        let base = toneBounds(filteredBase, eps: eps)
        let baseShift = stats.midLog - Float(base.mid)

        var packed = [SIMD2<Float>](repeating: .zero, count: n)
        for i in 0..<n {
            packed[i] = SIMD2(min(4.0, baseMap[i] + baseShift - logLProxy[i]), logLProxy[i])
        }

        // eps = 2^(-12 - max(EV, 0)). Translate both ramps by the same EV.
        let offset = logEps + 12
        let s17 = stats.logP0001 + offset
        let s18 = base.low + baseShift + offset
        let s19 = stats.logP9999 + offset
        let s20 = base.high + baseShift + offset
        let s27 = stats.midLog + offset
        let minL = stats.minimumLuminance

        let rampLoSlope: Float = (s17 + minL < s27) ? (-0.5 / (s17 - s27)) : 0
        let rampLoInt: Float = (s17 + minL < s27) ? (-rampLoSlope * s17) : 0.5
        let rampHiSlope: Float = (s19 - minL > s27) ? (0.5 / (s19 - s27)) : 0
        let rampHiInt: Float = (s19 - minL > s27) ? (0.5 - rampHiSlope * s27) : 0.5

        let skewW = min(0.5, max(0.125, 0.125 + 0.375 * (abs(stats.logSkew) - 0.5)))
        let midShift = 0.5 * ((s19 - s20) - (s17 - s18)) * skewW
        let rangeW = min(1.0, max(0.0, 1.0 - ((stats.logMax + offset - stats.logMean) - 4.0)))
        let rangeSig = max(0.25, 0.5 * sigma)
        let invRangeSigma2 = 0.5 / (rangeSig * rangeSig)

        return ToneMapField(
            width: pw, height: ph, packedRG: packed,
            minimumLuminance: minL, eps: eps, logEps: logEps, invRangeSigma2: invRangeSigma2,
            mid: s27,
            rampLoSlope: rampLoSlope, rampLoInt: rampLoInt,
            rampHiSlope: rampHiSlope, rampHiInt: rampHiInt,
            midShift: midShift, rangeW: rangeW
        )
    }

    /// Computes `ToneMapField` directly from a source `RGBImage` (post WB/Calibration) — used by Metal GPU path with caching.
    static func computeToneMapField(image: RGBImage, params: Params, stats: SceneStats) -> ToneMapField {
        if let proxy = stats.toneProxy {
            return buildToneMapField(logLProxy: proxy.samples, pw: proxy.width, ph: proxy.height, stats: stats)
        }
        let (proxy, pw, ph) = logLuminanceProxy(image: image, params: params, eps: stats.eps)
        return buildToneMapField(logLProxy: proxy, pw: pw, ph: ph, stats: stats)
    }

    private static func logLuminanceProxy(image: RGBImage, params: Params, eps: Float) -> ([Float], Int, Int) {
        let width = image.width
        let height = image.height
        var pw = width, ph = height
        while max(pw, ph) > 512 {
            pw = (pw + 1) / 2
            ph = (ph + 1) / 2
        }
        let luts = TransferLUTs.shared

        var logLProxy = [Float](repeating: log2f(eps), count: pw * ph)
        image.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let strideX = Float(width) / Float(pw)
            let strideY = Float(height) / Float(ph)
            let src = RawPtr(base: base)
            let columns = pw, rows = ph
            let workers = min(16, rows)
            logLProxy.withUnsafeMutableBufferPointer { buffer in
                let dst = MutPtr(base: buffer.baseAddress!)
                // Each worker owns complete rows. Preserve summation order inside every pixel.
                DispatchQueue.concurrentPerform(iterations: workers) { worker in
                    for py in (worker * rows / workers)..<((worker + 1) * rows / workers) {
                        let y0 = min(height - 1, Int(Float(py) * strideY))
                        let y1 = min(height, max(y0 + 1, Int(Float(py + 1) * strideY)))
                        let yStep = max(1, (y1 - y0) / 3)
                        for px in 0..<columns {
                            let x0 = min(width - 1, Int(Float(px) * strideX))
                            let x1 = min(width, max(x0 + 1, Int(Float(px + 1) * strideX)))
                            let xStep = max(1, (x1 - x0) / 3)
                            var sumL: Float = 0
                            var cnt = 0
                            var sy = y0
                            while sy < y1 {
                                let row = sy * width
                                var sx = x0
                                while sx < x1 {
                                    let p = (row + sx) * 3
                                    let lin = applyWBAndCalibration(SIMD3(src.base[p], src.base[p + 1], src.base[p + 2]),
                                                                    params: params, luts: luts)
                                    sumL += log2f(max(0, 0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z) + eps)
                                    cnt += 1
                                    sx += xStep
                                }
                                sy += yStep
                            }
                            dst.base[py * columns + px] = sumL / Float(max(1, cnt))
                        }
                    }
                }
            }
        }
        return (logLProxy, pw, ph)
    }

    /// Computes `ToneMapField` from linear `workLin` buffer (post WB/Calibration/Dehaze) for CPU path.
    private static func computeToneMapField(workLin: [Float], width: Int, height: Int, stats: SceneStats) -> ToneMapField {
        var pw = width, ph = height
        while max(pw, ph) > 512 {
            pw = (pw + 1) / 2
            ph = (ph + 1) / 2
        }
        let eps = stats.eps

        var logLProxy = [Float](repeating: log2f(eps), count: pw * ph)
        workLin.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let strideX = Float(width) / Float(pw)
            let strideY = Float(height) / Float(ph)
            for py in 0..<ph {
                let y0 = min(height - 1, Int(Float(py) * strideY))
                let y1 = min(height, max(y0 + 1, Int(Float(py + 1) * strideY)))
                let yStep = max(1, (y1 - y0) / 3)
                for px in 0..<pw {
                    let x0 = min(width - 1, Int(Float(px) * strideX))
                    let x1 = min(width, max(x0 + 1, Int(Float(px + 1) * strideX)))
                    let xStep = max(1, (x1 - x0) / 3)
                    var sumL: Float = 0
                    var cnt = 0
                    var sy = y0
                    while sy < y1 {
                        let row = sy * width
                        var sx = x0
                        while sx < x1 {
                            let p = (row + sx) * 3
                            sumL += log2f(max(0, 0.30 * base[p] + 0.59 * base[p + 1] + 0.11 * base[p + 2]) + eps)
                            cnt += 1
                            sx += xStep
                        }
                        sy += yStep
                    }
                    logLProxy[py * pw + px] = sumL / Float(max(1, cnt))
                }
            }
        }
        return buildToneMapField(logLProxy: logLProxy, pw: pw, ph: ph, stats: stats)
    }

    /// Exact CameraRaw PV15.4 `0xf42850` / `0xf430c0` per-pixel tone map kernel.
    @inline(__always)
    private static func applyToneMapPixelLinear(
        _ rgb: SIMD3<Float>,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        field: ToneMapField,
        highlights: Float,
        shadows: Float
    ) -> SIMD3<Float> {
        let lin = simd_max(rgb, .zero)
        let l = max(0, 0.30 * lin.x + 0.59 * lin.y + 0.11 * lin.z)
        let minL = field.minimumLuminance
        guard l > minL else { return lin }

        let logL = log2f(l + field.eps)
        let s11 = field.evalDelta(logL: logL, x: x, y: y, fullW: width, fullH: height)

        let t = clamp01(logL <= field.mid
            ? (field.rampLoSlope * logL + field.rampLoInt)
            : (field.rampHiSlope * logL + field.rampHiInt))
        let omt = 1.0 - t
        let omt2 = omt * omt; let omt4 = omt2 * omt2; let omt8 = omt4 * omt4
        let t2 = t * t; let t4 = t2 * t2; let t8 = t4 * t4

        let sFall: Float = shadows > 0 ? (0.5 + 0.5 * (1.0 - omt8)) : 1.0
        let hFall: Float = (highlights < 0 && field.rangeW > 0)
            ? (1.0 + field.rangeW * ((0.5 + 0.5 * (1.0 - t8)) - 1.0))
            : 1.0

        let denom = max(max(abs(shadows), abs(highlights)), minL)
        let mixShift = ((shadows + highlights) / denom) * field.midShift
        let hiDelta = (min(s11, 0) * max(-1, min(1, -highlights)) + abs(highlights) * t * mixShift) * hFall
        let shDelta = (max(s11, 0) * max(-1, min(1, shadows)) + abs(shadows) * omt * mixShift) * sFall
        var delta = shDelta + hiDelta

        // Exact 0xf43680..0xf436dc soft black/white endpoint protection
        if delta > 0 && logL > -2.0 * delta {
            let uW = clamp01((logL + 2.0 * delta) / max(2.0 * delta, 1e-7))
            delta *= (1.0 - uW * uW)
        } else if delta < 0 && logL < field.logEps - 2.0 * delta {
            let uB = clamp01((logL - (field.logEps - 2.0 * delta)) / (2.0 * delta))
            delta *= (1.0 - uB * uB)
        }

        let outLog = min(120.0, max(-120.0, logL + delta))
        let lNew = max(0, exp2f(outLog) - field.eps)
        let ratio = lNew / max(l, minL)
        return simd_max(lin * ratio, .zero)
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
