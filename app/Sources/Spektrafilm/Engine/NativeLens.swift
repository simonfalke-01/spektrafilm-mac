import Foundation
import CoreImage
import SpektraEngine

enum NativeLens {
    private static let files = Bundle.main.urls(forResourcesWithExtension: "xml", subdirectory: "lensfun-db") ?? []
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
        var camera: LensInfo.Camera?
        var lenses = [String:LensInfo.Profile]()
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
                    let fields = entry.elements(forName:"calibration").flatMap { $0.children ?? [] }.compactMap(\.name)
                    let profile = LensInfo.Profile(maker:maker, model:name, label:name.hasPrefix(maker) ? name : maker+" "+name,
                       distortion:fields.contains("distortion"), vignetting:fields.contains("vignetting"), chromaticAberration:fields.contains("tca"))
                    lenses[profile.id] = profile
                }
            }
        }
        let choices = lenses.values.sorted { $0.label < $1.label }
        let wanted = key(shot.lensModel)
        let match = choices.first { !wanted.isEmpty && [key($0.model),key($0.label)].contains(wanted) }
            ?? choices.first { wanted.count >= 7 && (key($0.model).contains(wanted) || wanted.contains(key($0.model))) }
        return LensInfo(shot:shot,camera:camera,automatic:match,lenses:choices)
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
            let params = [coeff,SIMD4(d("k2"),v("k1"),v("k2"),v("k3")),chroma("r"),chroma("b")]
            let frame = RGBImage(rendering:image)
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

private extension XMLElement {
    func text(_ tag: String) -> String { elements(forName:tag).first?.stringValue ?? "" }
    func number(_ name: String, _ fallback: Double = 0) -> Double { Double(attribute(forName:name)?.stringValue ?? "") ?? fallback }
}
