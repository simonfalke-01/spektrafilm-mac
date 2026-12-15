import Foundation
import CoreImage
import SpektraEngine

enum NativeLens {
    /// The Lensfun database: the app's copy, or one set by tests before first use.
    nonisolated(unsafe) static var files = Bundle.main.urls(forResourcesWithExtension: "xml", subdirectory: "lensfun-db") ?? []
    private static func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
    private static func elements(_ tag: String, in url: URL) -> [XMLElement] {
        (try? XMLDocument(contentsOf: url).rootElement()?.elements(forName: tag)) ?? []
    }

    static func info(_ url: URL) -> LensInfo? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL,nil),
              let tags = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any] else { return nil }
        let exif = tags[kCGImagePropertyExifDictionary] as? [CFString:Any] ?? [:]
        let tiff = tags[kCGImagePropertyTIFFDictionary] as? [CFString:Any] ?? [:]
        let shot = LensInfo.Shot(make: tiff[kCGImagePropertyTIFFMake] as? String ?? "",
            model: tiff[kCGImagePropertyTIFFModel] as? String ?? "", lensMake: exif[kCGImagePropertyExifLensMake] as? String ?? "",
            lensModel: exif[kCGImagePropertyExifLensModel] as? String ?? "", focal: exif[kCGImagePropertyExifFocalLength] as? Double ?? 0,
            aperture: exif[kCGImagePropertyExifFNumber] as? Double ?? 0)
        return info(shot: shot, specification: exif[kCGImagePropertyExifLensSpecification] as? [Double])
    }

    /// The camera and the lens profiles for its mount, with the one matching the shot's lens.
    static func info(shot: LensInfo.Shot, specification: [Double]? = nil) -> LensInfo {
        var camera: LensInfo.Camera?
        var lenses = [String: (profile: LensInfo.Profile, names: [String])]()
        let model = key(shot.model)
        for file in files where camera == nil && !model.isEmpty {
            for entry in elements("camera",in:file) where model == key(entry.text("model")) || model == key(entry.text("maker")+entry.text("model")) {
                camera = .init(maker:entry.text("maker"),model:entry.text("model"),mount:entry.text("mount"))
                break
            }
        }
        if let camera {
            for file in files {
                for entry in elements("lens",in:file) where entry.elements(forName:"mount").contains(where: { $0.stringValue == camera.mount }) {
                    let maker = entry.text("maker"), name = entry.text("model")
                    // Lensfun lists a lens under several names; the English one reads best.
                    let names = entry.elements(forName: "model").compactMap(\.stringValue)
                    let english = entry.elements(forName: "model").first { $0.attribute(forName: "lang")?.stringValue == "en" }?.stringValue ?? name
                    let fields = entry.elements(forName:"calibration").flatMap { $0.children ?? [] }.compactMap(\.name)
                    let profile = LensInfo.Profile(maker:maker, model:name, label:english.hasPrefix(maker) ? english : maker+" "+english,
                       distortion:fields.contains("distortion"), vignetting:fields.contains("vignetting"), chromaticAberration:fields.contains("tca"))
                    lenses[profile.id] = (profile, names)
                }
            }
        }
        let choices = lenses.values.sorted { $0.profile.label < $1.profile.label }
        let match = bestMatch(for: shot, specification: specification, among: choices)
        return LensInfo(shot:shot,camera:camera,automatic:match,lenses:choices.map(\.profile))
    }

    // MARK: Matching the file's lens

    /// The profile for the lens the file names, matched much as Lensfun matches: the focal range and
    /// the maximum aperture must agree; then the most words in common wins, the lens maker counting
    /// too. A file says "17-70mm F/2.8 DiIII-A VC RXD B070X" from "TAMRON" where Lensfun has
    /// "Tamron 17-70mm F/2.8 Di III-A VC RXD", so names are never compared whole.
    static func bestMatch(for shot: LensInfo.Shot, specification: [Double]?,
                          among candidates: [(profile: LensInfo.Profile, names: [String])]) -> LensInfo.Profile? {
        let wanted = shot.lensModel.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return nil }
        var spec = LensSpec(parsing: wanted)
        if let s = specification, s.count == 4, s[0] > 0, s[1] >= s[0] {
            spec.focal = s[0]...s[1]
            if s[2] > 0 { spec.aperture = s[2] }
        }
        let fileMaker = key(shot.lensMake)
        var best: (profile: LensInfo.Profile, score: Double)?
        for candidate in candidates {
            let maker = key(candidate.profile.maker)
            let makerScore = fileMaker.isEmpty ? 0 : (fileMaker == maker || fileMaker.hasPrefix(maker) || maker.hasPrefix(fileMaker) ? 0.5 : -0.3)
            for name in candidate.names {
                // the same name, word for word, is the lens
                if key(name) == key(wanted) || key(name) == key(shot.lensMake + wanted) { return candidate.profile }
                let theirs = LensSpec(parsing: name)
                guard spec.agrees(with: theirs, focal: shot.focal) else { continue }
                let score = wordOverlap(spec.words(dropping: fileMaker), theirs.words(dropping: maker)) + makerScore
                if score > (best?.score ?? 0.6) { best = (candidate.profile, score) }
            }
        }
        return best?.profile
    }

    /// The share of words two names have in common (Dice), counting a word as shared when the other
    /// name contains it ("DiIII" and "Di III", "B070X" and "B070").
    private static func wordOverlap(_ a: [String], _ b: [String]) -> Double {
        guard !a.isEmpty || !b.isEmpty else { return 1 }
        let joinedA = a.joined(), joinedB = b.joined()
        func shared(_ word: String, _ others: [String], _ joined: String) -> Bool {
            others.contains { $0 == word || ($0.count >= 3 && word.hasPrefix($0)) || (word.count >= 3 && $0.hasPrefix(word)) }
                || joined.contains(word)
        }
        let matched = a.filter { shared($0, b, joinedB) }.count + b.filter { shared($0, a, joinedA) }.count
        return Double(matched) / Double(a.count + b.count)
    }

    /// A lens name's focal range and maximum aperture, and the rest of its words.
    struct LensSpec {
        var focal: ClosedRange<Double>?
        var aperture: Double?
        var rest: String

        init(parsing name: String) {
            var text = name
            if let m = text.firstMatch(of: /(?i)(\d+(?:\.\d+)?)(?:\s*-\s*(\d+(?:\.\d+)?))?\s*mm/),
               let low = Double(m.1) {
                focal = low...max(low, m.2.flatMap { Double($0) } ?? low)
                text.replaceSubrange(m.range, with: " ")
            }
            if let m = text.firstMatch(of: /(?i)(?:f\s*\/?\s*|1:)(\d+(?:\.\d+)?)/), let value = Double(m.1) {
                aperture = value
                text.replaceSubrange(m.range, with: " ")
            }
            rest = text
        }

        /// Whether the other name can be the same lens: the same zoom range and widest aperture.
        func agrees(with other: LensSpec, focal shotFocal: Double) -> Bool {
            if let mine = focal, let theirs = other.focal {
                guard abs(mine.lowerBound - theirs.lowerBound) <= 0.5, abs(mine.upperBound - theirs.upperBound) <= 0.5 else { return false }
            } else if let theirs = other.focal, shotFocal > 0 {
                guard shotFocal >= theirs.lowerBound - 0.5, shotFocal <= theirs.upperBound + 0.5 else { return false }
            }
            if let mine = aperture, let theirs = other.aperture, abs(mine - theirs) > 0.11 { return false }
            return true
        }

        /// The remaining words, lowercased, without the maker's name or single letters.
        func words(dropping maker: String) -> [String] {
            rest.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
                .filter { $0.count >= 2 && $0 != maker && !(maker.count >= 4 && maker.hasPrefix($0)) }
        }
    }

    static func correct(_ image: CIImage, info: LensInfo, settings: LensSettings, gpu: GPU) throws -> CIImage {
        let selected = settings.automatic ? info.automatic : info.lenses.first { $0.model == settings.lensModel && $0.maker == settings.lensMaker }
        guard let selected else { return image }
        for file in files {
            guard let lens = elements("lens",in:file).first(where: { $0.text("maker")==selected.maker && $0.text("model")==selected.model }) else { continue }
            func nearest(_ name: String) -> XMLElement? {
                func score(_ row: XMLElement) -> Double {
                    abs(row.number("focal") - info.shot.focal) + abs(row.number("aperture") - info.shot.aperture)
                }
                return lens.elements(forName:"calibration").flatMap { $0.elements(forName:name) }.min { score($0)<score($1) }
            }
            let distortion = nearest("distortion"), vignette = nearest("vignetting"), tca = nearest("tca")
            func d(_ name: String) -> Float { Float((distortion?.number(name) ?? 0)*settings.distortion) }
            func v(_ name: String) -> Float { Float((vignette?.number(name) ?? 0)*settings.vignetting) }
            func chroma(_ c: String) -> SIMD4<Float> {
                guard settings.chromaticAberration, let tca else { return SIMD4(1,0,0,0) }
                let scale = tca.number("v"+c, tca.number("k"+c,1))
                return SIMD4(Float(scale),Float(tca.number("c"+c)),Float(tca.number("b"+c)),0)
            }
            let model = distortion?.attribute(forName:"model")?.stringValue
            var coeff = SIMD4<Float>(1,0,d("k1"),0)
            if model == "poly3" { coeff.x -= d("k1") }
            if model == "ptlens" { coeff = SIMD4(1-d("a")-d("b")-d("c"),d("c"),d("b"),d("a")) }
            let frame = RGBImage(rendering:image)
            // Zoom so every corrected pixel comes from inside the photo, then fold the zoom into the
            // coefficients the kernel evaluates (it reads them at the unzoomed radius).
            let red = chroma("r"), blue = chroma("b")
            let s = fillScale(width: frame.width, height: frame.height, distortion: coeff, k2: d("k2"), red: red, blue: blue)
            let zoomed = SIMD4(s, s*s, s*s*s, s*s*s*s) * coeff
            func radial(_ k: SIMD4<Float>) -> SIMD4<Float> { SIMD4(k.x, k.y*s, k.z*s*s, k.w) }
            let params = [zoomed, SIMD4(d("k2")*pow(s,5), v("k1")*s*s, v("k2")*pow(s,4), v("k3")*pow(s,6)), radial(red), radial(blue)]
            let src = gpu.upload(rgb:frame.pixels,width:frame.width,height:frame.height)
            let dst = gpu.makeTexture(width:frame.width,height:frame.height)
            try gpu.run { encoder in
                gpu.encode("lens_profile", on:encoder,textures:[src,dst],grid:.init(width:frame.width,height:frame.height,depth:1)) {
                    $0.setBytes(params,length:64,index:0)
                }
            }
            return RGBImage(width:frame.width,height:frame.height,pixels:gpu.download(dst)).ciImage
        }
        return image
    }
}

extension NativeLens {
    /// The zoom (Lensfun's auto-scale) at which the corrected photo exactly fills the frame. A
    /// pincushion correction pushes the edges outward: unzoomed, the kernel would read beyond the
    /// photo, and the clamped sampler smears the last row and column into streaks along the edge. A
    /// barrel correction pulls them inward and leaves room to show more of the photo. The largest
    /// zoom-out at which every edge pixel, in every channel, still reads from inside the photo.
    /// Mirrors `lens_profile`: radius over half the short side, `d(r) = k·(1, r, r², r³) + k2·r⁴`,
    /// lateral chromatic aberration scaling red and blue by `t·(1, r, r², 0)`.
    static func fillScale(width: Int, height: Int, distortion k: SIMD4<Float>, k2: Float,
                          red: SIMD4<Float>, blue: SIMD4<Float>) -> Float {
        let w = Float(width), h = Float(height)
        let half = SIMD2(w / 2, h / 2), norm = min(half.x, half.y)
        var edge = [SIMD2<Float>]()
        for i in 0...256 {
            let t = Float(i) / 256
            let x = 0.5 + t * (w - 1), y = 0.5 + t * (h - 1)
            edge += [SIMD2(x, 0.5), SIMD2(x, h - 0.5), SIMD2(0.5, y), SIMD2(w - 0.5, y)]
        }
        func fits(_ s: Float) -> Bool {
            edge.allSatisfy { point in
                let delta = point - half
                let r = (delta * delta).sum().squareRoot() / norm * s
                let powers = SIMD4<Float>(1, r, r * r, r * r * r)
                let d = (k * powers).sum() + k2 * r * r * r * r
                return [Float(1), (red * powers).sum(), (blue * powers).sum()].allSatisfy { lateral in
                    let source = half + delta * (s * d * lateral)
                    return source.x >= 0.5 && source.x <= w - 0.5 && source.y >= 0.5 && source.y <= h - 0.5
                }
            }
        }
        var (low, high): (Float, Float) = (0.5, 2)
        guard fits(low) else { return low }
        if fits(high) { return high }
        for _ in 0..<32 {
            let middle = (low + high) / 2
            if fits(middle) { low = middle } else { high = middle }
        }
        return low
    }
}

private extension XMLElement {
    func text(_ tag: String) -> String { elements(forName:tag).first?.stringValue ?? "" }
    func number(_ name: String, _ fallback: Double = 0) -> Double { Double(attribute(forName:name)?.stringValue ?? "") ?? fallback }
}
