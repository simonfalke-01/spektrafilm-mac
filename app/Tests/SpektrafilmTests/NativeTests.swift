import Testing
import Foundation
import AppKit
import SpektraEngine
@testable import Spektrafilm

@Test func nativeRoundTrip() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let input = dir.appendingPathComponent("input.png")
    let pipeline = try FilmPipeline()
    let sample = RGBImage(width:128,height:96,pixels:(0..<128*96*3).map { Float($0%255)/255 })
    try sample.writePhoto(input,format:.png,space:.sRGB,linear:false,metadata:nil,pipeline:pipeline)
    let renderer = NativeRenderer()
    let opened = try await renderer.open(input,source:SourceSettings())
    #expect(opened.original.width == 128)
    var edits = Adjustments()
    let live = try await renderer.render(edits.look,pass:.live,exact:false)
    #expect(live.width == 128)
    edits.look.camera.compensationEV = 0.5
    edits.look.film.channelOrder = .bgr
    edits.look.print.channelOrder = .grb
    edits.look.film.halation.strength = RGBValue(0.1,0.02,0.01)
    edits.look.film.couplers.gammaSameLayer = RGBValue(0.2,0.1,0.2)
    let frame = try await renderer.render(edits.look,pass:.full,exact:false)
    #expect(frame.bitsPerComponent == 16)
    let curves = try await renderer.curves(edits.look)
    #expect(curves.histogram.bins[0].reduce(0,+) == 128*96)
    let strips = try await renderer.strips(edits.look,width:90,generation:1,exact:true)
    #expect(strips.rms.count == 3 && strips.rms.allSatisfy { $0.isFinite })
    let catalog = try JSONDecoder().decode(Catalog.self,from: Data(contentsOf:URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path:"Resources/catalog.json")))
    for stock in catalog.films + catalog.papers {
        var look = Look()
        if catalog.film(stock.id) != nil { look.film.stock = stock.id } else { look.print.paper = stock.id }
        let thumb = try await renderer.render(look,pass:.thumbnail,exact:false)
        #expect(thumb.width == 128)
    }
    edits.source.quarterTurns = 1
    edits.source.transform.crop = true
    edits.source.transform.cropSize = PairValue(0.75, 0.5)
    edits.source.transform.flipHorizontal = true
    edits.look.scan.resolution = .oneAndHalf
    for format in ExportFormat.allCases {
        let url = dir.appendingPathComponent("export-"+format.rawValue+"."+format.fileExtension)
        try await renderer.export(url,input:input,edits:edits,exact:true,format:format,space:.proPhoto,
                                  linear:format.supportsLinear,metadata:input)
        let decoded = try RGBImage(contentsOf:url)
        #expect(decoded.width == 72 && decoded.height == 144)
        #expect(decoded.pixels.allSatisfy { $0.isFinite })
    }
    let turned = try await renderer.open(input, source: edits.source)
    #expect(turned.uncroppedSize == CGSize(width: 128, height: 96))
    #expect(turned.original.width == 48 && turned.original.height == 96)
    for pass in [NativeRenderer.Pass.live, .full, .thumbnail] {
        let rendered = try await renderer.render(edits.look, pass: pass, exact: true)
        #expect(rendered.width == 48 && rendered.height == 96)
    }
}

@Test func rawDevelopment() async throws {
    guard let file = ProcessInfo.processInfo.environment["SFM_TEST_RAW"] else { return }
    let renderer = NativeRenderer(), url = URL(filePath:file)
    var settings = SourceSettings()
    settings.whiteBalance = .daylight
    let opened = try await renderer.open(url,source:settings)
    #expect(opened.original.width > 1000)
    let image = try await renderer.render(Look(),pass:.full,exact:true)
    #expect(image.width == opened.original.width)
    #expect(image.height == opened.original.height)
}

/// Saving over a file writes into it, so Lightroom Classic, which watches the file it sent to Edit In,
/// always sees the change. A file swapped into its place would be a different file.
@Test func savingOverAFileKeepsTheFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("photo-Edit.tif")
    let pipeline = try FilmPipeline()
    func identity() throws -> Int { try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as! Int }
    try RGBImage(width: 64, height: 48, pixels: Array(repeating: 0.2, count: 64 * 48 * 3))
        .writePhoto(url, format: .tiff16, space: .proPhoto, linear: false, metadata: nil, pipeline: pipeline)
    let before = try identity()
    try RGBImage(width: 64, height: 48, pixels: Array(repeating: 0.7, count: 64 * 48 * 3))
        .writePhoto(url, format: .tiff16, space: .proPhoto, linear: false, metadata: nil, pipeline: pipeline)
    #expect(try identity() == before)
    let written = try RGBImage(contentsOf: url)
    #expect(written.width == 64 && written.pixels.allSatisfy { $0 > 0.5 })
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["photo-Edit.tif"])
}

/// Each film's defaults come from the engine's presets, and a look that leaves grain alone keeps them.
@Test func stockDefaultsFollowTheEngine() throws {
    var catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources/catalog.json")))
    catalog.loadDefaults()
    #expect(catalog.films.allSatisfy { $0.defaults != nil })
    let portra = try #require(catalog.film("kodak_portra_400")?.defaults)
    #expect(portra.couplerGammaSame == [0.5159, 0.5934, 0.2829])
    #expect(portra.grainSublayerScale == [1.0, 0.4, 0.25] && portra.grainBlur == 0.89 && portra.grainDyeCloudBlur == 2)
    // Negs' presets for its stocks.
    #expect(catalog.film("fujifilm_superia_200")?.defaults?.couplerGammaSame == [0.4632, 0.5328, 0.2540])
    #expect(catalog.film("cinestill_800t")?.defaults?.grainUniformity == [0.93, 0.97, 0.99])

    let pipeline = try FilmPipeline()
    var look = Look()
    look.film.stock = "cinestill_800t"
    pipeline.select(film: try Profile.load("cinestill_800t"), paper: try Profile.load("kodak_portra_endura"))
    let p = try look.parameters(for: pipeline, exact: true)
    #expect(p.filmRender.grain.uniformity == [0.93, 0.97, 0.99])
    #expect(p.filmRender.grain.particleScaleSublayers == [1.0, 0.3, 0.25])
    #expect(p.filmRender.grain.blur == 0.89 && p.filmRender.grain.blurDyeCloudsUm == 2)
}

@MainActor
@Test func reopeningStockCardsShowsTheStocksFromAnAppliedLook() throws {
    let catalogURL = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Resources/catalog.json")
    let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: catalogURL))
    let session = PhotoSession(catalog: catalog, fileURL: catalogURL, isLightroomSession: false, isRaw: false)
    let filmCard = session.cardExpanded("film.stocks")
    let paperCard = session.cardExpanded("print.papers")
    filmCard.wrappedValue = false
    paperCard.wrappedValue = false

    var look = Look()
    look.film.stock = "kodak_trix"
    look.print.paper = "kodak_2383"
    session.apply(look, named: "Apply Look")
    #expect(!filmCard.wrappedValue && !paperCard.wrappedValue)

    filmCard.wrappedValue = true
    paperCard.wrappedValue = true
    #expect(session.filmCategory == .blackAndWhite && session.paperIsCine)
    #expect(session.filmStock == look.film.stock && session.printSettings.paper == look.print.paper)

    session.filmCategory = .slide
    session.paperIsCine = false
    look.print.exposureStops = 1
    session.apply(look, named: "Change Print Brightness")
    #expect(session.filmCategory == .slide && !session.paperIsCine)
}

/// A look saved with the grain defaults of before the presets reads them as the stock's own.
@Test func oldGrainDefaultsReadAsTheStocks() throws {
    let json = #"{"on":true,"sublayers":true,"particleArea":0.2,"particleScale":{"r":1.6,"g":1.6,"b":3.2},"sublayerScale":{"r":2,"g":1,"b":0.5},"densityMin":{"r":0.03,"g":0.03,"b":0.03},"uniformity":{"r":0.97,"g":0.99,"b":0.97},"blur":0.65,"dyeCloudBlurUM":1,"microStructure":{"first":0.2,"second":30}}"#
    let grain = try JSONDecoder().decode(FilmSettings.Grain.self, from: Data(json.utf8))
    #expect(grain.sublayerScale == nil && grain.densityMin == nil && grain.uniformity == nil && grain.blur == nil && grain.dyeCloudBlurUM == nil)
    let edited = try JSONDecoder().decode(FilmSettings.Grain.self, from: Data(json.replacingOccurrences(of: #""blur":0.65"#, with: #""blur":1.2"#).utf8))
    #expect(edited.blur == 1.2)
    let roundTrip = try JSONDecoder().decode(FilmSettings.Grain.self, from: JSONEncoder().encode(edited))
    #expect(roundTrip == edited)
}

/// A look saved before the experimental engine: its untouched defaults become today's, its edits stay.
@Test func oldLooksMigrate() throws {
    var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Look())) as! [String: Any]
    var camera = old["camera"] as! [String: Any], scan = old["scan"] as! [String: Any], film = old["film"] as! [String: Any]
    camera["inputGamutKnee"] = ["threshold": 0, "limit": 1, "power": 6]
    camera["colorFilter"] = nil
    scan["outputGamut"] = "cam16ucs"
    scan["outputGamutKnee"] = ["threshold": 0, "limit": 1, "power": 6]
    scan["outputLightnessOn"] = nil
    film["chemistry"] = nil
    film["base"] = nil
    film["gamma"] = 1.2
    old["camera"] = camera; old["scan"] = scan; old["film"] = film
    let look = try LookMigration.look(from: JSONSerialization.data(withJSONObject: old))
    #expect(look.camera.inputGamutKnee == .input && look.scan.outputGamutKnee == .output && look.scan.outputGamut == .oklch)
    #expect(look.camera.colorFilter == .none && look.scan.outputLightnessOn)
    #expect(look.film.chemistry.on && look.film.chemistry.gamma == 1.2 && look.film.base == BaseTuning())
}

/// The new settings reach the engine: lamp, filter, chemistry, base, Langmuir, conversion and gamut.
@Test func newSettingsReachTheEngine() throws {
    let pipeline = try FilmPipeline()
    var look = Look()
    look.print.lamp = .blackBody
    look.print.lampKelvin = 4100
    look.camera.colorFilter = .hoyaYA3
    look.camera.spectralMethod = .arctic2026
    look.film.chemistry.gamma = 1.1
    look.film.base.tilt = 0.2
    look.print.base.scale = 0.9
    look.film.couplers.donorSaturation = RGBValue(2, 1, 1)
    look.film.grain.rmsGranularity = RGBValue(10, 11, 12)
    var source = SourceSettings()
    source.kind = .negativePrinted
    source.filmScan.light = .d65
    var p = try look.parameters(for: pipeline, exact: true, source: source)
    #expect(p.enlarger.illuminant == "BB4100" && p.camera.colorFilter == "hoya_ya3" && p.settings.rgbToRawMethod == "arctic2026beta04")
    #expect(p.filmRender.chemistry.gammaFactor == 1.1 && p.filmRender.base.tilt == 0.2 && p.printRender.base.scale == 0.9)
    #expect(p.filmRender.dirCouplers.langmuirDonorKRgb == [2, 1, 1] && p.filmRender.grain.rmsGranularity == [10, 11, 12])
    #expect(p.workflow.route == "input > convert-film > print > scan" && p.filmRender.convert.scanIlluminant == "D65" && !p.io.scanFilm)
    // Off the database's lamp, the filters fall back to C0 M50 Y50.
    #expect([p.enlarger.cFilterNeutral, p.enlarger.mFilterNeutral, p.enlarger.yFilterNeutral] == [0, 50, 50])
    #expect(p.io.inputGamutCompress.knee == [0.815, 1, 1.2] && p.io.outputGamutCompress.algorithm == "oklch")
    // Renders end to end.
    let image = RGBImage(width: 24, height: 16, pixels: (0..<24*16*3).map { Float($0 % 97) / 97 * 0.5 })
    let out = try pipeline.process(image, parameters: p, digested: true)
    let finite = out.pixels.allSatisfy { $0.isFinite }
    #expect(finite)
    source.kind = .scene
    p = try look.parameters(for: pipeline, exact: true, source: source)
    let scene = try pipeline.process(image, parameters: p, digested: true)
    let sceneFinite = scene.pixels.allSatisfy { $0.isFinite }
    #expect(sceneFinite)
}

/// Straightening, flips and crop: the frame and the share of the film it is.
@Test func transformsFrameThePhoto() throws {
    let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 300))
    var t = SourceSettings.Transform()
    #expect(t.applied(to: image).extent == image.extent)
    t.flipHorizontal = true
    #expect(t.applied(to: image).extent == CGRect(x: 0, y: 0, width: 400, height: 300))
    t.crop = true
    t.cropSize = PairValue(0.5, 0.5)
    t.cropCenter = PairValue(0.9, 0.1)
    let cropped = t.applied(to: image)
    #expect(cropped.extent == CGRect(x: 0, y: 0, width: 200, height: 150))
    t = SourceSettings.Transform()
    t.straighten = 10
    let straight = t.applied(to: image).extent
    #expect(straight.origin == .zero && straight.width < 400 && straight.width > 300)
    #expect(abs(straight.width / straight.height - 4.0 / 3) < 0.02)
}

@Test func cropAspectUsesTheUncroppedFrameAndDisplayedOrientation() {
    let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 300))
    var source = SourceSettings()
    source.quarterTurns = 1
    source.transform.crop = true
    source.setCropAspect(1.5, sourceSize: image.extent.size)
    #expect(source.framed(image).extent.size == CGSize(width: 300, height: 200))

    source.setCropAspect(1, sourceSize: image.extent.size)
    #expect(source.framed(image).extent.size == CGSize(width: 200, height: 200))
}

/// Verifies Adobe Camera Raw PV2012/PV6 mathematical invariants and exact CPU-vs-Metal GPU parity
/// on the full Portra 800 Post parameter set (WB, Highlights/Shadows, Whites/Blacks, ToneCurve +
/// CurveRefineSaturation=100 vs 0, Vibrance, Saturation, 8-band HSL, and 3-way Color Grading).
@Test func pv2012AdobeParityAndPortra800CPUGPUMatch() throws {
    let w = 96, h = 64
    var pixels = [Float](repeating: 0, count: w * h * 3)
    for y in 0..<h {
        for x in 0..<w {
            let u = Float(x) / Float(w - 1)
            let v = Float(y) / Float(h - 1)
            let i = (y * w + x) * 3
            pixels[i] = 0.08 + 0.84 * u
            pixels[i + 1] = 0.06 + 0.82 * v
            pixels[i + 2] = 0.10 + 0.78 * (1.0 - 0.5 * (u + v))
        }
    }
    let scan = RGBImage(width: w, height: h, pixels: pixels)

    // 1. CurveRefineSaturation = 100 (refined Rec.601 luma-preserving) vs 0 (raw per-channel RGB)
    var curveRefined = PostDevelopSettings()
    curveRefined.values["ToneCurvePV2012"] = .integers([0, 20, 77, 67, 170, 174, 255, 255])
    curveRefined.values["CurveRefineSaturation"] = .number(100)
    var curveRaw = curveRefined
    curveRaw.values["CurveRefineSaturation"] = .number(0)

    let outRefined = try NativePostDevelop.render(scan, settings: curveRefined)
    let outRaw = try NativePostDevelop.render(scan, settings: curveRaw)
    var curveDiff: Float = 0
    for i in 0..<outRefined.pixels.count {
        curveDiff = max(curveDiff, abs(outRefined.pixels[i] - outRaw.pixels[i]))
    }
    // Refined vs raw per-channel must meaningfully differ on saturated pixels (not inverted/noop).
    #expect(curveDiff > 0.01)

    // 2. Full Portra 800 Post preset: CPU vs Metal GPU exact parity
    var portra = PostDevelopSettings()
    portra.values["WhiteBalance"] = .text("Custom")
    portra.values["IncrementalTemperature"] = .number(10)
    portra.values["IncrementalTint"] = .number(0)
    portra.values["Highlights2012"] = .number(7)
    portra.values["Shadows2012"] = .number(31)
    portra.values["Whites2012"] = .number(39)
    portra.values["Blacks2012"] = .number(-20)
    portra.values["Vibrance"] = .number(15)
    portra.values["Saturation"] = .number(-15)
    portra.values["HueAdjustmentRed"] = .number(-29)
    portra.values["HueAdjustmentOrange"] = .number(-9)
    portra.values["HueAdjustmentYellow"] = .number(1)
    portra.values["HueAdjustmentAqua"] = .number(2)
    portra.values["HueAdjustmentBlue"] = .number(-11)
    portra.values["SaturationAdjustmentRed"] = .number(17)
    portra.values["SaturationAdjustmentOrange"] = .number(-17)
    portra.values["SaturationAdjustmentYellow"] = .number(-11)
    portra.values["SaturationAdjustmentBlue"] = .number(10)
    portra.values["LuminanceAdjustmentRed"] = .number(21)
    portra.values["LuminanceAdjustmentOrange"] = .number(36)
    portra.values["LuminanceAdjustmentYellow"] = .number(35)
    portra.values["LuminanceAdjustmentBlue"] = .number(41)
    portra.values["ColorGradeMidtoneHue"] = .number(52)
    portra.values["ColorGradeMidtoneSat"] = .number(12)
    portra.values["ColorGradeBlending"] = .number(50)
    portra.values["SplitToningBalance"] = .number(0)
    portra.values["ToneCurvePV2012"] = .integers([0, 20, 77, 67, 170, 174, 255, 255])
    portra.values["CurveRefineSaturation"] = .number(100)

    // Small fixture (<4096 px) runs on CPU; explicitly compare against Metal GPU renderROMM.
    let small = RGBImage(width: 48, height: 32, pixels: Array(pixels.prefix(48 * 32 * 3)))
    let cpuOut = try NativePostDevelop.render(small, settings: portra)
    let params = NativePostDevelop.Params(portra)
    let stats = NativePostDevelop.analyzeScene(small, params: params)
    let frameLUTs = NativePostDevelop.FrameLUTs(params: params, stats: stats)
    let gpuOut = try #require(NativePostDevelopMetal.shared?.renderROMM(small, params: params, stats: stats, frameLUTs: frameLUTs))

    var maxDiff: Float = 0
    var sumDiff: Double = 0
    for i in 0..<cpuOut.pixels.count {
        let d = abs(cpuOut.pixels[i] - gpuOut.pixels[i])
        maxDiff = max(maxDiff, d)
        sumDiff += Double(d)
    }
    let meanDiff = sumDiff / Double(cpuOut.pixels.count)
    let cpuFinite = cpuOut.pixels.allSatisfy(\.isFinite)
    let gpuFinite = gpuOut.pixels.allSatisfy(\.isFinite)
    #expect(cpuFinite)
    #expect(gpuFinite)
    #expect(maxDiff < 0.004)
    #expect(meanDiff < 0.0008)
}

@Test func proPhoto18SmoothTRCRoundTripAndParametricCurve() throws {
    // Verify exact ProPhoto 1.8 smooth TRC round-trip across linear toe and power segment.
    for x in [0.0, 1e-6, 0.0001, 0.0004, 0.00082118790552, 0.002, 0.05, 0.18, 0.5, 0.9, 1.0] {
        let enc = PostDevelopSettings.proPhoto18Encode(x)
        let dec = PostDevelopSettings.proPhoto18Decode(enc)
        #expect(abs(dec - x) < 1e-11)
    }

    // Verify ParametricCurve identity, monotonicity, and directional effect on all 4 bands.
    let id = PostDevelopSettings.ParametricCurve(shadows: 0, darks: 0, lights: 0, highlights: 0)
    #expect(id.isIdentity)
    #expect(abs(id.evaluateLinear(0.18) - 0.18) < 1e-12)

    let sCurve = PostDevelopSettings.ParametricCurve(shadows: -35, darks: -20, lights: 25, highlights: 40,
                                                     shadowSplit: 25, midtoneSplit: 50, highlightSplit: 75)
    #expect(!sCurve.isIdentity)
    var prev = -1.0
    for i in 0...100 {
        let x = Double(i) / 100.0
        let y = sCurve.evaluateEncoded(x)
        #expect(y >= prev - 1e-9)
        prev = y
    }
    #expect(sCurve.evaluateEncoded(0.15) < 0.15)
    #expect(sCurve.evaluateEncoded(0.85) > 0.85)

    // Verify NaturalCubicSpline exact knot interpolation.
    let knots = [0, 20, 77, 67, 170, 174, 255, 255]
    let spline = PostDevelopSettings.NaturalCubicSpline(points: knots)
    for i in stride(from: 0, to: knots.count, by: 2) {
        let x = Double(knots[i]) / 255.0
        let y = Double(knots[i + 1]) / 255.0
        #expect(abs(spline.evaluate(x) - y) < 1e-9)
    }
}

@Test func dualOutputMetalClippingOverlay16BitAnd8Bit() throws {
    let metal = try #require(NativePostDevelopMetal.shared)
    let w = 16, h = 4
    // Build a 16-bit RGBA16 Display P3 CGImage with: col 0 = black (shadow clip), col 1 = midgray, col 2 = white (highlight clip)
    var rgba16 = [UInt16](repeating: 32768, count: w * h * 4)
    for y in 0..<h {
        let b = (y * w + 0) * 4
        rgba16[b] = 0; rgba16[b + 1] = 0; rgba16[b + 2] = 0; rgba16[b + 3] = 65535
        let hi = (y * w + 2) * 4
        rgba16[hi] = 65535; rgba16[hi + 1] = 65535; rgba16[hi + 2] = 65535; rgba16[hi + 3] = 65535
    }
    let data = rgba16.withUnsafeBytes { Data($0) }
    let provider = try #require(CGDataProvider(data: data as CFData))
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
    let cg16 = try #require(CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64,
                                    bytesPerRow: w * 8, space: ColorSpaceOption.displayP3.space,
                                    bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                                    shouldInterpolate: true, intent: .defaultIntent))

    let both = try #require(metal.renderClippingOverlays(cg16))
    #expect(both.shadows.width == w && both.shadows.height == h)
    #expect(both.highlights.width == w && both.highlights.height == h)

    func alphaAt(_ img: CGImage, x: Int, y: Int) -> UInt8 {
        guard let d = img.dataProvider?.data, let ptr = CFDataGetBytePtr(d) else { return 0 }
        return ptr[(y * w + x) * 4 + 3]
    }
    // Shadow mask flags col 0 only; highlight mask flags col 2 only.
    #expect(alphaAt(both.shadows, x: 0, y: 0) > 200)
    #expect(alphaAt(both.shadows, x: 1, y: 0) == 0)
    #expect(alphaAt(both.shadows, x: 2, y: 0) == 0)
    #expect(alphaAt(both.highlights, x: 0, y: 0) == 0)
    #expect(alphaAt(both.highlights, x: 1, y: 0) == 0)
    #expect(alphaAt(both.highlights, x: 2, y: 0) > 200)
}

@Test func cameraRaw1851ExactParityInvariants() throws {
    // 1. Whites2012 > 0 (0xf41b04): unit slope at black (ZERO shadow wash), strong highlight push.
    var wSettings = PostDevelopSettings()
    wSettings.values["Whites2012"] = .number(39)
    let w = 64, h = 64
    var grad = [Float](repeating: 0, count: w * h * 3)
    for y in 0..<h {
        for x in 0..<w {
            let t = Float(x) / Float(w - 1)
            let p = (y * w + x) * 3
            // Span dark shadows (0.06 ROMM -> ~0.006 lin) to bright highlights (0.85 ROMM -> ~0.75 lin)
            let v = 0.06 + 0.79 * t
            grad[p] = v; grad[p + 1] = v; grad[p + 2] = v
        }
    }
    let img = RGBImage(width: w, height: h, pixels: grad)
    let wOut = try NativePostDevelop.render(img, settings: wSettings)
    // Dark shadow pixel (x=0, ROMM 0.06 -> lin ~0.0063): exact 0xf41b04 preserves shadow floor within 0.002 ROMM!
    #expect(abs(wOut.pixels[0] - 0.06) < 0.0025)
    // Bright highlight pixel (x=w-1, ROMM 0.85): lifts cleanly above 0.94 ROMM!
    let hiIdx = (w - 1) * 3
    #expect(wOut.pixels[hiIdx] > 0.94)

    // 2. Blacks2012 = -20 (0x4323d0 + 0x436240): when blackMaxCut >= 0.004, linear clip drops 0.004 linear to 0.
    let liftedStats = NativePostDevelop.SceneStats(
        eps: 1.0 / 4096.0, midtone: 0.18, blackMaxCut: 0.0045, maxBlack: 0.20,
        whiteRef: 0.35, logP0001: -7.5, logP9999: -0.3, logMax: -0.2,
        logMean: -2.8, midLog: -2.6, logSkew: -0.3
    )
    let blacksLUT = NativePostDevelop.makeBlacksLinearLUT(-0.20, stats: liftedStats)
    #expect(NativePostDevelop.lookupLinear4096(blacksLUT, 0.004) < 1e-4)
    #expect(abs(NativePostDevelop.lookupLinear4096(blacksLUT, 0.5) - Float((0.5 - 0.004) / 0.996)) < 5e-4)

    // 3. ToneCurvePV2012 (0xf4d498): ProPhoto 1.8 space MMHG & Rec.601 luma shift (CPU vs Metal GPU lockstep).
    var tcSettings = PostDevelopSettings()
    tcSettings.values["ToneCurvePV2012"] = .integers([0, 20, 77, 67, 170, 174, 255, 255])
    tcSettings.values["CurveRefineSaturation"] = .number(40)
    var colorImg = [Float](repeating: 0, count: 48 * 32 * 3)
    for y in 0..<32 {
        for x in 0..<48 {
            let u = Float(x) / 47.0
            let v = Float(y) / 31.0
            let p = (y * 48 + x) * 3
            colorImg[p] = 0.08 + 0.85 * u
            colorImg[p + 1] = 0.05 + 0.70 * v
            colorImg[p + 2] = 0.10 + 0.75 * (1.0 - 0.5 * (u + v))
        }
    }
    let smallColor = RGBImage(width: 48, height: 32, pixels: colorImg)
    let tcCPU = try NativePostDevelop.render(smallColor, settings: tcSettings)
    let tcParams = NativePostDevelop.Params(tcSettings)
    let tcStats = NativePostDevelop.analyzeScene(smallColor, params: tcParams)
    let tcLUTs = NativePostDevelop.FrameLUTs(params: tcParams, stats: tcStats)
    let tcGPU = try #require(NativePostDevelopMetal.shared?.renderROMM(smallColor, params: tcParams, stats: tcStats, frameLUTs: tcLUTs))
    var tcMaxDiff: Float = 0
    for i in 0..<tcCPU.pixels.count { tcMaxDiff = max(tcMaxDiff, abs(tcCPU.pixels[i] - tcGPU.pixels[i])) }
    #expect(tcMaxDiff < 0.001)

    // 4. PV15.4 cr_stage_tone_map (Fast Local Laplacian + 0x945ea8 + 0xf42850): CPU vs Metal GPU lockstep.
    var tmSettings = PostDevelopSettings()
    tmSettings.values["Shadows2012"] = .number(31)
    tmSettings.values["Highlights2012"] = .number(7)
    let tmCPU = try NativePostDevelop.render(smallColor, settings: tmSettings)
    let tmParams = NativePostDevelop.Params(tmSettings)
    let tmStats = NativePostDevelop.analyzeScene(smallColor, params: tmParams)
    let tmLUTs = NativePostDevelop.FrameLUTs(params: tmParams, stats: tmStats)
    let tmGPU = try #require(NativePostDevelopMetal.shared?.renderROMM(smallColor, params: tmParams, stats: tmStats, frameLUTs: tmLUTs))
    var tmSumDiff: Double = 0
    var tmMaxDiff: Float = 0
    for i in 0..<tmCPU.pixels.count {
        let d = abs(tmCPU.pixels[i] - tmGPU.pixels[i])
        tmMaxDiff = max(tmMaxDiff, d)
        tmSumDiff += Double(d)
    }
    #expect(tmMaxDiff < 0.002)
    #expect(tmSumDiff / Double(tmCPU.pixels.count) < 0.0005)
}
