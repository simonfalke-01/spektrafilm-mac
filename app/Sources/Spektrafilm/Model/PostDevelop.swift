import Foundation

enum LightroomValue: Codable, Equatable, Sendable {
    case number(Double), text(String), integers([Int]), boolean(Bool)

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let text = try? value.decode(String.self) { self = .text(text) }
        else if let integers = try? value.decode([Int].self) { self = .integers(integers) }
        else { self = .boolean(try value.decode(Bool.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case let .number(number): try value.encode(number)
        case let .text(text): try value.encode(text)
        case let .integers(integers): try value.encode(integers)
        case let .boolean(boolean): try value.encode(boolean)
        }
    }
}

struct PostDevelopSettings: Codable, Equatable, Sendable {
    var presetName: String?
    var values: [String: LightroomValue] = [:]

    static let mixerBands = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]
    static let identityCurve = [0, 0, 255, 255]

    var isActive: Bool { !values.isEmpty }

    func number(_ key: String, default fallback: Double = 0) -> Double {
        if case let .number(value) = values[key] { return value }
        return fallback
    }

    mutating func setNumber(_ value: Double, for key: String) {
        values[key] = .number(value)
        if key == "IncrementalTemperature" || key == "IncrementalTint" {
            values["WhiteBalance"] = .text("Custom")
            values["Temperature"] = nil
            values["Tint"] = nil
        }
    }

    func curve(_ key: String) -> [Int] {
        if case let .integers(points) = values[key], Self.validCurve(points) { return points }
        return Self.identityCurve
    }

    mutating func setCurve(_ points: [Int], for key: String) {
        guard Self.validCurve(points) else { return }
        values[key] = .integers(points)
        values["ToneCurveName2012"] = .text("Custom")
    }

    static func validCurve(_ points: [Int]) -> Bool {
        guard points.count >= 4, points.count.isMultiple(of: 2),
              points.allSatisfy((0...255).contains) else { return false }
        let inputs = stride(from: 0, to: points.count, by: 2).map { points[$0] }
        return zip(inputs, inputs.dropFirst()).allSatisfy { $0.0 < $0.1 }
    }

    var hasParametricCurveEdits: Bool {
        abs(number("ParametricShadows")) > 0.001
            || abs(number("ParametricDarks")) > 0.001
            || abs(number("ParametricLights")) > 0.001
            || abs(number("ParametricHighlights")) > 0.001
            || abs(number("ParametricShadowSplit", default: 25) - 25) > 0.001
            || abs(number("ParametricMidtoneSplit", default: 50) - 50) > 0.001
            || abs(number("ParametricHighlightSplit", default: 75) - 75) > 0.001
    }

    mutating func resetParametricCurve() {
        for key in ["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights",
                    "ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit"] {
            values[key] = nil
        }
    }

    // Point-curve coordinates use the sRGB transfer function on ProPhoto primaries.
    static func curveEncode(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
    }

    static func curveDecode(_ y: Double) -> Double {
        y <= 0.04045 ? y / 12.92 : pow((y + 0.055) / 1.055, 2.4)
    }

    /// Exact Adobe Camera Raw ProPhoto 1.8 smooth transfer function (`0xed1b14`, linear -> 1.8 encoded).
    /// C1-continuous cubic Hermite below `tLin = 0.00082118790552` (slope 32 at 0), `x^(1/1.8)` above.
    static func proPhoto18Encode(_ x: Double) -> Double {
        if x <= 0 { return 0 }
        let tLin = 0.00082118790552
        if x > tLin {
            return pow(x, 1.0 / 1.8)
        }
        let u = x / tLin
        let v = 1.0 - u
        let m0 = 0.02627801297664 // 32 * tLin
        let tEnc = 0.019310851
        let m1 = -0.010728250572282737
        return (m0 * u) * v * v + u * u * ((2.0 - u + v) * tEnc + m1 * v)
    }

    /// Exact inverse of `proPhoto18Encode` (`0xed1bd0`, 1.8 encoded -> linear).
    static func proPhoto18Decode(_ y: Double) -> Double {
        if y <= 0 { return 0 }
        let tEnc = 0.019310851
        if y >= tEnc {
            return pow(y, 1.8)
        }
        let tLin = 0.00082118790552
        let m0 = 0.02627801297664
        let m1 = -0.010728250572282737
        // Monotone cubic Hermite on u in [0, 1]; 5 Newton iterations reach full IEEE-754 double precision.
        var u = min(max(y / tEnc, 0), 1)
        for _ in 0..<6 {
            let v = 1.0 - u
            let f = (m0 * u) * v * v + u * u * ((3.0 - 2.0 * u) * tEnc + m1 * v) - y
            let df = m0 * (v * v - 2.0 * u * v) + 6.0 * u * v * tEnc + m1 * (2.0 * u - 3.0 * u * u)
            if abs(df) < 1e-18 { break }
            u = min(max(u - f / df, 0), 1)
        }
        return u * tLin
    }

    /// Exact Adobe Camera Raw `dng_spline_solver` (`0xe42e4c`): C2 natural cubic tridiagonal spline
    /// evaluated at arbitrary `x` in `[0, 1]`, with flat clamping outside shifted endpoints and `[0, 1]` clamp.
    struct NaturalCubicSpline: Sendable {
        let xs: [Double]
        let ys: [Double]
        let s: [Double]

        init(points: [Int]) {
            guard PostDevelopSettings.validCurve(points) else {
                self.xs = [0, 1]
                self.ys = [0, 1]
                self.s = [0, 0]
                return
            }
            let n = points.count / 2
            var xs = [Double](repeating: 0, count: n)
            var ys = [Double](repeating: 0, count: n)
            for i in 0..<n {
                xs[i] = Double(points[i * 2]) / 255.0
                ys[i] = Double(points[i * 2 + 1]) / 255.0
            }
            self.xs = xs
            self.ys = ys

            var s = [Double](repeating: 0, count: n)
            if n >= 3 {
                let m = n - 2
                var h = [Double](repeating: 0, count: n - 1)
                for i in 0..<(n - 1) { h[i] = xs[i + 1] - xs[i] }

                var cPrime = [Double](repeating: 0, count: m)
                var dPrime = [Double](repeating: 0, count: m)
                for k in 0..<m {
                    let i = k + 1
                    let a = h[i - 1]
                    let b = 2.0 * (h[i - 1] + h[i])
                    let c = h[i]
                    let d = 6.0 * ((ys[i + 1] - ys[i]) / h[i] - (ys[i] - ys[i - 1]) / h[i - 1])
                    if k == 0 {
                        cPrime[0] = c / b
                        dPrime[0] = d / b
                    } else {
                        let denom = b - a * cPrime[k - 1]
                        cPrime[k] = c / denom
                        dPrime[k] = (d - a * dPrime[k - 1]) / denom
                    }
                }
                s[n - 2] = dPrime[m - 1]
                if m >= 2 {
                    for k in stride(from: m - 2, through: 0, by: -1) {
                        s[k + 1] = dPrime[k] - cPrime[k] * s[k + 2]
                    }
                }
            }
            self.s = s
        }

        func evaluate(_ x: Double) -> Double {
            let n = xs.count
            if n < 2 { return min(max(x, 0), 1) }
            if x <= xs[0] { return min(max(ys[0], 0), 1) }
            if x >= xs[n - 1] { return min(max(ys[n - 1], 0), 1) }

            var lo = 0
            var hi = n - 1
            while hi - lo > 1 {
                let mid = (lo + hi) >> 1
                if xs[mid] <= x { lo = mid } else { hi = mid }
            }
            let h = xs[lo + 1] - xs[lo]
            if h <= 1e-12 { return min(max(ys[lo], 0), 1) }
            let dx = x - xs[lo]
            let s0 = s[lo]
            let s1 = s[lo + 1]
            let a = (s1 - s0) / (6.0 * h)
            let b = 0.5 * s0
            let c = (ys[lo + 1] - ys[lo]) / h - h * (2.0 * s0 + s1) / 6.0
            let value = ((a * dx + b) * dx + c) * dx + ys[lo]
            return min(max(value, 0), 1)
        }
    }

    /// Exact CameraRaw PV2012 Natural Cubic Spline sampled on the 0...255 point-curve grid.
    static func sampleCurve(_ points: [Int]) -> [Float] {
        guard validCurve(points) else {
            return (0...255).map { Float($0) / 255 }
        }
        let spline = NaturalCubicSpline(points: points)
        return (0...255).map { Float(spline.evaluate(Double($0) / 255.0)) }
    }

    /// Exact CameraRaw PV2012 Parametric Curve (`0x94e660` ctor + `0x94edcc` evaluator).
    /// Operates directly on linear ProPhoto `[0, 1]` using ProPhoto 1.8 decoded split points.
    struct ParametricCurve: Sendable {
        let darkA: Double      // [x19+0x08] from ParametricDarks
        let darkB: Double      // [x19+0x10]
        let lightA: Double     // [x19+0x18] from ParametricLights
        let lightB: Double     // [x19+0x20]
        let shadowA: Double    // [x19+0x28] from ParametricShadows
        let shadowB: Double    // [x19+0x30]
        let highlightA: Double // [x19+0x38] from ParametricHighlights
        let highlightB: Double // [x19+0x40]
        let midLin: Double     // [x19+0x48]
        let kLow: Double       // [x19+0x50] Mobius warp parameter on [0, midLin]
        let kMid: Double       // [x19+0x58] Mobius warp parameter on [0, 1]
        let kHigh: Double      // [x19+0x60] Mobius warp parameter on [midLin, 1]
        let isIdentity: Bool

        private static func quad(_ u: Double) -> Double {
            0.5 * u * u + 1.5 * u + 1.0
        }

        private static func lowSideParams(_ v: Double) -> (Double, Double) {
            if v >= 0 {
                return (quad(v / 100.0), 1.0)
            } else if v >= -50.0 {
                return (quad((v * 90.0 / 50.0) / 100.0), 1.0)
            } else {
                let d = v + 50.0
                let u1 = (d / 5.0 - 90.0) / 100.0
                let u2 = (2.0 * d) / 100.0
                return (quad(u1), quad(u2))
            }
        }

        private static func highSideParams(_ v: Double) -> (Double, Double) {
            if v <= 0 {
                return (quad(v / -100.0), 1.0)
            } else if v <= 50.0 {
                return (quad((v * -90.0 / 50.0) / 100.0), 1.0)
            } else {
                let d = 50.0 - v
                let u1 = (d / 5.0 - 90.0) / 100.0
                let u2 = (2.0 * d) / 100.0
                return (quad(u1), quad(u2))
            }
        }

        init(shadows: Double, darks: Double, lights: Double, highlights: Double,
             shadowSplit: Double = 25, midtoneSplit: Double = 50, highlightSplit: Double = 75) {
            self.isIdentity = abs(shadows) < 1e-6 && abs(darks) < 1e-6 && abs(lights) < 1e-6 && abs(highlights) < 1e-6
            (self.darkA, self.darkB) = Self.lowSideParams(min(max(darks, -100), 100))
            (self.lightA, self.lightB) = Self.highSideParams(min(max(lights, -100), 100))
            (self.shadowA, self.shadowB) = Self.lowSideParams(min(max(shadows, -100), 100))
            (self.highlightA, self.highlightB) = Self.highSideParams(min(max(highlights, -100), 100))

            var splits = [shadowSplit * 0.01, midtoneSplit * 0.01, highlightSplit * 0.01]
            splits.sort()
            var sLow = splits[0]
            let sMid = splits[1]
            var sHigh = splits[2]
            var span = sHigh - sLow
            if !(span > 0) {
                sLow = sMid - 0.1
                sHigh = sMid + 0.1
                span = sHigh - sLow
            }

            let loBase = min(sLow, 0.1)
            let hiBase = max(sHigh, 0.9)
            let scale = 0.8 / (hiBase - loBase)
            var lowM = (sLow - loBase) * scale + 0.1
            var highM = (sHigh - loBase) * scale + 0.1
            var spanM = highM - lowM
            if spanM < 0.2 {
                lowM = ((lowM - 0.1) * 0.6) / (0.8 - spanM) + 0.1
                highM = lowM + 0.2
                spanM = highM - lowM
            }
            var midM = ((sMid - sLow) / span) * spanM + lowM
            midM = min(midM, highM - 0.1)
            midM = max(midM, lowM + 0.1)

            // Decode split points from ProPhoto 1.8 perceptual space into Linear ProPhoto (`0x94ebdc..0x94ec64`)
            let midLin = PostDevelopSettings.proPhoto18Decode(midM)
            let lowLin = PostDevelopSettings.proPhoto18Decode(lowM)
            let highLin = PostDevelopSettings.proPhoto18Decode(highM)
            self.midLin = midLin
            self.kMid = (1.0 - midLin) / max(midLin, 1e-9)
            let relLow = lowLin / max(midLin, 1e-9)
            self.kLow = (1.0 - relLow) / max(relLow, 1e-9)
            let relHigh = (highLin - midLin) / max(1.0 - midLin, 1e-9)
            self.kHigh = (1.0 - relHigh) / max(relHigh, 1e-9)
        }

        private static func warp(_ t: Double, k: Double) -> Double {
            let num = k * t
            return num / max(num + (1.0 - t), 1e-12)
        }

        private static func unwarp(_ t: Double, k: Double) -> Double {
            return t / max(t + k * (1.0 - t), 1e-12)
        }

        /// Evaluates the parametric curve in Linear ProPhoto `[0, 1]` (`0x94edcc`).
        func evaluateLinear(_ xIn: Double) -> Double {
            if isIdentity { return min(max(xIn, 0), 1) }
            if xIn <= 0 { return 0 }
            if xIn >= 1 { return 1 }

            var x = xIn
            if x < midLin {
                var u = Self.warp(x / midLin, k: kLow)
                u = u * ((1.0 - u) * (shadowA + (2.0 - shadowA) * u) + u * u)
                u = u * ((1.0 - u) * (shadowB + (2.0 - shadowB) * u) + u * u)
                x = midLin * Self.unwarp(u, k: kLow)
            } else {
                let denom = 1.0 - midLin
                var u = Self.warp((x - midLin) / denom, k: kHigh)
                u = u * ((1.0 - u) * (1.0 + (2.0 - highlightA) * u) + u * u)
                u = u * ((1.0 - u) * (1.0 + (2.0 - highlightB) * u) + u * u)
                x = midLin + denom * Self.unwarp(u, k: kHigh)
            }

            var u = Self.warp(x, k: kMid)
            u = u * ((1.0 - u) * (darkA + (3.0 - lightA - darkA) * u) + u * u)
            u = u * ((1.0 - u) * (darkB + (3.0 - lightB - darkB) * u) + u * u)
            return min(max(Self.unwarp(u, k: kMid), 0), 1)
        }

        /// Evaluates the parametric curve in ProPhoto 1.8 perceptual coordinates `[0, 1]` (matching LrC's UI graph).
        func evaluateEncoded(_ xEnc: Double) -> Double {
            if isIdentity { return min(max(xEnc, 0), 1) }
            let lin = PostDevelopSettings.proPhoto18Decode(min(max(xEnc, 0), 1))
            return PostDevelopSettings.proPhoto18Encode(evaluateLinear(lin))
        }
    }

    /// Samples the Parametric Curve across `0...255` in ProPhoto 1.8 perceptual space for UI display.
    static func sampleParametricCurve(shadows: Double, darks: Double, lights: Double, highlights: Double,
                                      shadowSplit: Double = 25, midtoneSplit: Double = 50,
                                      highlightSplit: Double = 75) -> [Float] {
        let curve = ParametricCurve(shadows: shadows, darks: darks, lights: lights, highlights: highlights,
                                    shadowSplit: shadowSplit, midtoneSplit: midtoneSplit, highlightSplit: highlightSplit)
        return (0...255).map { Float(curve.evaluateEncoded(Double($0) / 255.0)) }
    }
}

struct LightroomPreset: Identifiable, Sendable {
    let id: URL
    let settings: PostDevelopSettings

    static func library(at folder: URL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/Adobe/CameraRaw/Settings")) -> [Self] {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles]) else { return [] }
        return files.compactMap { item -> Self? in
            guard let url = item as? URL, url.pathExtension.lowercased() == "xmp" else { return nil }
            return try? read(url)
        }.sorted { ($0.settings.presetName ?? "").localizedStandardCompare($1.settings.presetName ?? "") == .orderedAscending }
    }

    static func read(_ url: URL) throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return Self(id: url, settings: try parse(Data(contentsOf: url), fallbackName: url.deletingPathExtension().lastPathComponent))
    }

    static func parse(_ data: Data, fallbackName: String) throws -> PostDevelopSettings {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.values.keys.contains(where: { $0 != "ProcessVersion" && $0 != "WhiteBalance" }) else {
            throw parser.parserError ?? CocoaError(.fileReadCorruptFile)
        }
        return PostDevelopSettings(presetName: reader.name ?? fallbackName, values: reader.values)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        static let cameraRaw = "http://ns.adobe.com/camera-raw-settings/1.0/"
        static let curveKeys = Set(["ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"])
        static let textKeys = Set(["WhiteBalance", "ProcessVersion", "ToneCurveName2012", "CameraProfile"])
        static let booleanKeys = Set(["ConvertToGrayscale"])
        static let numberKeys = Set([
            "IncrementalTemperature", "IncrementalTint", "Temperature", "Tint",
            "Exposure2012", "Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012",
            "Texture", "Clarity2012", "Dehaze", "Vibrance", "Saturation", "CurveRefineSaturation",
            "ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights",
            "ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit",
            "SplitToningShadowHue", "SplitToningShadowSaturation", "SplitToningHighlightHue",
            "SplitToningHighlightSaturation", "SplitToningBalance", "ColorGradeShadowLum",
            "ColorGradeMidtoneHue", "ColorGradeMidtoneSat", "ColorGradeMidtoneLum",
            "ColorGradeHighlightLum", "ColorGradeGlobalHue", "ColorGradeGlobalSat", "ColorGradeGlobalLum",
            "ColorGradeBlending",
            "PostCropVignetteAmount", "PostCropVignetteMidpoint", "PostCropVignetteFeather",
            "PostCropVignetteRoundness", "PostCropVignetteStyle", "PostCropVignetteHighlightContrast",
            "ShadowTint", "RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation",
            "Sharpness", "SharpenRadius", "SharpenDetail", "SharpenEdgeMasking"
        ] + ["HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment"].flatMap { prefix in
            PostDevelopSettings.mixerBands.map { prefix + $0 }
        } + PostDevelopSettings.mixerBands.map { "GrayMixer" + $0 })

        var name: String?
        var values: [String: LightroomValue] = [:]
        private var descriptionDepth: Int?
        private var depth = 0
        private var sequence: String?
        private var items: [String] = []
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            depth += 1
            text = ""
            if descriptionDepth == nil, element == "Description",
               namespaceURI == "http://www.w3.org/1999/02/22-rdf-syntax-ns#" {
                descriptionDepth = depth
                for (key, value) in attributes {
                    if let name = key.split(separator: ":").last { store(String(name), value: value) }
                }
            }
            if let descriptionDepth, depth == descriptionDepth + 1, namespaceURI == Self.cameraRaw,
               element == "Name" || Self.curveKeys.contains(element) {
                sequence = element
                items.removeAll()
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            defer { depth -= 1; text = "" }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if sequence != nil, element == "li", !value.isEmpty { items.append(value) }
            guard let descriptionDepth, depth == descriptionDepth + 1, namespaceURI == Self.cameraRaw else { return }
            if sequence == element {
                if element == "Name" { name = items.first }
                else {
                    let points = items.flatMap { $0.split(separator: ",") }.compactMap {
                        Int($0.trimmingCharacters(in: .whitespaces))
                    }
                    if points.count == items.count * 2, PostDevelopSettings.validCurve(points) {
                        values[element] = .integers(points)
                    }
                }
                sequence = nil
            } else {
                store(element, value: value)
            }
        }

        private func store(_ key: String, value: String) {
            if Self.textKeys.contains(key), !value.isEmpty { values[key] = .text(value) }
            if Self.booleanKeys.contains(key) {
                switch value.lowercased() {
                case "true", "1": values[key] = .boolean(true)
                case "false", "0": values[key] = .boolean(false)
                default: break
                }
            }
            if Self.numberKeys.contains(key), let number = Double(value), number.isFinite { values[key] = .number(number) }
        }
    }
}
