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
/// Adobe Lightroom Classic Process Version 2012 / PV6 tone, colour, local-contrast,
/// dehaze, curve, HSL/B&W mixer, and 3-way+global colour grading in Linear ProPhoto
/// and MelissaRGB (ProPhoto primaries with sRGB TRC).
enum NativePostDevelop {
    // MARK: - Public Entry Point

    static func render(_ image: RGBImage, settings: PostDevelopSettings) throws -> RGBImage {
        try Task.checkCancellation()
        let width = image.width
        let height = image.height
        let pixelCount = width * height
        guard width > 0, height > 0, image.pixels.count == pixelCount * 3 else { return image }

        let params = Params(settings)
        // Exact bit-for-bit identity bypass when every operator is at its neutral default.
        guard params.hasAnyEffect else { return image }

        let frameLUTs = FrameLUTs(params: params)
        // Use Apple Silicon Metal GPU compute shaders for real photo frames; keep tiny test fixtures on CPU.
        if pixelCount >= 4096, let gpuResult = NativePostDevelopMetal.shared?.renderROMM(image, params: params, frameLUTs: frameLUTs) {
            return gpuResult
        }

        let luts = TransferLUTs.shared

        // Fast linear-only path when only White Balance, Calibration, and/or Exposure are active.
        if !params.needsMelissa {
            return try renderLinearOnly(image, params: params, luts: luts)
        }

        // Fast single-pass fused path when no spatial operators (Dehaze / Highlights / Shadows / Texture / Clarity / Sharpness) are active.
        if !params.needsSpatial {
            return try renderFusedPointOps(image, params: params, luts: luts, frameLUTs: frameLUTs)
        }

        // Full multi-stage spatial + tonal + colour pipeline in MelissaRGB.
        return try renderFullSpatial(image, params: params, luts: luts, frameLUTs: frameLUTs)
    }

    // MARK: - Precomputed Parameters & Frame LUTs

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

    struct FrameLUTs: Sendable {
        let blacks: [Float]?
        let contrast: [Float]?
        let masterCurve: [Float]?
        let redCurve: [Float]?
        let greenCurve: [Float]?
        let blueCurve: [Float]?
        let hueMixer: [SIMD4<Float>]?
        let colorGrade: [SIMD4<Float>]?

        init(params: Params) {
            self.blacks = params.blacks != 0 ? NativePostDevelop.makeBlacksLUT(params.blacks) : nil
            self.contrast = params.contrast != 0 ? NativePostDevelop.makeContrastLUT(params.contrast) : nil
            self.masterCurve = params.masterCurveActive
                ? NativePostDevelop.makeMasterCurveLUT(
                    parametric: params.parametric, splits: params.splits,
                    parametricActive: params.parametricActive, pointCurve: params.curves[0]
                )
                : nil
            if params.channelCurvesActive {
                self.redCurve = PostDevelopSettings.sampleCurve(params.curves[1])
                self.greenCurve = PostDevelopSettings.sampleCurve(params.curves[2])
                self.blueCurve = PostDevelopSettings.sampleCurve(params.curves[3])
            } else {
                self.redCurve = nil
                self.greenCurve = nil
                self.blueCurve = nil
            }
            self.hueMixer = (params.hslActive || params.grayMixerActive)
                ? NativePostDevelop.makeHueMixerLUT(bands: params.hslBands, grayMixer: params.grayMixer)
                : nil
            self.colorGrade = params.gradingActive
                ? NativePostDevelop.makeColorGradeLUT(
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
        let colorActive: Bool

        let parametric: [Float]
        let parametricActive: Bool
        let splits: [Float]
        let curves: [[Int]]
        let masterCurveActive: Bool
        let channelCurvesActive: Bool
        let refine: Float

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

        let needsMelissa: Bool
        let needsSpatial: Bool
        let hasAnyEffect: Bool

        init(_ settings: PostDevelopSettings) {
            func finiteNumber(_ name: String, _ fallback: Double = 0) -> Double {
                let raw = settings.number(name, default: fallback)
                return raw.isFinite ? min(50_000, max(-50_000, raw)) : fallback
            }
            func n(_ name: String, _ fallback: Double = 0) -> Float {
                Float(finiteNumber(name, fallback))
            }

            // On RGB/TIFF scans, Lightroom Classic ignores RAW Temperature/Tint when WhiteBalance is
            // "As Shot" and only applies IncrementalTemperature/IncrementalTint (-100...100).
            let wbMode: String
            if case let .text(mode) = settings.values["WhiteBalance"] {
                wbMode = mode
            } else {
                wbMode = ""
            }
            let isAsShot = wbMode.caseInsensitiveCompare("As Shot") == .orderedSame

            let deltaMired: Double
            if settings.values["IncrementalTemperature"] != nil {
                // Exact Adobe Camera Raw (0x916b44) IncrementalTemperature -> Kelvin mapping:
                // u = clamp(inc / 100, -1, 1), K = 50000 / (10 - 12u + 3u^2) (0 -> 5000K, +100 -> 50000K, -100 -> 2000K).
                let u = min(1.0, max(-1.0, finiteNumber("IncrementalTemperature") / 100.0))
                let kelvin = 50_000.0 / (10.0 - 12.0 * u + 3.0 * u * u)
                deltaMired = (1_000_000.0 / 5000.0) - (1_000_000.0 / kelvin)
            } else if !isAsShot, wbMode.caseInsensitiveCompare("Custom") == .orderedSame,
                      settings.values["Temperature"] != nil {
                let kelvin = min(50_000.0, max(2_000.0, finiteNumber("Temperature", 5500)))
                deltaMired = (1_000_000.0 / 5500.0) - (1_000_000.0 / kelvin)
            } else {
                deltaMired = 0
            }

            let tintDuv: Double
            if settings.values["IncrementalTint"] != nil {
                // Exact Adobe Camera Raw (0x917af0) IncrementalTint quadratic curve -> DNG Duv (150 / 3000 = 0.05).
                let t = min(1.0, max(-1.0, finiteNumber("IncrementalTint") / 100.0))
                let u = 0.5 * t * (1.0 + abs(t))
                tintDuv = u * 0.05
            } else if !isAsShot, wbMode.caseInsensitiveCompare("Custom") == .orderedSame,
                      settings.values["Tint"] != nil {
                let rawTint = min(150.0, max(-150.0, finiteNumber("Tint")))
                tintDuv = rawTint / 3000.0
            } else {
                tintDuv = 0
            }

            let wbOn = abs(deltaMired) > 1e-6 || abs(tintDuv) > 1e-7
            self.wbActive = wbOn
            self.wbMatrix = wbOn
                ? NativePostDevelop.bradfordWhiteBalanceMatrix(deltaMired: deltaMired, tintDuv: tintDuv)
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

            self.colorActive = bw || hslActive || vibrance != 0 || saturation != 0

            let param = ["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"]
                .map { clampUnit(n($0) / 100) }
            self.parametric = param
            self.parametricActive = param.contains { $0 != 0 }

            let s0 = min(0.45, max(0.05, n("ParametricShadowSplit", 25) / 100))
            let s1 = min(0.85, max(s0 + 0.05, n("ParametricMidtoneSplit", 50) / 100))
            let s2 = min(0.95, max(s1 + 0.05, n("ParametricHighlightSplit", 75) / 100))
            self.splits = [s0, s1, s2]

            let pts = ["", "Red", "Green", "Blue"].map { settings.curve("ToneCurvePV2012" + $0) }
            self.curves = pts
            let masterOn = pts[0] != PostDevelopSettings.identityCurve || parametricActive
            let chanOn = !bw && (pts[1] != PostDevelopSettings.identityCurve
                || pts[2] != PostDevelopSettings.identityCurve
                || pts[3] != PostDevelopSettings.identityCurve)
            self.masterCurveActive = masterOn
            self.channelCurvesActive = chanOn
            self.refine = min(1, max(0, n("CurveRefineSaturation", 100) / 100))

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
            let melissa = spatial || whites != 0 || blacks != 0 || contrast != 0
                || masterOn || chanOn || colorActive || gradingActive || vignetteActive
            self.needsSpatial = spatial
            self.needsMelissa = melissa
            self.hasAnyEffect = wbOn || calOn || exposureActive || melissa
        }
    }

    // MARK: - Transfer Function LUTs (L1-Resident, <1.5e-7 max error)

    private struct TransferLUTs: Sendable {
        static let shared = TransferLUTs()
        static let size = 2048
        static let sizeF: Float = 2048

        let rommToLin: [Float]
        let melissaToLin: [Float]
        let rommToMelissa: [Float]
        let melissaToRomm: [Float]
        let linToRommSqrt: [Float]
        let linToMelissaSqrt: [Float]

        private init() {
            let n = Self.size
            var r2l = [Float](repeating: 0, count: n + 1)
            var m2l = [Float](repeating: 0, count: n + 1)
            var r2m = [Float](repeating: 0, count: n + 1)
            var m2r = [Float](repeating: 0, count: n + 1)
            var l2r = [Float](repeating: 0, count: n + 1)
            var l2m = [Float](repeating: 0, count: n + 1)

            for i in 0...n {
                let t = Double(i) / Double(n)
                let linFromRomm = t < (1.0 / 32.0) ? t / 16.0 : pow(t, 1.8)
                let linFromMel = t <= 0.04045 ? t / 12.92 : pow((t + 0.055) / 1.055, 2.4)
                r2l[i] = Float(linFromRomm)
                m2l[i] = Float(linFromMel)

                let melFromRomm = linFromRomm <= 0.0031308
                    ? 12.92 * linFromRomm
                    : 1.055 * pow(linFromRomm, 1.0 / 2.4) - 0.055
                let rommFromMel = linFromMel < (1.0 / 512.0)
                    ? 16.0 * linFromMel
                    : pow(linFromMel, 1.0 / 1.8)
                r2m[i] = Float(melFromRomm)
                m2r[i] = Float(rommFromMel)

                let x = t * t
                l2r[i] = Float(x < (1.0 / 512.0) ? 16.0 * x : pow(x, 1.0 / 1.8))
                l2m[i] = Float(x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1.0 / 2.4) - 0.055)
            }
            self.rommToLin = r2l
            self.melissaToLin = m2l
            self.rommToMelissa = r2m
            self.melissaToRomm = m2r
            self.linToRommSqrt = l2r
            self.linToMelissaSqrt = l2m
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
        func decodeMelissa(_ v: Float) -> Float {
            if v <= 0 { return 0 }
            if v <= 0.04045 { return v * (1.0 / 12.92) }
            if v <= 1 { return Self.sample(melissaToLin, v) }
            return powf((v + 0.055) * (1.0 / 1.055), 2.4)
        }

        @inline(__always)
        func encodeMelissa(_ x: Float) -> Float {
            if x <= 0 { return 0 }
            if x <= 0.0031308 { return x * 12.92 }
            if x <= 1 { return Self.sample(linToMelissaSqrt, sqrtf(x)) }
            return 1.055 * powf(x, 1.0 / 2.4) - 0.055
        }

        @inline(__always)
        func rommToMelissaFast(_ v: Float) -> Float {
            if v <= 0 { return 0 }
            if v < 0.03125 { return v * 0.8075 }
            if v <= 1 { return Self.sample(rommToMelissa, v) }
            return encodeMelissa(powf(v, 1.8))
        }

        @inline(__always)
        func melissaToRommFast(_ v: Float) -> Float {
            if v <= 0 { return 0 }
            if v >= 1 { return 1 }
            if v <= 0.025234375 { return v * (16.0 / 12.92) }
            return Self.sample(melissaToRomm, v)
        }

        @inline(__always)
        func decodeROMM(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(decodeROMM(rgb.x), decodeROMM(rgb.y), decodeROMM(rgb.z))
        }

        @inline(__always)
        func encodeROMM(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(encodeROMM(rgb.x), encodeROMM(rgb.y), encodeROMM(rgb.z))
        }

        @inline(__always)
        func decodeMelissa(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(decodeMelissa(rgb.x), decodeMelissa(rgb.y), decodeMelissa(rgb.z))
        }

        @inline(__always)
        func encodeMelissa(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(encodeMelissa(rgb.x), encodeMelissa(rgb.y), encodeMelissa(rgb.z))
        }

        @inline(__always)
        func rommToMelissaFast(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(rommToMelissaFast(rgb.x), rommToMelissaFast(rgb.y), rommToMelissaFast(rgb.z))
        }

        @inline(__always)
        func melissaToRommFast(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(melissaToRommFast(rgb.x), melissaToRommFast(rgb.y), melissaToRommFast(rgb.z))
        }
    }

    // MARK: - Bradford Chromatic Adaptation (ProPhoto RGB D50)

    private static func bradfordWhiteBalanceMatrix(deltaMired: Double, tintDuv: Double) -> simd_float3x3 {
        // Exact ProPhoto RGB (ROMM RGB) D50 matrices matching SpektraEngine tables.json.
        let rgbToXYZ = simd_double3x3(rows: [
            SIMD3(0.7977, 0.1352, 0.0313),
            SIMD3(0.2880, 0.7119, 0.0001),
            SIMD3(0.0000, 0.0000, 0.8249)
        ])
        let xyzToRGB = rgbToXYZ.inverse
        let d50XYZ = rgbToXYZ * SIMD3<Double>(1, 1, 1) // (0.9642, 1.0, 0.8249)
        let d50Sum = d50XYZ.x + d50XYZ.y + d50XYZ.z
        let x50 = d50XYZ.x / d50Sum
        let y50 = d50XYZ.y / d50Sum
        let d50Denom = -2 * x50 + 12 * y50 + 3
        let u50 = 4 * x50 / d50Denom
        let v50 = 6 * y50 / d50Denom

        // Krystek (1985) Planckian locus in CIE 1960 UCS (u, v).
        func planckianUV(_ tempK: Double) -> (Double, Double) {
            let t = tempK
            let t2 = t * t
            let u = (0.860117757 + 1.54118254e-4 * t + 1.28641212e-7 * t2)
                / (1.0 + 8.42420235e-4 * t + 7.08145163e-7 * t2)
            let v = (0.317398726 + 4.22806245e-5 * t + 4.20481691e-8 * t2)
                / (1.0 - 2.89741816e-5 * t + 1.61456053e-7 * t2)
            return (u, v)
        }

        let (u0, v0) = planckianUV(5000.0)
        // Positive deltaMired -> warmer photo -> cooler assumed source illuminant (lower mired, higher K).
        let srcMired = min(500.0, max(50.0, 200.0 - deltaMired))
        let srcK = 1_000_000.0 / srcMired
        let (uP, vP) = planckianUV(srcK)

        // Unit normal to Planckian locus pointing toward Green (-u, +v).
        let (uHi, vHi) = planckianUV(srcK * 1.01)
        let (uLo, vLo) = planckianUV(srcK * 0.99)
        let du = uHi - uLo
        let dv = vHi - vLo
        let normLen = max(1e-12, hypot(du, dv))
        let nU = dv / normLen
        let nV = -du / normLen

        // Positive tint -> more magenta -> assumed source illuminant shifted toward green (+Duv).
        let duv = tintDuv
        let uSrc = uP + (u50 - u0) + duv * nU
        let vSrc = vP + (v50 - v0) + duv * nV

        let uvDenom = max(1e-6, 2 * uSrc - 8 * vSrc + 4)
        let xSrc = min(0.70, max(0.10, (3 * uSrc) / uvDenom))
        let ySrc = min(0.70, max(0.10, (2 * vSrc) / uvDenom))
        let zSrc = max(0.02, 1.0 - xSrc - ySrc)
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

    // MARK: - Camera Calibration Primary Matrix & Post-Crop Vignette

    /// Builds a D50-white-preserving 3×3 calibration matrix matching Lightroom's Red/Green/Blue
    /// Primary Hue & Saturation shifts in linear ProPhoto RGB.
    static func calibrationPrimaryMatrix(
        rHue: Float, rSat: Float, gHue: Float, gSat: Float, bHue: Float, bSat: Float
    ) -> simd_float3x3 {
        func shifted(_ primary: SIMD3<Float>, _ cwNeighbor: SIMD3<Float>, _ ccwNeighbor: SIMD3<Float>, hue: Float, sat: Float) -> SIMD3<Float> {
            let h = hue * 0.28
            var v = primary + (h >= 0 ? (cwNeighbor - primary) * h : (ccwNeighbor - primary) * (-h))
            let lum = proPhotoLight(v)
            let sScale = sat >= 0 ? (1 + sat * 0.45) : max(0.15, 1 + sat * 0.75)
            v = SIMD3(repeating: lum) + (v - SIMD3(repeating: lum)) * sScale
            return v
        }
        let rCol = shifted(SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(1, 0, 1), hue: rHue, sat: rSat)
        let gCol = shifted(SIMD3(0, 1, 0), SIMD3(0, 1, 1), SIMD3(1, 1, 0), hue: gHue, sat: gSat)
        let bCol = shifted(SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(0, 1, 1), hue: bHue, sat: bSat)
        // Normalize rows so D50 white (1, 1, 1) maps strictly to (1, 1, 1).
        let rowSum = rCol + gCol + bCol
        let inv = SIMD3(
            rowSum.x > 1e-4 ? 1 / rowSum.x : 1,
            rowSum.y > 1e-4 ? 1 / rowSum.y : 1,
            rowSum.z > 1e-4 ? 1 / rowSum.z : 1
        )
        return simd_float3x3(columns: (rCol * inv, gCol * inv, bCol * inv))
    }

    @inline(__always)
    private static func exposureRolloff(_ x: Float, exposureEV: Float) -> Float {
        // Adobe PV2012 cr_exposure_rolloff_curve: smooth highlight shoulder roll-off for positive
        // exposure so speculars compress gracefully toward 1.0 instead of hard-clipping.
        guard exposureEV > 0.05, x > 0.80 else { return x }
        let knee: Float = 0.80
        let excess = x - knee
        let softness: Float = min(0.55, 0.18 + 0.14 * exposureEV)
        return knee + excess / (1.0 + excess * softness)
    }

    @inline(__always)
    private static func applyLinearStage(_ raw: SIMD3<Float>, params: Params, luts: TransferLUTs) -> SIMD3<Float> {
        var lin = luts.decodeROMM(raw)
        if params.wbActive { lin = simd_max(params.wbMatrix * lin, .zero) }
        if params.calibrationActive {
            lin = simd_max(params.calibrationMatrix * lin, .zero)
            if abs(params.shadowTint) > 1e-5 {
                let y = clamp01(proPhotoLight(lin))
                let w = (1 - y) * (1 - y) * params.shadowTint * 0.08
                lin = simd_max(SIMD3(lin.x * (1 + w * 0.5), lin.y * (1 - w), lin.z * (1 + w * 0.5)), .zero)
            }
        }
        if params.exposureActive {
            lin *= params.exposureGain
            if params.exposureEV > 0.05 {
                lin = SIMD3(
                    exposureRolloff(lin.x, exposureEV: params.exposureEV),
                    exposureRolloff(lin.y, exposureEV: params.exposureEV),
                    exposureRolloff(lin.z, exposureEV: params.exposureEV)
                )
            }
        }
        return lin
    }

    @inline(__always)
    private static func applyVignettePixel(
        _ rgb: SIMD3<Float>, x: Int, y: Int, width: Int, height: Int, params: Params, luts: TransferLUTs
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
        guard mask > 1e-5 else { return rgb }
        let strength = mask * params.vignetteAmount
        if params.vignetteStyle == 3 {
            let target: Float = strength >= 0 ? 1 : 0
            return clamp01(rgb + (SIMD3(repeating: target) - rgb) * abs(strength) * 0.85)
        } else if params.vignetteStyle == 2 {
            let factor = exp2f(strength * 1.45)
            return clamp01(rgb * factor)
        } else {
            // Highlight Priority (LrC default style 1): linear exposure falloff with highlight protection.
            var lin = luts.decodeMelissa(rgb)
            let yLin = max(0, proPhotoLight(lin))
            let hlProtect = strength < 0 ? (1 - params.vignetteHighlights * smoothstep(0.35, 1.0, yLin) * 0.75) : 1
            lin *= exp2f(strength * 2.1 * hlProtect)
            return clamp01(luts.encodeMelissa(simd_max(lin, .zero)))
        }
    }

    // MARK: - Fast Linear-Only Path (WB + Calibration + Exposure)

    private static func renderLinearOnly(
        _ image: RGBImage, params: Params, luts: TransferLUTs
    ) throws -> RGBImage {
        let width = image.width, height = image.height
        let inputPixels = image.pixels
        var output = [Float](repeating: 0, count: inputPixels.count)

        try output.withUnsafeMutableBufferPointer { outBuf in
            try inputPixels.withUnsafeBufferPointer { inBuf in
                guard let oBase = outBuf.baseAddress, let iBase = inBuf.baseAddress else { return }
                let outPtr = MutPtr(base: oBase)
                let inPtr = RawPtr(base: iBase)
                try parallelRows(height: height) { yStart, yEnd in
                    let iStart = yStart * width
                    let iEnd = yEnd * width
                    for idx in iStart..<iEnd {
                        let p = idx * 3
                        let raw = SIMD3(clamp01(inPtr.base[p]), clamp01(inPtr.base[p + 1]), clamp01(inPtr.base[p + 2]))
                        let lin = applyLinearStage(raw, params: params, luts: luts)
                        let enc = luts.encodeROMM(lin)
                        outPtr.base[p] = clamp01(enc.x)
                        outPtr.base[p + 1] = clamp01(enc.y)
                        outPtr.base[p + 2] = clamp01(enc.z)
                    }
                }
            }
        }
        return RGBImage(width: width, height: height, pixels: output)
    }

    // MARK: - Fast Fused Single-Pass Point-Operator Path

    private static func renderFusedPointOps(
        _ image: RGBImage,
        params: Params,
        luts: TransferLUTs,
        frameLUTs: FrameLUTs
    ) throws -> RGBImage {
        let width = image.width, height = image.height
        let inputPixels = image.pixels
        var output = [Float](repeating: 0, count: inputPixels.count)
        let linearActive = params.wbActive || params.calibrationActive || params.exposureActive

        try output.withUnsafeMutableBufferPointer { outBuf in
            try inputPixels.withUnsafeBufferPointer { inBuf in
                guard let oBase = outBuf.baseAddress, let iBase = inBuf.baseAddress else { return }
                let outPtr = MutPtr(base: oBase)
                let inPtr = RawPtr(base: iBase)
                try parallelRows(height: height) { yStart, yEnd in
                    for y in yStart..<yEnd {
                        for x in 0..<width {
                            let idx = y * width + x
                            let p = idx * 3
                            let raw = SIMD3(clamp01(inPtr.base[p]), clamp01(inPtr.base[p + 1]), clamp01(inPtr.base[p + 2]))
                            var rgb: SIMD3<Float>
                            if linearActive {
                                rgb = luts.encodeMelissa(applyLinearStage(raw, params: params, luts: luts))
                            } else {
                                rgb = luts.rommToMelissaFast(raw)
                            }

                            if params.whites != 0 { rgb = applyWhites(rgb, whites: params.whites, luts: luts) }
                            if let bLUT = frameLUTs.blacks { rgb = applyBlacks(rgb, lut: bLUT) }
                            if let cLUT = frameLUTs.contrast { rgb = applyContrast(rgb, lut: cLUT) }
                            let enc = applyFinishingPixel(clamp01(rgb), x: x, y: y, width: width, height: height,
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

    // MARK: - Full Multi-Scale Spatial + Tonal + Colour Pipeline

    private static func renderFullSpatial(
        _ image: RGBImage,
        params: Params,
        luts: TransferLUTs,
        frameLUTs: FrameLUTs
    ) throws -> RGBImage {
        let width = image.width, height = image.height
        let pixelCount = width * height
        let inputPixels = image.pixels
        let linearActive = params.wbActive || params.calibrationActive || params.exposureActive
        let hasToneRecovery = params.highlights != 0 || params.shadows != 0
        let hasPresence = params.texture != 0 || params.clarity != 0 || params.sharpness > 1e-4

        var workRGB = [Float](repeating: 0, count: pixelCount * 3)
        var lumBuf = [Float](repeating: 0, count: pixelCount)

        // Stage 1-2: ROMM -> (Linear -> WB -> Exposure) -> MelissaRGB + photometric luminance L.
        try workRGB.withUnsafeMutableBufferPointer { wBuf in
            try lumBuf.withUnsafeMutableBufferPointer { lBuf in
                try inputPixels.withUnsafeBufferPointer { inBuf in
                    guard let wBase = wBuf.baseAddress,
                          let lBase = lBuf.baseAddress,
                          let inBase = inBuf.baseAddress else { return }
                    let wPtr = MutPtr(base: wBase)
                    let lPtr = MutPtr(base: lBase)
                    let inPtr = RawPtr(base: inBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        let iStart = yStart * width
                        let iEnd = yEnd * width
                        for idx in iStart..<iEnd {
                            let p = idx * 3
                            let raw = SIMD3(clamp01(inPtr.base[p]), clamp01(inPtr.base[p + 1]), clamp01(inPtr.base[p + 2]))
                            let lin: SIMD3<Float>
                            let mel: SIMD3<Float>
                            if linearActive {
                                let l = applyLinearStage(raw, params: params, luts: luts)
                                lin = l
                                mel = luts.encodeMelissa(l)
                            } else {
                                lin = luts.decodeROMM(raw)
                                mel = luts.rommToMelissaFast(raw)
                            }
                            wPtr.base[p] = mel.x
                            wPtr.base[p + 1] = mel.y
                            wPtr.base[p + 2] = mel.z
                            lPtr.base[idx] = luts.encodeMelissa(max(0, proPhotoLight(lin)))
                        }
                    }
                }
            }
        }

        // Stage 3: Dark Channel Prior Dehaze (He et al. + Fast Guided Filter transmission).
        if params.dehaze != 0 {
            try applyDehaze(workRGB: &workRGB, lumBuf: &lumBuf, width: width, height: height,
                            dehaze: params.dehaze, luts: luts)
        }

        // Stage 4: Multi-scale edge-preserving Guided Filter base for Highlights & Shadows.
        let hsCoarse: GuidedCoefficients?
        let hsMid: GuidedCoefficients?
        if hasToneRecovery {
            let minDim = min(width, height)
            let coarseR = max(3, minDim / 20)
            let midR = max(2, minDim / 64)
            let coarseSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            let midSub = minDim >= 16 ? 2 : 1
            hsCoarse = try fastSelfGuidedFilter(guide: lumBuf, width: width, height: height,
                                                radius: coarseR, eps: 0.020, subsample: coarseSub)
            hsMid = try fastSelfGuidedFilter(guide: lumBuf, width: width, height: height,
                                             radius: midR, eps: 0.012, subsample: midSub)
        } else {
            hsCoarse = nil
            hsMid = nil
        }

        // If Presence (Texture/Clarity) is inactive, fuse Basic Tone + Finishing into one final output pass.
        if !hasPresence {
            var output = [Float](repeating: 0, count: pixelCount * 3)
            try output.withUnsafeMutableBufferPointer { outBuf in
                try workRGB.withUnsafeBufferPointer { wBuf in
                    try lumBuf.withUnsafeBufferPointer { lBuf in
                        guard let oBase = outBuf.baseAddress,
                              let wBase = wBuf.baseAddress,
                              let lBase = lBuf.baseAddress else { return }
                        let outPtr = MutPtr(base: oBase)
                        let wPtr = RawPtr(base: wBase)
                        let lPtr = RawPtr(base: lBase)
                        try parallelRows(height: height) { yStart, yEnd in
                            for y in yStart..<yEnd {
                                for x in 0..<width {
                                    let idx = y * width + x
                                    let p = idx * 3
                                    var rgb = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                                    if let cG = hsCoarse, let mG = hsMid {
                                        rgb = applyHighlightsShadowsPixel(
                                            rgb, lum: lPtr.base[idx], x: x, y: y, width: width, height: height,
                                            coarse: cG, mid: mG,
                                            highlights: params.highlights, shadows: params.shadows, luts: luts
                                        )
                                    }
                                    if params.whites != 0 { rgb = applyWhites(rgb, whites: params.whites, luts: luts) }
                                    if let bLUT = frameLUTs.blacks { rgb = applyBlacks(rgb, lut: bLUT) }
                                    if let cLUT = frameLUTs.contrast { rgb = applyContrast(rgb, lut: cLUT) }
                                    let enc = applyFinishingPixel(clamp01(rgb), x: x, y: y, width: width, height: height,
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

        // Stage 4-6 in-place before Presence (Texture/Clarity), updating clamped Melissa luminance L.
        let needBasicPass = hasToneRecovery || params.whites != 0
            || frameLUTs.blacks != nil || frameLUTs.contrast != nil || linearActive
        try workRGB.withUnsafeMutableBufferPointer { wBuf in
            try lumBuf.withUnsafeMutableBufferPointer { lBuf in
                guard let wBase = wBuf.baseAddress, let lBase = lBuf.baseAddress else { return }
                let wPtr = MutPtr(base: wBase)
                let lPtr = MutPtr(base: lBase)
                if needBasicPass {
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                var rgb = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                                if let cG = hsCoarse, let mG = hsMid {
                                    rgb = applyHighlightsShadowsPixel(
                                        rgb, lum: lPtr.base[idx], x: x, y: y, width: width, height: height,
                                        coarse: cG, mid: mG,
                                        highlights: params.highlights, shadows: params.shadows, luts: luts
                                    )
                                }
                                if params.whites != 0 { rgb = applyWhites(rgb, whites: params.whites, luts: luts) }
                                if let bLUT = frameLUTs.blacks { rgb = applyBlacks(rgb, lut: bLUT) }
                                if let cLUT = frameLUTs.contrast { rgb = applyContrast(rgb, lut: cLUT) }
                                rgb = clamp01(rgb)
                                wPtr.base[p] = rgb.x
                                wPtr.base[p + 1] = rgb.y
                                wPtr.base[p + 2] = rgb.z
                                lPtr.base[idx] = clamp01(proPhotoLight(rgb))
                            }
                        }
                    }
                } else {
                    try parallelRows(height: height) { yStart, yEnd in
                        let iStart = yStart * width
                        let iEnd = yEnd * width
                        for idx in iStart..<iEnd {
                            let p = idx * 3
                            let rgb = clamp01(SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2]))
                            wPtr.base[p] = rgb.x
                            wPtr.base[p + 1] = rgb.y
                            wPtr.base[p + 2] = rgb.z
                            lPtr.base[idx] = clamp01(proPhotoLight(rgb))
                        }
                    }
                }
            }
        }

        // Stage 7: Multi-Scale Bandpass Texture & Edge-Preserving Clarity.
        let texFine: [Float]?
        let texMed: [Float]?
        if params.texture != 0 {
            let maxDim = max(width, height)
            let medRadius = max(1, Int((Float(maxDim) / 300.0).rounded()))
            texFine = min(width, height) >= 8 ? try binomialBlur3Tap(lumBuf, width: width, height: height) : nil
            let pass1 = try boxMean2D(lumBuf, width: width, height: height, radius: medRadius)
            texMed = try boxMean2D(pass1, width: width, height: height, radius: medRadius)
        } else {
            texFine = nil
            texMed = nil
        }

        let clarityGuide: GuidedCoefficients?
        if params.clarity != 0 {
            let minDim = min(width, height)
            let clarR = max(2, minDim / 36)
            let clarSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            clarityGuide = try fastSelfGuidedFilter(guide: lumBuf, width: width, height: height,
                                                    radius: clarR, eps: 0.025, subsample: clarSub)
        } else {
            clarityGuide = nil
        }

        // Stage 7-11 Fused Final Pass: Texture + Clarity + Finishing + ROMM Encode.
        var output = [Float](repeating: 0, count: pixelCount * 3)
        let texAmt = params.texture
        let clarAmt = params.clarity

        try output.withUnsafeMutableBufferPointer { outBuf in
            try workRGB.withUnsafeBufferPointer { wBuf in
                try lumBuf.withUnsafeBufferPointer { lBuf in
                    guard let oBase = outBuf.baseAddress,
                          let wBase = wBuf.baseAddress,
                          let lBase = lBuf.baseAddress else { return }
                    let outPtr = MutPtr(base: oBase)
                    let wPtr = RawPtr(base: wBase)
                    let lPtr = RawPtr(base: lBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                var rgb = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                                let l = lPtr.base[idx]

                                var dL: Float = 0
                                var clarDetailSoft: Float = 0

                                if let med = texMed {
                                    let band: Float
                                    if let fine = texFine {
                                        band = 0.65 * (l - med[idx]) + 0.35 * (fine[idx] - med[idx])
                                    } else {
                                        band = l - med[idx]
                                    }
                                    let soft = band / (1.0 + 4.0 * abs(band))
                                    let edgeGuard = smoothstep(0.0, 0.06, l) * (1.0 - smoothstep(0.94, 1.0, l))
                                    dL += texAmt * 0.95 * soft * (0.20 + 0.80 * edgeGuard)
                                }

                                if let cGuide = clarityGuide {
                                    let lBaseClar = cGuide.eval(guide: l, x: x, y: y, fullW: width, fullH: height)
                                    let detail = l - lBaseClar
                                    clarDetailSoft = detail / (1.0 + 2.5 * abs(detail))
                                    let midMask = 4.0 * l * (1.0 - l)
                                    dL += clarAmt * 0.80 * clarDetailSoft * (0.25 + 0.75 * midMask)
                                }

                                if dL != 0 {
                                    let lNew = clamp01(l + dL)
                                    if l > 1e-4 {
                                        let ratio = min(4.0, max(0.1, lNew / l))
                                        rgb = clamp01(rgb * ratio)
                                    } else {
                                        rgb = clamp01(rgb + SIMD3(repeating: lNew - l))
                                    }
                                    if clarAmt != 0 {
                                        let satBoost = 1.0 + 0.14 * clarAmt * clarDetailSoft
                                        let lumPost = proPhotoLight(rgb)
                                        rgb = clamp01(SIMD3(repeating: lumPost) + (rgb - SIMD3(repeating: lumPost)) * satBoost)
                                    }
                                }

                                let enc = applyFinishingPixel(rgb, x: x, y: y, width: width, height: height,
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

    @inline(__always)
    private static func applyFinishingPixel(
        _ input: SIMD3<Float>,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        params: Params,
        luts: TransferLUTs,
        frameLUTs: FrameLUTs
    ) -> SIMD3<Float> {
        var rgb = input
        if let mLUT = frameLUTs.masterCurve {
            rgb = applyMasterCurve(rgb, lut: mLUT, refine: params.refine)
        }
        if let rLUT = frameLUTs.redCurve, let gLUT = frameLUTs.greenCurve, let bLUT = frameLUTs.blueCurve {
            rgb = SIMD3(lookup256(rLUT, rgb.x), lookup256(gLUT, rgb.y), lookup256(bLUT, rgb.z))
        }
        if params.colorActive {
            rgb = applyColorMixerAndSaturation(rgb, params: params, luts: luts, hueLUT: frameLUTs.hueMixer)
        }
        if let gLUT = frameLUTs.colorGrade {
            rgb = applyColorGrade(rgb, lut: gLUT)
        }
        if params.vignetteActive {
            rgb = applyVignettePixel(rgb, x: x, y: y, width: width, height: height, params: params, luts: luts)
        }
        return clamp01(luts.melissaToRommFast(clamp01(rgb)))
    }

    // MARK: - Dark Channel Prior Dehaze

    private static func applyDehaze(
        workRGB: inout [Float],
        lumBuf: inout [Float],
        width: Int,
        height: Int,
        dehaze: Float,
        luts: TransferLUTs
    ) throws {
        let count = width * height
        var minChan = [Float](repeating: 0, count: count)

        try workRGB.withUnsafeBufferPointer { wBuf in
            try minChan.withUnsafeMutableBufferPointer { mBuf in
                guard let wBase = wBuf.baseAddress, let mBase = mBuf.baseAddress else { return }
                let wPtr = RawPtr(base: wBase)
                let mPtr = MutPtr(base: mBase)
                try parallelRows(height: height) { yStart, yEnd in
                    let iStart = yStart * width
                    let iEnd = yEnd * width
                    for idx in iStart..<iEnd {
                        let p = idx * 3
                        mPtr.base[idx] = clamp01(min(wPtr.base[p], min(wPtr.base[p + 1], wPtr.base[p + 2])))
                    }
                }
            }
        }

        let patchRadius = max(1, min(width, height) / 96)
        let darkChannel = try slidingMin2D(minChan, width: width, height: height, radius: patchRadius)

        // O(N) atmospheric light estimation via 256-bin histogram of the dark channel.
        var hist = [Int](repeating: 0, count: 256)
        for v in darkChannel {
            hist[min(255, max(0, Int(v * 255.0)))] += 1
        }
        let targetTop = max(1, count / 200)
        var acc = 0
        var threshBin = 255
        for b in stride(from: 255, through: 0, by: -1) {
            acc += hist[b]
            if acc >= targetTop {
                threshBin = b
                break
            }
        }
        let thresh = Float(threshBin) / 255.0

        var sumA = SIMD3<Double>.zero
        var weightA: Double = 0
        workRGB.withUnsafeBufferPointer { wBuf in
            guard let wBase = wBuf.baseAddress else { return }
            for idx in 0..<count where darkChannel[idx] >= thresh {
                let p = idx * 3
                let c = SIMD3<Double>(Double(clamp01(wBase[p])),
                                      Double(clamp01(wBase[p + 1])),
                                      Double(clamp01(wBase[p + 2])))
                let luma = 0.2880 * c.x + 0.7119 * c.y + 0.0001 * c.z
                let w = luma * luma + 0.05
                sumA += c * w
                weightA += w
            }
        }
        let rawA: SIMD3<Float> = weightA > 0
            ? SIMD3(Float(sumA.x / weightA), Float(sumA.y / weightA), Float(sumA.z / weightA))
            : SIMD3(repeating: 0.92)
        let aLuma = proPhotoLight(rawA)
        let blendedA = rawA * 0.45 + SIMD3(repeating: aLuma) * 0.55
        let airlight = SIMD3(
            min(1.0, max(0.72, blendedA.x)),
            min(1.0, max(0.72, blendedA.y)),
            min(1.0, max(0.72, blendedA.z))
        )

        if dehaze > 0 {
            let invA = SIMD3(1.0 / airlight.x, 1.0 / airlight.y, 1.0 / airlight.z)
            var normMin = [Float](repeating: 0, count: count)
            try workRGB.withUnsafeBufferPointer { wBuf in
                try normMin.withUnsafeMutableBufferPointer { nBuf in
                    guard let wBase = wBuf.baseAddress, let nBase = nBuf.baseAddress else { return }
                    let wPtr = RawPtr(base: wBase)
                    let nPtr = MutPtr(base: nBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        let iStart = yStart * width
                        let iEnd = yEnd * width
                        for idx in iStart..<iEnd {
                            let p = idx * 3
                            let r = clamp01(wPtr.base[p]) * invA.x
                            let g = clamp01(wPtr.base[p + 1]) * invA.y
                            let b = clamp01(wPtr.base[p + 2]) * invA.z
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

            let minDim = min(width, height)
            let guideR = max(2, minDim / 24)
            let guideSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            let transGuide = try fastCrossGuidedFilter(
                guide: lumBuf, input: rawTrans, width: width, height: height,
                radius: guideR, eps: 0.002, subsample: guideSub
            )
            let tFloor: Float = 0.20 + 0.14 * (1.0 - dehaze)

            try workRGB.withUnsafeMutableBufferPointer { wBuf in
                try lumBuf.withUnsafeMutableBufferPointer { lBuf in
                    guard let wBase = wBuf.baseAddress, let lBase = lBuf.baseAddress else { return }
                    let wPtr = MutPtr(base: wBase)
                    let lPtr = MutPtr(base: lBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                let l = lPtr.base[idx]
                                let tRaw = transGuide.eval(guide: l, x: x, y: y, fullW: width, fullH: height)
                                let t = min(1.0, max(tFloor, tRaw))
                                let c = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                                var recovered = (c - airlight * (1.0 - t)) / t
                                recovered = SIMD3(
                                    softFloor(recovered.x),
                                    softFloor(recovered.y),
                                    softFloor(recovered.z)
                                )
                                wPtr.base[p] = recovered.x
                                wPtr.base[p + 1] = recovered.y
                                wPtr.base[p + 2] = recovered.z
                                let yLin = max(0, proPhotoLight(luts.decodeMelissa(recovered)))
                                lPtr.base[idx] = luts.encodeMelissa(yLin)
                            }
                        }
                    }
                }
            }
        } else {
            // Negative Dehaze: physical forward atmospheric scattering veil.
            let strength = (-dehaze) * 0.62
            let fogColor = airlight * 0.55 + SIMD3<Float>(repeating: 0.90) * 0.45
            let minDim = min(width, height)
            let guideR = max(2, minDim / 24)
            let guideSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            let veilGuide = try fastCrossGuidedFilter(
                guide: lumBuf, input: darkChannel, width: width, height: height,
                radius: guideR, eps: 0.01, subsample: guideSub
            )

            try workRGB.withUnsafeMutableBufferPointer { wBuf in
                try lumBuf.withUnsafeMutableBufferPointer { lBuf in
                    guard let wBase = wBuf.baseAddress, let lBase = lBuf.baseAddress else { return }
                    let wPtr = MutPtr(base: wBase)
                    let lPtr = MutPtr(base: lBase)
                    try parallelRows(height: height) { yStart, yEnd in
                        for y in yStart..<yEnd {
                            for x in 0..<width {
                                let idx = y * width + x
                                let p = idx * 3
                                let l = lPtr.base[idx]
                                let dSmooth = clamp01(veilGuide.eval(guide: l, x: x, y: y, fullW: width, fullH: height))
                                let veil = min(0.85, strength * (0.65 + 0.35 * dSmooth))
                                let c = SIMD3(wPtr.base[p], wPtr.base[p + 1], wPtr.base[p + 2])
                                let hazed = c * (1.0 - veil) + fogColor * veil
                                wPtr.base[p] = hazed.x
                                wPtr.base[p + 1] = hazed.y
                                wPtr.base[p + 2] = hazed.z
                                let yLin = max(0, proPhotoLight(luts.decodeMelissa(hazed)))
                                lPtr.base[idx] = luts.encodeMelissa(yLin)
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

    // MARK: - Basic Tone Operators (Highlights/Shadows, Whites/Blacks, Contrast)

    @inline(__always)
    private static func mapShadowsBase(_ l: Float, shadows: Float) -> Float {
        guard shadows != 0, l > 0 else { return max(0, l) }
        if l >= 1.0 { return l }
        // Calibrated to Lightroom PV2012 shadow lift/deepen curve in MelissaRGB.
        let weight = powf(1.0 - l, 1.85)
        let strength: Float = shadows >= 0 ? 0.72 : 0.62
        return powf(l, 1.0 - strength * shadows * weight)
    }

    @inline(__always)
    private static func mapHighlightsBase(_ l: Float, highlights: Float) -> Float {
        guard highlights != 0, l > 0 else { return max(0, l) }
        if highlights < 0 {
            let g: Float = l <= 1.0
                ? powf(l, 1.85) * (1.42 - 0.42 * l)
                : 1.0 + 1.15 * (l - 1.0)
            return max(0, l + highlights * 0.34 * g)
        } else {
            if l >= 1.0 { return l }
            return l + highlights * 0.30 * l * l * (1.0 - l) * 3.6
        }
    }

    @inline(__always)
    private static func applyHighlightsShadowsPixel(
        _ rgb: SIMD3<Float>,
        lum: Float,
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
        let l = max(0, lum)
        let lBaseC = max(0, coarse.eval(guide: l, x: x, y: y, fullW: width, fullH: height))
        let lBaseM = max(0, mid.eval(guide: l, x: x, y: y, fullW: width, fullH: height))
        let lBase = 0.65 * lBaseC + 0.35 * lBaseM

        // Sequential composition guarantees strict monotonicity even when Shadows > 0 and Highlights < 0 together.
        let lDirect = mapHighlightsBase(mapShadowsBase(l, shadows: shadows), highlights: highlights)
        let lBaseMapped = mapHighlightsBase(mapShadowsBase(lBase, shadows: shadows), highlights: highlights)

        // Restore compressed local detail inside recovered highlights/shadows while anchoring pure black (l == 0)
        // and preserving exact edge-aware monotonicity across sharp silhouettes.
        let dOrig = l - lBase
        let dMapped = lDirect - lBaseMapped
        let toeGuard = smoothstep(0.0, 0.08, l)
        let highMask = smoothstep(0.42, 0.88, min(lBase, 1.0))
        let lowMask = 1.0 - smoothstep(0.08, 0.50, min(lBase, 1.0))

        // Where tone mapping compresses local contrast (|dMapped| < |dOrig|), recover original local texture.
        let restoreWeight = (0.85 * max(0, -highlights) * highMask
            + 0.45 * max(0, -shadows) * lowMask) * toeGuard
        let boostWeight = (0.20 * max(0, -highlights) * highMask
            + 0.15 * max(0, shadows) * lowMask) * toeGuard
        let detailRestore = (dOrig - dMapped) * restoreWeight + (dOrig / (1.0 + 4.0 * abs(dOrig))) * boostWeight
        let lNew = max(0, lDirect + detailRestore)

        let yOld = luts.decodeMelissa(l)
        guard yOld > 1e-7 else {
            return .zero
        }
        let yNew = luts.decodeMelissa(lNew)
        let ratio = min(64.0, max(0.0, yNew / yOld))

        var lin = luts.decodeMelissa(rgb) * ratio
        if highlights < 0, yNew <= 1.0 {
            let maxC = max(lin.x, max(lin.y, lin.z))
            if maxC > 1.0, maxC > yNew + 1e-5 {
                let desat = (maxC - 1.0) / (maxC - yNew)
                lin = SIMD3(repeating: yNew) + (lin - SIMD3(repeating: yNew)) * (1.0 - min(1.0, desat))
            }
        }
        return luts.encodeMelissa(simd_max(lin, .zero))
    }

    /// Exact Adobe Camera Raw `cr_white_reduce_curve` (0x435e50/0x435f80) and
    /// `cr_white_expand_pinned_curve` (0x436010) evaluated in linear ProPhoto RGB.
    @inline(__always)
    private static func whitesCurveLinear(_ x: Float, whites: Float) -> Float {
        if x <= 0 { return 0 }
        if whites < 0 {
            let g = powf(1.7320508075688772, -whites)
            let p = powf(min(x, 4.0), g)
            return x + x * (p - x)
        } else {
            let wClip = max(0.35, 1.0 - 0.45 * whites)
            let w2 = wClip * wClip
            return min(1.0, (x / (x + 1.0)) * (1.0 + x / w2))
        }
    }

    @inline(__always)
    private static func applyWhites(_ rgb: SIMD3<Float>, whites: Float, luts: TransferLUTs) -> SIMD3<Float> {
        let lin = simd_max(luts.decodeMelissa(rgb), .zero)
        let out = SIMD3(
            whitesCurveLinear(lin.x, whites: whites),
            whitesCurveLinear(lin.y, whites: whites),
            whitesCurveLinear(lin.z, whites: whites)
        )
        return luts.encodeMelissa(simd_max(out, .zero))
    }

    private static func makeBlacksLUT(_ blacks: Float) -> [Float] {
        // Smooth Bezier shadow toe matching Adobe cr_black_bezier_curve / cr_black_lift_curve:
        // preserves smooth dark gradation into lifted tone curves instead of hard-clipping shadows.
        let n = 1024
        var lut = [Float](repeating: 0, count: n + 1)
        if blacks < 0 {
            let b = -blacks
            let cut = b * 0.08
            let pull = b * 0.14
            for i in 0...n {
                let x = Float(i) / Float(n)
                if x <= cut {
                    lut[i] = 0
                } else {
                    let u = (x - cut) / max(0.05, 1.0 - cut)
                    let curve = u - pull * powf(1.0 - u, 2.2) * u
                    lut[i] = min(1.0, max(0.0, curve))
                }
            }
            lut[n] = 1.0
        } else {
            let lift = blacks * 0.16
            for i in 0...n {
                let x = Float(i) / Float(n)
                lut[i] = min(1.0, max(0.0, x + lift * powf(1.0 - x, 1.75)))
            }
            lut[n] = 1.0
        }
        return lut
    }

    @inline(__always)
    private static func applyBlacks(_ rgb: SIMD3<Float>, lut: [Float]) -> SIMD3<Float> {
        @inline(__always)
        func eval(_ v: Float) -> Float {
            if v <= 0 { return lut[0] }
            if v >= 1 { return v }
            let scaled = v * 1024.0
            let i = min(1023, Int(scaled))
            return lut[i] + (lut[i + 1] - lut[i]) * (scaled - Float(i))
        }
        return SIMD3(eval(rgb.x), eval(rgb.y), eval(rgb.z))
    }

    /// Exact Adobe Camera Raw `cr_curve_contrast` (0x954a14 / 0x94f5e0) in MelissaRGB
    /// pivoting at 18% linear gray (`0.461` sRGB TRC), with exact `k = contrast * 0.095`.
    private static func makeContrastLUT(_ contrast: Float) -> [Float] {
        let n = 1024
        let pivot = 0.461
        let gammaP = log(0.5) / log(pivot)
        let invGammaP = 1.0 / gammaP
        let k = Double(contrast) * 0.095

        var lut = [Float](repeating: 0, count: n + 1)
        lut[0] = 0
        lut[n] = 1
        for i in 1..<n {
            let x = Double(i) / Double(n)
            let u = pow(x, gammaP)
            let delta: Double
            if u > 0.5 {
                let t = 4.0 * (u - 0.75)
                delta = 1.0 - t * t
            } else {
                let t = 4.0 * (u - 0.25)
                delta = t * t - 1.0
            }
            let uOut = min(1.0, max(0.0, u + k * delta))
            lut[i] = Float(min(1.0, max(0.0, pow(uOut, invGammaP))))
        }
        return lut
    }

    @inline(__always)
    private static func lookup1024(_ table: [Float], _ v: Float) -> Float {
        if v <= 0 { return table[0] }
        if v >= 1 { return table[1024] }
        let scaled = v * 1024.0
        let i = min(1023, Int(scaled))
        return table[i] + (table[i + 1] - table[i]) * (scaled - Float(i))
    }

    @inline(__always)
    private static func lookup256(_ table: [Float], _ v: Float) -> Float {
        let x = clamp01(v) * 255.0
        let i = min(254, Int(x))
        return table[i] + (table[i + 1] - table[i]) * (x - Float(i))
    }

    @inline(__always)
    private static func applyContrast(_ rgb: SIMD3<Float>, lut: [Float]) -> SIMD3<Float> {
        let c = clamp01(rgb)
        return applyCurveRefined(c, lut: lut, refine: 1.0)
    }

    // MARK: - Parametric + Point Tone Curve + CurveRefineSaturation

    private static func makeMasterCurveLUT(
        parametric: [Float],
        splits: [Float],
        parametricActive: Bool,
        pointCurve: [Int]
    ) -> [Float] {
        let n = 1024
        let pointSampled = PostDevelopSettings.sampleCurve(pointCurve)
        let hasPoint = pointCurve != PostDevelopSettings.identityCurve

        @inline(__always)
        func smoothBump(_ x: Float, lo: Float, peak: Float, hi: Float) -> Float {
            if x <= lo || x >= hi { return 0 }
            if x <= peak {
                let s = sinf(((x - lo) / max(1e-5, peak - lo)) * (.pi * 0.5))
                return s * s
            } else {
                let c = cosf(((x - peak) / max(1e-5, hi - peak)) * (.pi * 0.5))
                return c * c
            }
        }

        let s0 = splits[0], s1 = splits[1], s2 = splits[2]
        var lut = [Float](repeating: 0, count: n + 1)
        for i in 0...n {
            var y = Float(i) / Float(n)
            if parametricActive {
                let b0 = smoothBump(y, lo: 0, peak: s0 * 0.60, hi: s1)
                let b1 = smoothBump(y, lo: 0, peak: 0.5 * (s0 + s1), hi: s2)
                let b2 = smoothBump(y, lo: s0, peak: 0.5 * (s1 + s2), hi: 1.0)
                let b3 = smoothBump(y, lo: s1, peak: s2 + (1.0 - s2) * 0.40, hi: 1.0)
                y = clamp01(y + (parametric[0] * b0 + parametric[1] * b1
                    + parametric[2] * b2 + parametric[3] * b3) * 0.22)
            }
            if hasPoint {
                y = lookup256(pointSampled, y)
            }
            lut[i] = clamp01(y)
        }
        return lut
    }

    /// Exact Adobe Camera Raw `cr_stage_rgb_tone` (0xf4d498) CurveRefineSaturation kernel:
    /// - `refine == 0` (`CurveRefineSaturation = 0`): raw per-channel RGB curve.
    /// - `refine == 1` (`CurveRefineSaturation = 100`): Rec.601 (`0.30 R + 0.59 G + 0.11 B`)
    ///   luminance-preserving shift with gamut clamping toward target luminance.
    @inline(__always)
    private static func applyCurveRefined(_ rgb: SIMD3<Float>, lut: [Float], refine: Float) -> SIMD3<Float> {
        let curved = SIMD3(lookup1024(lut, rgb.x), lookup1024(lut, rgb.y), lookup1024(lut, rgb.z))
        if refine <= 1e-4 { return curved }

        let lumBefore = 0.30 * rgb.x + 0.59 * rgb.y + 0.11 * rgb.z
        let lumAfter = 0.30 * curved.x + 0.59 * curved.y + 0.11 * curved.z
        let delta = lumAfter - lumBefore
        var p = rgb + SIMD3(repeating: delta)

        let minP = min(p.x, min(p.y, p.z))
        if minP < 0 {
            let denom = lumAfter - minP
            let s = denom > 1e-7 ? (lumAfter / denom) : 0
            p = SIMD3(repeating: lumAfter) + (p - SIMD3(repeating: lumAfter)) * s
        }
        let maxP = max(p.x, max(p.y, p.z))
        if maxP > 1 {
            let denom = maxP - lumAfter
            let s = denom > 1e-7 ? ((1.0 - lumAfter) / denom) : 0
            p = SIMD3(repeating: lumAfter) + (p - SIMD3(repeating: lumAfter)) * s
        }

        if refine >= 0.9999 { return clamp01(p) }
        return clamp01(curved + (p - curved) * refine)
    }

    @inline(__always)
    private static func applyMasterCurve(_ rgb: SIMD3<Float>, lut: [Float], refine: Float) -> SIMD3<Float> {
        applyCurveRefined(rgb, lut: lut, refine: refine)
    }

    // MARK: - Exact Adobe Camera Raw MMHG, Vibrance, Saturation & 8-Band HSL Color Mixer

    /// Solves a periodic Fritsch-Carlson monotone cubic Hermite spline across `[0, 360]`
    /// matching Adobe's `0x6ffe6c` 360-entry periodic HSL table builder.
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

    /// Exact Adobe Camera Raw `0x6ff850` + `0x4c167c` 361-entry periodic HSL LUT in ProPhoto/MelissaRGB:
    /// Exact 8 hue centers: Red (0°), Orange (30°), Yellow (55°), Green (95°), Aqua (160°), Blue (230°), Purple (275°), Magenta (330°).
    /// Layout: `.x = hueShiftSextant`, `.y = satAdj (-1...1)`, `.z = lumAdj (-1...1)`, `.w = grayAdj (-1...1)`.
    private static func makeHueMixerLUT(bands: [SIMD3<Float>], grayMixer: [Float]) -> [SIMD4<Float>] {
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
            // Exact Adobe 0x4c167c: maxShiftDeg = max(30.0, 0.9 * neighborGap), converted to [0, 6] sextants (/ 60.0).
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

    /// Exact Adobe Camera Raw PV6 `RGB -> MMHG` (`0xf216f4`, `c = 0.5`).
    /// Returns `(mLo, mHi, H in [0, 6], chroma = mHi - mLo)`.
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

    /// Exact Adobe Camera Raw PV6 `MMHG -> RGB` (`0xf21e7c`, exact algebraic inverse of `rgbToMMHG`).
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

    @inline(__always)
    private static func applyColorMixerAndSaturation(
        _ rgb: SIMD3<Float>,
        params: Params,
        luts: TransferLUTs,
        hueLUT: [SIMD4<Float>]?
    ) -> SIMD3<Float> {
        let mmhg = rgbToMMHG(rgb)
        var mLo = mmhg.x
        var mHi = mmhg.y
        var h = mmhg.z
        let chroma = mmhg.w

        if params.monochrome {
            var bw = proPhotoLight(rgb)
            if params.grayMixerActive, chroma > 1e-5, let hLUT = hueLUT {
                let grayMix = sampleHueLUT360(hLUT, hueSextant: h).w
                if grayMix != 0 {
                    let c = clamp01(chroma)
                    let c1 = c * (2.0 - c)
                    let c2 = c1 * (2.0 - c1)
                    let c3 = c2 * (2.0 - c2)
                    let d = c3 * grayMix * 0.55
                    bw = clamp01(bw * (1.0 + d * max(0, 1.0 - bw)))
                }
            }
            return SIMD3(repeating: clamp01(bw))
        }

        guard chroma > 1e-7 else { return rgb }

        // 1. Exact Adobe Camera Raw Vibrance (`0xf2302c` pos / `0xf231ac` neg) in MMHG.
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

        // 2. Exact Adobe Camera Raw 8-Band HSL Color Mixer (`0xf22600`).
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

        // 3. Global Saturation using the exact same MMHG saturation operator.
        if params.saturation != 0 {
            applyMMHGSaturation(mLo: &mLo, mHi: &mHi, satAdj: params.saturation)
        }

        return clamp01(mmhgToRGB(mLo: mLo, mHi: mHi, hue: h))
    }

    // MARK: - Exact Adobe Camera Raw `cr_stage_SplitTone` / `cr_split_tone_function` Color Grading

    /// Exact Adobe `0x8f43cc` wheel-hue -> ProPhoto-luminance-preserving RGB gains (`0.2880859375 R + 0.7119140625 G = 1`).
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

    /// Builds a 1025-entry 3×1D per-channel LUT in MelissaRGB implementing Adobe Camera Raw's
    /// exact `cr_split_tone_function` (`0x8f4114`, `0x8f49a4`, `0x8f5020`).
    private static func makeColorGradeLUT(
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
        @inline(__always) func srgbEnc(_ x: Double) -> Double {
            if x <= 0 { return 0 }
            if x <= 0.0031308 { return 12.92 * x }
            return 1.055 * pow(x, 1.0 / 2.4) - 0.055
        }
        @inline(__always) func srgbDec(_ v: Double) -> Double {
            if v <= 0 { return 0 }
            if v <= 0.04045 { return v / 12.92 }
            return pow((v + 0.055) / 1.055, 2.4)
        }

        // Exact Adobe 0x8f4114 wheel parameters
        let sGain = adobeWheelRGB(hueDeg: Double(grades[0].hue), sat01: Double(grades[0].sat), lo: 0.05, hi: 2.5, invert: false)
        let hRaw = adobeWheelRGB(hueDeg: Double(grades[2].hue), sat01: Double(grades[2].sat), lo: 0.2, hi: 2.5, invert: true)
        let hGain = SIMD3<Double>(repeating: 3.0) - hRaw

        // Midtone & Global color offsets in [-1, 1] scaled by sat01 (exact 0x8f41c0 / 0x8f4208 -> 0x8f43cc)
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

        let pivotLin = srgbDec(0.5 + 0.4 * bal)
        let kBal = (1.0 - pivotLin) / max(1e-6, pivotLin)
        let blendWarp = rational(Double(blending), 3.0 / 7.0)
        let mid50Lin = srgbDec(0.5)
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

        let n = 1024
        var lut = [SIMD4<Float>](repeating: .zero, count: n + 1)
        for i in 0...n {
            let mel = Double(i) / Double(n)
            let lin = srgbDec(mel)
            let rOut = srgbEnc(evalChannel(lin, sG: sGain.x, hG: hGain.x, mC: mColor.x, gC: gColor.x))
            let gOut = srgbEnc(evalChannel(lin, sG: sGain.y, hG: hGain.y, mC: mColor.y, gC: gColor.y))
            let bOut = srgbEnc(evalChannel(lin, sG: sGain.z, hG: hGain.z, mC: mColor.z, gC: gColor.z))
            lut[i] = SIMD4(Float(rOut), Float(gOut), Float(bOut), 0)
        }
        return lut
    }

    @inline(__always)
    private static func applyColorGrade(_ rgb: SIMD3<Float>, lut: [SIMD4<Float>]) -> SIMD3<Float> {
        @inline(__always) func sample(_ v: Float, lane: Int) -> Float {
            let c = clamp01(v) * 1024.0
            let i = min(1023, Int(c))
            return lut[i][lane] + (lut[i + 1][lane] - lut[i][lane]) * (c - Float(i))
        }
        return SIMD3(sample(rgb.x, lane: 0), sample(rgb.y, lane: 1), sample(rgb.z, lane: 2))
    }

    // MARK: - Fast Guided Filter (O(N), Edge-Preserving, Halo-Free)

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
            let v = min(4.0, max(0, gSub[i]))
            gClamped[i] = v
            gg[i] = v * v
        }

        let meanI = try boxMean2D(gClamped, width: sw, height: sh, radius: rSub)
        let meanII = try boxMean2D(gg, width: sw, height: sh, radius: rSub)

        var a = [Float](repeating: 0, count: n)
        var b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let mi = meanI[i]
            let varI = max(0, meanII[i] - mi * mi)
            let ai = varI / (varI + eps)
            a[i] = ai
            b[i] = mi * (1.0 - ai)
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
            let gv = min(2.0, max(0, gSub[i]))
            let pv = pSub[i]
            gClamped[i] = gv
            gg[i] = gv * gv
            gp[i] = gv * pv
        }

        let meanI = try boxMean2D(gClamped, width: sw, height: sh, radius: rSub)
        let meanP = try boxMean2D(pSub, width: sw, height: sh, radius: rSub)
        let meanII = try boxMean2D(gg, width: sw, height: sh, radius: rSub)
        let meanIP = try boxMean2D(gp, width: sw, height: sh, radius: rSub)

        var a = [Float](repeating: 0, count: n)
        var b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let mi = meanI[i]
            let mp = meanP[i]
            let varI = max(0, meanII[i] - mi * mi)
            let covIP = meanIP[i] - mi * mp
            let ai = covIP / (varI + eps)
            a[i] = ai
            b[i] = mp - ai * mi
        }
        let meanA = try boxMean2D(a, width: sw, height: sh, radius: rSub)
        let meanB = try boxMean2D(b, width: sw, height: sh, radius: rSub)
        return GuidedCoefficients(a: meanA, b: meanB, w: sw, h: sh)
    }

    private static func downsampleArea(
        _ src: [Float], width: Int, height: Int, sw: Int, sh: Int, factor: Int
    ) -> [Float] {
        var dst = [Float](repeating: 0, count: sw * sh)
        dst.withUnsafeMutableBufferPointer { dBuf in
            src.withUnsafeBufferPointer { sBuf in
                guard let dBase = dBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                let dPtr = MutPtr(base: dBase)
                let sPtr = RawPtr(base: sBase)
                let chunks = min(sh, 8)
                let rowsPer = (sh + chunks - 1) / chunks
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    let y0 = chunk * rowsPer
                    let y1 = min(sh, y0 + rowsPer)
                    for dy in y0..<y1 {
                        let sy0 = dy * factor
                        let sy1 = min(height, sy0 + factor)
                        let hCount = sy1 - sy0
                        for dx in 0..<sw {
                            let sx0 = dx * factor
                            let sx1 = min(width, sx0 + factor)
                            let wCount = sx1 - sx0
                            var sum: Float = 0
                            for sy in sy0..<sy1 {
                                let rowOff = sy * width
                                for sx in sx0..<sx1 { sum += sPtr.base[rowOff + sx] }
                            }
                            dPtr.base[dy * sw + dx] = sum / Float(hCount * wCount)
                        }
                    }
                }
            }
        }
        return dst
    }

    // MARK: - Separable O(N) Box Blur, 3-Tap Binomial Blur & van Herk 2D Sliding Min

    private static func boxMean2D(_ src: [Float], width: Int, height: Int, radius: Int) throws -> [Float] {
        guard radius > 0, width > 0, height > 0 else { return src }
        let count = width * height
        var temp = [Float](repeating: 0, count: count)
        var dst = [Float](repeating: 0, count: count)
        let invWin = 1.0 / Double(2 * radius + 1)

        try temp.withUnsafeMutableBufferPointer { tBuf in
            try src.withUnsafeBufferPointer { sBuf in
                guard let tBase = tBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                let tPtr = MutPtr(base: tBase)
                let sPtr = RawPtr(base: sBase)
                let lastX = width - 1
                try parallelRows(height: height) { yStart, yEnd in
                    for y in yStart..<yEnd {
                        let row = y * width
                        var sum = Double(sPtr.base[row]) * Double(radius + 1)
                        for k in 1...radius { sum += Double(sPtr.base[row + min(lastX, k)]) }
                        tPtr.base[row] = Float(sum * invWin)
                        for x in 1..<width {
                            let addX = min(lastX, x + radius)
                            let remX = max(0, x - radius - 1)
                            sum += Double(sPtr.base[row + addX]) - Double(sPtr.base[row + remX])
                            tPtr.base[row + x] = Float(sum * invWin)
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
                        var sum = Double(tPtr.base[x]) * Double(radius + 1)
                        for k in 1...radius { sum += Double(tPtr.base[min(lastY, k) * width + x]) }
                        dPtr.base[x] = Float(sum * invWin)
                        for y in 1..<height {
                            let addY = min(lastY, y + radius)
                            let remY = max(0, y - radius - 1)
                            sum += Double(tPtr.base[addY * width + x]) - Double(tPtr.base[remY * width + x])
                            dPtr.base[y * width + x] = Float(sum * invWin)
                        }
                    }
                }
            }
        }
        return dst
    }

    private static func binomialBlur3Tap(_ src: [Float], width: Int, height: Int) throws -> [Float] {
        guard width >= 2, height >= 2 else { return src }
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
                        tPtr.base[row] = 0.75 * sPtr.base[row] + 0.25 * sPtr.base[row + 1]
                        if width > 2 {
                            for x in 1..<lastX {
                                tPtr.base[row + x] = 0.25 * (sPtr.base[row + x - 1] + sPtr.base[row + x + 1]) + 0.5 * sPtr.base[row + x]
                            }
                        }
                        tPtr.base[row + lastX] = 0.75 * sPtr.base[row + lastX] + 0.25 * sPtr.base[row + lastX - 1]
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

    /// Exact ProPhoto RGB (ROMM RGB) CIE Y luminance weights matching `tables.json`.
    @inline(__always)
    private static func proPhotoLight(_ rgb: SIMD3<Float>) -> Float {
        rgb.x * 0.2880 + rgb.y * 0.7119 + rgb.z * 0.0001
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

    /// Maximum scalar `k >= 0` such that `luma + k * chromaVec` remains within `[0, 1]^3`.
    @inline(__always)
    private static func maxGamutChromaScale(luma: Float, chromaVec: SIMD3<Float>) -> Float {
        var kMax: Float = 1e6
        let hi = max(0, 1.0 - luma)
        let lo = max(0, luma)
        if chromaVec.x > 1e-6 { kMax = min(kMax, hi / chromaVec.x) }
        else if chromaVec.x < -1e-6 { kMax = min(kMax, lo / -chromaVec.x) }
        if chromaVec.y > 1e-6 { kMax = min(kMax, hi / chromaVec.y) }
        else if chromaVec.y < -1e-6 { kMax = min(kMax, lo / -chromaVec.y) }
        if chromaVec.z > 1e-6 { kMax = min(kMax, hi / chromaVec.z) }
        else if chromaVec.z < -1e-6 { kMax = min(kMax, lo / -chromaVec.z) }
        return max(0, kMax)
    }

    @inline(__always)
    private static func rgbToHue(_ rgb: SIMD3<Float>, maxVal: Float, chroma: Float) -> Float {
        var hue: Float
        if rgb.x == maxVal {
            hue = 60.0 * (rgb.y - rgb.z) / chroma
        } else if rgb.y == maxVal {
            hue = 120.0 + 60.0 * (rgb.z - rgb.x) / chroma
        } else {
            hue = 240.0 + 60.0 * (rgb.x - rgb.y) / chroma
        }
        if hue < 0 { hue += 360.0 }
        if hue >= 360.0 { hue -= 360.0 }
        return hue
    }

    @inline(__always)
    private static func hueChromaToRGB(hue: Float, chroma: Float, minimum: Float) -> SIMD3<Float> {
        let h = ((hue / 60.0).truncatingRemainder(dividingBy: 6.0) + 6.0).truncatingRemainder(dividingBy: 6.0)
        let secondary = chroma * (1.0 - abs(h.truncatingRemainder(dividingBy: 2.0) - 1.0))
        let primary: SIMD3<Float>
        switch Int(h) {
        case 0: primary = SIMD3(chroma, secondary, 0)
        case 1: primary = SIMD3(secondary, chroma, 0)
        case 2: primary = SIMD3(0, chroma, secondary)
        case 3: primary = SIMD3(0, secondary, chroma)
        case 4: primary = SIMD3(secondary, 0, chroma)
        default: primary = SIMD3(chroma, 0, secondary)
        }
        return primary + SIMD3(repeating: minimum)
    }
}
