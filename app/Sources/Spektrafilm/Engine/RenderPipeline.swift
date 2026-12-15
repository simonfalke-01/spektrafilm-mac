import Accelerate
import AppKit
import IOSurface
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - Engine messages

private struct RawBody: Encodable, Sendable {
    let whiteBalance: String
    let temperature: Double
    let tint: Double
    let lens: LensSettings
}

private struct OpenBody: Encodable, Sendable {
    let doc: String
    let path: String
    let raw: RawBody
    let proxyMax: Int
}

private struct OpenReply: Decodable {
    let autoEV: [String: Double]?
    let highlights: [[Double]]?
    let proxy: Buffer?
    let original: Buffer?
    struct Buffer: Decodable { let path: String; let width: Int; let height: Int }
}

private struct PathBody: Encodable, Sendable { let path: String }

private struct LUTBody: Encodable, Sendable {
    let doc: String
    let look: Look
    let size: Int
    let autoEV: Double
}

private struct LUTReply: Decodable { let path: String; let size: Int }

private struct ThumbsBody: Encodable, Sendable {
    let doc: String
    let autoEV: Double
    let items: [Item]
    struct Item: Encodable, Sendable { let key: String; let look: Look }
}

private struct ThumbEvent: Decodable { let key: String; let path: String; let width: Int; let height: Int }

private struct RefineBody: Encodable, Sendable {
    let doc: String
    let look: Look
    let autoEV: Double
    let exact: Bool
    let size: Int
}

private struct ImageReply: Decodable { let path: String; let width: Int; let height: Int }

private struct DocBody: Encodable, Sendable { let doc: String }

private struct TilesBody: Encodable, Sendable {
    let doc: String
    let look: Look
    let autoEV: Double
    let exact: Bool
    let rect: Rect
    let have: [String]
    struct Rect: Encodable, Sendable { let x: Double; let y: Double; let w: Double; let h: Double }
}

private struct TilesReply: Decodable { let pending: Bool? }

private struct TileEvent: Decodable, Sendable {
    let event: String
    let key: String
    let path: String
    let width: Int
    let height: Int
    let rect: Rect
    struct Rect: Decodable, Sendable { let x: Double; let y: Double; let w: Double; let h: Double }
}

private struct CurvesBody: Encodable, Sendable {
    let doc: String
    let look: Look
    let autoEV: Double
}

private struct GrainStripsBody: Encodable, Sendable {
    let kind: String
    let doc: String
    let look: Look
    let exact: Bool
    let width: Int
    let height: Int
    let layerHeight: Int
}

private struct GrainStripsReply: Decodable {
    let size: Buffer
    let softness: Buffer
    let layers: Buffer
    /// RMS granularity of the cyan, magenta and yellow layers (density σ × 1000).
    let rms: [Double]
    struct Buffer: Decodable { let path: String; let width: Int; let height: Int }
}

private struct LoupeBody: Encodable, Sendable {
    let kind: String
    let doc: String
    let look: Look
    let autoEV: Double
    let exact: Bool
    let x: Double
    let y: Double
    let width: Int
    let height: Int
}

private struct LoupeReply: Decodable {
    /// The full-resolution image is still being developed; ask again shortly.
    let pending: Bool?
    let path: String?
    let width: Int?
    let height: Int?
    let rect: Rect?
    struct Rect: Decodable { let x: Double; let y: Double; let w: Double; let h: Double }
}

private struct SweepBody: Encodable, Sendable {
    let doc: String
    let look: Look
    let autoEV: Double
    let size: Int
    let paths: [[String]]
    let points: [[Double]]
    let current: [Double]
}

private struct CubeEvent: Decodable, Sendable { let point: [Double]; let path: String; let size: Int }

/// The look as JSON, for comparing two looks setting by setting.
private enum LookJSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    static func object(_ look: Look) -> [String: Any] {
        guard let data = try? encoder.encode(look) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    static func data(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    static func number(_ any: Any?) -> Double? {
        guard let number = any as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    static func number(at path: [String], in object: [String: Any]) -> Double? {
        var node: Any? = object
        for key in path { node = (node as? [String: Any])?[key] }
        return number(node)
    }

    static func removing(_ path: [String], from object: [String: Any]) -> [String: Any] {
        guard let first = path.first else { return object }
        var copy = object
        if path.count == 1 {
            copy[first] = nil
        } else if let child = object[first] as? [String: Any] {
            copy[first] = removing(Array(path.dropFirst()), from: child)
        }
        return copy
    }

    /// The numeric settings that differ between two looks (at most two), if nothing else differs.
    static func numericChanges(from a: [String: Any], to b: [String: Any]) -> [(path: [String], value: Double)]? {
        var changes: [(path: [String], value: Double)] = []
        var other = false
        func walk(_ x: Any?, _ y: Any?, _ path: [String]) {
            guard !other, changes.count <= 2 else { return }
            if let dx = x as? [String: Any], let dy = y as? [String: Any] {
                for key in Set(dx.keys).union(dy.keys).sorted() { walk(dx[key], dy[key], path + [key]) }
            } else if let nx = number(x), let ny = number(y) {
                if nx != ny { changes.append((path, ny)) }
            } else if !((x as? NSObject)?.isEqual(y) ?? (x == nil && y == nil)) {
                other = true
            }
        }
        walk(a, b, [])
        return !other && !changes.isEmpty && changes.count <= 2 ? changes : nil
    }

}

struct ExportBody: Encodable, Sendable {
    let doc: String
    let look: Look
    let autoEV: Double
    let exact: Bool
    let path: String
    let format: String
    let colorSpace: String
    let linear: Bool
    let copyMetadata: Bool
    let metadataSource: String?
    let quarterTurns: Int
}

struct ProgressEvent: Decodable, Sendable { let stage: String; let step: Int; let total: Int? }

// MARK: - Pixel buffers

enum PixelBuffer {
    /// Reads and deletes an engine buffer file.
    static func take(_ path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        defer { try? FileManager.default.removeItem(at: url) }
        return try? Data(contentsOf: url)
    }

    /// Display P3 image from float16 RGBA.
    static func image(halfFloat data: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                       space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    /// Display P3 image from 8-bit RGBA.
    static func image(rgba8 data: Data, width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - Pipeline

/// Drives rendering for one photo:
/// 1. every edit bakes a small 3D LUT of the film/print/scan colour transform and
///    applies it to the proxy on the GPU (instant);
/// 2. when edits pause, a finer LUT, then a render with every spatial effect;
/// 3. thumbnails for the film and paper browsers follow the current settings.
@MainActor
final class RenderPipeline {
    private unowned let session: PhotoSession
    private let docID = UUID().uuidString
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
                                              .cacheIntermediates: false])
    private var proxy: CIImage?
    private var autoEV: [String: Double] = [:]
    private var generation = 0
    private var lutInFlight = false
    private var lutPending = false
    /// The last exactly baked colour cube, without the camera exposure (see `lutLook`), and the
    /// look it was baked for.
    private var cube: (data: Data, size: Int, key: Data?)?
    private var cubeJSON: [String: Any]?
    /// What the canvas renders: the exact cube, or a blend of sweep cubes while a value is dragged.
    private var displayCube: DisplayCube?

    /// The cube or cubes the canvas renders through. Each cube's data stays the same object while
    /// it is used, so Core Image keeps its texture; a blend only changes the mix factor.
    struct DisplayCube {
        let a: Data
        let b: Data?
        /// The second row of a two-setting blend: c and d mix like a and b, then the rows mix by `mixY`.
        let c: Data?
        let d: Data?
        let mix: Float
        let mixY: Float
        let size: Int
        init(_ data: Data, size: Int) { a = data; b = nil; c = nil; d = nil; mix = 0; mixY = 0; self.size = size }
        init(_ a: Data, _ b: Data, mix: Float, size: Int) {
            self.a = a; self.b = b; c = nil; d = nil; self.mix = mix; mixY = 0; self.size = size
        }
        init(_ a: Data, _ b: Data, _ c: Data, _ d: Data, mix: Float, mixY: Float, size: Int) {
            self.a = a; self.b = b; self.c = c; self.d = d; self.mix = mix; self.mixY = mixY; self.size = size
        }
    }
    /// Cubes for one setting across its range while it is dragged.
    private var sweep: Sweep?
    private var sweepPending: (path: [String], rest: Data)?
    private var applyInFlight = false
    private var applyPending = false
    /// Display surfaces for the live preview, reused round robin (one shows while the next renders).
    private var surfaces: [IOSurface] = []
    private var idleTask: Task<Void, Never>?
    private var thumbsTask: Task<Void, Never>?
    private var reopenTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var loupeTask: Task<Void, Never>?
    private var curvesKey: Data?
    private var isOpen = false
    private var refinedLongEdge = 0

    init(session: PhotoSession) {
        self.session = session
    }

    private var effectiveEV: Double {
        let camera = session.adjustments.look.camera
        guard camera.autoExposure else { return 0 }
        return autoEV[camera.metering.rawValue] ?? autoEV["center_weighted"] ?? 0
    }

    // MARK: open

    func open() {
        reopenTask?.cancel()
        reopenTask = Task { await performOpen() }
    }

    private func performOpen() async {
        session.renderStatus = .developing
        if session.lensInfo == nil {
            Task {
                if let data = try? await Engines.interactive.request("lens_info", PathBody(path: session.fileURL.path)),
                   let info = try? JSONDecoder().decode(LensInfo.self, from: data) {
                    session.lensInfo = info
                }
            }
        }
        let source = session.adjustments.source
        let raw = RawBody(whiteBalance: source.whiteBalance.rawValue, temperature: source.temperature,
                          tint: source.tint, lens: source.lens)
        let body = OpenBody(doc: docID, path: session.fileURL.path, raw: raw, proxyMax: 3072)
        do {
            async let renderOpen = Engines.render.request("open", body)
            let data = try await Engines.interactive.request("open", body)
            guard !Task.isCancelled else { return }
            let reply = try JSONDecoder().decode(OpenReply.self, from: data)
            autoEV = reply.autoEV ?? [:]
            if let highlights = reply.highlights {
                session.highlights = highlights.compactMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
            }
            if let buffer = reply.proxy, let pixels = PixelBuffer.take(buffer.path) {
                proxy = CIImage(bitmapData: pixels, bytesPerRow: buffer.width * 8,
                                size: CGSize(width: buffer.width, height: buffer.height), format: .RGBAh, colorSpace: nil)
                scaledProxy = nil
            }
            if let buffer = reply.original, let pixels = PixelBuffer.take(buffer.path),
               let image = PixelBuffer.image(halfFloat: pixels, width: buffer.width, height: buffer.height) {
                session.original = NSImage(cgImage: image, size: NSSize(width: buffer.width, height: buffer.height))
            }
            _ = try await renderOpen
            isOpen = true
            session.renderStatus = .idle
            session.engineError = nil
            curvesKey = nil
            adjustmentsChanged()
            scheduleThumbnails(after: .zero)
        } catch let error as EngineError {
            session.renderStatus = .idle
            session.engineError = error.message
        } catch {
            session.renderStatus = .idle
            session.engineError = error.localizedDescription
        }
    }

    // MARK: edits

    /// Call on every change to the look. Source (RAW) changes re-develop instead.
    func adjustmentsChanged(sourceChanged: Bool = false) {
        guard isOpen || sourceChanged else { return }
        if sourceChanged {
            reopenTask?.cancel()
            reopenTask = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                await performOpen()
            }
            return
        }
        generation += 1
        session.detailTiles = [:]
        if let cube, cube.key == lutKey {
            // only the exposure or a spatial setting changed: the cube stands, at most a GPU shift
            displayCube = DisplayCube(cube.data, size: cube.size)
            applyCube()
        } else {
            if let blended = blendedCube() {
                // a dragged value between two sweep cubes: blended on the spot; the exact cube is
                // baked once the drag pauses (the idle bake below)
                displayCube = blended
                applyCube()
            } else {
                requestLUT(size: 32)
            }
            requestSweepIfDragging()
        }
        requestCurvesIfNeeded()
        idleTask?.cancel()
        let captured = generation
        idleTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, captured == generation else { return }
            await bakeLUT(size: 64, generation: captured)
            guard !Task.isCancelled, captured == generation else { return }
            // zoomed in, the visible full-resolution tiles come first; otherwise the whole frame
            if needsTiles {
                await renderTiles(generation: captured)
                guard !Task.isCancelled, captured == generation else { return }
            }
            await refine(generation: captured)
            guard !Task.isCancelled, captured == generation else { return }
            if session.wantsLoupe { await renderGrainStrips(generation: captured) }
            if session.wantsLoupe { await renderLoupe(.grain, generation: captured) }
            if session.wantsHalationLoupe { await renderLoupe(.halation, generation: captured) }
        }
        scheduleThumbnails(after: .milliseconds(900))
    }

    private func requestLUT(size: Int) {
        if lutInFlight {
            lutPending = true
            return
        }
        lutInFlight = true
        let captured = generation
        Task {
            await bakeLUT(size: size, generation: captured)
            lutInFlight = false
            if lutPending {
                lutPending = false
                requestLUT(size: size)
            }
        }
    }

    /// Camera exposure multiplies the light reaching the film and nothing else (verified exact
    /// against spektrafilm), so the cube is baked at 0 EV and the exposure is applied on the GPU
    /// as a shift of the log-encoded proxy. Exposure scrubbing never waits for the engine. When the
    /// enlarger follows the camera, the exposure also changes the print, so it is baked in.
    private func lutLook() -> Look {
        var look = session.adjustments.look
        if !look.print.followsCamera { look.camera.compensationEV = 0 }
        // spatial and random effects are switched off when a cube is baked (spektrafilm zeroes them),
        // so they cannot change it: leaving them out means dragging them never waits for a bake
        let fresh = Look()
        look.film.grain = fresh.film.grain
        look.film.halation = fresh.film.halation
        look.film.couplers.diffusionUM = fresh.film.couplers.diffusionUM
        look.camera.lensBlurUM = fresh.camera.lensBlurUM
        look.camera.diffusion = fresh.camera.diffusion
        look.camera.formatMM = fresh.camera.formatMM
        look.print.lensBlur = fresh.print.lensBlur
        look.print.diffusion = fresh.print.diffusion
        look.print.glare = fresh.print.glare
        look.scan.sharpenRadius = fresh.scan.sharpenRadius
        look.scan.sharpenAmount = fresh.scan.sharpenAmount
        look.scan.lensBlur = fresh.scan.lensBlur
        look.scan.resolution = fresh.scan.resolution
        return look
    }

    private var lutKey: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        struct Key: Encodable { let look: Look; let ev: Double }
        return try? encoder.encode(Key(look: lutLook(), ev: effectiveEV))
    }

    /// Exposure applied on the GPU, in the proxy's log encoding (log2 over SHAPER_HI − SHAPER_LO = 20 stops).
    private var gpuExposureShift: Double {
        session.adjustments.look.print.followsCamera ? 0 : session.displayedExposure / 20
    }

    /// Exposure is being scrubbed: a GPU-only frame, nothing else re-renders until the edit ends.
    func liveExposureChanged() {
        applyCube()
    }

    /// A surface Core Animation isn't showing, in the proxy's size.
    private func freeSurface(width: Int, height: Int) -> IOSurface? {
        surfaces.removeAll { $0.width != width || $0.height != height }
        if let free = surfaces.first(where: { !$0.isInUse && !rendering.contains(ObjectIdentifier($0)) }) {
            rendering.insert(ObjectIdentifier(free))
            return free
        }
        guard surfaces.count < 6 else { return nil }
        let properties: [IOSurfacePropertyKey: Any] = [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
            .bytesPerRow: (width * 4 + 63) / 64 * 64,
        ]
        guard let surface = IOSurface(properties: properties) else { return nil }
        if let space = CGColorSpace(name: CGColorSpace.displayP3), let list = space.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, list)
        }
        surfaces.append(surface)
        rendering.insert(ObjectIdentifier(surface))
        return surface
    }

    /// Surfaces a render is writing into right now.
    private var rendering: Set<ObjectIdentifier> = []

    private func bakeLUT(size: Int, generation captured: Int) async {
        guard proxy != nil else { return }
        let key = lutKey
        let look = lutLook()
        let body = LUTBody(doc: docID, look: look, size: size, autoEV: effectiveEV)
        do {
            let data = try await Engines.interactive.request("lut", body)
            let reply = try JSONDecoder().decode(LUTReply.self, from: data)
            guard let cubeData = PixelBuffer.take(reply.path) else { return }
            // a newer edit already has a LUT on the way; a finer LUT for an old edit is stale
            guard captured == generation || size == 32 else { return }
            cube = (cubeData, reply.size, key)
            cubeJSON = LookJSON.object(look)
            // a cube for an older value only shows when no blended one is current
            if key == lutKey || blendedCube() == nil {
                displayCube = DisplayCube(cubeData, size: reply.size)
                applyCube()
            }
        } catch {
            if let engineError = error as? EngineError, engineError.isSuperseded { return }
            session.engineError = error.localizedDescription
        }
    }

    /// Renders the proxy through the cube off the main thread; while one render runs, the next
    /// waits and then uses the latest settings, so the canvas keeps up with a scrub.
    private var applyRunning = 0
    private var latestShown = 0
    private var renderSerial = 0
    private var scaledProxy: (longEdge: Int, image: CIImage)?
    private var lastPreviewLongEdge = 0

    /// The proxy at the resolution the canvas shows it (full proxy when zoomed in), prepared once
    /// and reused by every frame.
    private func previewSource() -> CIImage? {
        guard let proxy else { return nil }
        let longEdge = max(proxy.extent.width, proxy.extent.height)
        guard let viewport = session.viewport,
              let fullLong = [session.info.pixelWidth, session.info.pixelHeight].compactMap({ $0 }).max(), fullLong > 0
        else { return proxy }
        let needed = (Double(fullLong) * viewport.density / 256).rounded(.up) * 256
        let target = min(Double(longEdge), max(1024, needed))
        guard target < Double(longEdge) * 0.9 else { return proxy }
        if let scaledProxy, scaledProxy.longEdge == Int(target) { return scaledProxy.image }
        let scale = target / Double(longEdge)
        let scaled = proxy.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let bounds = scaled.extent.integral
        let width = Int(bounds.width), height = Int(bounds.height)
        var data = Data(count: width * height * 8)
        data.withUnsafeMutableBytes { buffer in
            context.render(scaled, toBitmap: buffer.baseAddress!, rowBytes: width * 8, bounds: bounds, format: .RGBAh, colorSpace: nil)
        }
        let image = CIImage(bitmapData: data, bytesPerRow: width * 8, size: CGSize(width: width, height: height),
                            format: .RGBAh, colorSpace: nil)
        scaledProxy = (Int(target), image)
        return image
    }

    /// Renders the proxy through the cube off the main thread, two frames at a time at most:
    /// one renders on the GPU while the last is being presented. Frames that finish out of order
    /// are dropped, so the canvas only ever moves forward.
    private func applyCube() {
        guard let cube = displayCube, let source = previewSource() else { return }
        lastPreviewLongEdge = Int(max(source.extent.width, source.extent.height))
        if applyRunning >= 2 { applyPending = true; return }
        guard let surface = freeSurface(width: Int(source.extent.width), height: Int(source.extent.height)) else {
            // every surface is being shown or written: take the next one that frees up
            applyPending = true
            Task { try? await Task.sleep(for: .milliseconds(2)); if applyPending, applyRunning == 0 { applyPending = false; applyCube() } }
            return
        }
        applyRunning += 1
        renderSerial += 1
        let serial = renderSerial
        let work = RenderWork(proxy: source, context: context, cube: cube, shift: gpuExposureShift,
                              surface: surface, histogram: serial % 2 == 1)
        Task {
            let histogram = await Task.detached(priority: .userInitiated) { work.render() }.value
            rendering.remove(ObjectIdentifier(surface))
            if serial > latestShown {
                latestShown = serial
                session.showPreview(surface, size: source.extent.size, histogramImage: histogram)
            }
            applyRunning -= 1
            if applyPending {
                applyPending = false
                applyCube()
            }
        }
    }

    // MARK: sweeps while dragging

    /// Cubes on a grid over one or two settings, baked while they are dragged.
    private struct Sweep {
        let paths: [[String]]
        /// The look without the swept values: the sweep holds while everything else stays.
        let rest: Data
        /// Grid values along each swept setting.
        let axes: [[Double]]
        var samples: [[Double]: Data]
        let size: Int
    }

    /// The current value of the swept settings sits in a grid cell: blend its corner cubes.
    private func blendedCube() -> DisplayCube? {
        guard let sweep, !sweep.samples.isEmpty else { return nil }
        let current = LookJSON.object(lutLook())
        var rest = current
        var values: [Double] = []
        for path in sweep.paths {
            guard let value = LookJSON.number(at: path, in: current) else { return nil }
            values.append(value)
            rest = LookJSON.removing(path, from: rest)
        }
        guard LookJSON.data(rest) == sweep.rest else { return nil }
        // the cell along each axis, and the position within it
        var lower: [Double] = [], upper: [Double] = [], fraction: [Float] = []
        for (axis, value) in zip(sweep.axes, values) {
            guard let first = axis.first, let last = axis.last, value >= first - 1e-9, value <= last + 1e-9 else { return nil }
            let i = max(0, min(axis.count - 2, (axis.lastIndex { $0 <= value } ?? 0)))
            lower.append(axis[i]); upper.append(axis[i + 1])
            fraction.append(Float(min(max((value - axis[i]) / (axis[i + 1] - axis[i]), 0), 1)))
        }
        if values.count == 1 {
            guard let a = sweep.samples[[lower[0]]], let b = sweep.samples[[upper[0]]] else { return nil }
            return DisplayCube(a, b, mix: fraction[0], size: sweep.size)
        }
        guard let c00 = sweep.samples[[lower[0], lower[1]]], let c10 = sweep.samples[[upper[0], lower[1]]],
              let c01 = sweep.samples[[lower[0], upper[1]]], let c11 = sweep.samples[[upper[0], upper[1]]] else { return nil }
        return DisplayCube(c00, c10, c01, c11, mix: fraction[0], mixY: fraction[1], size: sweep.size)
    }

    /// While a control reports a drag, bake cubes across its range for the settings it moves.
    private func requestSweepIfDragging() {
        guard let ranges = session.dragRanges, !ranges.isEmpty, ranges.count <= 2,
              ranges.allSatisfy({ $0.upperBound > $0.lowerBound }), let base = cubeJSON else { return }
        let look = lutLook()
        let current = LookJSON.object(look)
        guard let changes = LookJSON.numericChanges(from: base, to: current), changes.count == ranges.count else { return }
        let paths = changes.map(\.path)
        var restObject = current
        for path in paths { restObject = LookJSON.removing(path, from: restObject) }
        let rest = LookJSON.data(restObject)
        if let sweep, sweep.paths == paths, sweep.rest == rest { return }
        if let pending = sweepPending, pending.path == paths.flatMap({ $0 }), pending.rest == rest { return }
        sweepPending = (paths.flatMap { $0 }, rest)
        let count = ranges.count == 1 ? 17 : 7
        let axes = ranges.map { range in
            (0..<count).map { range.lowerBound + (range.upperBound - range.lowerBound) * Double($0) / Double(count - 1) }
        }
        let points: [[Double]] = axes.count == 1 ? axes[0].map { [$0] } : axes[0].flatMap { x in axes[1].map { y in [x, y] } }
        sweep = Sweep(paths: paths, rest: rest, axes: axes, samples: [:], size: 32)
        let body = SweepBody(doc: docID, look: look, autoEV: effectiveEV, size: 32, paths: paths, points: points,
                             current: changes.map(\.value))
        let handler: @Sendable (Data) -> Void = { [weak self] data in
            guard let event = try? JSONDecoder().decode(CubeEvent.self, from: data), let cube = PixelBuffer.take(event.path) else { return }
            Task { @MainActor in self?.addSweepSample(paths: paths, rest: rest, point: event.point, data: cube) }
        }
        Task {
            _ = try? await Engines.interactive.request("lut_sweep", body, onEvent: handler)
            if let pending = sweepPending, pending.path == paths.flatMap({ $0 }), pending.rest == rest { sweepPending = nil }
        }
    }

    private func addSweepSample(paths: [[String]], rest: Data, point: [Double], data: Data) {
        guard var current = sweep, current.paths == paths, current.rest == rest else { return }
        current.samples[point] = data
        sweep = current
        if let blended = blendedCube() {
            displayCube = blended
            applyCube()
        }
    }

    /// Grain, halation, couplers and the other spatial effects need an exact render.
    /// Rendering precision is an app setting: spektrafilm's LUT-accelerated path, or exact spectral.
    private var exact: Bool { UserDefaults.standard.bool(forKey: "exactRendering") }

    private func refine(generation captured: Int) async {
        session.renderStatus = .refining
        defer { if captured == generation { session.renderStatus = .idle } }
        let size = min(max(session.viewport?.fitLongEdge ?? 2048, 1024), 6000)
        let body = RefineBody(doc: docID, look: session.adjustments.look, autoEV: effectiveEV, exact: exact, size: size)
        do {
            let data = try await Engines.render.request("refine", body)
            let reply = try JSONDecoder().decode(ImageReply.self, from: data)
            guard let pixels = PixelBuffer.take(reply.path), captured == generation,
                  let image = PixelBuffer.image(halfFloat: pixels, width: reply.width, height: reply.height) else { return }
            session.show(image, refined: true)
            refinedLongEdge = max(reply.width, reply.height)
        } catch {
            if let engineError = error as? EngineError, engineError.isSuperseded { return }
            session.engineError = error.localizedDescription
            return
        }
        if needsTiles { await renderTiles(generation: captured) }
    }

    // MARK: full resolution when zoomed in

    func viewportChanged() {
        // zooming in needs a sharper live preview: re-render when the canvas needs more pixels
        if displayCube != nil, session.previewSurface != nil, let source = previewSource(),
           Int(max(source.extent.width, source.extent.height)) != lastPreviewLongEdge {
            applyCube()
        }
        detailTask?.cancel()
        let captured = generation
        detailTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, isOpen, captured == generation else { return }
            // the canvas needs more pixels at fit than the last whole-frame render has
            if let viewport = session.viewport, refinedLongEdge > 0,
               Double(viewport.fitLongEdge) > Double(refinedLongEdge) * 1.1, session.renderStatus == .idle {
                await refine(generation: captured)
                return
            }
            if needsTiles { await renderTiles(generation: captured) }
        }
        if session.wantsLoupe, session.loupeCenter == nil { scheduleLoupe(after: .milliseconds(450)) }
    }

    // MARK: instruments

    /// Film curves depend on the stock and the camera, not on exposure compensation or contrast:
    /// the instrument applies those itself while dragging.
    private func requestCurvesIfNeeded() {
        let look = session.adjustments.look
        var camera = look.camera
        camera.compensationEV = 0
        struct Key: Encodable { let stock: String; let order: ChannelOrder; let camera: CameraSettings; let ev: Double }
        // sorted keys: JSONEncoder's key order otherwise varies between encodings of equal values
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let key = try? encoder.encode(Key(stock: look.film.stock, order: look.film.channelOrder, camera: camera, ev: effectiveEV))
        guard isOpen, key != curvesKey else { return }
        curvesKey = key
        let body = CurvesBody(doc: docID, look: look, autoEV: effectiveEV)
        Task {
            do {
                let data = try await Engines.interactive.request("curves", body)
                guard key == curvesKey else { return }
                session.filmCurves = try JSONDecoder().decode(FilmCurves.self, from: data)
            } catch {
                if let engineError = error as? EngineError, engineError.isSuperseded { return }
                curvesKey = nil
            }
        }
    }

    func loupeChanged() {
        scheduleLoupe(after: .milliseconds(60))
    }

    private var loupeBusy: Set<LoupeKind> = []
    private var loupeDirty: Set<LoupeKind> = []

    /// While a value is being dragged: keep the visible loupes rendering back to back,
    /// so they follow the drag as fast as the engine renders (a debounce would wait for a pause).
    func refreshLoupesNow() {
        guard isOpen else { return }
        var kinds: [LoupeKind] = []
        // the strips are fast (about a tenth of a second) and refresh on their own loop,
        // so they keep up with the drag instead of waiting for the loupe
        if session.wantsLoupe { kinds += [.strips, .grain] }
        if session.wantsHalationLoupe { kinds.append(.halation) }
        for kind in kinds {
            if loupeBusy.contains(kind) { loupeDirty.insert(kind); continue }
            loupeBusy.insert(kind)
            Task {
                if kind == .strips {
                    await renderGrainStrips(generation: generation)
                } else {
                    await renderLoupe(kind, generation: generation)
                }
                loupeBusy.remove(kind)
                if loupeDirty.remove(kind) != nil { refreshLoupesNow() }
            }
        }
    }

    enum LoupeKind: String { case grain, halation, strips }

    private func scheduleLoupe(after delay: Duration) {
        loupeTask?.cancel()
        guard isOpen, session.wantsLoupe || session.wantsHalationLoupe else { return }
        let captured = generation
        loupeTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, captured == generation else { return }
            // both requests go out together; the engine keeps only the newest of each kind
            async let grain: Void = session.wantsLoupe ? renderLoupe(.grain, generation: captured) : ()
            async let halation: Void = session.wantsHalationLoupe ? renderLoupe(.halation, generation: captured) : ()
            _ = await (grain, halation)
            if session.wantsLoupe, session.grainStrips == nil { await renderGrainStrips(generation: captured) }
        }
    }

    private func renderLoupe(_ kind: LoupeKind, generation captured: Int) async {
        let turns = session.adjustments.source.quarterTurns
        let center: CGPoint
        let pixelsPerPoint: Double
        let overscan: CGFloat
        switch kind {
        case .grain:
            center = session.loupeCenter
                ?? session.viewport.map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) }
                ?? CGPoint(x: 0.5, y: 0.5)
            pixelsPerPoint = session.loupeMagnification == 2 ? 1.0 : 2.0
            // rendered larger than the loupe so dragging pans over real pixels
            overscan = loupeOverscan
        case .halation, .strips:
            let spots = session.highlights
            center = spots.isEmpty ? CGPoint(x: 0.5, y: 0.5) : spots[session.highlightIndex % spots.count]
            pixelsPerPoint = 2  // 1:1: a wider view, so the whole glow fits
            overscan = 1
        }
        let view = session.loupeViewSize
        var width = Int(view.width * pixelsPerPoint * overscan)
        var height = Int(view.height * pixelsPerPoint * overscan)
        if turns % 2 == 1 { swap(&width, &height) }
        let body = LoupeBody(kind: kind.rawValue, doc: docID, look: session.adjustments.look, autoEV: effectiveEV, exact: exact,
                             x: center.x, y: center.y, width: width, height: height)
        setRendering(kind, true)
        defer { setRendering(kind, false) }
        do {
            let data = try await Engines.render.request("loupe", body)
            let reply = try JSONDecoder().decode(LoupeReply.self, from: data)
            if reply.pending == true {
                // still developing the full-resolution image: try again without holding up anything else
                scheduleLoupe(after: .seconds(1.5))
                return
            }
            guard let path = reply.path, let width = reply.width, let height = reply.height, let rect = reply.rect,
                  let pixels = PixelBuffer.take(path),
                  var image = PixelBuffer.image(halfFloat: pixels, width: width, height: height) else { return }
            image = image.rotated(quarterTurns: turns) ?? image
            let loupe = LoupeImage(image: image, rect: CGRect(x: rect.x, y: rect.y, width: rect.w, height: rect.h),
                                   generation: captured)
            switch kind {
            case .grain: session.loupe = loupe
            case .halation, .strips: session.halationLoupe = loupe
            }
        } catch {
            if let engineError = error as? EngineError, engineError.isSuperseded { return }
            session.engineError = error.localizedDescription
        }
    }

    private func setRendering(_ kind: LoupeKind, _ on: Bool) {
        switch kind {
        case .grain: session.isRenderingLoupe = on
        case .halation: session.isRenderingHalationLoupe = on
        case .strips: break
        }
    }

    private func renderGrainStrips(generation captured: Int) async {
        let width = Int(session.loupeViewSize.width), height = 26
        let body = GrainStripsBody(kind: "strips", doc: docID, look: session.adjustments.look, exact: exact, width: width,
                                   height: height, layerHeight: 20)
        do {
            let data = try await Engines.render.request("grain_strips", body)
            let reply = try JSONDecoder().decode(GrainStripsReply.self, from: data)
            guard let sizePixels = PixelBuffer.take(reply.size.path), let softPixels = PixelBuffer.take(reply.softness.path),
                  let layerPixels = PixelBuffer.take(reply.layers.path),
                  let size = PixelBuffer.image(halfFloat: sizePixels, width: reply.size.width, height: reply.size.height),
                  let softness = PixelBuffer.image(halfFloat: softPixels, width: reply.softness.width, height: reply.softness.height),
                  let layers = PixelBuffer.image(halfFloat: layerPixels, width: reply.layers.width, height: reply.layers.height)
            else { return }
            session.grainStrips = GrainStrips(size: size, softness: softness, layers: layers, rms: reply.rms, generation: captured)
        } catch {
            if let engineError = error as? EngineError, engineError.isSuperseded { return }
            session.engineError = error.localizedDescription
        }
    }

    /// True when the canvas shows the photo denser than the whole-frame render can supply.
    private var needsTiles: Bool {
        // until a whole-frame render exists there is nothing to compare the zoom against
        guard refinedLongEdge > 0, let viewport = session.viewport,
              let fullLong = [session.info.pixelWidth, session.info.pixelHeight].compactMap({ $0 }).max(), fullLong > 0
        else { return false }
        let available = Double(max(refinedLongEdge, 1)) / Double(fullLong)
        return viewport.density > available * 1.15
    }

    private func renderTiles(generation captured: Int) async {
        guard isOpen, captured == generation, let viewport = session.viewport else { return }
        // a margin around the visible part so small pans are already rendered
        let padded = viewport.rect.insetBy(dx: -viewport.rect.width * 0.1, dy: -viewport.rect.height * 0.1)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let have = session.detailTiles.values.filter { $0.generation == captured }.map(\.key)
        let body = TilesBody(doc: docID, look: session.adjustments.look, autoEV: effectiveEV, exact: exact,
                             rect: .init(x: padded.minX, y: padded.minY, w: padded.width, h: padded.height), have: have)
        session.isRenderingDetail = true
        defer { if captured == generation { session.isRenderingDetail = false } }
        let handler: @Sendable (Data) -> Void = { [weak session] data in
            guard let event = try? JSONDecoder().decode(TileEvent.self, from: data), event.event == "tile",
                  let pixels = PixelBuffer.take(event.path),
                  let image = PixelBuffer.image(halfFloat: pixels, width: event.width, height: event.height) else { return }
            let tile = DetailTile(key: event.key, image: image,
                                  rect: CGRect(x: event.rect.x, y: event.rect.y, width: event.rect.w, height: event.rect.h),
                                  generation: captured)
            Task { @MainActor in
                guard let session, session.pipelineGeneration == captured else { return }
                session.detailTiles[tile.key] = tile
            }
        }
        do {
            let data = try await Engines.render.request("tiles", body, onEvent: handler)
            if (try? JSONDecoder().decode(TilesReply.self, from: data))?.pending == true {
                // the full-resolution image is still being developed: ask again shortly
                try? await Task.sleep(for: .seconds(1.5))
                if captured == generation, needsTiles { await renderTiles(generation: captured) }
            }
        } catch {
            if let engineError = error as? EngineError, engineError.isSuperseded { return }
            session.engineError = error.localizedDescription
        }
    }

    var currentGeneration: Int { generation }

    // MARK: thumbnails

    private func scheduleThumbnails(after delay: Duration) {
        thumbsTask?.cancel()
        thumbsTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await renderThumbnails()
        }
    }

    private func renderThumbnails() async {
        let base = session.adjustments.look
        var items: [ThumbsBody.Item] = []
        for film in session.catalog.films {
            var look = base
            look.film.stock = film.id
            items.append(.init(key: "film:\(film.id)", look: look))
        }
        for paper in session.catalog.papers {
            var look = base
            look.print.paper = paper.id
            items.append(.init(key: "paper:\(paper.id)", look: look))
        }
        let body = ThumbsBody(doc: docID, autoEV: effectiveEV, items: items)
        let handler: @Sendable (Data) -> Void = { [weak session] data in
            guard let event = try? JSONDecoder().decode(ThumbEvent.self, from: data),
                  let pixels = PixelBuffer.take(event.path),
                  let image = PixelBuffer.image(rgba8: pixels, width: event.width, height: event.height) else { return }
            let thumbnail = NSImage(cgImage: image, size: NSSize(width: event.width, height: event.height))
            Task { @MainActor in session?.setThumbnail(thumbnail, key: event.key) }
        }
        _ = try? await Engines.interactive.request("thumbs", body, onEvent: handler)
    }

    // MARK: export

    func export(to url: URL, format: ExportFormat, colorSpace: ColorSpaceOption, linear: Bool, copyMetadata: Bool,
                metadataSource: URL?, progress: @escaping @Sendable (ProgressEvent) -> Void) async throws -> URL {
        let body = ExportBody(doc: docID, look: session.adjustments.look, autoEV: effectiveEV, exact: exact, path: url.path,
                              format: format.rawValue, colorSpace: colorSpace.rawValue, linear: linear,
                              copyMetadata: copyMetadata, metadataSource: metadataSource?.path,
                              quarterTurns: session.adjustments.source.quarterTurns)
        _ = try await Engines.render.request("export", body) { data in
            if let event = try? JSONDecoder().decode(ProgressEvent.self, from: data) { progress(event) }
        }
        return url
    }
}


extension CGImage {
    /// The image turned clockwise by quarter turns, as the canvas shows it.
    func rotated(quarterTurns: Int) -> CGImage? {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return self }
        let swaps = turns % 2 == 1
        let width = swaps ? height : self.width, height = swaps ? self.width : self.height
        guard let space = colorSpace,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent,
                                      bytesPerRow: 0, space: space, bitmapInfo: bitmapInfo.rawValue) else { return nil }
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -CGFloat(turns) * .pi / 2)
        context.draw(self, in: CGRect(x: -CGFloat(self.width) / 2, y: -CGFloat(self.height) / 2,
                                      width: CGFloat(self.width), height: CGFloat(self.height)))
        return context.makeImage()
    }
}


/// One render of the proxy through a colour cube, straight into a display surface on the GPU,
/// plus a small image for the histogram. Core Image objects and surfaces are thread-safe.
private struct RenderWork: @unchecked Sendable {
    let proxy: CIImage
    let context: CIContext
    let cube: RenderPipeline.DisplayCube
    let shift: Double
    let surface: IOSurface
    /// Every other frame also makes the histogram's small copy.
    let histogram: Bool

    /// Renders into the surface; returns the histogram's image.
    func render() -> CGImage? {
        var input = proxy
        if shift != 0 {
            let s = CGFloat(shift)
            input = input.applyingFilter("CIColorMatrix", parameters: ["inputBiasVector": CIVector(x: s, y: s, z: s, w: 0)])
        }
        func through(_ data: Data) -> CIImage? {
            let filter = CIFilter.colorCube()
            filter.inputImage = input
            filter.cubeDimension = Float(cube.size)
            filter.cubeData = data
            return filter.outputImage
        }
        func mixed(_ first: CIImage?, _ second: CIImage?, _ t: Float) -> CIImage? {
            guard let first, let second else { return first }
            let dissolve = CIFilter.dissolveTransition()
            dissolve.inputImage = first
            dissolve.targetImage = second
            dissolve.time = t
            return dissolve.outputImage
        }
        // between sweep cubes: mixed on the GPU, only the factors change per frame
        var mapped = through(cube.a)
        if let b = cube.b { mapped = mixed(mapped, through(b), cube.mix) }
        if let c = cube.c, let d = cube.d { mapped = mixed(mapped, mixed(through(c), through(d), cube.mix), cube.mixY) }
        guard let output = mapped?.cropped(to: proxy.extent),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let destination = CIRenderDestination(ioSurface: surface)
        destination.colorSpace = space
        destination.isFlipped = true
        _ = try? context.startTask(toRender: output, to: destination).waitUntilCompleted()
        guard histogram else { return nil }
        // the histogram needs only a small copy
        let scale = min(1, 480 / max(proxy.extent.width, proxy.extent.height))
        let small = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(small, from: small.extent.integral, format: .RGBA8, colorSpace: space)
    }
}
