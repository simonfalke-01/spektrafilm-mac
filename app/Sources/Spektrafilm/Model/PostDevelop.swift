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

    /// Monotone cubic Hermite spline (Fritsch-Carlson / Brodlie) matching Adobe Camera Raw's
    /// `dng_spline_solver` used by Lightroom Classic PV2012 tone curves, with flat clamping
    /// outside shifted endpoints and output clamped to [0, 1].
    static func sampleCurve(_ points: [Int]) -> [Float] {
        guard validCurve(points) else {
            return (0...255).map { Float($0) / 255 }
        }
        let n = points.count / 2
        let xs = (0..<n).map { Double(points[$0 * 2]) }
        let ys = (0..<n).map { Double(points[$0 * 2 + 1]) / 255.0 }
        let hs = (0..<(n - 1)).map { xs[$0 + 1] - xs[$0] }
        let ss = (0..<(n - 1)).map { (ys[$0 + 1] - ys[$0]) / hs[$0] }

        var m = [Double](repeating: 0, count: n)
        if n == 2 {
            m[0] = ss[0]
            m[1] = ss[0]
        } else {
            // Interior tangents: weighted harmonic mean preserving monotonicity (Adobe DNG SDK dng_spline.cpp).
            for i in 1..<(n - 1) {
                let s0 = ss[i - 1], s1 = ss[i]
                if s0 * s1 > 0 {
                    let w1 = 2 * hs[i] + hs[i - 1]
                    let w2 = hs[i] + 2 * hs[i - 1]
                    m[i] = (w1 + w2) / (w1 / s0 + w2 / s1)
                } else {
                    m[i] = 0
                }
            }
            // Non-centered three-point endpoint tangents clamped to prevent overshoot.
            var m0 = ((2 * hs[0] + hs[1]) * ss[0] - hs[0] * ss[1]) / (hs[0] + hs[1])
            if m0 * ss[0] <= 0 {
                m0 = 0
            } else if ss[0] * ss[1] < 0, abs(m0) > abs(3 * ss[0]) {
                m0 = 3 * ss[0]
            }
            m[0] = m0

            let last = n - 1
            var mn = ((2 * hs[last - 1] + hs[last - 2]) * ss[last - 1] - hs[last - 1] * ss[last - 2])
                / (hs[last - 1] + hs[last - 2])
            if mn * ss[last - 1] <= 0 {
                mn = 0
            } else if ss[last - 1] * ss[last - 2] < 0, abs(mn) > abs(3 * ss[last - 1]) {
                mn = 3 * ss[last - 1]
            }
            m[last] = mn

            // Fritsch-Carlson radial monotonicity cap (alpha^2 + beta^2 <= 9).
            for i in 0..<(n - 1) {
                let s = ss[i]
                if abs(s) < 1e-12 {
                    m[i] = 0
                    m[i + 1] = 0
                } else {
                    let alpha = m[i] / s
                    let beta = m[i + 1] / s
                    let r2 = alpha * alpha + beta * beta
                    if r2 > 9 {
                        let tau = 3.0 / sqrt(r2)
                        m[i] = tau * alpha * s
                        m[i + 1] = tau * beta * s
                    }
                }
            }
        }

        var segment = 0
        return (0...255).map { sample in
            let x = Double(sample)
            if x <= xs[0] { return Float(min(1, max(0, ys[0]))) }
            if x >= xs[n - 1] { return Float(min(1, max(0, ys[n - 1]))) }
            while segment + 2 < n && xs[segment + 1] < x { segment += 1 }
            let h = hs[segment]
            let t = min(1, max(0, (x - xs[segment]) / h))
            let t2 = t * t
            let t3 = t2 * t
            let h00 = 2 * t3 - 3 * t2 + 1
            let h10 = t3 - 2 * t2 + t
            let h01 = -2 * t3 + 3 * t2
            let h11 = t3 - t2
            let value = h00 * ys[segment] + h10 * h * m[segment] + h01 * ys[segment + 1] + h11 * h * m[segment + 1]
            return Float(min(1, max(0, value)))
        }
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
