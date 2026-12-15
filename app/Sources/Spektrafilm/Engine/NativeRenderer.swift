import AppKit
import CoreImage
import SpektraEngine

struct OpenedSource: Sendable {
    let original: CGImage
    let highlights: [CGPoint]
    let lens: LensInfo?
}

/// One serialized Metal context per photo. No image or request crosses a process boundary.
actor NativeRenderer {
    private var engine: FilmPipeline?
    private var stocks: [String: Profile] = [:]
    private var selection: [String] = []
    private var full: RGBImage?
    private var preview: RGBImage?
    private var small: RGBImage?
    private var meters: [MeteringMethod:Double] = [:]
    private var settings: SourceSettings?
    private var openedURL: URL?

    private func selected(_ look: Look) throws -> FilmPipeline {
        if engine == nil { engine = try FilmPipeline() }
        let pipe = engine!
        let key = [look.film.stock,look.print.paper,look.film.channelOrder.rawValue,look.print.channelOrder.rawValue]
        if key != selection {
            let names = try Profile.stocks()
            func stock(_ name: String, _ order: ChannelOrder) throws -> Profile {
                guard names.contains(name) else { throw PipelineError.invalid("Unknown stock " + name) }
                if stocks[name] == nil { stocks[name] = try Profile.load(name) }
                let profile = stocks[name]!
                return order == .rgb ? profile : try profile.reorderingDyes(order.channels)
            }
            let film = try stock(look.film.stock, look.film.channelOrder)
            let paper = try stock(look.print.paper, look.print.channelOrder)
            guard film.info.stage == .filming, paper.info.stage == .printing else { throw PipelineError.invalid("Invalid film or paper") }
            pipe.select(film: film, paper: paper)
            selection = key
        }
        return pipe
    }

    func open(_ url: URL, source: SourceSettings) throws -> OpenedSource {
        try Task.checkCancellation()
        let pipe = try selected(Look())
        let lens = url.isRawImage ? NativeLens.info(url) : nil
        let image = try source.decode(url, lens: lens, gpu: pipe.gpu)
        try Task.checkCancellation()
        let frame = RGBImage(rendering: image)
        let proxy = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 1440))
        let thumb = RGBImage(rendering: RGBImage.scaledDown(image, maxPixels: 256))
        // the original as the RAW is normally seen, not the engine's flat linear input
        let shown = url.isRawImage ? try source.decode(url, lens: lens, gpu: pipe.gpu, forDisplay: true) : image
        try Task.checkCancellation()
        let context = CIContext()
        guard let original = context.createCGImage(shown, from: shown.extent, format: .RGBA8, colorSpace: ColorSpaceOption.displayP3.space)
        else { throw PipelineError.invalid("Could not display the original photo.") }
        let color = try Tables.load().colourSpaces["ITU-R BT.2020"]!
        let readings = Dictionary(uniqueKeysWithValues: MeteringMethod.allCases.map {
            ($0, autoExposureEV(of: thumb, colourSpace: color, cctfDecoding: false, method: $0.rawValue))
        })
        try Task.checkCancellation()
        full = frame
        preview = proxy
        small = thumb
        meters = readings
        settings = source
        openedURL = url
        return OpenedSource(original: original, highlights: thumb.brightSpots, lens: lens)
    }

    enum Pass { case live, full, thumbnail }

    func render(_ look: Look, pass: Pass, exact: Bool) throws -> CGImage {
        try Task.checkCancellation()
        let pipe = try selected(look)
        let input = switch pass { case .live: preview; case .full: full; case .thumbnail: small }
        guard let input else { throw PipelineError.invalid("Open a photo first.") }
        let quick = pass != .full
        let p = try look.parameters(for: pipe, exact: exact, preview: quick)
        let out = try pipe.process(input, parameters: p, fast: quick, digested: true, meteredEV: meters[look.camera.metering])
        try Task.checkCancellation()
        return try pipe.picture(out, bits: quick ? 8 : 16)
    }

    func curves(_ look: Look) throws -> FilmCurves {
        try Task.checkCancellation()
        let pipe = try selected(look)
        guard let small else { throw PipelineError.invalid("Missing source") }
        var p = try look.parameters(for: pipe, exact: true)
        p.camera.exposureCompensationEv = 0
        p.filmRender.densityCurveGamma = 1
        let raw = try pipe.process(small, parameters: p, collect: "log_e_film", digested: true, meteredEV: meters[look.camera.metering])
        var bins = Array(repeating: Array(repeating: 0, count: 180), count: 3)
        for (i, x) in raw.pixels.enumerated() where x.isFinite {
            bins[i%3][Int(min(179,max(0,(x+3)*30)))] += 1
        }
        let data = pipe.film.data
        return FilmCurves(logExposure: data.logExposure.map { $0.isFinite ? $0 : nil },
                          density: (0..<3).map { c in data.densityCurves.map { $0[c].isFinite ? $0[c] : nil } },
                          positive: pipe.film.info.type == .positive, histogram: .init(lo: -3, hi: 3, bins: bins))
    }

    func strips(_ look: Look, width: Int, generation: Int, exact: Bool) throws -> GrainStrips {
        let pipe = try selected(look)
        guard let full else { throw PipelineError.invalid("Missing source") }
        let w = max(32,width), h = 26
        var p = try look.parameters(for: pipe, exact: exact)
        p.camera.filmFormatMm *= Double(w) / Double(max(full.width,full.height))
        p.filmRender.grain.active = true
        p.settings.useEnlargerLut = false
        p.settings.useScannerLut = false
        let input = RGBImage(width: w, height: h, pixels: Array(repeating: 0, count: w*h*3))
        func strip(_ size: Bool) throws -> CGImage {
            var samples = [[Float]]()
            for i in 0...4 {
                try Task.checkCancellation()
                var sample = p
                if size { sample.filmRender.grain.particleAreaUm2 = 0.02 * pow(50, Double(i)/4) }
                else { sample.filmRender.grain.blur = Double(i)/2 }
                samples.append(try pipe.process(input, parameters: sample, inject: "log_e_film", digested: true).pixels)
            }
            var mixed = input.pixels
            for i in mixed.indices {
                let x = 4 * Float(i/3%w) / Float(w-1), left = min(3,Int(x)), t = x - Float(left)
                mixed[i] = samples[left][i]*(1-t) + samples[left+1][i]*t
            }
            return try pipe.picture(RGBImage(width: w,height: h,pixels: mixed))
        }
        let density = try pipe.process(input, parameters: p, inject: "log_e_film", collect: "cmy_film", digested: true)
        var layers = [Float](), rms = [Double](repeating: 0, count: 3)
        for c in [2,1,0] {
            let values = stride(from: c, to: density.pixels.count, by: 3).map { Double(density.pixels[$0]) }
            let mean = values.reduce(0,+) / Double(values.count)
            rms[c] = 1000 * sqrt(values.reduce(0) { $0 + ($1-mean)*($1-mean) } / Double(values.count))
            for d in values {
                let v = Float(0.42 + 3.2*(d-mean))
                for i in 0..<3 { layers.append(i == c ? v*0.28 : v) }
            }
        }
        return try GrainStrips(size: strip(true), softness: strip(false),
                               layers: pipe.picture(RGBImage(width:w,height:h*3,pixels:layers)), rms:rms, generation:generation)
    }

    func export(_ url: URL, input: URL, edits: Adjustments, exact: Bool, format: ExportFormat,
                space: ColorSpaceOption, linear: Bool, metadata: URL?) throws {
        if openedURL != input || settings?.needsDecode(from: edits.source) != false {
            _ = try open(input, source: edits.source)
        }
        guard let full else { throw PipelineError.invalid("Missing full-resolution source") }
        let look = edits.look, pipe = try selected(look)
        let isLinear = format == .exr || (format.supportsLinear && linear)
        var p = try look.parameters(for: pipe, exact: exact, output: space, linear: isLinear)
        p.io.upscaleFactor = look.scan.resolution.rawValue
        let pixels = try pipe.process(full, parameters: p, digested: true, meteredEV: meters[look.camera.metering])
        try Task.checkCancellation()
        try pixels.writePhoto(url, format: format, space: space, linear: isLinear, turns: edits.source.quarterTurns,
                              metadata: metadata, pipeline: pipe)
    }
}

extension FilmPipeline {
    func picture(_ image: RGBImage, bits: Int = 8, space: CGColorSpace = ColorSpaceOption.displayP3.space) throws -> CGImage {
        let texture = gpu.upload(rgb: image.pixels, width: image.width, height: image.height)
        return try gpu.image(of: texture, bits: bits, colorSpace: space)
    }
}

extension RGBImage {
    var brightSpots: [CGPoint] {
        var points = [CGPoint]()
        for _ in 0..<3 {
            var peak = -Float.infinity, point = CGPoint.zero
            for i in 0..<(width*height) {
                let value = pixels[i*3] + 2*pixels[i*3+1] + pixels[i*3+2]
                if value <= peak { continue }
                let p = CGPoint(x: (Double(i%width)+0.5)/Double(width), y: (Double(i/width)+0.5)/Double(height))
                if points.contains(where: { hypot($0.x-p.x,$0.y-p.y) < 0.2 }) { continue }
                peak = value
                point = p
            }
            if peak.isFinite { points.append(point) }
        }
        return points
    }
}
