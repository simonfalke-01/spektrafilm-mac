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
                let inc = min(100.0, max(-100.0, finiteNumber("IncrementalTemperature")))
                deltaMired = (inc / 100.0) * 115.0
            } else if !isAsShot, wbMode.caseInsensitiveCompare("Custom") == .orderedSame,
                      settings.values["Temperature"] != nil {
                let kelvin = min(50_000.0, max(2_000.0, finiteNumber("Temperature", 5500)))
                deltaMired = (1_000_000.0 / 5500.0) - (1_000_000.0 / kelvin)
            } else {
                deltaMired = 0
            }

            let tintNorm: Double
            if settings.values["IncrementalTint"] != nil {
                tintNorm = min(100.0, max(-100.0, finiteNumber("IncrementalTint"))) / 100.0
            } else if !isAsShot, wbMode.caseInsensitiveCompare("Custom") == .orderedSame,
                      settings.values["Tint"] != nil {
                tintNorm = min(150.0, max(-150.0, finiteNumber("Tint"))) / 100.0
            } else {
                tintNorm = 0
            }

            let wbOn = abs(deltaMired) > 1e-6 || abs(tintNorm) > 1e-6
            self.wbActive = wbOn
            self.wbMatrix = wbOn
                ? NativePostDevelop.bradfordWhiteBalanceMatrix(deltaMired: deltaMired, tintNorm: tintNorm)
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

    private static func bradfordWhiteBalanceMatrix(deltaMired: Double, tintNorm: Double) -> simd_float3x3 {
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
        let duv = tintNorm * 0.032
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

                            if params.whites != 0 { rgb = applyWhites(rgb, whites: params.whites) }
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
                                    if params.whites != 0 { rgb = applyWhites(rgb, whites: params.whites) }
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
                                if params.whites != 0 { rgb = applyWhites(rgb, whites: params.whites) }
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
            rgb = applyColorMixerAndSaturation(rgb, params: params, hueLUT: frameLUTs.hueMixer)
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

    @inline(__always)
    private static func whitesCurve(_ x: Float, whites: Float) -> Float {
        if x <= 0 { return 0 }
        let u = min(x, 1.0)
        // Calibrated to Adobe cr_white_expand_curve / cr_white_reduce_curve in MelissaRGB.
        let w = 0.22 + 0.78 * (u * u * (3.0 - 2.0 * u))
        if whites >= 0 {
            let scale = 1.0 / (1.0 - 0.38 * whites)
            return x * (1.0 + (scale - 1.0) * w)
        } else {
            return x * (1.0 + 0.28 * whites * w)
        }
    }

    @inline(__always)
    private static func applyWhites(_ rgb: SIMD3<Float>, whites: Float) -> SIMD3<Float> {
        let perChan = SIMD3(whitesCurve(rgb.x, whites: whites),
                            whitesCurve(rgb.y, whites: whites),
                            whitesCurve(rgb.z, whites: whites))
        let l = max(0, proPhotoLight(rgb))
        guard l > 1e-5 else { return perChan }
        let lumScaled = rgb * (whitesCurve(l, whites: whites) / l)
        return perChan * 0.5 + lumScaled * 0.5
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

    /// PV2012 S-curve in MelissaRGB pivoting at 18% linear gray (`0.461` MelissaRGB),
    /// strictly monotonic and anchored at 0 and 1.
    private static func makeContrastLUT(_ contrast: Float) -> [Float] {
        let n = 1024
        let pivot = 0.461
        let gammaP = log(0.5) / log(pivot)
        let invGammaP = 1.0 / gammaP
        let k = exp2(Double(contrast) * 0.80)

        var lut = [Float](repeating: 0, count: n + 1)
        lut[0] = 0
        lut[n] = 1
        for i in 1..<n {
            let x = Double(i) / Double(n)
            let u = pow(x, gammaP)
            let uOut = u <= 0.5
                ? 0.5 * pow(2.0 * u, k)
                : 1.0 - 0.5 * pow(2.0 * (1.0 - u), k)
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
        let perChan = SIMD3(lookup1024(lut, c.x), lookup1024(lut, c.y), lookup1024(lut, c.z))
        let l = proPhotoLight(c)
        guard l > 1e-5 else { return perChan }
        let lumScaled = clamp01(c * (lookup1024(lut, l) / l))
        return perChan * 0.65 + lumScaled * 0.35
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

    @inline(__always)
    private static func applyMasterCurve(_ rgb: SIMD3<Float>, lut: [Float], refine: Float) -> SIMD3<Float> {
        let curved = SIMD3(lookup1024(lut, rgb.x), lookup1024(lut, rgb.y), lookup1024(lut, rgb.z))
        if refine >= 0.9999 { return curved }

        let l = proPhotoLight(rgb)
        let lTarget = lookup1024(lut, l)
        let chromaVec = rgb - SIMD3(repeating: l)
        let preserved: SIMD3<Float>

        if lTarget <= 1e-5 {
            preserved = .zero
        } else if lTarget >= 1.0 - 1e-5 {
            preserved = SIMD3(repeating: 1.0)
        } else if l <= 1e-5 || l >= 1.0 - 1e-5 {
            preserved = SIMD3(repeating: lTarget)
        } else {
            let kSat: Float = lTarget <= l
                ? (lTarget / l)
                : min(lTarget / l, (lTarget * (1.0 - lTarget)) / max(1e-5, l * (1.0 - l)))
            let kClamped = min(kSat, maxGamutChromaScale(luma: lTarget, chromaVec: chromaVec))
            preserved = clamp01(SIMD3(repeating: lTarget) + chromaVec * kClamped)
        }

        return preserved + (curved - preserved) * refine
    }

    // MARK: - 8-Band HSL Color Mixer, B&W GrayMixer, Vibrance & Saturation

    /// Builds a 512-entry hue LUT with exact Partition of Unity between adjacent Lightroom bands:
    /// Red (0°), Orange (30°), Yellow (60°), Green (120°), Aqua (180°), Blue (240°), Purple (280°), Magenta (320°).
    /// Layout: `.x = hueShiftDeg`, `.y = satFactor`, `.z = lumShift`, `.w = grayShift`.
    private static func makeHueMixerLUT(bands: [SIMD3<Float>], grayMixer: [Float]) -> [SIMD4<Float>] {
        let centers: [Float] = [0, 30, 60, 120, 180, 240, 280, 320]
        let posTravel: [Float] = [28, 28, 45, 45, 45, 36, 36, 36]
        let negTravel: [Float] = [36, 28, 28, 45, 45, 45, 36, 36]

        let n = 512
        var lut = [SIMD4<Float>](repeating: SIMD4(0, 1, 0, 0), count: n)

        for idx in 0..<n {
            let h = Float(idx) * (360.0 / Float(n))
            var i = 7
            for k in 0..<7 where h >= centers[k] && h < centers[k + 1] {
                i = k
                break
            }
            let next = (i + 1) & 7
            let hLo = centers[i]
            let hHi: Float = (i == 7) ? 360.0 : centers[next]
            let t = (h - hLo) / (hHi - hLo)
            let wNext = t * t * (3.0 - 2.0 * t)
            let wCurr = 1.0 - wNext

            let bCurr = bands[i]
            let bNext = bands[next]
            let dhCurr = bCurr.x >= 0 ? bCurr.x * posTravel[i] : bCurr.x * negTravel[i]
            let dhNext = bNext.x >= 0 ? bNext.x * posTravel[next] : bNext.x * negTravel[next]
            let deltaHue = wCurr * dhCurr + wNext * dhNext

            let satMix = wCurr * bCurr.y + wNext * bNext.y
            let satFactor: Float = satMix >= 0 ? (1.0 + satMix * 0.85) : max(0, 1.0 + satMix)

            let lumMix = wCurr * bCurr.z + wNext * bNext.z
            let grayMix = wCurr * grayMixer[i] + wNext * grayMixer[next]
            lut[idx] = SIMD4(deltaHue, satFactor, lumMix, grayMix)
        }
        return lut
    }

    @inline(__always)
    private static func sampleHueLUT(_ lut: [SIMD4<Float>], hue: Float) -> SIMD4<Float> {
        let pos = hue * (512.0 / 360.0)
        let i0 = Int(pos) & 511
        let i1 = (i0 + 1) & 511
        return lut[i0] + (lut[i1] - lut[i0]) * (pos - floorf(pos))
    }

    @inline(__always)
    private static func applyColorMixerAndSaturation(
        _ rgb: SIMD3<Float>,
        params: Params,
        hueLUT: [SIMD4<Float>]?
    ) -> SIMD3<Float> {
        let l = proPhotoLight(rgb)
        let maxVal = max(rgb.x, max(rgb.y, rgb.z))
        let minVal = min(rgb.x, min(rgb.y, rgb.z))
        let chroma = maxVal - minVal

        if params.monochrome {
            var bw = l
            if params.grayMixerActive, chroma > 1e-5, let hLUT = hueLUT {
                let hue = rgbToHue(rgb, maxVal: maxVal, chroma: chroma)
                let grayMix = sampleHueLUT(hLUT, hue: hue).w
                if grayMix != 0 {
                    let satWeight = smoothstep(0.0, 0.30, chroma / max(maxVal, 1e-5))
                    let dG = grayMix * satWeight * 0.50
                    bw = dG >= 0
                        ? clamp01(bw + dG * (1.0 - bw) * smoothstep(0.0, 0.12, bw))
                        : clamp01(bw * (1.0 + dG * 0.85))
                }
            }
            return SIMD3(repeating: clamp01(bw))
        }

        guard chroma > 1e-5 else { return rgb }

        let hue = rgbToHue(rgb, maxVal: maxVal, chroma: chroma)
        let satHSV = clamp01(chroma / max(maxVal, 1e-5))

        var hueShift: Float = 0
        var hslSatScale: Float = 1
        var lTarget = l

        if params.hslActive, let hLUT = hueLUT {
            let entry = sampleHueLUT(hLUT, hue: hue)
            // Earlier chroma onset so subtle skin/sky tones respond like Lightroom's cr_hsl_tuner.
            let satWeight = smoothstep(0.0, 0.15, satHSV)
            hueShift = entry.x * satWeight
            hslSatScale = entry.y
            let lumMix = entry.z
            if lumMix != 0 {
                // Multiplicative stop-like luminance shift with highlight shoulder protection.
                let gain = exp2f(lumMix * satWeight * 0.85)
                if gain >= 1.0 {
                    let lifted = l * gain
                    lTarget = clamp01(l + (lifted - l) * (1.0 - l * 0.55))
                } else {
                    lTarget = clamp01(l * gain)
                }
            }
        }

        var vibScale: Float = 1
        if params.vibrance != 0 {
            let v = params.vibrance
            if v > 0 {
                let skinDist = min(abs(hue - 25.0), 360.0 - abs(hue - 25.0))
                let skinProtect = 1.0 - 0.60 * (1.0 - smoothstep(0.0, 32.0, skinDist))
                vibScale = 1.0 + v * 0.95 * powf(1.0 - satHSV, 1.35) * skinProtect
            } else {
                vibScale = 1.0 + v * (0.55 + 0.20 * satHSV)
            }
        }

        let globSatScale: Float = params.saturation >= 0
            ? (1.0 + params.saturation * 0.90)
            : max(0, 1.0 + params.saturation)

        let totalSat = max(0, hslSatScale * vibScale * globSatScale)
        if totalSat <= 1e-5 { return SIMD3(repeating: lTarget) }

        let baseRGB = hueShift != 0
            ? hueChromaToRGB(hue: hue + hueShift, chroma: chroma, minimum: minVal)
            : rgb
        let chromaVec = baseRGB - SIMD3(repeating: proPhotoLight(baseRGB))
        let kEff = min(totalSat, maxGamutChromaScale(luma: lTarget, chromaVec: chromaVec))
        return clamp01(SIMD3(repeating: lTarget) + chromaVec * kEff)
    }

    // MARK: - Lightroom 3-Way + Global Color Grading

    private static func makeColorGradeLUT(
        grades: [GradeWheel],
        blending: Float,
        balance: Float
    ) -> [SIMD4<Float>] {
        let tints: [SIMD3<Float>] = grades.map { wheel in
            let pure = hueChromaToRGB(hue: wheel.hue, chroma: 1, minimum: 0)
            return pure - SIMD3(repeating: proPhotoLight(pure))
        }

        let balGamma = exp2f(-balance * 1.15)
        let spread = 0.06 + blending * 0.44
        let sLo = max(0.0, 0.35 - spread)
        let sHi = min(1.0, 0.35 + spread)
        let hLo = max(0.0, 0.65 - spread)
        let hHi = min(1.0, 0.65 + spread)

        var lut = [SIMD4<Float>](repeating: .zero, count: 256)
        for i in 0..<256 {
            let l = Float(i) / 255.0
            let lBal = l > 0 ? powf(l, balGamma) : 0

            let wShadow = 1.0 - smoothstep(sLo, sHi, lBal)
            let wHighlight = smoothstep(hLo, hHi, lBal)
            let wMidStrict = max(0.0, 1.0 - wShadow - wHighlight)
            let wMidBroad = 4.0 * lBal * (1.0 - lBal)
            let wMidtone = wMidStrict * (1.0 - blending * 0.5) + wMidBroad * (blending * 0.5)

            let envS = 0.12 + 0.88 * smoothstep(0.0, 0.10, l)
            let envH = 0.12 + 0.88 * (1.0 - smoothstep(0.90, 1.0, l))
            let envG = 0.15 + 0.85 * sinf(l * .pi)

            let colorShift = (
                tints[0] * (powf(grades[0].sat, 1.12) * wShadow * envS)
                + tints[1] * (powf(grades[1].sat, 1.12) * wMidtone)
                + tints[2] * (powf(grades[2].sat, 1.12) * wHighlight * envH)
                + tints[3] * (powf(grades[3].sat, 1.12) * envG)
            ) * 0.30

            let dL = (grades[0].lum * wShadow
                + grades[1].lum * wMidtone
                + grades[2].lum * wHighlight
                + grades[3].lum) * 0.22
            let lumEnv: Float = dL >= 0 ? (0.30 + 0.70 * (1.0 - l)) : (0.30 + 0.70 * l)
            let targetL = clamp01(l + dL * lumEnv)

            lut[i] = SIMD4(colorShift.x, colorShift.y, colorShift.z, targetL)
        }
        return lut
    }

    @inline(__always)
    private static func applyColorGrade(_ rgb: SIMD3<Float>, lut: [SIMD4<Float>]) -> SIMD3<Float> {
        let l = clamp01(proPhotoLight(rgb))
        let pos = l * 255.0
        let i = min(254, Int(pos))
        let entry = lut[i] + (lut[i + 1] - lut[i]) * (pos - Float(i))

        let shift = SIMD3(entry.x, entry.y, entry.z)
        let targetL = entry.w

        let graded: SIMD3<Float>
        if abs(targetL - l) > 1e-5 {
            if l > 1e-4 {
                let chromaVec = rgb - SIMD3(repeating: l)
                let kSat: Float = targetL <= l
                    ? (targetL / l)
                    : min(targetL / l, (targetL * (1.0 - targetL)) / max(1e-5, l * (1.0 - l)))
                let kClamped = min(kSat, maxGamutChromaScale(luma: targetL, chromaVec: chromaVec))
                graded = SIMD3(repeating: targetL) + chromaVec * kClamped
            } else {
                graded = SIMD3(repeating: targetL)
            }
        } else {
            graded = rgb
        }

        let combinedChroma = (graded - SIMD3(repeating: targetL)) + shift
        let kMax = maxGamutChromaScale(luma: targetL, chromaVec: combinedChroma)
        return clamp01(SIMD3(repeating: targetL) + combinedChroma * min(1.0, kMax))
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
