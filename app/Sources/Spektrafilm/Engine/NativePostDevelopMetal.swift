import CoreGraphics
import Foundation
import Metal
import MetalPerformanceShaders
import simd
import SpektraEngine

/// Hyper-optimized Apple Silicon Metal + MetalPerformanceShaders (MPS) compute engine for
/// Lightroom Classic PV2012 / PV6 Post-Develop.
///
/// Key Apple Silicon optimizations:
/// - Direct packed float3 `MTLBuffer` upload (zero CPU RGB->RGBA repacking).
/// - VRAM input buffer caching across interactive drags (0 bytes uploaded on slider ticks).
/// - Hardware `MPSImageBox` and `MPSImageAreaMin` (O(1) radius-independent filtering on GPU).
/// - Pooled full-res and subsampled guided-filter scratch textures (zero per-frame allocations).
/// - Direct shared-memory `MTLBuffer` output (zero texture untiling `getBytes` stall).
final class NativePostDevelopMetal: @unchecked Sendable {
    static let shared: NativePostDevelopMetal? = NativePostDevelopMetal()

    private let lock = NSLock()
    private let device: MTLDevice
    private let queue: MTLCommandQueue

    private let pStage1: MTLComputePipelineState
    private let pDownsample: MTLComputePipelineState
    private let pGuidedAB: MTLComputePipelineState
    private let pDehazePrep: MTLComputePipelineState
    private let pDehazeApply: MTLComputePipelineState
    private let pBasicTone: MTLComputePipelineState
    private let pFinishROMM: MTLComputePipelineState
    private let pFinishP3_8: MTLComputePipelineState
    private let pFinishP3_16: MTLComputePipelineState
    private let pClipOverlay: MTLComputePipelineState

    // Cached MPS hardware kernels by odd kernel size (reused across frames, zero rebuild cost).
    private var mpsBoxCache: [Int: MPSImageBox] = [:]
    private var mpsMinCache: [Int: MPSImageAreaMin] = [:]

    // 3-slot cached input float3 MTLBuffers (live proxy + full-res + crop preview).
    private struct CachedInput {
        let cacheKey: Int
        let width: Int
        let height: Int
        let buffer: MTLBuffer
    }
    private var inputCache: [CachedInput] = []

    // Pooled full-resolution scratch textures & shared output buffers.
    private var scratchW = 0
    private var scratchH = 0
    private var workTex: MTLTexture?
    private var lumTex: MTLTexture?
    private var auxA: MTLTexture?
    private var auxB: MTLTexture?
    private var texMedTex: MTLTexture?
    private var texFineTex: MTLTexture?
    private var sharpBlurTex: MTLTexture?
    private var outROMMBuf: MTLBuffer?
    private var outP3_8Buf: MTLBuffer?
    private var outP3_16Buf: MTLBuffer?

    // Pooled subsampled guided-filter scratch sets keyed by (slot, sw, sh).
    private struct GuidedKey: Hashable {
        let slot: Int
        let w: Int
        let h: Int
    }
    private struct GuidedPool {
        let mom: MTLTexture
        let mean4: MTLTexture
        let abRaw: MTLTexture
        let abSmooth: MTLTexture
    }
    private var guidedPools: [GuidedKey: GuidedPool] = [:]

    // Fixed-size LUT buffers reused across frames.
    private let blacksBuf: MTLBuffer
    private let contrastBuf: MTLBuffer
    private let masterCurveBuf: MTLBuffer
    private let rgbCurvesBuf: MTLBuffer
    private let hueMixerBuf: MTLBuffer
    private let colorGradeBuf: MTLBuffer
    private let dummyRG: MTLTexture
    private let dummyR: MTLTexture

    // Uniform struct strictly matching MSL `PostUniforms` (16-byte aligned).
    private struct PostUniforms {
        var wbRow0: SIMD4<Float>
        var wbRow1: SIMD4<Float>
        var wbRow2: SIMD4<Float>
        var calRow0: SIMD4<Float>
        var calRow1: SIMD4<Float>
        var calRow2: SIMD4<Float>
        // flags0: (wbActive, calActive, expActive, monochrome)
        var flags0: SIMD4<UInt32>
        // flags1: (hasBlacks, hasContrast, hasMasterCurve, hasChannelCurves)
        var flags1: SIMD4<UInt32>
        // flags2: (hasHueLUT, hasColorGrade, hasHS, hasVignette)
        var flags2: SIMD4<UInt32>
        // flags3: (hasTexture, hasClarity, hasSharpness, vignetteStyle)
        var flags3: SIMD4<UInt32>
        // tone0: (exposureGain, shadowTint, highlights, shadows)
        var tone0: SIMD4<Float>
        // tone1: (whites, texture, clarity, sharpness)
        var tone1: SIMD4<Float>
        // tone2: (sharpenMasking, refine, vibrance, saturation)
        var tone2: SIMD4<Float>
        // color0: (hslActive, grayMixerActive, hasTexFine, colorActive)
        var color0: SIMD4<UInt32>
        // vig0: (amount, midpoint, feather, roundness)
        var vig0: SIMD4<Float>
        // vig1: (highlights, width, height, exposureEV)
        var vig1: SIMD4<Float>
    }

    private struct GuidedUniforms {
        var radius: Int32
        var eps: Float
        var width: Int32
        var height: Int32
    }

    private struct DehazeUniforms {
        var airlight: SIMD4<Float> // .w = dehaze
        var params: SIMD4<Float>   // (tFloor, strength, width, height)
    }

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        let options = MTLCompileOptions()
        options.mathMode = .fast
        guard let library = try? device.makeLibrary(source: Self.metalSource, options: options) else { return nil }

        func pipe(_ name: String) -> MTLComputePipelineState? {
            guard let fn = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: fn)
        }

        guard let pStage1 = pipe("post_stage1"),
              let pDownsample = pipe("post_downsample_moments"),
              let pGuidedAB = pipe("post_guided_ab"),
              let pDehazePrep = pipe("post_dehaze_prep"),
              let pDehazeApply = pipe("post_dehaze_apply"),
              let pBasicTone = pipe("post_basic_tone"),
              let pFinishROMM = pipe("post_finish_romm"),
              let pFinishP3_8 = pipe("post_finish_p3_8"),
              let pFinishP3_16 = pipe("post_finish_p3_16"),
              let pClipOverlay = pipe("clip_overlay_bgra8"),
              let blacksBuf = device.makeBuffer(length: 1025 * MemoryLayout<Float>.stride, options: .storageModeShared),
              let contrastBuf = device.makeBuffer(length: 1025 * MemoryLayout<Float>.stride, options: .storageModeShared),
              let masterCurveBuf = device.makeBuffer(length: 1025 * MemoryLayout<Float>.stride, options: .storageModeShared),
              let rgbCurvesBuf = device.makeBuffer(length: 256 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let hueMixerBuf = device.makeBuffer(length: 361 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let colorGradeBuf = device.makeBuffer(length: 1025 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
        else { return nil }

        let dRG = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: 1, height: 1, mipmapped: false)
        dRG.usage = [.shaderRead]
        let dR = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1, height: 1, mipmapped: false)
        dR.usage = [.shaderRead]
        guard let dummyRG = device.makeTexture(descriptor: dRG),
              let dummyR = device.makeTexture(descriptor: dR) else { return nil }

        self.device = device
        self.queue = queue
        self.pStage1 = pStage1
        self.pDownsample = pDownsample
        self.pGuidedAB = pGuidedAB
        self.pDehazePrep = pDehazePrep
        self.pDehazeApply = pDehazeApply
        self.pBasicTone = pBasicTone
        self.pFinishROMM = pFinishROMM
        self.pFinishP3_8 = pFinishP3_8
        self.pFinishP3_16 = pFinishP3_16
        self.pClipOverlay = pClipOverlay
        self.blacksBuf = blacksBuf
        self.contrastBuf = contrastBuf
        self.masterCurveBuf = masterCurveBuf
        self.rgbCurvesBuf = rgbCurvesBuf
        self.hueMixerBuf = hueMixerBuf
        self.colorGradeBuf = colorGradeBuf
        self.dummyRG = dummyRG
        self.dummyR = dummyR
    }

    // MARK: - Public GPU Render API

    /// Renders `image` (ROMM RGB) through Post-Develop directly to a Display P3 `CGImage` on GPU.
    func renderDisplayP3CGImage(
        _ image: RGBImage,
        settings: PostDevelopSettings,
        bits: Int,
        cacheKey: Int
    ) -> CGImage? {
        let params = NativePostDevelop.Params(settings)
        let frameLUTs = NativePostDevelop.FrameLUTs(params: params)
        lock.lock()
        defer { lock.unlock() }

        let width = image.width, height = image.height
        guard width > 0, height > 0, image.pixels.count == width * height * 3 else { return nil }
        guard let inBuf = uploadOrCached(image, cacheKey: cacheKey),
              ensureScratch(width: width, height: height) else { return nil }

        let targetBuf = bits == 16 ? outP3_16Buf : outP3_8Buf
        let finishPipe = bits == 16 ? pFinishP3_16 : pFinishP3_8
        guard let outBuf = targetBuf else { return nil }

        guard encodePipeline(input: inBuf, outputBuf: outBuf, finishPipe: finishPipe,
                             width: width, height: height, params: params, frameLUTs: frameLUTs)
        else { return nil }

        let space = ColorSpaceOption.displayP3.space
        if bits == 16 {
            let bpr = width * 8
            let data = Data(bytes: outBuf.contents(), count: bpr * height)
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                           bytesPerRow: bpr, space: space, bitmapInfo: bitmapInfo,
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        } else {
            let bpr = width * 4
            let data = Data(bytes: outBuf.contents(), count: bpr * height)
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                           bytesPerRow: bpr, space: space, bitmapInfo: bitmapInfo,
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    /// Renders `image` (ROMM RGB) through Post-Develop on GPU and returns encoded ROMM RGB pixels.
    func renderROMM(
        _ image: RGBImage,
        params: NativePostDevelop.Params,
        frameLUTs: NativePostDevelop.FrameLUTs,
        cacheKey: Int = 0
    ) -> RGBImage? {
        lock.lock()
        defer { lock.unlock() }

        let width = image.width, height = image.height
        guard width > 0, height > 0, image.pixels.count == width * height * 3 else { return nil }
        guard let inBuf = uploadOrCached(image, cacheKey: cacheKey),
              ensureScratch(width: width, height: height),
              let outBuf = outROMMBuf else { return nil }

        guard encodePipeline(input: inBuf, outputBuf: outBuf, finishPipe: pFinishROMM,
                             width: width, height: height, params: params, frameLUTs: frameLUTs)
        else { return nil }

        let floatCount = width * height * 3
        let srcPtr = outBuf.contents().bindMemory(to: Float.self, capacity: floatCount)
        let rgb = Array(UnsafeBufferPointer(start: srcPtr, count: floatCount))
        return RGBImage(width: width, height: height, pixels: rgb)
    }

    /// Generates a 1:1 full-resolution shadow or highlight clipping overlay directly on Metal GPU.
    func renderClippingOverlay(_ image: CGImage, shadows: Bool) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        let bpr = width * 4
        let byteCount = bpr * height
        guard let inBuf = device.makeBuffer(length: byteCount, options: .storageModeShared),
              let outBuf = device.makeBuffer(length: byteCount, options: .storageModeShared),
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: inBuf.contents(),
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: image.colorSpace ?? sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return nil }
        var params = SIMD4<UInt32>(UInt32(width), UInt32(height), shadows ? 1 : 0, 0)
        enc.setBuffer(inBuf, offset: 0, index: 0)
        enc.setBuffer(outBuf, offset: 0, index: 1)
        enc.setBytes(&params, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 2)
        dispatch(enc, pClipOverlay, width: width, height: height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }

        let data = Data(bytes: outBuf.contents(), count: byteCount)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bpr, space: sRGB, bitmapInfo: bitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: - Cached Buffers, Pooled Textures & Hardware MPS Kernels

    /// Direct zero-repacking upload of packed float3 RGB into a shared Apple Silicon `MTLBuffer`.
    private func uploadOrCached(_ image: RGBImage, cacheKey: Int) -> MTLBuffer? {
        if cacheKey != 0,
           let hit = inputCache.first(where: { $0.cacheKey == cacheKey && $0.width == image.width && $0.height == image.height }) {
            return hit.buffer
        }
        let byteCount = image.pixels.count * MemoryLayout<Float>.stride
        let buf: MTLBuffer? = image.pixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: byteCount, options: .storageModeShared)
        }
        guard let buf else { return nil }
        if cacheKey != 0 {
            inputCache.removeAll { $0.cacheKey == cacheKey }
            if inputCache.count >= 3 { inputCache.removeFirst() }
            inputCache.append(CachedInput(cacheKey: cacheKey, width: image.width, height: image.height, buffer: buf))
        }
        return buf
    }

    private func makeTex(_ format: MTLPixelFormat, width: Int, height: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: max(1, width), height: max(1, height), mipmapped: false
        )
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    private func ensureScratch(width: Int, height: Int) -> Bool {
        if scratchW == width && scratchH == height && workTex != nil { return true }
        workTex = makeTex(.rgba32Float, width: width, height: height)
        lumTex = makeTex(.r32Float, width: width, height: height)
        auxA = makeTex(.r32Float, width: width, height: height)
        auxB = makeTex(.r32Float, width: width, height: height)
        texMedTex = makeTex(.r32Float, width: width, height: height)
        texFineTex = makeTex(.r32Float, width: width, height: height)
        sharpBlurTex = makeTex(.r32Float, width: width, height: height)
        outROMMBuf = device.makeBuffer(length: width * height * 3 * MemoryLayout<Float>.stride, options: .storageModeShared)
        outP3_8Buf = device.makeBuffer(length: width * height * 4, options: .storageModeShared)
        outP3_16Buf = device.makeBuffer(length: width * height * 8, options: .storageModeShared)
        guidedPools.removeAll(keepingCapacity: true)
        scratchW = width
        scratchH = height
        return workTex != nil && lumTex != nil && outROMMBuf != nil && outP3_8Buf != nil && outP3_16Buf != nil
    }

    private func guidedPool(slot: Int, width: Int, height: Int) -> GuidedPool? {
        let key = GuidedKey(slot: slot, w: width, h: height)
        if let hit = guidedPools[key] { return hit }
        guard let mom = makeTex(.rgba32Float, width: width, height: height),
              let mean4 = makeTex(.rgba32Float, width: width, height: height),
              let abRaw = makeTex(.rg32Float, width: width, height: height),
              let abSmooth = makeTex(.rg32Float, width: width, height: height) else { return nil }
        let pool = GuidedPool(mom: mom, mean4: mean4, abRaw: abRaw, abSmooth: abSmooth)
        if guidedPools.count >= 8 { guidedPools.removeAll(keepingCapacity: true) }
        guidedPools[key] = pool
        return pool
    }

    private func boxFilter(radius: Int) -> MPSImageBox {
        let k = max(1, radius) * 2 + 1
        if let hit = mpsBoxCache[k] { return hit }
        let f = MPSImageBox(device: device, kernelWidth: k, kernelHeight: k)
        f.edgeMode = .clamp
        if mpsBoxCache.count >= 24 { mpsBoxCache.removeAll(keepingCapacity: true) }
        mpsBoxCache[k] = f
        return f
    }

    private func minFilter(radius: Int) -> MPSImageAreaMin {
        let k = max(1, radius) * 2 + 1
        if let hit = mpsMinCache[k] { return hit }
        let f = MPSImageAreaMin(device: device, kernelWidth: k, kernelHeight: k)
        f.edgeMode = .clamp
        if mpsMinCache.count >= 16 { mpsMinCache.removeAll(keepingCapacity: true) }
        mpsMinCache[k] = f
        return f
    }

    private func uploadLUTs(_ luts: NativePostDevelop.FrameLUTs) {
        if let b = luts.blacks {
            b.withUnsafeBytes { blacksBuf.contents().copyMemory(from: $0.baseAddress!, byteCount: min($0.count, blacksBuf.length)) }
        }
        if let c = luts.contrast {
            c.withUnsafeBytes { contrastBuf.contents().copyMemory(from: $0.baseAddress!, byteCount: min($0.count, contrastBuf.length)) }
        }
        if let m = luts.masterCurve {
            m.withUnsafeBytes { masterCurveBuf.contents().copyMemory(from: $0.baseAddress!, byteCount: min($0.count, masterCurveBuf.length)) }
        }
        if let r = luts.redCurve, let g = luts.greenCurve, let b = luts.blueCurve {
            let dst = rgbCurvesBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: 256)
            for i in 0..<256 { dst[i] = SIMD4(r[i], g[i], b[i], 0) }
        }
        if let h = luts.hueMixer {
            h.withUnsafeBytes { hueMixerBuf.contents().copyMemory(from: $0.baseAddress!, byteCount: min($0.count, hueMixerBuf.length)) }
        }
        if let g = luts.colorGrade {
            g.withUnsafeBytes { colorGradeBuf.contents().copyMemory(from: $0.baseAddress!, byteCount: min($0.count, colorGradeBuf.length)) }
        }
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pipe: MTLComputePipelineState, width: Int, height: Int) {
        enc.setComputePipelineState(pipe)
        let w = pipe.threadExecutionWidth
        let h = max(1, pipe.maxTotalThreadsPerThreadgroup / w)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    /// Runs a zero-allocation, O(1)-radius MPS-accelerated guided filter returning `(a, b)` in `rg32Float`.
    private func runGuidedFilter(
        cmd: MTLCommandBuffer,
        slot: Int,
        guide: MTLTexture,
        input: MTLTexture,
        fullW: Int,
        fullH: Int,
        radius: Int,
        eps: Float,
        subsample: Int
    ) -> MTLTexture? {
        let s = max(1, subsample)
        let sw = max(1, (fullW + s - 1) / s)
        let sh = max(1, (fullH + s - 1) / s)
        let rSub = max(1, radius / s)

        guard let pool = guidedPool(slot: slot, width: sw, height: sh) else { return nil }

        // 1. Downsample moments (I, I^2, P, I*P)
        guard let enc1 = cmd.makeComputeCommandEncoder() else { return nil }
        var u = GuidedUniforms(radius: Int32(s), eps: eps, width: Int32(fullW), height: Int32(fullH))
        enc1.setTexture(guide, index: 0)
        enc1.setTexture(input, index: 1)
        enc1.setTexture(pool.mom, index: 2)
        enc1.setBytes(&u, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc1, pDownsample, width: sw, height: sh)
        enc1.endEncoding()

        // 2. O(1) Apple Silicon hardware MPSImageBox over packed float4 moments
        let box = boxFilter(radius: rSub)
        box.encode(commandBuffer: cmd, sourceTexture: pool.mom, destinationTexture: pool.mean4)

        // 3. Compute (a, b) = (cov / (var + eps), meanP - a * meanI)
        guard let enc2 = cmd.makeComputeCommandEncoder() else { return nil }
        var ub = GuidedUniforms(radius: Int32(rSub), eps: eps, width: Int32(sw), height: Int32(sh))
        enc2.setTexture(pool.mean4, index: 0)
        enc2.setTexture(pool.abRaw, index: 1)
        enc2.setBytes(&ub, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc2, pGuidedAB, width: sw, height: sh)
        enc2.endEncoding()

        // 4. O(1) Apple Silicon hardware MPSImageBox over (a, b)
        box.encode(commandBuffer: cmd, sourceTexture: pool.abRaw, destinationTexture: pool.abSmooth)
        return pool.abSmooth
    }

    private func encodePipeline(
        input: MTLBuffer,
        outputBuf: MTLBuffer,
        finishPipe: MTLComputePipelineState,
        width: Int,
        height: Int,
        params: NativePostDevelop.Params,
        frameLUTs: NativePostDevelop.FrameLUTs
    ) -> Bool {
        guard let workTex, let lumTex, let auxA, let auxB,
              let texMedTex, let texFineTex, let sharpBlurTex,
              let cmd = queue.makeCommandBuffer() else { return false }

        uploadLUTs(frameLUTs)

        let wb = params.wbMatrix
        let cal = params.calibrationMatrix
        let hasHS = params.highlights != 0 || params.shadows != 0
        let hasTex = params.texture != 0
        let hasClar = params.clarity != 0
        let hasSharp = params.sharpness > 1e-4

        var uniforms = PostUniforms(
            wbRow0: SIMD4(wb.columns.0.x, wb.columns.1.x, wb.columns.2.x, 0),
            wbRow1: SIMD4(wb.columns.0.y, wb.columns.1.y, wb.columns.2.y, 0),
            wbRow2: SIMD4(wb.columns.0.z, wb.columns.1.z, wb.columns.2.z, 0),
            calRow0: SIMD4(cal.columns.0.x, cal.columns.1.x, cal.columns.2.x, 0),
            calRow1: SIMD4(cal.columns.0.y, cal.columns.1.y, cal.columns.2.y, 0),
            calRow2: SIMD4(cal.columns.0.z, cal.columns.1.z, cal.columns.2.z, 0),
            flags0: SIMD4(params.wbActive ? 1 : 0, params.calibrationActive ? 1 : 0,
                          params.exposureActive ? 1 : 0, params.monochrome ? 1 : 0),
            flags1: SIMD4(frameLUTs.blacks != nil ? 1 : 0, frameLUTs.contrast != nil ? 1 : 0,
                          frameLUTs.masterCurve != nil ? 1 : 0, frameLUTs.redCurve != nil ? 1 : 0),
            flags2: SIMD4(frameLUTs.hueMixer != nil ? 1 : 0, frameLUTs.colorGrade != nil ? 1 : 0,
                          hasHS ? 1 : 0, params.vignetteActive ? 1 : 0),
            flags3: SIMD4(hasTex ? 1 : 0, hasClar ? 1 : 0, hasSharp ? 1 : 0, UInt32(params.vignetteStyle)),
            tone0: SIMD4(params.exposureGain, params.shadowTint, params.highlights, params.shadows),
            tone1: SIMD4(params.whites, params.texture, params.clarity, params.sharpness),
            tone2: SIMD4(params.sharpenMasking, params.refine, params.vibrance, params.saturation),
            color0: SIMD4(params.hslActive ? 1 : 0, params.grayMixerActive ? 1 : 0,
                          (hasTex && min(width, height) >= 8) ? 1 : 0, params.colorActive ? 1 : 0),
            vig0: SIMD4(params.vignetteAmount, params.vignetteMidpoint, params.vignetteFeather, params.vignetteRoundness),
            vig1: SIMD4(params.vignetteHighlights, Float(width), Float(height), params.exposureEV)
        )

        // Stage 1: Direct packed float3 ROMM -> Linear (WB + Calibration + Exposure + Rolloff) -> MelissaRGB + Lum
        guard let enc1 = cmd.makeComputeCommandEncoder() else { return false }
        enc1.setBuffer(input, offset: 0, index: 0)
        enc1.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 1)
        enc1.setTexture(workTex, index: 0)
        enc1.setTexture(lumTex, index: 1)
        enc1.setTexture(auxA, index: 2)
        dispatch(enc1, pStage1, width: width, height: height)
        enc1.endEncoding()

        // Stage 2: Hardware MPS Dark Channel Prior Dehaze (when active)
        if params.dehaze != 0 {
            let minDim = min(width, height)
            let patchR = max(1, minDim / 96)
            minFilter(radius: patchR).encode(commandBuffer: cmd, sourceTexture: auxA, destinationTexture: auxB)

            if let enc = cmd.makeComputeCommandEncoder() {
                var du = DehazeUniforms(
                    airlight: SIMD4(0.92, 0.92, 0.92, params.dehaze),
                    params: SIMD4(0.20 + 0.14 * (1 - abs(params.dehaze)), abs(params.dehaze) * 0.62, Float(width), Float(height))
                )
                enc.setTexture(auxB, index: 0)
                enc.setTexture(auxA, index: 1)
                enc.setBytes(&du, length: MemoryLayout<DehazeUniforms>.stride, index: 0)
                dispatch(enc, pDehazePrep, width: width, height: height)
                enc.endEncoding()
            }
            let guideR = max(2, minDim / 24)
            let guideSub = minDim >= 2048 ? 8 : (minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1))
            if let dGuide = runGuidedFilter(cmd: cmd, slot: 0, guide: lumTex, input: auxA, fullW: width, fullH: height,
                                            radius: guideR, eps: params.dehaze > 0 ? 0.002 : 0.01, subsample: guideSub),
               let enc = cmd.makeComputeCommandEncoder() {
                var du = DehazeUniforms(
                    airlight: SIMD4(0.92, 0.92, 0.92, params.dehaze),
                    params: SIMD4(0.20 + 0.14 * (1 - abs(params.dehaze)), abs(params.dehaze) * 0.62, Float(width), Float(height))
                )
                enc.setTexture(workTex, index: 0)
                enc.setTexture(lumTex, index: 1)
                enc.setTexture(dGuide, index: 2)
                enc.setBytes(&du, length: MemoryLayout<DehazeUniforms>.stride, index: 0)
                dispatch(enc, pDehazeApply, width: width, height: height)
                enc.endEncoding()
            }
        }

        // Stage 3: Hardware MPS Multi-Scale Guided Filter Highlights & Shadows + Whites + Blacks + Contrast
        var hsCoarse: MTLTexture = dummyRG
        var hsMid: MTLTexture = dummyRG
        if hasHS {
            let minDim = min(width, height)
            let coarseR = max(3, minDim / 20)
            let midR = max(2, minDim / 64)
            let coarseSub = minDim >= 2048 ? 8 : (minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1))
            let midSub = minDim >= 2048 ? 4 : (minDim >= 16 ? 2 : 1)
            if let c = runGuidedFilter(cmd: cmd, slot: 1, guide: lumTex, input: lumTex, fullW: width, fullH: height,
                                       radius: coarseR, eps: 0.020, subsample: coarseSub) { hsCoarse = c }
            if let m = runGuidedFilter(cmd: cmd, slot: 2, guide: lumTex, input: lumTex, fullW: width, fullH: height,
                                       radius: midR, eps: 0.012, subsample: midSub) { hsMid = m }
        }

        if hasHS || params.whites != 0 || frameLUTs.blacks != nil || frameLUTs.contrast != nil {
            guard let enc = cmd.makeComputeCommandEncoder() else { return false }
            enc.setTexture(workTex, index: 0)
            enc.setTexture(lumTex, index: 1)
            enc.setTexture(hsCoarse, index: 2)
            enc.setTexture(hsMid, index: 3)
            enc.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 0)
            enc.setBuffer(blacksBuf, offset: 0, index: 1)
            enc.setBuffer(contrastBuf, offset: 0, index: 2)
            dispatch(enc, pBasicTone, width: width, height: height)
            enc.endEncoding()
        }

        // Stage 4: Hardware MPS Bandpass Texture, Guided Clarity, and Edge-Masked Sharpening
        if hasTex {
            let maxDim = max(width, height)
            let medR = max(1, Int((Float(maxDim) / 300.0).rounded()))
            let medBox = boxFilter(radius: medR)
            medBox.encode(commandBuffer: cmd, sourceTexture: lumTex, destinationTexture: auxB)
            medBox.encode(commandBuffer: cmd, sourceTexture: auxB, destinationTexture: texMedTex)
            if min(width, height) >= 8 {
                boxFilter(radius: 1).encode(commandBuffer: cmd, sourceTexture: lumTex, destinationTexture: texFineTex)
            }
        }

        var clarGuide: MTLTexture = dummyRG
        if hasClar {
            let minDim = min(width, height)
            let clarR = max(2, minDim / 36)
            let clarSub = minDim >= 2048 ? 8 : (minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1))
            if let g = runGuidedFilter(cmd: cmd, slot: 3, guide: lumTex, input: lumTex, fullW: width, fullH: height,
                                       radius: clarR, eps: 0.025, subsample: clarSub) { clarGuide = g }
        }

        if hasSharp {
            let sr = max(1, Int(params.sharpenRadius.rounded()))
            boxFilter(radius: sr).encode(commandBuffer: cmd, sourceTexture: lumTex, destinationTexture: sharpBlurTex)
        }

        // Stage 5: Fused Finishing writing directly to shared output buffer
        guard let encFin = cmd.makeComputeCommandEncoder() else { return false }
        encFin.setTexture(workTex, index: 0)
        encFin.setTexture(lumTex, index: 1)
        encFin.setTexture(hasTex ? texMedTex : dummyR, index: 2)
        encFin.setTexture(hasTex ? texFineTex : dummyR, index: 3)
        encFin.setTexture(clarGuide, index: 4)
        encFin.setTexture(hasSharp ? sharpBlurTex : dummyR, index: 5)
        encFin.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 0)
        encFin.setBuffer(masterCurveBuf, offset: 0, index: 1)
        encFin.setBuffer(rgbCurvesBuf, offset: 0, index: 2)
        encFin.setBuffer(hueMixerBuf, offset: 0, index: 3)
        encFin.setBuffer(colorGradeBuf, offset: 0, index: 4)
        encFin.setBuffer(outputBuf, offset: 0, index: 5)
        dispatch(encFin, finishPipe, width: width, height: height)
        encFin.endEncoding()

        cmd.commit()
        cmd.waitUntilCompleted()
        return cmd.status == .completed
    }

    // MARK: - Embedded Metal Shading Language Kernels

    private static let metalSource = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct PostUniforms {
        float4 wbRow0;
        float4 wbRow1;
        float4 wbRow2;
        float4 calRow0;
        float4 calRow1;
        float4 calRow2;
        uint4 flags0; // wbActive, calActive, expActive, monochrome
        uint4 flags1; // hasBlacks, hasContrast, hasMasterCurve, hasChannelCurves
        uint4 flags2; // hasHueLUT, hasColorGrade, hasHS, hasVignette
        uint4 flags3; // hasTexture, hasClarity, hasSharpness, vignetteStyle
        float4 tone0; // exposureGain, shadowTint, highlights, shadows
        float4 tone1; // whites, texture, clarity, sharpness
        float4 tone2; // sharpenMasking, refine, vibrance, saturation
        uint4 color0; // hslActive, grayMixerActive, hasTexFine, colorActive
        float4 vig0;  // amount, midpoint, feather, roundness
        float4 vig1;  // highlights, width, height, exposureEV
    };

    struct GuidedUniforms {
        int radius;
        float eps;
        int width;
        int height;
    };

    struct DehazeUniforms {
        float4 airlight; // .w = dehaze
        float4 params;   // tFloor, strength, width, height
    };

    constant float3 kProPhotoY = float3(0.2880402f, 0.7118741f, 0.0000857f);

    // Exact ISO 22028-2 ROMM/ProPhoto RGB (D50) -> Bradford D50-to-D65 -> Linear Display P3 (D65)
    constant float3x3 kProPhotoToDisplayP3 = float3x3(
        float3( 1.6323872f, -0.1536852f,  0.0103890f),
        float3(-0.3795779f,  1.1666891f, -0.0628054f),
        float3(-0.2528093f, -0.0130039f,  1.0524165f)
    );

    // Exact ProPhoto (D50) <-> sRGB (D65) linear matrices for perceptual HSL/Vibrance hue matching
    constant float3x3 kProPhotoToSRGB = float3x3(
        float3( 2.0340762f, -0.2288134f, -0.0085698f),
        float3(-0.7273343f,  1.2317302f, -0.1532866f),
        float3(-0.3067417f, -0.0029169f,  1.1618564f)
    );

    constant float3x3 kSRGBToProPhoto = float3x3(
        float3(0.5293459f, 0.0983744f, 0.0168832f),
        float3(0.3300728f, 0.8734611f, 0.1176725f),
        float3(0.1405813f, 0.0281647f, 0.8654443f)
    );

    inline float proPhotoLight(float3 rgb) {
        return dot(rgb, kProPhotoY);
    }

    inline float decodeROMM1(float v) {
        if (v <= 0.0f) return 0.0f;
        if (v < 0.03125f) return v * 0.0625f;
        return pow(v, 1.8f);
    }

    inline float3 decodeROMM(float3 v) {
        return float3(decodeROMM1(v.x), decodeROMM1(v.y), decodeROMM1(v.z));
    }

    inline float encodeROMM1(float x) {
        if (x <= 0.0f) return 0.0f;
        if (x < 0.001953125f) return x * 16.0f;
        return pow(x, 1.0f / 1.8f);
    }

    inline float3 encodeROMM(float3 x) {
        return float3(encodeROMM1(x.x), encodeROMM1(x.y), encodeROMM1(x.z));
    }

    inline float decodeMelissa1(float v) {
        if (v <= 0.0f) return 0.0f;
        if (v <= 0.04045f) return v * (1.0f / 12.92f);
        return pow((v + 0.055f) * (1.0f / 1.055f), 2.4f);
    }

    inline float3 decodeMelissa(float3 v) {
        return float3(decodeMelissa1(v.x), decodeMelissa1(v.y), decodeMelissa1(v.z));
    }

    inline float encodeMelissa1(float x) {
        if (x <= 0.0f) return 0.0f;
        if (x <= 0.0031308f) return x * 12.92f;
        return 1.055f * pow(x, 1.0f / 2.4f) - 0.055f;
    }

    inline float3 encodeMelissa(float3 x) {
        return float3(encodeMelissa1(x.x), encodeMelissa1(x.y), encodeMelissa1(x.z));
    }

    inline float smoothstepC(float lo, float hi, float v) {
        float t = clamp((v - lo) / max(1e-6f, hi - lo), 0.0f, 1.0f);
        return t * t * (3.0f - 2.0f * t);
    }

    inline float exposureRolloff(float x, float ev) {
        if (ev <= 0.05f || x <= 0.80f) return x;
        float excess = x - 0.80f;
        float softness = min(0.55f, 0.18f + 0.14f * ev);
        return 0.80f + excess / (1.0f + excess * softness);
    }

    inline float lookup1024(device const float* lut, float v) {
        if (v <= 0.0f) return lut[0];
        if (v >= 1.0f) return lut[1024];
        float s = v * 1024.0f;
        int i = min(1023, int(s));
        return mix(lut[i], lut[i + 1], s - float(i));
    }

    inline float3 lookupRGB256(device const float4* lut, float3 v) {
        float3 s = clamp(v, 0.0f, 1.0f) * 255.0f;
        int rx = min(254, int(s.x));
        int gx = min(254, int(s.y));
        int bx = min(254, int(s.z));
        return float3(
            mix(lut[rx].x, lut[rx + 1].x, s.x - float(rx)),
            mix(lut[gx].y, lut[gx + 1].y, s.y - float(gx)),
            mix(lut[bx].z, lut[bx + 1].z, s.z - float(bx))
        );
    }

    inline float maxGamutChromaScale(float luma, float3 cv) {
        float kMax = 1e6f;
        if (cv.x > 1e-6f) kMax = min(kMax, (1.0f - luma) / cv.x);
        else if (cv.x < -1e-6f) kMax = min(kMax, -luma / cv.x);
        if (cv.y > 1e-6f) kMax = min(kMax, (1.0f - luma) / cv.y);
        else if (cv.y < -1e-6f) kMax = min(kMax, -luma / cv.y);
        if (cv.z > 1e-6f) kMax = min(kMax, (1.0f - luma) / cv.z);
        else if (cv.z < -1e-6f) kMax = min(kMax, -luma / cv.z);
        return max(0.0f, kMax);
    }

    inline float rgbToHue(float3 rgb, float maxVal, float chroma) {
        float h;
        if (maxVal == rgb.x) h = fmod((rgb.y - rgb.z) / chroma, 6.0f);
        else if (maxVal == rgb.y) h = (rgb.z - rgb.x) / chroma + 2.0f;
        else h = (rgb.x - rgb.y) / chroma + 4.0f;
        h *= 60.0f;
        return h < 0.0f ? (h + 360.0f) : h;
    }

    inline float3 hueChromaToRGB(float hue, float chroma, float minimum) {
        float h = fmod(hue, 360.0f);
        if (h < 0.0f) h += 360.0f;
        float sector = h * (1.0f / 60.0f);
        int idx = int(sector);
        float x = chroma * (1.0f - abs(fmod(sector, 2.0f) - 1.0f));
        float3 base;
        switch (idx) {
            case 0: base = float3(chroma, x, 0.0f); break;
            case 1: base = float3(x, chroma, 0.0f); break;
            case 2: base = float3(0.0f, chroma, x); break;
            case 3: base = float3(0.0f, x, chroma); break;
            case 4: base = float3(x, 0.0f, chroma); break;
            default: base = float3(chroma, 0.0f, x); break;
        }
        return base + float3(minimum);
    }

    inline float2 sampleGuidedBilinear(texture2d<float, access::read> abTex, float x, float y, int fullW, int fullH) {
        int sw = int(abTex.get_width());
        int sh = int(abTex.get_height());
        float gx = clamp((x + 0.5f) * float(sw) / float(max(1, fullW)) - 0.5f, 0.0f, float(max(0, sw - 1)));
        float gy = clamp((y + 0.5f) * float(sh) / float(max(1, fullH)) - 0.5f, 0.0f, float(max(0, sh - 1)));
        int x0 = int(gx), y0 = int(gy);
        int x1 = min(sw - 1, x0 + 1), y1 = min(sh - 1, y0 + 1);
        float fx = gx - float(x0), fy = gy - float(y0);
        float2 c00 = abTex.read(uint2(x0, y0)).xy;
        float2 c10 = abTex.read(uint2(x1, y0)).xy;
        float2 c01 = abTex.read(uint2(x0, y1)).xy;
        float2 c11 = abTex.read(uint2(x1, y1)).xy;
        return mix(mix(c00, c10, fx), mix(c01, c11, fx), fy);
    }

    inline float mapShadowsBase(float l, float shadows) {
        if (shadows == 0.0f || l <= 0.0f) return max(0.0f, l);
        if (l >= 1.0f) return l;
        float weight = pow(1.0f - l, 1.85f);
        float strength = shadows >= 0.0f ? 0.72f : 0.62f;
        return pow(l, 1.0f - strength * shadows * weight);
    }

    inline float mapHighlightsBase(float l, float highlights) {
        if (highlights == 0.0f || l <= 0.0f) return max(0.0f, l);
        if (highlights < 0.0f) {
            float g = l <= 1.0f ? pow(l, 1.85f) * (1.42f - 0.42f * l) : (1.0f + 1.15f * (l - 1.0f));
            return max(0.0f, l + highlights * 0.34f * g);
        } else {
            if (l >= 1.0f) return l;
            return l + highlights * 0.30f * l * l * (1.0f - l) * 3.6f;
        }
    }

    inline float3 lookupRGB1024(device const float4* lut, float3 v) {
        float3 s = clamp(v, 0.0f, 1.0f) * 1024.0f;
        int rx = min(1023, int(s.x));
        int gx = min(1023, int(s.y));
        int bx = min(1023, int(s.z));
        return float3(
            mix(lut[rx].x, lut[rx + 1].x, s.x - float(rx)),
            mix(lut[gx].y, lut[gx + 1].y, s.y - float(gx)),
            mix(lut[bx].z, lut[bx + 1].z, s.z - float(bx))
        );
    }

    /// Exact Adobe Camera Raw `cr_stage_rgb_tone` (0xf4d498) CurveRefineSaturation kernel.
    inline float3 applyCurveRefined(float3 rgb, device const float* lut, float refine) {
        float3 curved = float3(lookup1024(lut, rgb.x), lookup1024(lut, rgb.y), lookup1024(lut, rgb.z));
        if (refine <= 1e-4f) return curved;
        float lumBefore = 0.30f * rgb.x + 0.59f * rgb.y + 0.11f * rgb.z;
        float lumAfter = 0.30f * curved.x + 0.59f * curved.y + 0.11f * curved.z;
        float3 p = rgb + float3(lumAfter - lumBefore);
        float minP = min(p.x, min(p.y, p.z));
        if (minP < 0.0f) {
            float denom = lumAfter - minP;
            float s = denom > 1e-7f ? (lumAfter / denom) : 0.0f;
            p = float3(lumAfter) + (p - float3(lumAfter)) * s;
        }
        float maxP = max(p.x, max(p.y, p.z));
        if (maxP > 1.0f) {
            float denom = maxP - lumAfter;
            float s = denom > 1e-7f ? ((1.0f - lumAfter) / denom) : 0.0f;
            p = float3(lumAfter) + (p - float3(lumAfter)) * s;
        }
        if (refine >= 0.9999f) return clamp(p, 0.0f, 1.0f);
        return clamp(mix(curved, p, refine), 0.0f, 1.0f);
    }

    /// Exact Adobe Camera Raw PV6 `RGB -> MMHG` (0xf216f4, c = 0.5).
    inline float4 rgbToMMHG(float3 rgb) {
        float r = max(0.0f, rgb.x), g = max(0.0f, rgb.y), b = max(0.0f, rgb.z);
        float hi = max(r, max(g, b));
        float lo = min(r, min(g, b));
        float delta = hi - lo;
        if (delta <= 1e-7f) return float4(lo, hi, 0.0f, 0.0f);
        float mid = r + g + b - hi - lo;
        float t = (mid - lo) / delta;
        float h;
        if (r >= g && g >= b) h = t;
        else if (g > r && r >= b) h = 2.0f - t;
        else if (g >= b && b > r) h = 2.0f + t;
        else if (b > g && g > r) h = 4.0f - t;
        else if (b > r && r >= g) h = 4.0f + t;
        else h = 6.0f - t;
        float mHi = hi + 0.5f * t * t * (mid - hi);
        float mLo = lo + 0.5f * (1.0f - t) * (1.0f - t) * (mid - lo);
        return float4(mLo, mHi, h >= 6.0f ? 0.0f : h, mHi - mLo);
    }

    /// Exact Adobe Camera Raw PV6 `MMHG -> RGB` (0xf21e7c).
    inline float3 mmhgToRGB(float mLo, float mHi, float hue) {
        float h = fmod(hue, 6.0f);
        if (h < 0.0f) h += 6.0f;
        int sextant = clamp(int(h), 0, 5);
        float frac = h - float(sextant);
        float t = (sextant & 1) == 0 ? frac : (1.0f - frac);
        float t2 = t * t;
        float t3 = t2 * t;
        float denom = 1.0f / (t2 - t + 2.0f);
        float hi = clamp(((t2 * (t - 1.0f)) * mLo - (t3 - 2.0f * t2 + t - 2.0f) * mHi) * denom, 0.0f, 1.0f);
        float lo = clamp(((t3 - t2 + 2.0f) * mLo - (t * (t - 1.0f) * (t - 1.0f)) * mHi) * denom, 0.0f, 1.0f);
        float mid = lo + t * (hi - lo);
        switch (sextant) {
            case 0: return float3(hi, mid, lo);
            case 1: return float3(mid, hi, lo);
            case 2: return float3(lo, hi, mid);
            case 3: return float3(lo, mid, hi);
            case 4: return float3(mid, lo, hi);
            default: return float3(hi, lo, mid);
        }
    }

    inline void applyMMHGSaturation(thread float& mLo, thread float& mHi, float satAdj) {
        if (satAdj < 0.0f) {
            float mid = 0.5f * (mLo + mHi);
            mLo += satAdj * (mLo - mid);
            mHi += satAdj * (mHi - mid);
        } else if (satAdj > 0.0f && mHi > 1e-7f) {
            float sat = max(0.0f, (mHi - mLo) / mHi);
            float hProt = max(0.0f, 1.0f - mLo);
            float sh0 = min(1.0f, 16.0f * mHi);
            float sh = sh0 * (2.0f - sh0);
            float denom = max(0.05f, 1.0f - (5.0f / 6.0f) * satAdj * hProt * sh * (1.0f - sat));
            mLo = max(0.0f, mHi * (1.0f - sat / denom));
        }
    }

    inline float4 sampleHueLUT360(device const float4* lut, float hueSextant) {
        float h = fmod(hueSextant, 6.0f);
        if (h < 0.0f) h += 6.0f;
        float pos = h * 60.0f;
        int i0 = clamp(int(pos), 0, 359);
        return mix(lut[i0], lut[i0 + 1], pos - float(i0));
    }

    inline float whitesCurveLinear(float x, float whites) {
        if (x <= 0.0f) return 0.0f;
        if (whites < 0.0f) {
            float g = pow(1.7320508f, -whites);
            float p = pow(min(x, 4.0f), g);
            return x + x * (p - x);
        } else {
            float wClip = max(0.35f, 1.0f - 0.45f * whites);
            float w2 = wClip * wClip;
            return min(1.0f, (x / (x + 1.0f)) * (1.0f + x / w2));
        }
    }

    inline float softFloor(float x) {
        if (x >= 0.04f) return x;
        if (x <= -0.20f) return 0.0f;
        float t = (x + 0.20f) * (1.0f / 0.24f);
        return 0.04f * t * t;
    }

    // MARK: - Stage 1: Direct float3 ROMM -> Linear (WB + Calibration + Exposure + Rolloff) -> MelissaRGB + Lum

    kernel void post_stage1(
        device const float* inRGB [[buffer(0)]],
        constant PostUniforms& u [[buffer(1)]],
        texture2d<float, access::write> workTex [[texture(0)]],
        texture2d<float, access::write> lumTex [[texture(1)]],
        texture2d<float, access::write> minTex [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = uint(u.vig1.y), h = uint(u.vig1.z);
        if (gid.x >= w || gid.y >= h) return;
        size_t base = (size_t(gid.y) * size_t(w) + size_t(gid.x)) * 3;
        float3 raw = clamp(float3(inRGB[base], inRGB[base + 1], inRGB[base + 2]), 0.0f, 1.0f);
        float3 lin = decodeROMM(raw);
        if (u.flags0.x != 0) {
            lin = max(float3(dot(u.wbRow0.xyz, lin), dot(u.wbRow1.xyz, lin), dot(u.wbRow2.xyz, lin)), 0.0f);
        }
        if (u.flags0.y != 0) {
            lin = max(float3(dot(u.calRow0.xyz, lin), dot(u.calRow1.xyz, lin), dot(u.calRow2.xyz, lin)), 0.0f);
            float st = u.tone0.y;
            if (abs(st) > 1e-5f) {
                float y = clamp(proPhotoLight(lin), 0.0f, 1.0f);
                float wt = (1.0f - y) * (1.0f - y) * st * 0.08f;
                lin = max(float3(lin.x * (1.0f + wt * 0.5f), lin.y * (1.0f - wt), lin.z * (1.0f + wt * 0.5f)), 0.0f);
            }
        }
        if (u.flags0.z != 0) {
            lin *= u.tone0.x;
            float ev = u.vig1.w;
            if (ev > 0.05f) {
                lin = float3(exposureRolloff(lin.x, ev), exposureRolloff(lin.y, ev), exposureRolloff(lin.z, ev));
            }
        }
        float3 mel = encodeMelissa(lin);
        float lum = encodeMelissa1(max(0.0f, proPhotoLight(lin)));
        workTex.write(float4(mel, 1.0f), gid);
        lumTex.write(float4(lum, 0.0f, 0.0f, 1.0f), gid);
        minTex.write(float4(min(clamp(mel.x, 0.0f, 1.0f), min(clamp(mel.y, 0.0f, 1.0f), clamp(mel.z, 0.0f, 1.0f))), 0.0f, 0.0f, 1.0f), gid);
    }

    // MARK: - Guided Filter Moments & Coefficients (Box Filtering handled by hardware MPSImageBox)

    kernel void post_downsample_moments(
        texture2d<float, access::read> guide [[texture(0)]],
        texture2d<float, access::read> inp [[texture(1)]],
        texture2d<float, access::write> outMom [[texture(2)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outMom.get_width() || gid.y >= outMom.get_height()) return;
        int s = max(1, u.radius);
        int x0 = int(gid.x) * s;
        int y0 = int(gid.y) * s;
        int x1 = min(u.width, x0 + s);
        int y1 = min(u.height, y0 + s);
        float sumI = 0.0f, sumP = 0.0f, cnt = 0.0f;
        for (int y = y0; y < y1; ++y) {
            for (int x = x0; x < x1; ++x) {
                sumI += guide.read(uint2(x, y)).x;
                sumP += inp.read(uint2(x, y)).x;
                cnt += 1.0f;
            }
        }
        float inv = 1.0f / max(1.0f, cnt);
        float g = sumI * inv;
        float p = sumP * inv;
        outMom.write(float4(g, g * g, p, g * p), gid);
    }

    kernel void post_guided_ab(
        texture2d<float, access::read> mean4 [[texture(0)]],
        texture2d<float, access::write> outAB [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        float4 m = mean4.read(gid);
        float varI = max(0.0f, m.y - m.x * m.x);
        float covIP = m.w - m.x * m.z;
        float a = covIP / (varI + u.eps);
        float b = m.z - a * m.x;
        outAB.write(float4(a, b, 0.0f, 0.0f), gid);
    }

    // MARK: - Dehaze

    kernel void post_dehaze_prep(
        texture2d<float, access::read> darkTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant DehazeUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= darkTex.get_width() || gid.y >= darkTex.get_height()) return;
        float d = darkTex.read(gid).x;
        float val = u.airlight.w > 0.0f ? max(0.10f, 1.0f - (0.78f * u.airlight.w) * min(1.0f, d / 0.92f)) : d;
        outTex.write(float4(val, 0.0f, 0.0f, 1.0f), gid);
    }

    kernel void post_dehaze_apply(
        texture2d<float, access::read_write> workTex [[texture(0)]],
        texture2d<float, access::read_write> lumTex [[texture(1)]],
        texture2d<float, access::read> guideAB [[texture(2)]],
        constant DehazeUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        int w = int(u.params.z), h = int(u.params.w);
        if (int(gid.x) >= w || int(gid.y) >= h) return;
        float l = lumTex.read(gid).x;
        float2 ab = sampleGuidedBilinear(guideAB, float(gid.x), float(gid.y), w, h);
        float filtered = ab.x * l + ab.y;
        float3 c = workTex.read(gid).rgb;
        float3 outC;
        if (u.airlight.w > 0.0f) {
            float t = clamp(filtered, u.params.x, 1.0f);
            float3 rec = (c - u.airlight.xyz * (1.0f - t)) / t;
            outC = float3(softFloor(rec.x), softFloor(rec.y), softFloor(rec.z));
        } else {
            float dSmooth = clamp(filtered, 0.0f, 1.0f);
            float veil = min(0.85f, u.params.y * (0.65f + 0.35f * dSmooth));
            outC = mix(c, float3(0.91f), veil);
        }
        workTex.write(float4(outC, 1.0f), gid);
        lumTex.write(float4(encodeMelissa1(max(0.0f, proPhotoLight(decodeMelissa(outC)))), 0.0f, 0.0f, 1.0f), gid);
    }

    // MARK: - Basic Tone (Highlights/Shadows + Whites + Blacks + Contrast)

    kernel void post_basic_tone(
        texture2d<float, access::read_write> workTex [[texture(0)]],
        texture2d<float, access::read_write> lumTex [[texture(1)]],
        texture2d<float, access::read> hsCoarse [[texture(2)]],
        texture2d<float, access::read> hsMid [[texture(3)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* blacksLUT [[buffer(1)]],
        device const float* contrastLUT [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        int w = int(u.vig1.y), h = int(u.vig1.z);
        if (int(gid.x) >= w || int(gid.y) >= h) return;

        float3 rgb = workTex.read(gid).rgb;
        float lum = lumTex.read(gid).x;

        if (u.flags2.z != 0) {
            float l = max(0.0f, lum);
            float2 abC = sampleGuidedBilinear(hsCoarse, float(gid.x), float(gid.y), w, h);
            float2 abM = sampleGuidedBilinear(hsMid, float(gid.x), float(gid.y), w, h);
            float lBase = 0.65f * max(0.0f, abC.x * l + abC.y) + 0.35f * max(0.0f, abM.x * l + abM.y);

            float highlights = u.tone0.z;
            float shadows = u.tone0.w;
            float lDirect = mapHighlightsBase(mapShadowsBase(l, shadows), highlights);
            float lBaseMapped = mapHighlightsBase(mapShadowsBase(lBase, shadows), highlights);

            float dOrig = l - lBase;
            float dMapped = lDirect - lBaseMapped;
            float toeGuard = smoothstepC(0.0f, 0.08f, l);
            float highMask = smoothstepC(0.42f, 0.88f, min(lBase, 1.0f));
            float lowMask = 1.0f - smoothstepC(0.08f, 0.50f, min(lBase, 1.0f));
            float restoreWeight = (0.85f * max(0.0f, -highlights) * highMask
                                 + 0.45f * max(0.0f, -shadows) * lowMask) * toeGuard;
            float boostWeight = (0.20f * max(0.0f, -highlights) * highMask
                               + 0.15f * max(0.0f, shadows) * lowMask) * toeGuard;
            float detailRestore = (dOrig - dMapped) * restoreWeight + (dOrig / (1.0f + 4.0f * abs(dOrig))) * boostWeight;
            float lNew = max(0.0f, lDirect + detailRestore);

            float yOld = decodeMelissa1(l);
            if (yOld > 1e-7f) {
                float yNew = decodeMelissa1(lNew);
                float ratio = clamp(yNew / yOld, 0.0f, 64.0f);
                float3 lin = decodeMelissa(rgb) * ratio;
                if (highlights < 0.0f && yNew <= 1.0f) {
                    float maxC = max(lin.x, max(lin.y, lin.z));
                    if (maxC > 1.0f && maxC > yNew + 1e-5f) {
                        float desat = min(1.0f, (maxC - 1.0f) / (maxC - yNew));
                        lin = float3(yNew) + (lin - float3(yNew)) * (1.0f - desat);
                    }
                }
                rgb = encodeMelissa(max(lin, 0.0f));
            } else {
                rgb = float3(0.0f);
            }
        }

        if (u.tone1.x != 0.0f) {
            float whites = u.tone1.x;
            float3 lin = max(decodeMelissa(rgb), 0.0f);
            float3 wOut = float3(
                whitesCurveLinear(lin.x, whites),
                whitesCurveLinear(lin.y, whites),
                whitesCurveLinear(lin.z, whites)
            );
            rgb = encodeMelissa(max(wOut, 0.0f));
        }

        if (u.flags1.x != 0) {
            rgb = float3(
                rgb.x >= 1.0f ? rgb.x : lookup1024(blacksLUT, rgb.x),
                rgb.y >= 1.0f ? rgb.y : lookup1024(blacksLUT, rgb.y),
                rgb.z >= 1.0f ? rgb.z : lookup1024(blacksLUT, rgb.z)
            );
        }

        if (u.flags1.y != 0) {
            rgb = applyCurveRefined(clamp(rgb, 0.0f, 1.0f), contrastLUT, 1.0f);
        }

        rgb = clamp(rgb, 0.0f, 1.0f);
        workTex.write(float4(rgb, 1.0f), gid);
        lumTex.write(float4(clamp(proPhotoLight(rgb), 0.0f, 1.0f), 0.0f, 0.0f, 1.0f), gid);
    }

    // MARK: - Fused Finishing Pixel Function

    inline float3 computeFinishedMelissa(
        uint2 gid,
        texture2d<float, access::read> workTex,
        texture2d<float, access::read> lumTex,
        texture2d<float, access::read> texMed,
        texture2d<float, access::read> texFine,
        texture2d<float, access::read> clarGuide,
        texture2d<float, access::read> sharpBlur,
        constant PostUniforms& u,
        device const float* masterCurveLUT,
        device const float4* rgbCurvesLUT,
        device const float4* hueMixerLUT,
        device const float4* colorGradeLUT
    ) {
        int w = int(u.vig1.y), h = int(u.vig1.z);
        float3 rgb = clamp(workTex.read(gid).rgb, 0.0f, 1.0f);
        float l = clamp(lumTex.read(gid).x, 0.0f, 1.0f);

        // Presence: Texture + Clarity + Edge-Masked Sharpening
        if (u.flags3.x != 0 || u.flags3.y != 0 || u.flags3.z != 0) {
            float dL = 0.0f;
            float clarDetailSoft = 0.0f;

            if (u.flags3.x != 0) {
                float med = texMed.read(gid).x;
                float band = (u.color0.z != 0) ? (0.65f * (l - med) + 0.35f * (texFine.read(gid).x - med)) : (l - med);
                float soft = band / (1.0f + 4.0f * abs(band));
                float edgeGuard = smoothstepC(0.0f, 0.06f, l) * (1.0f - smoothstepC(0.94f, 1.0f, l));
                dL += u.tone1.y * 0.95f * soft * (0.20f + 0.80f * edgeGuard);
            }
            if (u.flags3.y != 0) {
                float2 ab = sampleGuidedBilinear(clarGuide, float(gid.x), float(gid.y), w, h);
                float detail = l - (ab.x * l + ab.y);
                clarDetailSoft = detail / (1.0f + 2.5f * abs(detail));
                float midMask = 4.0f * l * (1.0f - l);
                dL += u.tone1.z * 0.80f * clarDetailSoft * (0.25f + 0.75f * midMask);
            }
            if (u.flags3.z != 0) {
                float detail = l - sharpBlur.read(gid).x;
                float mask = u.tone2.x > 0.0f ? smoothstepC(0.005f, 0.08f * u.tone2.x + 0.005f, abs(detail)) : 1.0f;
                dL += clamp(detail * u.tone1.w * 1.15f * mask, -0.18f, 0.18f);
            }
            if (dL != 0.0f) {
                float lNew = clamp(l + dL, 0.0f, 1.0f);
                if (l > 1e-4f) rgb = clamp(rgb * clamp(lNew / l, 0.1f, 4.0f), 0.0f, 1.0f);
                else rgb = clamp(rgb + float3(lNew - l), 0.0f, 1.0f);
                if (u.flags3.y != 0) {
                    float satBoost = 1.0f + 0.14f * u.tone1.z * clarDetailSoft;
                    float lp = proPhotoLight(rgb);
                    rgb = clamp(float3(lp) + (rgb - float3(lp)) * satBoost, 0.0f, 1.0f);
                }
            }
        }

        // Master Tone Curve (Exact Adobe `cr_stage_rgb_tone` 0xf4d498 + CurveRefineSaturation)
        if (u.flags1.z != 0) {
            rgb = applyCurveRefined(rgb, masterCurveLUT, u.tone2.y);
        }

        // Per-channel R / G / B Point Curves
        if (u.flags1.w != 0) {
            rgb = lookupRGB256(rgbCurvesLUT, rgb);
        }

        // Exact Adobe Camera Raw MMHG: Vibrance, 8-Band HSL Color Mixer, B&W GrayMixer & Global Saturation
        if (u.color0.w != 0) {
            float4 mmhg = rgbToMMHG(rgb);
            float mLo = mmhg.x, mHi = mmhg.y, h = mmhg.z, chroma = mmhg.w;

            if (u.flags0.w != 0) {
                float bw = proPhotoLight(rgb);
                if (u.color0.y != 0 && chroma > 1e-5f && u.flags2.x != 0) {
                    float grayMix = sampleHueLUT360(hueMixerLUT, h).w;
                    if (grayMix != 0.0f) {
                        float c = clamp(chroma, 0.0f, 1.0f);
                        c = c * (2.0f - c);
                        c = c * (2.0f - c);
                        c = c * (2.0f - c);
                        bw = clamp(bw * (1.0f + c * grayMix * 0.55f * max(0.0f, 1.0f - bw)), 0.0f, 1.0f);
                    }
                }
                rgb = float3(clamp(bw, 0.0f, 1.0f));
            } else if (chroma > 1e-7f) {
                // 1. Exact Adobe Vibrance (0xf2302c pos / 0xf231ac neg)
                float vib = u.tone2.z;
                if (vib > 0.0f) {
                    float minV = max(0.0f, mLo), maxV = max(0.0f, mHi);
                    float diff = maxV - minV;
                    if (diff > 1e-7f && maxV > 1e-7f) {
                        float sat = diff / maxV;
                        float hr = h + 1.0f;
                        if (hr >= 6.0f) hr -= 6.0f;
                        float skin = min(clamp(hr, 0.0f, 1.0f), clamp(1.0f - 4.0f * (hr - 1.5f), 0.0f, 1.0f)) * (1.0f - sat * sat);
                        float vEff = vib * (1.0f - skin + vib * skin);
                        float k = (5.0f / 6.0f) - 0.404762f * skin;
                        float hProt = max(0.0f, 1.0f - minV);
                        float sh0 = min(1.0f, 16.0f * maxV);
                        float sh = sh0 * (2.0f - sh0);
                        float s1 = sat * (1.0f - sat);
                        float s2 = s1 * (2.0f - s1);
                        float newMax = maxV * (1.0f + 0.25f * s2 * sh * vEff * max(0.0f, 1.0f - maxV));
                        float denom = max(0.05f, 1.0f - k * vEff * hProt * sh * (1.0f - sat));
                        mHi = newMax;
                        mLo = max(0.0f, newMax * (1.0f - sat / denom));
                    }
                } else if (vib < 0.0f) {
                    float minV = max(0.0f, mLo), maxV = max(0.0f, mHi);
                    float diff = maxV - minV;
                    if (diff > 1e-7f && maxV > 1e-7f) {
                        float sat = diff / maxV;
                        float sh0 = min(1.0f, 16.0f * maxV);
                        float sh = sh0 * (2.0f - sh0);
                        float s1 = sat * (1.0f - sat);
                        float s2 = s1 * (2.0f - s1);
                        float satMult = (1.0f + vib) + (-vib * sat * (0.5f * sat + 0.5f)) * sh;
                        float newMax = maxV * (1.0f + sh * vib * s2 * max(0.0f, 1.0f - maxV));
                        mHi = newMax;
                        mLo = max(0.0f, newMax * (1.0f - (1.0f + 0.25f * vib) * sat * satMult));
                    }
                }

                // 2. Exact Adobe 8-Band HSL Color Mixer (0xf22600)
                if (u.color0.x != 0 && u.flags2.x != 0) {
                    float4 entry = sampleHueLUT360(hueMixerLUT, h);
                    float lumAdj = entry.z;
                    if (lumAdj != 0.0f) {
                        float c = clamp(mHi - mLo, 0.0f, 1.0f);
                        c = c * (2.0f - c);
                        c = c * (2.0f - c);
                        c = c * (2.0f - c);
                        float d = c * lumAdj;
                        mLo = max(0.0f, mLo * (1.0f + d * max(0.0f, 1.0f - mLo)));
                        mHi = max(0.0f, mHi * (1.0f + d * max(0.0f, 1.0f - mHi)));
                        mLo = max(0.0f, mLo * (1.0f + d * (1.0f - clamp(mLo, 0.0f, 1.0f))));
                        mHi = max(0.0f, mHi * (1.0f + d * (1.0f - clamp(mHi, 0.0f, 1.0f))));
                    }
                    if (entry.y != 0.0f) {
                        applyMMHGSaturation(mLo, mHi, entry.y);
                    }
                    h += entry.x;
                }

                // 3. Global Saturation
                if (u.tone2.w != 0.0f) {
                    applyMMHGSaturation(mLo, mHi, u.tone2.w);
                }

                rgb = clamp(mmhgToRGB(mLo, mHi, h), 0.0f, 1.0f);
            }
        }

        // Exact Adobe `cr_stage_SplitTone` 3-Way + Global Color Grading (3x1D rational-remap LUTs)
        if (u.flags2.y != 0) {
            rgb = clamp(lookupRGB1024(colorGradeLUT, rgb), 0.0f, 1.0f);
        }

        // Post-Crop Vignette
        if (u.flags2.w != 0) {
            float vx = (float(gid.x) + 0.5f) / float(max(1, w)) * 2.0f - 1.0f;
            float vy = (float(gid.y) + 0.5f) / float(max(1, h)) * 2.0f - 1.0f;
            float aspect = float(w) / float(max(1, h));
            float rnd = u.vig0.w;
            float ax = rnd > 0.0f ? (1.0f + rnd * (aspect > 1.0f ? aspect - 1.0f : 0.0f)) : 1.0f;
            float ay = rnd > 0.0f ? (1.0f + rnd * (aspect < 1.0f ? (1.0f / aspect) - 1.0f : 0.0f)) : 1.0f;
            float px = abs(vx * ax), py = abs(vy * ay);
            float pExp = rnd < 0.0f ? (2.0f + (-rnd) * 4.5f) : 2.0f;
            float dist = pow(pow(px, pExp) + pow(py, pExp), 1.0f / pExp);
            float mid = 0.20f + u.vig0.y * 0.95f;
            float feather = max(0.05f, u.vig0.z * 0.85f);
            float mask = smoothstepC(mid - feather * 0.5f, mid + feather * 0.5f + 0.35f, dist);
            if (mask > 1e-5f) {
                float strength = mask * u.vig0.x;
                uint style = u.flags3.w;
                if (style == 3) {
                    float target = strength >= 0.0f ? 1.0f : 0.0f;
                    rgb = clamp(mix(rgb, float3(target), abs(strength) * 0.85f), 0.0f, 1.0f);
                } else if (style == 2) {
                    rgb = clamp(rgb * exp2(strength * 1.45f), 0.0f, 1.0f);
                } else {
                    float3 lin = decodeMelissa(rgb);
                    float yLin = max(0.0f, proPhotoLight(lin));
                    float hlProtect = strength < 0.0f ? (1.0f - u.vig1.x * smoothstepC(0.35f, 1.0f, yLin) * 0.75f) : 1.0f;
                    lin *= exp2(strength * 2.1f * hlProtect);
                    rgb = clamp(encodeMelissa(max(lin, 0.0f)), 0.0f, 1.0f);
                }
            }
        }

        return clamp(rgb, 0.0f, 1.0f);
    }

    kernel void post_finish_romm(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> lumTex [[texture(1)]],
        texture2d<float, access::read> texMed [[texture(2)]],
        texture2d<float, access::read> texFine [[texture(3)]],
        texture2d<float, access::read> clarGuide [[texture(4)]],
        texture2d<float, access::read> sharpBlur [[texture(5)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* masterCurveLUT [[buffer(1)]],
        device const float4* rgbCurvesLUT [[buffer(2)]],
        device const float4* hueMixerLUT [[buffer(3)]],
        device const float4* colorGradeLUT [[buffer(4)]],
        device float* outRGB [[buffer(5)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = uint(u.vig1.y), h = uint(u.vig1.z);
        if (gid.x >= w || gid.y >= h) return;
        float3 mel = computeFinishedMelissa(gid, workTex, lumTex, texMed, texFine, clarGuide, sharpBlur,
                                            u, masterCurveLUT, rgbCurvesLUT, hueMixerLUT, colorGradeLUT);
        float3 romm = clamp(encodeROMM(decodeMelissa(mel)), 0.0f, 1.0f);
        size_t base = (size_t(gid.y) * size_t(w) + size_t(gid.x)) * 3;
        outRGB[base] = romm.x;
        outRGB[base + 1] = romm.y;
        outRGB[base + 2] = romm.z;
    }

    kernel void post_finish_p3_8(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> lumTex [[texture(1)]],
        texture2d<float, access::read> texMed [[texture(2)]],
        texture2d<float, access::read> texFine [[texture(3)]],
        texture2d<float, access::read> clarGuide [[texture(4)]],
        texture2d<float, access::read> sharpBlur [[texture(5)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* masterCurveLUT [[buffer(1)]],
        device const float4* rgbCurvesLUT [[buffer(2)]],
        device const float4* hueMixerLUT [[buffer(3)]],
        device const float4* colorGradeLUT [[buffer(4)]],
        device uchar4* outBGRA [[buffer(5)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = uint(u.vig1.y), h = uint(u.vig1.z);
        if (gid.x >= w || gid.y >= h) return;
        float3 mel = computeFinishedMelissa(gid, workTex, lumTex, texMed, texFine, clarGuide, sharpBlur,
                                            u, masterCurveLUT, rgbCurvesLUT, hueMixerLUT, colorGradeLUT);
        float3 linPP = decodeMelissa(mel);
        float3 linP3 = clamp(kProPhotoToDisplayP3 * linPP, 0.0f, 1.0f);
        float3 p3 = clamp(encodeMelissa(linP3), 0.0f, 1.0f);
        uchar r = uchar(p3.x * 255.0f + 0.5f);
        uchar g = uchar(p3.y * 255.0f + 0.5f);
        uchar b = uchar(p3.z * 255.0f + 0.5f);
        outBGRA[size_t(gid.y) * size_t(w) + size_t(gid.x)] = uchar4(b, g, r, 255);
    }

    kernel void post_finish_p3_16(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> lumTex [[texture(1)]],
        texture2d<float, access::read> texMed [[texture(2)]],
        texture2d<float, access::read> texFine [[texture(3)]],
        texture2d<float, access::read> clarGuide [[texture(4)]],
        texture2d<float, access::read> sharpBlur [[texture(5)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* masterCurveLUT [[buffer(1)]],
        device const float4* rgbCurvesLUT [[buffer(2)]],
        device const float4* hueMixerLUT [[buffer(3)]],
        device const float4* colorGradeLUT [[buffer(4)]],
        device ushort4* outRGBA [[buffer(5)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = uint(u.vig1.y), h = uint(u.vig1.z);
        if (gid.x >= w || gid.y >= h) return;
        float3 mel = computeFinishedMelissa(gid, workTex, lumTex, texMed, texFine, clarGuide, sharpBlur,
                                            u, masterCurveLUT, rgbCurvesLUT, hueMixerLUT, colorGradeLUT);
        float3 linPP = decodeMelissa(mel);
        float3 linP3 = clamp(kProPhotoToDisplayP3 * linPP, 0.0f, 1.0f);
        float3 p3 = clamp(encodeMelissa(linP3), 0.0f, 1.0f);
        ushort r = ushort(p3.x * 65535.0f + 0.5f);
        ushort g = ushort(p3.y * 65535.0f + 0.5f);
        ushort b = ushort(p3.z * 65535.0f + 0.5f);
        outRGBA[size_t(gid.y) * size_t(w) + size_t(gid.x)] = ushort4(r, g, b, 65535);
    }

    kernel void clip_overlay_bgra8(
        device const uchar4* inBGRA [[buffer(0)]],
        device uchar4* outBGRA [[buffer(1)]],
        constant uint4& p [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = p.x, h = p.y;
        if (gid.x >= w || gid.y >= h) return;
        size_t idx = size_t(gid.y) * size_t(w) + size_t(gid.x);
        uchar4 px = inBGRA[idx]; // .x = B, .y = G, .z = R
        if (p.z != 0) {
            bool clipped = (px.x == 0 || px.y == 0 || px.z == 0);
            // Premultiplied BGRA blue (#267DFF @ 88% alpha)
            outBGRA[idx] = clipped ? uchar4(224, 110, 34, 224) : uchar4(0, 0, 0, 0);
        } else {
            bool clipped = (px.x == 255 || px.y == 255 || px.z == 255);
            // Premultiplied BGRA red (#FF3B30 @ 88% alpha)
            outBGRA[idx] = clipped ? uchar4(42, 52, 224, 224) : uchar4(0, 0, 0, 0);
        }
    }
    """#
}
