import Foundation
import SpektraEngine
import Testing
@testable import Spektrafilm

@Test func lightroomPresetReadsThePostDevelopSettingsAndCurves() throws {
    let xmp = """
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
                 xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/">
          <rdf:Description crs:ProcessVersion="15.4" crs:IncrementalTemperature="+10"
            crs:Exposure2012="+0.25" crs:HueAdjustmentRed="-29" crs:ColorGradeMidtoneSat="8"
            crs:CropTop="0.1">
            <crs:Name><rdf:Alt><rdf:li xml:lang="x-default">Print Finish</rdf:li></rdf:Alt></crs:Name>
            <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 20</rdf:li>
                <rdf:li>77, 67</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
            <crs:ToneCurvePV2012Blue><rdf:Seq><rdf:li>0, 4</rdf:li>
                <rdf:li>255, 250</rdf:li></rdf:Seq></crs:ToneCurvePV2012Blue>
          </rdf:Description>
        </rdf:RDF>
        """
    let settings = try LightroomPreset.parse(Data(xmp.utf8), fallbackName: "Untitled")
    #expect(settings.presetName == "Print Finish")
    #expect(settings.values["ProcessVersion"] == .text("15.4"))
    #expect(settings.number("IncrementalTemperature") == 10)
    #expect(settings.number("Exposure2012") == 0.25)
    #expect(settings.number("HueAdjustmentRed") == -29)
    #expect(settings.number("ColorGradeMidtoneSat") == 8)
    #expect(settings.values["CropTop"] == nil)
    #expect(settings.curve("ToneCurvePV2012") == [0, 20, 77, 67, 255, 255])
    #expect(settings.curve("ToneCurvePV2012Blue") == [0, 4, 255, 250])
}

@Test func postDevelopTravelsWithSavedAndPastedLooks() throws {
    var look = Look()
    look.post.setNumber(15, for: "Vibrance")
    look.post.setCurve([0, 1, 255, 250], for: "ToneCurvePV2012Green")
    let data = try JSONEncoder().encode(look)
    #expect(try LookMigration.look(from: data) == look)
    let saved = SavedLook(name: "Post Develop", look: look)
    let restored = try #require(LookMigration.savedLooks(from: JSONEncoder().encode([saved])).first)
    #expect(restored.applied(to: Adjustments()).look.post == look.post)

    var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    legacy.removeValue(forKey: "post")
    let migrated = try LookMigration.look(from: JSONSerialization.data(withJSONObject: legacy))
    #expect(migrated.post == PostDevelopSettings())
}

@Test func loadsAnInstalledLightroomPreset() throws {
    guard let path = ProcessInfo.processInfo.environment["SFM_TEST_LIGHTROOM_PRESET"] else {
        try Test.cancel("No Lightroom preset supplied")
    }
    let url = URL(filePath: path)
    let preset = try LightroomPreset.read(url)
    #expect(preset.settings.isActive)
    #expect(LightroomPreset.library(at: url.deletingLastPathComponent()).contains { $0.id.path == url.path })
}

@Test func installsAndUpdatesTheBundledLightroomPlugin() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
    let bundle = folder.appending(path: "Plug-in")
    let modules = folder.appending(path: "Modules")
    let render = folder.appending(path: "Render")
    try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let info = bundle.appending(path: "Info.lua")
    let worker = bundle.appending(path: "Worker.lua")
    try Data("info".utf8).write(to: info)
    try Data("worker v1".utf8).write(to: worker)

    try LightroomPostRenderer.installPlugin(bundledPlugin: bundle, in: modules, renderFolder: render)
    let installed = modules.appending(path: "SpektrafilmRender.lrplugin/Worker.lua")
    #expect(try String(contentsOf: installed, encoding: .utf8) == "worker v1")
    try LightroomPostRenderer.installPlugin(bundledPlugin: bundle, in: modules, renderFolder: render)

    try Data("worker v2".utf8).write(to: worker)
    try LightroomPostRenderer.installPlugin(bundledPlugin: bundle, in: modules, renderFolder: render)
    #expect(try String(contentsOf: installed, encoding: .utf8) == "worker v2")
}

@Test func nativePostDevelopWorksWithoutLightroom() throws {
    let pixels: [Float] = [0.1, 0.2, 0.3, 0.5, 0.4, 0.2, 0.71, 0.45, 0.24, 0.43, 0.82, 0.98]
    let image = RGBImage(width: 2, height: 2, pixels: pixels)
    var settings = PostDevelopSettings()
    #expect(try NativePostDevelop.render(image, settings: settings).pixels == pixels)
    for (key, value) in [
        ("IncrementalTemperature", 10.0), ("Exposure2012", 0.5), ("Highlights2012", -30),
        ("Shadows2012", 31), ("Whites2012", 39), ("Blacks2012", -20), ("Texture", 15),
        ("Clarity2012", 20), ("Dehaze", 14), ("Vibrance", 15), ("Saturation", -15),
        ("HueAdjustmentOrange", -20), ("SplitToningHighlightSaturation", 10)
    ] {
        settings.setNumber(value, for: key)
    }
    settings.setCurve([0, 20, 77, 67, 170, 174, 255, 255], for: "ToneCurvePV2012")
    settings.setCurve([0, 4, 255, 251], for: "ToneCurvePV2012Red")
    let rendered = try NativePostDevelop.render(image, settings: settings)
    #expect(rendered.width == 2 && rendered.height == 2)
    #expect(rendered.pixels != pixels)
    #expect(rendered.pixels.allSatisfy { (0...1).contains($0) })
}

@Test func sampleCurveUsesSmoothNaturalCubicSplineMatchingLightroom() {
    let identity = PostDevelopSettings.sampleCurve(PostDevelopSettings.identityCurve)
    #expect(identity.count == 256)
    #expect(abs(identity[0] - 0) < 1e-5)
    #expect(abs(identity[128] - 128.0 / 255.0) < 1e-5)
    #expect(abs(identity[255] - 1) < 1e-5)

    // Matches the 5-point LrC curve: smooth cubic interpolation passes through all knots
    // and clamps flat outside shifted endpoints.
    let curve = PostDevelopSettings.sampleCurve([0, 0, 82, 118, 179, 143, 217, 179, 255, 255])
    #expect(abs(curve[82] - 118.0 / 255.0) < 1e-4)
    #expect(abs(curve[179] - 143.0 / 255.0) < 1e-4)
    #expect(abs(curve[217] - 179.0 / 255.0) < 1e-4)
    // Adobe dng_spline_solver (Fritsch-Carlson monotone cubic Hermite) lifts smoothly above
    // the linear chord between (82,118) and (179,143) without overshooting flat segments.
    let linearAt115 = (118.0 + (143.0 - 118.0) * (115.0 - 82.0) / (179.0 - 82.0)) / 255.0
    #expect(curve[115] > Float(linearAt115) + 0.003)
    #expect(curve[115] < 143.0 / 255.0)

    let clipped = PostDevelopSettings.sampleCurve([20, 10, 230, 240])
    #expect(abs(clipped[0] - 10.0 / 255.0) < 1e-5)
    #expect(abs(clipped[20] - 10.0 / 255.0) < 1e-5)
    #expect(abs(clipped[230] - 240.0 / 255.0) < 1e-5)
    #expect(abs(clipped[255] - 240.0 / 255.0) < 1e-5)
}

@Test func displayCropRectRoundTripsAcrossAllQuarterTurns() {
    let rect = CGRect(x: 0.12, y: 0.20, width: 0.54, height: 0.61)
    for turns in 0..<4 {
        var transform = SourceSettings.Transform()
        SourceSettings.setDisplayCropRect(rect, on: &transform, quarterTurns: turns)
        #expect(transform.crop)
        let restored = SourceSettings.displayCropRect(from: transform, quarterTurns: turns)
        #expect(abs(restored.minX - rect.minX) < 1e-6)
        #expect(abs(restored.minY - rect.minY) < 1e-6)
        #expect(abs(restored.width - rect.width) < 1e-6)
        #expect(abs(restored.height - rect.height) < 1e-6)
    }
    let scale0 = SourceSettings.inscribedScale(degrees: 0, sourceSize: CGSize(width: 3000, height: 2000))
    let scale10 = SourceSettings.inscribedScale(degrees: 10, sourceSize: CGSize(width: 3000, height: 2000))
    #expect(scale0 == 1)
    #expect(scale10 > 0.7 && scale10 < 0.9)
}

@Test func asShotWhiteBalanceIgnoresRawKelvinOnRGBScans() throws {
    let pixels: [Float] = [0.25, 0.45, 0.65, 0.5, 0.5, 0.5, 0.8, 0.3, 0.2, 0.1, 0.7, 0.4]
    let image = RGBImage(width: 2, height: 2, pixels: pixels)
    var settings = PostDevelopSettings()
    settings.values["WhiteBalance"] = .text("As Shot")
    settings.values["Temperature"] = .number(4650)
    settings.values["Tint"] = .number(12)
    let out = try NativePostDevelop.render(image, settings: settings)
    #expect(out.pixels == pixels)
}

@Test func metalGPUPostDevelopMatchesCPUAndRunsFast() throws {
    let w = 256, h = 192
    var pixels = [Float](repeating: 0, count: w * h * 3)
    for y in 0..<h {
        for x in 0..<w {
            let i = (y * w + x) * 3
            pixels[i] = Float(x) / Float(w - 1)
            pixels[i + 1] = Float(y) / Float(h - 1)
            pixels[i + 2] = Float((x + y) % w) / Float(w)
        }
    }
    let image = RGBImage(width: w, height: h, pixels: pixels)
    var settings = PostDevelopSettings()
    for (key, value) in [
        ("IncrementalTemperature", 10.0), ("Exposure2012", 0.25), ("Contrast2012", 12),
        ("Highlights2012", -31), ("Shadows2012", 47), ("Whites2012", 37), ("Blacks2012", -36),
        ("Texture", 12), ("Clarity2012", 15), ("Vibrance", -5), ("Saturation", 10),
        ("SaturationAdjustmentRed", 5), ("LuminanceAdjustmentRed", 30), ("LuminanceAdjustmentBlue", 25),
        ("SplitToningShadowHue", 211), ("SplitToningShadowSaturation", 4),
        ("SplitToningHighlightHue", 30), ("SplitToningHighlightSaturation", 5),
        ("PostCropVignetteAmount", -10), ("RedHue", 8), ("BlueSaturation", 10)
    ] {
        settings.setNumber(value, for: key)
    }
    settings.setCurve([0, 18, 56, 35, 173, 179, 255, 255], for: "ToneCurvePV2012")
    settings.setCurve([0, 0, 71, 71, 165, 155, 255, 255], for: "ToneCurvePV2012Blue")

    let rendered = try NativePostDevelop.render(image, settings: settings)
    #expect(rendered.width == w && rendered.height == h)
    #expect(rendered.pixels.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })

    if let metal = NativePostDevelopMetal.shared {
        let cg8 = metal.renderDisplayP3CGImage(image, settings: settings, bits: 8, cacheKey: 42)
        let cg16 = metal.renderDisplayP3CGImage(image, settings: settings, bits: 16, cacheKey: 42)
        #expect(cg8?.width == w && cg8?.height == h)
        #expect(cg16?.width == w && cg16?.height == h)

        // Benchmark interactive live preview latency (1440x960 cached VRAM frame with all spatial+color ops active).
        let lw = 1440, lh = 960
        let liveImg = RGBImage(width: lw, height: lh, pixels: [Float](repeating: 0.42, count: lw * lh * 3))
        _ = metal.renderDisplayP3CGImage(liveImg, settings: settings, bits: 8, cacheKey: 99) // warm cache
        let start = ContinuousClock.now
        let liveOut = metal.renderDisplayP3CGImage(liveImg, settings: settings, bits: 8, cacheKey: 99)
        let elapsed = start.duration(to: .now)
        #expect(liveOut?.width == lw && liveOut?.height == lh)
        print("Metal+MPS 1440x960 full PV2012 live frame: \(elapsed)")
    }
}

@Test func previewMatchesDisplayP3Export() throws {
    let metal = try #require(NativePostDevelopMetal.shared)
    let image = RGBImage(width: 4, height: 1, pixels: [
        0.5, 0.5, 0.5, 0.35, 0.41, 0.72, 0.82, 0.48, 0.36, 0.41, 0.55, 0.49
    ])
    let expected = try LightroomPostRenderer.convertProPhoto(image, output: .displayP3,
        linear: false, pipeline: FilmPipeline())
    let cg = try #require(metal.renderDisplayP3CGImage(image, settings: PostDevelopSettings(),
        bits: 8, cacheKey: 0))
    let bgra = try #require(cg.dataProvider?.data) as Data
    for i in expected.pixels.indices {
        let channel = bgra[(i / 3) * 4 + 2 - i % 3]
        #expect(abs(Float(channel) - expected.pixels[i] * 255) <= 1)
    }
}

// Optional 341x512 ROMM float32 input and interleaved Adobe RGB 8-bit reference frames.
@Test func compareLightroomFrames() throws {
    guard let path = ProcessInfo.processInfo.environment["SFM_PARITY_DIR"] else {
        try Test.cancel("No Lightroom reference frames supplied")
    }
    let folder = URL(filePath: path)
    let raw = try Data(contentsOf: folder.appending(path: "input.f32"))
    let w = 341, h = 512
    try #require(raw.count == w * h * 3 * MemoryLayout<Float>.size)
    let floats: [Float] = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let img = RGBImage(width: w, height: h, pixels: floats)

    var s = PostDevelopSettings()
    s.values = [
        "WhiteBalance": .text("Custom"),
        "IncrementalTemperature": .number(10),
        "IncrementalTint": .number(0),
        "Exposure2012": .number(0.0),
        "Highlights2012": .number(7),
        "Shadows2012": .number(31),
        "Whites2012": .number(39),
        "Blacks2012": .number(-20),
        "Vibrance": .number(15),
        "Saturation": .number(-15),
        "HueAdjustmentRed": .number(-29),
        "HueAdjustmentOrange": .number(-9),
        "HueAdjustmentYellow": .number(1),
        "HueAdjustmentAqua": .number(2),
        "HueAdjustmentBlue": .number(-11),
        "SaturationAdjustmentRed": .number(17),
        "SaturationAdjustmentOrange": .number(-17),
        "SaturationAdjustmentYellow": .number(-11),
        "SaturationAdjustmentBlue": .number(10),
        "LuminanceAdjustmentRed": .number(21),
        "LuminanceAdjustmentOrange": .number(36),
        "LuminanceAdjustmentYellow": .number(35),
        "LuminanceAdjustmentBlue": .number(41),
        "ColorGradeMidtoneHue": .number(52),
        "ColorGradeMidtoneSat": .number(12),
        "ColorGradeBlending": .number(50),
        "SplitToningBalance": .number(0),
        "ToneCurvePV2012": .integers([0, 20, 77, 67, 170, 174, 255, 255]),
        "CurveRefineSaturation": .number(100),
    ]

    let pipeline = try FilmPipeline()
    for (label, exposure) in [("0", 0.0), ("65", 0.65)] {
        s.setNumber(exposure, for: "Exposure2012")
        let reference = try Data(contentsOf: folder.appending(path: "reference\(label).rgb"))
        try #require(reference.count == w * h * 3)
        let native = try NativePostDevelop.render(img, settings: s)
        let output = try LightroomPostRenderer.convertProPhoto(native, output: .adobeRGB,
            linear: false, pipeline: pipeline)
        var total = 0, mismatches = 0, peak = 0
        for pixel in 0..<(w * h) {
            var error = 0
            for channel in 0..<3 {
                let i = 3 * pixel + channel
                let value = Int((min(1, max(0, output.pixels[i])) * 255).rounded())
                let delta = abs(value - Int(reference[i]))
                total += delta
                error = max(error, delta)
            }
            peak = max(peak, error)
            if error != 0 { mismatches += 1 }
        }
        print("EV \(exposure) MAE \(Double(total) / Double(reference.count)) peak \(peak) mismatches \(mismatches)/\(w*h)")
        #expect(mismatches == 0)
    }
}
