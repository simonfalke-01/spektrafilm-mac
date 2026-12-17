import CoreGraphics
import IOSurface
import Foundation
import Metal
import MetalPerformanceShaders
import simd
import SpektraEngine

/// A completed GPU frame. Keep its surface out of the pool until both the
/// session and the window server have finished presenting it.
final class PostPreviewFrame: @unchecked Sendable {
    let surface: IOSurface

    let histogram: Histogram

    init(_ surface: IOSurface, histogram: Histogram) {
        self.histogram = histogram
        self.surface = surface
        surface.incrementUseCount()
    }

    deinit { surface.decrementUseCount() }
}

/// Hyper-optimized Apple Silicon Metal + MetalPerformanceShaders (MPS) compute engine for
/// Adobe Lightroom Classic 15.5.1 (CameraRaw 18.5.1 / PV15.4) Post-Develop in Linear ProPhoto RGB.
///
/// Key Apple Silicon optimizations:
/// - Direct packed float3 `MTLBuffer` upload (zero CPU RGB->RGBA repacking).
/// - VRAM input buffer & SceneStats caching across interactive drags (0 bytes uploaded on slider ticks).
/// - Single-pass fused compute kernel when no spatial operators are active (zero scratch texture writes).
/// - Hardware `MPSImageBox` and `MPSImageAreaMin` (O(1) radius-independent GPU filtering).
/// - Pooled full-res `rgba32Float` and subsampled guided-filter scratch textures (zero per-frame allocs).
/// - Zero-copy dual-output clipping overlay kernel reading raw RGBA16 / BGRA8 CGImage bytes directly.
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
    private let pToneExposure: MTLComputePipelineState
    private let pFinishROMM: MTLComputePipelineState
    private let pHistogram: MTLComputePipelineState
    private let histogramCounts: MTLBuffer
    private static let histogramBytes = (4 * Histogram.binCount + 2) * MemoryLayout<UInt32>.stride
    private let pResampleScan: MTLComputePipelineState
    private var displayScan: (key: FrameCacheKey, buffer: MTLBuffer)?
    private let pFinishSurface: MTLComputePipelineState
    private let pFusedSurface: MTLComputePipelineState
    private var surfaces: [(surface: IOSurface, texture: MTLTexture)] = []
    private let pFinishP3_8: MTLComputePipelineState
    private let pFinishP3_16: MTLComputePipelineState
    private let pFusedROMM: MTLComputePipelineState
    private let pFusedP3_8: MTLComputePipelineState
    private let pFusedP3_16: MTLComputePipelineState
    private let pClipBothBGRA8: MTLComputePipelineState
    private let pClipBothRGBA16: MTLComputePipelineState

    // Cached MPS hardware kernels by odd kernel size.
    private var mpsBoxCache: [Int: MPSImageBox] = [:]
    private var mpsMinCache: [Int: MPSImageAreaMin] = [:]

    // 4-slot cached input float3 MTLBuffers + SceneStats (live proxy + settled + full-res + crop preview).
    private struct CachedInput {
        let cacheKey: Int
        let width: Int
        let height: Int
        let buffer: MTLBuffer
    }
    private struct FrameCacheKey: Hashable {
        let id: Int
        let width: Int
        let height: Int
        var area: Int { width * height }
    }
    private final class OutputBufferLease {
        let buffer: MTLBuffer
        private let recycle: (MTLBuffer) -> Void
        init(buffer: MTLBuffer, recycle: @escaping (MTLBuffer) -> Void) {
            self.buffer = buffer
            self.recycle = recycle
        }
        deinit { recycle(buffer) }
    }
    private var inputCache: [CachedInput] = []
    private var statsCache: [FrameCacheKey: (wbHash: Int, stats: NativePostDevelop.SceneStats)] = [:]
    private var toneMapCache: [FrameCacheKey: (wbHash: Int, field: NativePostDevelop.ToneMapField, texture: MTLTexture)] = [:]
    private let outputPoolLock = NSLock()
    private var spareOutput: MTLBuffer?

    // The finish pass only reads workTex and guideTex. Keep their identity
    // until the next write so color-only changes can skip stages 1 through 5.
    private struct ToneResultKey: Equatable {
        let frame: FrameCacheKey
        let scene: Int
        let highlights, shadows, whites, blacks, dehaze: Float
        let needsGuide: Bool
    }
    private var toneResult: ToneResultKey?

    // Pooled full-resolution scratch textures & shared output buffers.
    private var scratchW = 0
    private var scratchH = 0
    private var workTex: MTLTexture?
    private var guideTex: MTLTexture?
    private var auxA: MTLTexture?
    private var auxB: MTLTexture?
    private var texMedTex: MTLTexture?
    private var texFineTex: MTLTexture?
    private var sharpBlurTex: MTLTexture?
    private var outROMMBuf: MTLBuffer?

    // Pooled clipping overlay buffers (reused across frames, zero per-toggle allocation).
    private var clipShadowBuf: MTLBuffer?
    private var clipHighlightBuf: MTLBuffer?
    private var clipInBuf: MTLBuffer?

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

    // Fixed-size LUT buffers reused across frames (4097 entries for linear sqrt-indexed LUTs).
    private let blacksBuf: MTLBuffer
    private let contrastBuf: MTLBuffer
    private let parametricBuf: MTLBuffer
    private let pointCurveBuf: MTLBuffer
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
        // flags0: (wbActive, calActive, usesBaselineTone, monochrome)
        var flags0: SIMD4<UInt32>
        // flags1: (hasBlacks, hasContrast, hasParametric, hasPointCurve)
        var flags1: SIMD4<UInt32>
        // flags2: (hasChannelCurves, hasHueLUT, hasColorGrade, hasHS)
        var flags2: SIMD4<UInt32>
        // flags3: (hasTexture, hasClarity, hasSharpness, vignetteStyle)
        var flags3: SIMD4<UInt32>
        // flags4: (hslStageActive, hslActive, grayMixerActive, hasTexFine)
        var flags4: SIMD4<UInt32>
        // flags5: (hasVignette, needPostStage5Guide, width, height)
        var flags5: SIMD4<UInt32>
        // tone0: (linearExposureGain, exposureShoulderEV, shadowTint, highlights)
        var tone0: SIMD4<Float>
        // tone1: (shadows, whites, whitesW2, whitesNegG)
        var tone1: SIMD4<Float>
        // tone2: (texture, clarity, sharpness, sharpenMasking)
        var tone2: SIMD4<Float>
        // tone3: (curveS0, vibrance, saturation, negativeEV)
        var tone3: SIMD4<Float>
        // vig0: (amount, midpoint, feather, roundness)
        var vig0: SIMD4<Float>
        // vig1: (highlights, widthF, heightF, 0)
        var vig1: SIMD4<Float>
        // tm0: (eps, logEps, invRangeSigma2, mid)
        var tm0: SIMD4<Float>
        // tm1: (rampLoSlope, rampLoInt, rampHiSlope, rampHiInt)
        var tm1: SIMD4<Float>
        // tm2: (midShift, rangeW, minimumLuminance, 0)
        var tm2: SIMD4<Float>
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

        let lutLen = (NativePostDevelop.linearLUTSize + 1) * MemoryLayout<Float>.stride
        let lut4Len = (NativePostDevelop.linearLUTSize + 1) * MemoryLayout<SIMD4<Float>>.stride

        guard let pStage1 = pipe("post_stage1"),
              let pDownsample = pipe("post_downsample_moments"),
              let pGuidedAB = pipe("post_guided_ab"),
              let pDehazePrep = pipe("post_dehaze_prep"),
              let pDehazeApply = pipe("post_dehaze_apply"),
              let pToneExposure = pipe("post_tone_exposure"),
              let pFinishROMM = pipe("post_finish_romm"),
              let pHistogram = pipe("post_histogram"),
              let histogramCounts = device.makeBuffer(length: Self.histogramBytes, options: .storageModeShared),
              let pResampleScan = pipe("post_resample_scan"),
              let pFinishSurface = pipe("post_finish_surface"),
              let pFusedSurface = pipe("post_fused_surface"),
              let pFinishP3_8 = pipe("post_finish_p3_8"),
              let pFinishP3_16 = pipe("post_finish_p3_16"),
              let pFusedROMM = pipe("post_fused_romm"),
              let pFusedP3_8 = pipe("post_fused_p3_8"),
              let pFusedP3_16 = pipe("post_fused_p3_16"),
              let pClipBothBGRA8 = pipe("clip_overlay_both_bgra8"),
              let pClipBothRGBA16 = pipe("clip_overlay_both_rgba16"),
              let blacksBuf = device.makeBuffer(length: 2 * lutLen, options: .storageModeShared),
              let contrastBuf = device.makeBuffer(length: 3 * lutLen, options: .storageModeShared),
              let parametricBuf = device.makeBuffer(length: lutLen, options: .storageModeShared),
              let pointCurveBuf = device.makeBuffer(length: lutLen, options: .storageModeShared),
              let rgbCurvesBuf = device.makeBuffer(length: lut4Len, options: .storageModeShared),
              let hueMixerBuf = device.makeBuffer(length: 361 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let colorGradeBuf = device.makeBuffer(length: lut4Len, options: .storageModeShared)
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
        self.pToneExposure = pToneExposure
        self.pFinishROMM = pFinishROMM
        self.pHistogram = pHistogram
        self.histogramCounts = histogramCounts
        self.pResampleScan = pResampleScan
        self.pFinishSurface = pFinishSurface
        self.pFusedSurface = pFusedSurface
        self.pFinishP3_8 = pFinishP3_8
        self.pFinishP3_16 = pFinishP3_16
        self.pFusedROMM = pFusedROMM
        self.pFusedP3_8 = pFusedP3_8
        self.pFusedP3_16 = pFusedP3_16
        self.pClipBothBGRA8 = pClipBothBGRA8
        self.pClipBothRGBA16 = pClipBothRGBA16
        self.blacksBuf = blacksBuf
        // One allocation for the per-frame contrast table and the immutable
        // forward and inverse baseline curves. Keep the first table writable.
        self.contrastBuf = contrastBuf
        _ = BaselineTone.forward.withUnsafeBytes { memcpy(contrastBuf.contents() + lutLen, $0.baseAddress!, lutLen) }
        _ = BaselineTone.inverse.withUnsafeBytes { memcpy(contrastBuf.contents() + 2 * lutLen, $0.baseAddress!, lutLen) }
        self.parametricBuf = parametricBuf
        self.pointCurveBuf = pointCurveBuf
        self.rgbCurvesBuf = rgbCurvesBuf
        self.hueMixerBuf = hueMixerBuf
        self.colorGradeBuf = colorGradeBuf
        self.dummyRG = dummyRG
        self.dummyR = dummyR
    }

    // MARK: - Public GPU Render API

    // A fitted photo can have many sensor pixels per screen pixel. Integrate
    // the original scan once per display size, before the interactive passes.
    private func inputForDisplay(_ source: MTLBuffer, image: RGBImage, key: FrameCacheKey) -> MTLBuffer? {
        if key.width == image.width && key.height == image.height { return source }
        if key.id != 0, let cached = displayScan, cached.key == key { return cached.buffer }
        guard let result = device.makeBuffer(length: key.area * 3 * MemoryLayout<Float>.stride, options: .storageModePrivate),
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { return nil }
        var dimensions = SIMD4(UInt32(image.width), UInt32(image.height), UInt32(key.width), UInt32(key.height))
        encoder.setBuffer(source, offset: 0, index: 0)
        encoder.setBuffer(result, offset: 0, index: 1)
        encoder.setBytes(&dimensions, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 2)
        dispatch(encoder, pResampleScan, width: key.width, height: key.height)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { return nil }
        if key.id != 0 { displayScan = (key, result) }
        return result
    }

    /// Interactive preview writes to the layer's backing store. The settled
    /// image and exports still use their original precision and color paths.
    func renderDisplayP3Surface(_ image: RGBImage, settings: PostDevelopSettings, cacheKey: Int, displayLongEdge: Int? = nil) -> PostPreviewFrame? {
        let params = NativePostDevelop.Params(settings)
        lock.lock()
        defer { lock.unlock() }
        let longEdge = max(image.width, image.height)
        guard image.width > 0, image.height > 0, image.pixels.count == image.width * image.height * 3 else { return nil }
        let scale = min(1.0, Double(max(1, displayLongEdge ?? longEdge)) / Double(longEdge))
        let width = Int(ceil(Double(image.width) * scale))
        let height = Int(ceil(Double(image.height) * scale))
        let key = FrameCacheKey(id: cacheKey, width: width, height: height)
        guard let source = uploadOrCached(image, cacheKey: cacheKey),
              let input = inputForDisplay(source, image: image, key: key),
              ensureScratch(width: width, height: height, needTextures: params.needsSpatial, needROMMOutput: false)
        else { return nil }

        surfaces.removeAll { $0.surface.width != width || $0.surface.height != height }
        let target: (surface: IOSurface, texture: MTLTexture)
        if let available = surfaces.first(where: { !$0.surface.isInUse }) {
            target = available
        } else {
            guard surfaces.count < 3,
                  let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                                       .pixelFormat: 0x42475241]) else { return nil }
            if let icc = ColorSpaceOption.displayP3.space.copyICCData() {
                IOSurfaceSetValue(surface, kIOSurfaceICCProfile, icc)
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                height: height, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = [.shaderRead, .shaderWrite]
            guard let texture = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return nil }
            target = (surface, texture)
            surfaces.append(target)
        }
        let stats = cachedOrAnalyzeScene(image, params: params, cacheKey: cacheKey)
        let tables = NativePostDevelop.FrameLUTs(params: params, stats: stats)
        guard encodePipeline(image: image, input: input, outputBuf: nil, outputSurface: target.texture,
                             finishPipe: pFinishSurface, fusedPipe: pFusedSurface,
                             width: width, height: height, params: params, stats: stats,
                             frameLUTs: tables, cacheKey: cacheKey) else { return nil }
        // The command buffer has completed and the renderer lock still owns
        // the counter buffer. Snapshot only the 1,026 counters for this frame.
        let bins = histogramCounts.contents().assumingMemoryBound(to: UInt32.self)
        let n = Histogram.binCount
        func channel(_ index: Int) -> [Double] {
            (0..<n).map { Double(bins[index * n + $0]) }
        }
        let size = Histogram.sampleSize(width: width, height: height)
        let histogram = Histogram.normalized(channel(0), channel(1), channel(2), channel(3),
            shadows: Int(bins[4 * n]), highlights: Int(bins[4 * n + 1]), count: size.width * size.height)
        return PostPreviewFrame(target.surface, histogram: histogram)
    }

    /// Renders `image` (ROMM RGB) through PV15.4 Post-Develop directly to a Display P3 `CGImage` on GPU.
    func renderDisplayP3CGImage(
        _ image: RGBImage,
        settings: PostDevelopSettings,
        bits: Int,
        cacheKey: Int
    ) -> CGImage? {
        let params = NativePostDevelop.Params(settings)
        lock.lock()
        defer { lock.unlock() }

        let width = image.width, height = image.height
        guard width > 0, height > 0, image.pixels.count == width * height * 3 else { return nil }

        let stats = cachedOrAnalyzeScene(image, params: params, cacheKey: cacheKey)
        let frameLUTs = NativePostDevelop.FrameLUTs(params: params, stats: stats)

        guard let inBuf = uploadOrCached(image, cacheKey: cacheKey),
              ensureScratch(width: width, height: height, needTextures: params.needsSpatial, needROMMOutput: false) else { return nil }

        let finishPipe = bits == 16 ? pFinishP3_16 : pFinishP3_8
        let fusedPipe = bits == 16 ? pFusedP3_16 : pFusedP3_8
        let bytesPerPixel = bits == 16 ? 8 : 4
        let outputByteCount = width * height * bytesPerPixel
        guard let outBuf = acquireOutputBuffer(length: outputByteCount) else { return nil }
        let lease = OutputBufferLease(buffer: outBuf) { [weak self] in self?.recycleOutputBuffer($0) }

        guard encodePipeline(image: image, input: inBuf, outputBuf: outBuf, finishPipe: finishPipe, fusedPipe: fusedPipe,
                             width: width, height: height, params: params, stats: stats, frameLUTs: frameLUTs, cacheKey: cacheKey)
        else { return nil }

        let space = ColorSpaceOption.displayP3.space
        let leaseInfo = Unmanaged.passRetained(lease).toOpaque()
        guard let provider = CGDataProvider(
            dataInfo: leaseInfo,
            data: outBuf.contents(),
            size: outputByteCount,
            releaseData: { info, _, _ in
                if let info { Unmanaged<OutputBufferLease>.fromOpaque(info).release() }
            }
        ) else {
            Unmanaged<OutputBufferLease>.fromOpaque(leaseInfo).release()
            return nil
        }
        if bits == 16 {
            let bpr = width * 8
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                           bytesPerRow: bpr, space: space, bitmapInfo: bitmapInfo,
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        } else {
            let bpr = width * 4
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                           bytesPerRow: bpr, space: space, bitmapInfo: bitmapInfo,
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    /// Renders `image` (ROMM RGB) through PV15.4 Post-Develop on GPU and returns encoded ROMM RGB pixels.
    func renderROMM(
        _ image: RGBImage,
        params: NativePostDevelop.Params,
        stats: NativePostDevelop.SceneStats,
        frameLUTs: NativePostDevelop.FrameLUTs,
        cacheKey: Int = 0
    ) -> RGBImage? {
        lock.lock()
        defer { lock.unlock() }

        let width = image.width, height = image.height
        guard width > 0, height > 0, image.pixels.count == width * height * 3 else { return nil }
        guard let inBuf = uploadOrCached(image, cacheKey: cacheKey),
              ensureScratch(width: width, height: height, needTextures: params.needsSpatial, needROMMOutput: true),
              let outBuf = outROMMBuf else { return nil }

        guard encodePipeline(image: image, input: inBuf, outputBuf: outBuf, finishPipe: pFinishROMM, fusedPipe: pFusedROMM,
                             width: width, height: height, params: params, stats: stats, frameLUTs: frameLUTs, cacheKey: cacheKey)
        else { return nil }

        let floatCount = width * height * 3
        let srcPtr = outBuf.contents().bindMemory(to: Float.self, capacity: floatCount)
        let rgb = Array(UnsafeBufferPointer(start: srcPtr, count: floatCount))
        return RGBImage(width: width, height: height, pixels: rgb)
    }

    /// Generates BOTH 1:1 full-resolution shadow and highlight clipping masks in a single Metal GPU pass,
    /// reading raw `CGImage` pixel bytes directly (ZERO `CGContext.draw` CPU stall).
    func renderClippingOverlays(_ image: CGImage) -> (shadows: CGImage, highlights: CGImage)? {
        lock.lock()
        defer { lock.unlock() }

        let width = image.width, height = image.height
        guard width > 0, height > 0, let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let outBPR = width * 4
        let outByteCount = outBPR * height
        if clipShadowBuf == nil || clipShadowBuf!.length < outByteCount {
            clipShadowBuf = device.makeBuffer(length: outByteCount, options: .storageModeShared)
        }
        if clipHighlightBuf == nil || clipHighlightBuf!.length < outByteCount {
            clipHighlightBuf = device.makeBuffer(length: outByteCount, options: .storageModeShared)
        }
        guard let shBuf = clipShadowBuf, let hiBuf = clipHighlightBuf else { return nil }

        // Fast zero-redraw path: read raw CGDataProvider bytes directly for our standard 16-bit RGBA16 or 8-bit BGRA8 outputs.
        let alpha = image.alphaInfo
        let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
        let is16BitRGBA = image.bitsPerComponent == 16 && image.bitsPerPixel == 64
            && byteOrder == .byteOrder16Little
            && (alpha == .noneSkipLast || alpha == .premultipliedLast || alpha == .last)
        let is8BitBGRA = image.bitsPerComponent == 8 && image.bitsPerPixel == 32
            && byteOrder == .byteOrder32Little
            && (alpha == .noneSkipFirst || alpha == .premultipliedFirst || alpha == .first)

        let pipeline: MTLComputePipelineState
        let srcStrideElems: UInt32
        let srcBuf: MTLBuffer

        if (is16BitRGBA || is8BitBGRA),
           let cfData = image.dataProvider?.data,
           let rawPtr = CFDataGetBytePtr(cfData) {
            let srcBytes = CFDataGetLength(cfData)
            let bpr = image.bytesPerRow
            guard srcBytes >= bpr * height else { return nil }
            if clipInBuf == nil || clipInBuf!.length < srcBytes {
                clipInBuf = device.makeBuffer(length: srcBytes, options: .storageModeShared)
            }
            guard let inBuf = clipInBuf else { return nil }
            memcpy(inBuf.contents(), rawPtr, srcBytes)
            srcBuf = inBuf
            if is16BitRGBA {
                pipeline = pClipBothRGBA16
                srcStrideElems = UInt32(bpr / 8)
            } else {
                pipeline = pClipBothBGRA8
                srcStrideElems = UInt32(bpr / 4)
            }
        } else {
            // Fallback for arbitrary CGImage pixel formats (e.g., TIFFs with unusual packing)
            if clipInBuf == nil || clipInBuf!.length < outByteCount {
                clipInBuf = device.makeBuffer(length: outByteCount, options: .storageModeShared)
            }
            guard let inBuf = clipInBuf,
                  let ctx = CGContext(
                    data: inBuf.contents(),
                    width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: outBPR,
                    space: image.colorSpace ?? sRGB,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                  )
            else { return nil }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            srcBuf = inBuf
            pipeline = pClipBothBGRA8
            srcStrideElems = UInt32(width)
        }

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else { return nil }
        var params = SIMD4<UInt32>(UInt32(width), UInt32(height), srcStrideElems, 0)
        enc.setBuffer(srcBuf, offset: 0, index: 0)
        enc.setBuffer(shBuf, offset: 0, index: 1)
        enc.setBuffer(hiBuf, offset: 0, index: 2)
        enc.setBytes(&params, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 3)
        dispatch(enc, pipeline, width: width, height: height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let shData = Data(bytes: shBuf.contents(), count: outByteCount)
        let hiData = Data(bytes: hiBuf.contents(), count: outByteCount)
        guard let shProv = CGDataProvider(data: shData as CFData),
              let hiProv = CGDataProvider(data: hiData as CFData),
              let shCG = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: outBPR, space: sRGB, bitmapInfo: bitmapInfo,
                                 provider: shProv, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let hiCG = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: outBPR, space: sRGB, bitmapInfo: bitmapInfo,
                                 provider: hiProv, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return (shCG, hiCG)
    }

    /// Single-mask convenience wrapper used by tests and legacy callers.
    func renderClippingOverlay(_ image: CGImage, shadows: Bool) -> CGImage? {
        guard let both = renderClippingOverlays(image) else { return nil }
        return shadows ? both.shadows : both.highlights
    }

    // MARK: - Cached Buffers, SceneStats, Pooled Textures & Hardware MPS Kernels

    private func sceneHash(params: NativePostDevelop.Params) -> Int {
        var hasher = Hasher()
        hasher.combine(params.usesBaselineTone)
        hasher.combine(params.wbActive)
        hasher.combine(params.wbMatrix.columns.0)
        hasher.combine(params.wbMatrix.columns.1)
        hasher.combine(params.wbMatrix.columns.2)
        hasher.combine(params.calibrationActive)
        hasher.combine(params.calibrationMatrix.columns.0)
        hasher.combine(params.calibrationMatrix.columns.1)
        hasher.combine(params.calibrationMatrix.columns.2)
        hasher.combine(params.shadowTint)
        hasher.combine(params.exposureEV)
        return hasher.finalize()
    }

    private func cachedOrAnalyzeScene(_ image: RGBImage, params: NativePostDevelop.Params, cacheKey: Int) -> NativePostDevelop.SceneStats {
        guard params.needsSceneStats else { return .neutral }
        let wbHash = sceneHash(params: params)
        let frameKey = FrameCacheKey(id: cacheKey, width: image.width, height: image.height)
        if cacheKey != 0, let hit = statsCache[frameKey], hit.wbHash == wbHash {
            return NativePostDevelop.adjustingWhites(hit.stats, params: params)
        }
        let stats = NativePostDevelop.analyzeScene(image, params: params)
        if cacheKey != 0 {
            Self.trimFrameCache(&statsCache, inserting: frameKey, limit: 12)
            statsCache[frameKey] = (wbHash, stats)
        }
        return stats
    }

    private func cachedOrComputeToneMap(
        _ image: RGBImage,
        params: NativePostDevelop.Params,
        stats: NativePostDevelop.SceneStats,
        cacheKey: Int
    ) -> (field: NativePostDevelop.ToneMapField, texture: MTLTexture)? {
        let wbHash = sceneHash(params: params)
        let frameKey = FrameCacheKey(id: cacheKey, width: image.width, height: image.height)
        if cacheKey != 0, let hit = toneMapCache[frameKey], hit.wbHash == wbHash {
            return (hit.field, hit.texture)
        }
        let field = NativePostDevelop.computeToneMapField(image: image, params: params, stats: stats)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg32Float, width: field.width, height: field.height, mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        field.packedRG.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, field.width, field.height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: field.width * MemoryLayout<SIMD2<Float>>.stride
            )
        }
        if cacheKey != 0 {
            Self.trimFrameCache(&toneMapCache, inserting: frameKey, limit: 12)
            toneMapCache[frameKey] = (wbHash, field, tex)
        }
        return (field, tex)
    }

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
            inputCache.removeAll { $0.cacheKey == cacheKey && $0.width == image.width && $0.height == image.height }
            if inputCache.count >= 6 {
                let replaceableDraft = inputCache.indices.filter {
                    inputCache[$0].cacheKey == cacheKey
                        && inputCache[$0].width * inputCache[$0].height <= image.width * image.height
                }
                let otherFrame = inputCache.indices.first { inputCache[$0].cacheKey != cacheKey }
                let victim = replaceableDraft.min { lhs, rhs in
                    inputCache[lhs].width * inputCache[lhs].height < inputCache[rhs].width * inputCache[rhs].height
                } ?? otherFrame ?? inputCache.startIndex
                inputCache.remove(at: victim)
            }
            inputCache.append(CachedInput(cacheKey: cacheKey, width: image.width, height: image.height, buffer: buf))
        }
        return buf
    }

    private static func trimFrameCache<Value>(
        _ cache: inout [FrameCacheKey: Value],
        inserting key: FrameCacheKey,
        limit: Int
    ) {
        guard cache[key] == nil, cache.count >= limit else { return }
        let replaceableDraft = cache.keys.filter { $0.id == key.id && $0.area <= key.area }
        let victim = replaceableDraft.min(by: { $0.area < $1.area })
            ?? cache.keys.first(where: { $0.id != key.id })
            ?? cache.keys.first!
        cache.removeValue(forKey: victim)
    }

    private func acquireOutputBuffer(length: Int) -> MTLBuffer? {
        outputPoolLock.lock()
        if let buffer = spareOutput, buffer.length >= length {
            spareOutput = nil
            outputPoolLock.unlock()
            return buffer
        }
        outputPoolLock.unlock()
        return device.makeBuffer(length: length, options: .storageModeShared)
    }

    private func recycleOutputBuffer(_ buffer: MTLBuffer) {
        outputPoolLock.lock()
        if (spareOutput?.length ?? 0) < buffer.length { spareOutput = buffer }
        outputPoolLock.unlock()
    }

    private func ensureScratch(width: Int, height: Int, needTextures: Bool, needROMMOutput: Bool) -> Bool {
        let count = width * height
        if needROMMOutput && (outROMMBuf == nil || outROMMBuf!.length < count * 3 * MemoryLayout<Float>.stride) {
            outROMMBuf = device.makeBuffer(length: count * 3 * MemoryLayout<Float>.stride, options: .storageModeShared)
        }
        if needROMMOutput && outROMMBuf == nil { return false }

        guard needTextures else { return true }
        if scratchW == width, scratchH == height, workTex != nil { return true }

        func makeTex(_ format: MTLPixelFormat) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .private
            return device.makeTexture(descriptor: desc)
        }

        // Use rgba32Float so GPU linear ProPhoto math matches CPU Float32 with zero half-float precision loss!
        guard let work = makeTex(.rgba32Float),
              let guide = makeTex(.r32Float),
              let a = makeTex(.r32Float),
              let b = makeTex(.r32Float),
              let tMed = makeTex(.r32Float),
              let tFine = makeTex(.r32Float),
              let sBlur = makeTex(.r32Float) else { return false }

        toneResult = nil
        scratchW = width
        scratchH = height
        workTex = work
        guideTex = guide
        auxA = a
        auxB = b
        texMedTex = tMed
        texFineTex = tFine
        sharpBlurTex = sBlur
        return true
    }

    private func guidedPool(slot: Int, w: Int, h: Int) -> GuidedPool? {
        let key = GuidedKey(slot: slot, w: w, h: h)
        if let hit = guidedPools[key] { return hit }
        func make(_ format: MTLPixelFormat) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        guard let mom = make(.rgba32Float),
              let mean4 = make(.rgba32Float),
              let abRaw = make(.rg32Float),
              let abSmooth = make(.rg32Float) else { return nil }
        let pool = GuidedPool(mom: mom, mean4: mean4, abRaw: abRaw, abSmooth: abSmooth)
        if guidedPools.count >= 24 { guidedPools.removeAll() }
        guidedPools[key] = pool
        return pool
    }

    private func mpsBox(radius: Int) -> MPSImageBox {
        let size = max(1, 2 * radius + 1)
        if let hit = mpsBoxCache[size] { return hit }
        let k = MPSImageBox(device: device, kernelWidth: size, kernelHeight: size)
        k.edgeMode = .clamp
        mpsBoxCache[size] = k
        return k
    }

    private func mpsAreaMin(radius: Int) -> MPSImageAreaMin {
        let size = max(1, 2 * radius + 1)
        if let hit = mpsMinCache[size] { return hit }
        let k = MPSImageAreaMin(device: device, kernelWidth: size, kernelHeight: size)
        k.edgeMode = .clamp
        mpsMinCache[size] = k
        return k
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pipe: MTLComputePipelineState, width: Int, height: Int) {
        enc.setComputePipelineState(pipe)
        let w = min(16, pipe.threadExecutionWidth)
        let h = max(1, min(16, pipe.maxTotalThreadsPerThreadgroup / w))
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    private func encodeGuidedFilter(
        cmd: MTLCommandBuffer,
        guide: MTLTexture,
        input: MTLTexture?,
        fullW: Int,
        fullH: Int,
        radius: Int,
        eps: Float,
        subsample: Int,
        slot: Int
    ) -> MTLTexture? {
        let s = max(1, subsample)
        let sw = max(1, (fullW + s - 1) / s)
        let sh = max(1, (fullH + s - 1) / s)
        let rSub = max(1, radius / s)
        guard let pool = guidedPool(slot: slot, w: sw, h: sh),
              let enc1 = cmd.makeComputeCommandEncoder() else { return nil }

        var u = GuidedUniforms(radius: Int32(s), eps: eps, width: Int32(fullW), height: Int32(fullH))
        enc1.setTexture(guide, index: 0)
        enc1.setTexture(input ?? guide, index: 1)
        enc1.setTexture(pool.mom, index: 2)
        enc1.setBytes(&u, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc1, pDownsample, width: sw, height: sh)
        enc1.endEncoding()

        let box = mpsBox(radius: rSub)
        box.encode(commandBuffer: cmd, sourceTexture: pool.mom, destinationTexture: pool.mean4)

        guard let enc2 = cmd.makeComputeCommandEncoder() else { return nil }
        var u2 = GuidedUniforms(radius: Int32(rSub), eps: eps, width: Int32(sw), height: Int32(sh))
        enc2.setTexture(pool.mean4, index: 0)
        enc2.setTexture(pool.abRaw, index: 1)
        enc2.setBytes(&u2, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc2, pGuidedAB, width: sw, height: sh)
        enc2.endEncoding()

        box.encode(commandBuffer: cmd, sourceTexture: pool.abRaw, destinationTexture: pool.abSmooth)
        return pool.abSmooth
    }

    // MARK: - Complete PV15.4 Metal Pipeline Encoding

    // Count the finished Display P3 surface in the same submission, with no
    // full-size readback, color conversion, extra GPU wait or UI-thread scan.
    private func encodeHistogram(_ cmd: MTLCommandBuffer, surface: MTLTexture) -> Bool {
        guard let encoder = cmd.makeComputeCommandEncoder() else { return false }
        memset(histogramCounts.contents(), 0, Self.histogramBytes)
        let size = Histogram.sampleSize(width: surface.width, height: surface.height)
        var grid = SIMD2(UInt32(size.width), UInt32(size.height))
        encoder.setTexture(surface, index: 0)
        encoder.setBuffer(histogramCounts, offset: 0, index: 0)
        encoder.setBytes(&grid, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
        dispatch(encoder, pHistogram, width: size.width, height: size.height)
        encoder.endEncoding()
        return true
    }

    private func encodePipeline(
        image: RGBImage,
        input: MTLBuffer,
        outputBuf: MTLBuffer?,
        outputSurface: MTLTexture? = nil,
        finishPipe: MTLComputePipelineState,
        fusedPipe: MTLComputePipelineState,
        width: Int,
        height: Int,
        params: NativePostDevelop.Params,
        stats: NativePostDevelop.SceneStats,
        frameLUTs: NativePostDevelop.FrameLUTs,
        cacheKey: Int
    ) -> Bool {
        // Upload active LUTs (4097 entries each -> ~16 KB memcpy in unified memory)
        let lutCount = NativePostDevelop.linearLUTSize + 1
        if let inverse = frameLUTs.inverseShoulder {
            let offset = lutCount * MemoryLayout<Float>.stride
            _ = inverse.withUnsafeBytes { memcpy(blacksBuf.contents() + offset, $0.baseAddress!, offset) }
        }
        if let b = frameLUTs.blacks {
            _ = b.withUnsafeBytes { memcpy(blacksBuf.contents(), $0.baseAddress!, lutCount * MemoryLayout<Float>.stride) }
        }
        if let c = frameLUTs.contrast {
            _ = c.withUnsafeBytes { memcpy(contrastBuf.contents(), $0.baseAddress!, lutCount * MemoryLayout<Float>.stride) }
        }
        if let p = frameLUTs.parametric {
            _ = p.withUnsafeBytes { memcpy(parametricBuf.contents(), $0.baseAddress!, lutCount * MemoryLayout<Float>.stride) }
        }
        if let pt = frameLUTs.pointCurve {
            _ = pt.withUnsafeBytes { memcpy(pointCurveBuf.contents(), $0.baseAddress!, lutCount * MemoryLayout<Float>.stride) }
        }
        if let rc = frameLUTs.redCurve, let gc = frameLUTs.greenCurve, let bc = frameLUTs.blueCurve {
            let dst = rgbCurvesBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: lutCount)
            for i in 0..<lutCount { dst[i] = SIMD4(rc[i], gc[i], bc[i], 0) }
        }
        if let h = frameLUTs.hueMixer {
            _ = h.withUnsafeBytes { memcpy(hueMixerBuf.contents(), $0.baseAddress!, 361 * MemoryLayout<SIMD4<Float>>.stride) }
        }
        if let g = frameLUTs.colorGrade {
            _ = g.withUnsafeBytes { memcpy(colorGradeBuf.contents(), $0.baseAddress!, lutCount * MemoryLayout<SIMD4<Float>>.stride) }
        }

        let wb = params.wbMatrix
        let cal = params.calibrationMatrix
        let hasHS = params.highlights != 0 || params.shadows != 0
        let hasTexture = params.texture != 0
        let hasClarity = params.clarity != 0
        let hasSharp = params.sharpness > 1e-4
        let hasTexFine = hasTexture && min(width, height) >= 8
        let needPostStage5Guide = hasTexture || hasClarity || hasSharp
        let whitesW2: Float = params.whites > 1e-5
            ? NativePostDevelop.whitesClipW2(whites: params.whites, whiteRef: stats.whiteRef)
            : 1.0
        // Exact CameraRaw 0x435e50: g = pow(sqrt(3), -2*whites) = pow(3, -whites)
        let whitesNegG: Float = params.whites < -1e-5
            ? powf(3.0, -params.whites)
            : 1.0

        // Exact CameraRaw PV15.4 Fast Local Laplacian ToneMap field (cached across slider drags!)
        var toneMapTex: MTLTexture = dummyRG
        var tm0 = SIMD4<Float>(stats.eps, log2f(stats.eps), 1.0, stats.midLog)
        var tm1 = SIMD4<Float>(0, 0.5, 0, 0.5)
        var tm2 = SIMD4<Float>(0, 0, 0, 0)
        if hasHS {
            guard let tm = cachedOrComputeToneMap(image, params: params, stats: stats, cacheKey: cacheKey) else { return false }
            toneMapTex = tm.texture
            let f = tm.field
            tm0 = SIMD4(f.eps, f.logEps, f.invRangeSigma2, f.mid)
            tm1 = SIMD4(f.rampLoSlope, f.rampLoInt, f.rampHiSlope, f.rampHiInt)
            tm2 = SIMD4(f.midShift, f.rangeW, f.minimumLuminance, 0)
        }

        var uniforms = PostUniforms(
            wbRow0: SIMD4(wb.columns.0.x, wb.columns.1.x, wb.columns.2.x, 0),
            wbRow1: SIMD4(wb.columns.0.y, wb.columns.1.y, wb.columns.2.y, 0),
            wbRow2: SIMD4(wb.columns.0.z, wb.columns.1.z, wb.columns.2.z, 0),
            calRow0: SIMD4(cal.columns.0.x, cal.columns.1.x, cal.columns.2.x, 0),
            calRow1: SIMD4(cal.columns.0.y, cal.columns.1.y, cal.columns.2.y, 0),
            calRow2: SIMD4(cal.columns.0.z, cal.columns.1.z, cal.columns.2.z, 0),
            flags0: SIMD4(params.wbActive ? 1 : 0, params.calibrationActive ? 1 : 0,
                          params.usesBaselineTone ? 1 : 0, params.monochrome ? 1 : 0),
            flags1: SIMD4(frameLUTs.blacks != nil ? 1 : 0, frameLUTs.contrast != nil ? 1 : 0,
                          frameLUTs.parametric != nil ? 1 : 0, frameLUTs.pointCurve != nil ? 1 : 0),
            flags2: SIMD4(frameLUTs.redCurve != nil ? 1 : 0, frameLUTs.hueMixer != nil ? 1 : 0,
                          frameLUTs.colorGrade != nil ? 1 : 0, hasHS ? 1 : 0),
            flags3: SIMD4(hasTexture ? 1 : 0, hasClarity ? 1 : 0,
                          hasSharp ? 1 : 0, UInt32(params.vignetteStyle)),
            flags4: SIMD4(params.hslStageActive ? 1 : 0, params.hslActive ? 1 : 0,
                          params.grayMixerActive ? 1 : 0, hasTexFine ? 1 : 0),
            flags5: SIMD4(params.vignetteActive ? 1 : 0, needPostStage5Guide ? 1 : 0,
                          UInt32(width), UInt32(height)),
            tone0: SIMD4(stats.exposureGain, stats.exposureShoulderEV, params.shadowTint, params.highlights),
            tone1: SIMD4(params.shadows, params.whites, whitesW2, whitesNegG),
            tone2: SIMD4(params.texture, params.clarity, params.sharpness, params.sharpenMasking),
            tone3: SIMD4(1.0 - params.curveRefineSat, params.vibrance, params.saturation, min(0, params.exposureEV)),
            vig0: SIMD4(params.vignetteAmount, params.vignetteMidpoint, params.vignetteFeather, params.vignetteRoundness),
            vig1: SIMD4(params.vignetteHighlights, Float(width), Float(height), 0),
            tm0: tm0,
            tm1: tm1,
            tm2: tm2
        )

        guard let cmd = queue.makeCommandBuffer() else { return false }

        // FAST PATH: Single fused pass when no spatial operators are active!
        if !params.needsSpatial {
            guard let enc = cmd.makeComputeCommandEncoder() else { return false }
            enc.setBuffer(input, offset: 0, index: 0)
            if let outputSurface { enc.setTexture(outputSurface, index: 6) }
            else { enc.setBuffer(outputBuf, offset: 0, index: 1) }
            enc.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 2)
            enc.setBuffer(blacksBuf, offset: 0, index: 3)
            enc.setBuffer(contrastBuf, offset: 0, index: 4)
            enc.setBuffer(parametricBuf, offset: 0, index: 5)
            enc.setBuffer(pointCurveBuf, offset: 0, index: 6)
            enc.setBuffer(rgbCurvesBuf, offset: 0, index: 7)
            enc.setBuffer(hueMixerBuf, offset: 0, index: 8)
            enc.setBuffer(colorGradeBuf, offset: 0, index: 9)
            dispatch(enc, fusedPipe, width: width, height: height)
            enc.endEncoding()
            if let outputSurface, !encodeHistogram(cmd, surface: outputSurface) { return false }
            cmd.commit()
            cmd.waitUntilCompleted()
            return cmd.status == .completed
        }

        // FULL SPATIAL PATH (Exact PV15.4 order)
        guard let work = workTex, let guide = guideTex, let auxA, let auxB,
              let texMed = texMedTex, let texFine = texFineTex, let sharpBlur = sharpBlurTex else { return false }

        let toneKey = ToneResultKey(
            frame: FrameCacheKey(id: cacheKey, width: width, height: height),
            scene: sceneHash(params: params), highlights: params.highlights, shadows: params.shadows,
            whites: params.whites, blacks: params.blacks, dehaze: params.dehaze, needsGuide: needPostStage5Guide
        )
        if cacheKey == 0 || toneResult != toneKey {
            toneResult = nil
            // Stages 1-2: ROMM Decode -> WB + Calibration -> Linear ProPhoto `work` + ProPhoto 1.8 `guide`
            guard let enc1 = cmd.makeComputeCommandEncoder() else { return false }
            enc1.setBuffer(input, offset: 0, index: 0)
            enc1.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 1)
            enc1.setBuffer(contrastBuf, offset: 0, index: 2)
            enc1.setTexture(work, index: 0)
            enc1.setTexture(guide, index: 1)
            dispatch(enc1, pStage1, width: width, height: height)
            enc1.endEncoding()

            // Stage 3: Dehaze
            if params.dehaze != 0 {
                let minDim = min(width, height)
                let patchR = max(1, minDim / 96)
                let guideR = max(2, minDim / 24)
                let guideSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
                let dehaze = params.dehaze
                let airlight = SIMD3<Float>(repeating: 0.90)
                let tFloor: Float = 0.20 + 0.14 * (1.0 - max(0, dehaze))
                let strength: Float = max(0, -dehaze) * 0.62
                var du = DehazeUniforms(
                    airlight: SIMD4(airlight.x, airlight.y, airlight.z, dehaze),
                    params: SIMD4(tFloor, strength, Float(width), Float(height))
                )

                guard let encDP = cmd.makeComputeCommandEncoder() else { return false }
                encDP.setTexture(work, index: 0)
                encDP.setTexture(auxA, index: 1)
                encDP.setBytes(&du, length: MemoryLayout<DehazeUniforms>.stride, index: 0)
                dispatch(encDP, pDehazePrep, width: width, height: height)
                encDP.endEncoding()

                mpsAreaMin(radius: patchR).encode(commandBuffer: cmd, sourceTexture: auxA, destinationTexture: auxB)

                let eps: Float = dehaze > 0 ? 0.002 : 0.01
                guard let transAB = encodeGuidedFilter(cmd: cmd, guide: guide, input: auxB,
                                                       fullW: width, fullH: height,
                                                       radius: guideR, eps: eps, subsample: guideSub, slot: 0),
                      let encDA = cmd.makeComputeCommandEncoder() else { return false }
                encDA.setTexture(work, index: 0)
                encDA.setTexture(guide, index: 1)
                encDA.setTexture(transAB, index: 2)
                encDA.setBytes(&du, length: MemoryLayout<DehazeUniforms>.stride, index: 0)
                dispatch(encDA, pDehazeApply, width: width, height: height)
                encDA.endEncoding()
            }

            // Stage 4: Exact PV15.4 `cr_stage_tone_map` (Fast Local Laplacian deltaMap) + Stage 5: Exposure + Whites + Blacks
            guard let encTE = cmd.makeComputeCommandEncoder() else { return false }
            encTE.setTexture(work, index: 0)
            encTE.setTexture(guide, index: 1)
            encTE.setTexture(toneMapTex, index: 2)
            encTE.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 0)
            encTE.setBuffer(blacksBuf, offset: 0, index: 1)
            dispatch(encTE, pToneExposure, width: width, height: height)
            encTE.endEncoding()
        }

        // Stages 6-8 spatial pre-passes (Texture, Sharpen, Clarity)
        var tMedTex: MTLTexture = dummyR
        var tFineTex: MTLTexture = dummyR
        if hasTexture {
            let maxDim = max(width, height)
            let medR = max(1, Int((Float(maxDim) / 300.0).rounded()))
            let box = mpsBox(radius: medR)
            box.encode(commandBuffer: cmd, sourceTexture: guide, destinationTexture: auxA)
            box.encode(commandBuffer: cmd, sourceTexture: auxA, destinationTexture: texMed)
            tMedTex = texMed
            if hasTexFine {
                mpsBox(radius: 1).encode(commandBuffer: cmd, sourceTexture: guide, destinationTexture: texFine)
                tFineTex = texFine
            }
        }

        var sBlurTex: MTLTexture = dummyR
        if hasSharp {
            let r = max(1, Int(params.sharpenRadius.rounded()))
            mpsBox(radius: r).encode(commandBuffer: cmd, sourceTexture: guide, destinationTexture: sharpBlur)
            sBlurTex = sharpBlur
        }

        var clarTex: MTLTexture = dummyRG
        if hasClarity {
            let minDim = min(width, height)
            let clarR = max(2, minDim / 36)
            let clarSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            guard let clT = encodeGuidedFilter(cmd: cmd, guide: guide, input: nil,
                                               fullW: width, fullH: height,
                                               radius: clarR, eps: 0.025, subsample: clarSub, slot: 3)
            else { return false }
            clarTex = clT
        }

        // Stages 6-15 Fused Finish Pass (Texture + Sharpen + Clarity + GlobalSat + HSLTuner + Contrast + Parametric + PointCurve + RGB Curves + ColorGrading + Vignette + Output Encode)
        guard let encFin = cmd.makeComputeCommandEncoder() else { return false }
        encFin.setTexture(work, index: 0)
        encFin.setTexture(guide, index: 1)
        encFin.setTexture(tMedTex, index: 2)
        encFin.setTexture(tFineTex, index: 3)
        encFin.setTexture(clarTex, index: 4)
        encFin.setTexture(sBlurTex, index: 5)
        if let outputSurface { encFin.setTexture(outputSurface, index: 6) }
        else { encFin.setBuffer(outputBuf, offset: 0, index: 0) }
        encFin.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 1)
        encFin.setBuffer(contrastBuf, offset: 0, index: 2)
        encFin.setBuffer(parametricBuf, offset: 0, index: 3)
        encFin.setBuffer(pointCurveBuf, offset: 0, index: 4)
        encFin.setBuffer(rgbCurvesBuf, offset: 0, index: 5)
        encFin.setBuffer(hueMixerBuf, offset: 0, index: 6)
        encFin.setBuffer(colorGradeBuf, offset: 0, index: 7)
        dispatch(encFin, finishPipe, width: width, height: height)
        encFin.endEncoding()
        if let outputSurface, !encodeHistogram(cmd, surface: outputSurface) { return false }

        cmd.commit()
        cmd.waitUntilCompleted()
        let completed = cmd.status == .completed
        toneResult = completed && cacheKey != 0 ? toneKey : nil
        return completed
    }

    // MARK: - Embedded Metal Shading Language (MSL) Kernels — 100% Lockstep with NativePostDevelop.swift

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void post_histogram(texture2d<float, access::sample> image [[texture(0)]],
                               device atomic_uint *bins [[buffer(0)]],
                               constant uint2 &grid [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (any(gid >= grid)) return;
        constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        const float2 uv = (float2(gid) + 0.5f) / float2(grid);
        // A BGRA texture is sampled in logical RGB order.
        const uint3 c = uint3(image.sample(linearSampler, uv).rgb * 255.0f + 0.5f);
        const uint luma = (2126u*c.r + 7152u*c.g + 722u*c.b) / 10000u;
        atomic_fetch_add_explicit(bins + c.r, 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(bins + 256 + c.g, 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(bins + 512 + c.b, 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(bins + 768 + luma, 1u, memory_order_relaxed);
        if (any(c == 0u)) atomic_fetch_add_explicit(bins + 1024, 1u, memory_order_relaxed);
        if (any(c == 255u)) atomic_fetch_add_explicit(bins + 1025, 1u, memory_order_relaxed);
    }

    kernel void post_resample_scan(device const packed_float3 *src [[buffer(0)]],
                                   device packed_float3 *dst [[buffer(1)]],
                                   constant uint4 &dims [[buffer(2)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        if (any(gid >= dims.zw)) return;
        float2 scale = float2(dims.xy) / float2(dims.zw);
        float2 start = float2(gid) * scale;
        float2 end = min(float2(gid + 1u) * scale, float2(dims.xy));
        float3 sum = 0;
        for (uint y = uint(start.y); y < uint(ceil(end.y)); y++) {
            float wy = min(end.y, float(y + 1)) - max(start.y, float(y));
            for (uint x = uint(start.x); x < uint(ceil(end.x)); x++) {
                float wx = min(end.x, float(x + 1)) - max(start.x, float(x));
                sum += float3(src[y * dims.x + x]) * (wx * wy);
            }
        }
        dst[gid.y * dims.z + gid.x] = packed_float3(sum / (scale.x * scale.y));
    }

    struct PostUniforms {
        float4 wbRow0, wbRow1, wbRow2;
        float4 calRow0, calRow1, calRow2;
        uint4 flags0; // (wbActive, calActive, usesBaselineTone, monochrome)
        uint4 flags1; // (hasBlacks, hasContrast, hasParametric, hasPointCurve)
        uint4 flags2; // (hasChannelCurves, hasHueLUT, hasColorGrade, hasHS)
        uint4 flags3; // (hasTexture, hasClarity, hasSharpness, vignetteStyle)
        uint4 flags4; // (hslStageActive, hslActive, grayMixerActive, hasTexFine)
        uint4 flags5; // (hasVignette, needPostStage5Guide, width, height)
        float4 tone0; // (linearExposureGain, exposureShoulderEV, shadowTint, highlights)
        float4 tone1; // (shadows, whites, whitesW2, whitesNegG)
        float4 tone2; // (texture, clarity, sharpness, sharpenMasking)
        float4 tone3; // (curveS0, vibrance, saturation, negativeEV)
        float4 vig0;  // (amount, midpoint, feather, roundness)
        float4 vig1;  // (highlights, widthF, heightF, 0)
        float4 tm0;   // (eps, logEps, invRangeSigma2, mid)
        float4 tm1;   // (rampLoSlope, rampLoInt, rampHiSlope, rampHiInt)
        float4 tm2;   // (midShift, rangeW, minimumLuminance, 0)
    };

    struct GuidedUniforms {
        int radius;
        float eps;
        int width;
        int height;
    };

    struct DehazeUniforms {
        float4 airlight; // .w = dehaze
        float4 params;   // (tFloor, strength, width, height)
    };

    // Same column-major transform as SpektraEngine's passthrough export:
    // Display P3 XYZ-to-RGB * CAT02(D50 -> D65) * ProPhoto RGB-to-XYZ.
    static constant float3x3 kProPhotoToDisplayP3 = float3x3(
        float3( 1.63501493f, -0.15082569f,  0.00879148f),
        float3(-0.38953906f,  1.15816617f, -0.04684372f),
        float3(-0.24562707f, -0.00726535f,  1.03779155f)
    );

    inline float clamp01(float x) { return clamp(x, 0.0f, 1.0f); }
    inline float3 clamp01(float3 v) { return clamp(v, float3(0.0f), float3(1.0f)); }
    inline float proPhotoY(float3 c) { return c.x * 0.2880859375f + c.y * 0.7119140625f; }
    inline float rec601Y(float3 c) { return c.x * 0.30f + c.y * 0.59f + c.z * 0.11f; }

    inline float smoothstep_f(float lo, float hi, float v) {
        if (hi <= lo) return v >= hi ? 1.0f : 0.0f;
        float t = clamp01((v - lo) / (hi - lo));
        return t * t * (3.0f - 2.0f * t);
    }

    // ISO 22028-2 ROMM RGB transfer
    inline float decodeROMM(float v) {
        if (v <= 0.0f) return 0.0f;
        if (v < 0.03125f) return v * 0.0625f;
        return pow(v, 1.8f);
    }
    inline float3 decodeROMM3(float3 v) { return float3(decodeROMM(v.x), decodeROMM(v.y), decodeROMM(v.z)); }

    inline float encodeROMM(float x) {
        if (x <= 0.0f) return 0.0f;
        if (x < 0.001953125f) return x * 16.0f;
        return pow(x, 1.0f / 1.8f);
    }
    inline float3 encodeROMM3(float3 x) { return float3(encodeROMM(x.x), encodeROMM(x.y), encodeROMM(x.z)); }

    // Exact CameraRaw ProPhoto 1.8 smooth TRC (0xed1b14 / 0xed1bd0)
    inline float encodePro18(float x) {
        if (x <= 0.0f) return 0.0f;
        const float tLin = 0.00082118790552f;
        if (x > tLin) return pow(x, 1.0f / 1.8f);
        float u = x / tLin;
        float v = 1.0f - u;
        return (0.02627801297664f * u) * v * v + u * u * ((3.0f - 2.0f * u) * 0.019310851f - 0.010728250572282737f * v);
    }

    inline float decodePro18(float y) {
        if (y <= 0.0f) return 0.0f;
        const float tEnc = 0.019310851f;
        if (y >= tEnc) return pow(y, 1.8f);
        const float tLin = 0.00082118790552f;
        const float m0 = 0.02627801297664f;
        const float m1 = -0.010728250572282737f;
        float u = clamp(y / tEnc, 0.0f, 1.0f);
        for (int iter = 0; iter < 5; ++iter) {
            float v = 1.0f - u;
            float f = (m0 * u) * v * v + u * u * ((3.0f - 2.0f * u) * tEnc + m1 * v) - y;
            float df = m0 * (v * v - 2.0f * u * v) + 6.0f * u * v * tEnc + m1 * (2.0f * u - 3.0f * u * u);
            u = clamp(u - f / max(df, 1e-9f), 0.0f, 1.0f);
        }
        return u * tLin;
    }

    inline float encodeSRGB(float x) {
        x = clamp01(x);
        return x <= 0.0031308f ? x * 12.92f : 1.055f * pow(x, 1.0f / 2.4f) - 0.055f;
    }
    inline float3 encodeSRGB_3(float3 c) { return float3(encodeSRGB(c.x), encodeSRGB(c.y), encodeSRGB(c.z)); }

    inline float decodeSRGB(float v) {
        return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f);
    }

    inline float lookup4096(device const float* lut, float x) {
        if (x <= 0.0f) return lut[0];
        if (x >= 1.0f) return lut[4096];
        float s = sqrt(x) * 4096.0f;
        int i = min(4095, int(s));
        return mix(lut[i], lut[i + 1], s - float(i));
    }

    inline float lookupUniform4096(device const float* lut, float x) {
        if (x <= 0.0f) return lut[0];
        if (x >= 1.0f) return lut[4096];
        float s = x * 4096.0f;
        int i = min(4095, int(s));
        return mix(lut[i], lut[i + 1], s - float(i));
    }

    inline float3 lookup4096_rgb(device const float4* lut, float3 c) {
        float3 out;
        for (int ch = 0; ch < 3; ++ch) {
            float x = c[ch];
            if (x <= 0.0f) { out[ch] = lut[0][ch]; }
            else if (x >= 1.0f) { out[ch] = lut[4096][ch]; }
            else {
                float s = sqrt(x) * 4096.0f;
                int i = min(4095, int(s));
                out[ch] = mix(lut[i][ch], lut[i + 1][ch], s - float(i));
            }
        }
        return out;
    }

    inline float3 lookupUniform4096_rgb(device const float4* lut, float3 c) {
        float3 out;
        for (int ch = 0; ch < 3; ++ch) {
            float x = c[ch];
            if (x <= 0.0f) { out[ch] = lut[0][ch]; }
            else if (x >= 1.0f) { out[ch] = lut[4096][ch]; }
            else {
                float s = x * 4096.0f;
                int i = min(4095, int(s));
                out[ch] = mix(lut[i][ch], lut[i + 1][ch], s - float(i));
            }
        }
        return out;
    }

    inline float4 sampleHueLUT(device const float4* lut, float h) {
        h = fmod(h, 6.0f);
        if (h < 0.0f) h += 6.0f;
        float pos = h * 60.0f;
        int i0 = clamp(int(pos), 0, 359);
        return mix(lut[i0], lut[i0 + 1], pos - float(i0));
    }

    // Exact CameraRaw 0xf216f4 RGB -> MMHG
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

    // Exact CameraRaw 0xf21e7c MMHG -> RGB
    inline float3 mmhgToRGB(float mLo, float mHi, float hue) {
        float h = fmod(hue, 6.0f);
        if (h < 0.0f) h += 6.0f;
        int sextant = clamp(int(h), 0, 5);
        float frac = h - float(sextant);
        float t = (sextant & 1) == 0 ? frac : (1.0f - frac);
        float t2 = t * t;
        float t3 = t2 * t;
        float denom = 1.0f / (t2 - t + 2.0f);
        float hi = clamp01(((t2 * (t - 1.0f)) * mLo - (t3 - 2.0f * t2 + t - 2.0f) * mHi) * denom);
        float lo = clamp01(((t3 - t2 + 2.0f) * mLo - (t * (t - 1.0f) * (t - 1.0f)) * mHi) * denom);
        float mid = lo + t * (hi - lo);
        if (sextant == 0) return float3(hi, mid, lo);
        if (sextant == 1) return float3(mid, hi, lo);
        if (sextant == 2) return float3(lo, hi, mid);
        if (sextant == 3) return float3(lo, mid, hi);
        if (sextant == 4) return float3(mid, lo, hi);
        return float3(hi, lo, mid);
    }

    inline void applyMMHGSat(thread float& mLo, thread float& mHi, float satAdj) {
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

    inline float3 applyRGBTone(float3 rgb, device const float* lut, float s0, bool sqrtIndexed);
    inline float3 applyWBAndCal(float3 rawROMM, constant PostUniforms& u, device const float* contrastLUT) {
        float3 lin = decodeROMM3(rawROMM);
        if (u.flags0.z != 0) {
            lin = applyRGBTone(lin, contrastLUT + 2 * 4097, 0.0f, false);
        }
        if (u.flags0.x != 0) {
            lin = max(float3(dot(u.wbRow0.xyz, lin), dot(u.wbRow1.xyz, lin), dot(u.wbRow2.xyz, lin)), float3(0.0f));
        }
        if (u.flags0.y != 0) {
            lin = max(float3(dot(u.calRow0.xyz, lin), dot(u.calRow1.xyz, lin), dot(u.calRow2.xyz, lin)), float3(0.0f));
            float st = u.tone0.z;
            if (fabs(st) > 1e-5f) {
                float y = clamp01(proPhotoY(lin));
                float w = (1.0f - y) * (1.0f - y) * st * 0.08f;
                lin = max(float3(lin.x * (1.0f + w * 0.5f), lin.y * (1.0f - w), lin.z * (1.0f + w * 0.5f)), float3(0.0f));
            }
        }
        return lin;
    }

    inline float3 reconstructOrdered(float3 rgb, float loNew, float hiNew) {
        float r = max(0.0f, rgb.x), g = max(0.0f, rgb.y), b = max(0.0f, rgb.z);
        float hi = max(r, max(g, b));
        float lo = min(r, min(g, b));
        float delta = hi - lo;
        if (delta <= 1e-7f) return float3(hiNew);
        float mid = r + g + b - hi - lo;
        float t = (mid - lo) / delta;
        float midNew = loNew + t * (hiNew - loNew);
        if (r >= g && g >= b) return float3(hiNew, midNew, loNew);
        if (g > r && r >= b) return float3(midNew, hiNew, loNew);
        if (g >= b && b > r) return float3(loNew, hiNew, midNew);
        if (b > g && g > r) return float3(loNew, midNew, hiNew);
        if (b > r && r >= g) return float3(midNew, loNew, hiNew);
        return float3(hiNew, loNew, midNew);
    }

    inline float3 applyExposureWhitesBlacks(float3 inputLin, constant PostUniforms& u, device const float* blacksLUT) {
        float3 lin = max(inputLin, float3(0.0f));

        // 5a. Linear portion of Exposure2012. The shoulder follows Whites.
        if (u.tone3.w < 0.0f) {
            lin *= exp2(min(0.0f, u.tone3.w + 1.0f));
            lin = applyRGBTone(lin, blacksLUT + 4097, 0.0f, false);
        } else {
            lin *= u.tone0.x;
        }

        // 5b. Exact CameraRaw Whites2012 (0xf41b04..0xf41c94 + 0x955cd8 for >0, 0x435e50 + 0x955c30 for <0)
        float whites = u.tone1.y;
        if (whites > 1e-5f) {
            float invW2 = u.tone1.z;
            float s3 = max(1.0f, exp2(u.tone0.y));
            float invS3 = 1.0f / s3;
            float hi = max(lin.x, max(lin.y, lin.z));
            float lo = min(lin.x, min(lin.y, lin.z));
            float uHi = hi * s3;
            float uLo = lo * s3;
            float hiN = hi > 0.0f ? (((uHi / (uHi + 1.0f)) * (1.0f + uHi * invW2)) * invS3) : 0.0f;
            float loN = lo > 0.0f ? (((uLo / (uLo + 1.0f)) * (1.0f + uLo * invW2)) * invS3) : 0.0f;
            if (hiN > 1.0f) {
                hiN = 1.0f;
                loN = min(loN, 1.0f);
            }
            lin = reconstructOrdered(lin, max(0.0f, loN), max(0.0f, hiN));
        } else if (whites < -1e-5f) {
            float g = u.tone1.w; // pow(3.0, -whites)
            float hi = min(max(lin.x, max(lin.y, lin.z)), 4.0f);
            float lo = min(min(lin.x, min(lin.y, lin.z)), 4.0f);
            float hiN = hi > 0.0f ? max(0.0f, hi + hi * (pow(hi, g) - hi)) : 0.0f;
            float loN = lo > 0.0f ? max(0.0f, lo + lo * (pow(lo, g) - lo)) : 0.0f;
            lin = reconstructOrdered(lin, loN, hiN);
        }

        // Exact segmented exposure shoulder (0x955d24..0x956300), evaluated on
        // ordered endpoints to preserve hue.
        if (u.tone0.y > 1e-7f) {
            float hi = max(lin.x, max(lin.y, lin.z));
            float lo = min(lin.x, min(lin.y, lin.z));
            float mapped[2] = { lo, hi };
            for (uint endpoint = 0; endpoint < 2; ++endpoint) {
                float y = pow(clamp(mapped[endpoint], 0.0f, 1.0f), 1.0f / 2.2f);
                float base = pow(2.0f, 1.0f / 2.2f);
                float remaining = u.tone0.y;
                for (uint segmentIndex = 0; segmentIndex < 4; ++segmentIndex) {
                    float segment = min(remaining, 2.0f);
                    if (segment <= 1e-7f) break;
                    float gain = pow(base, segment);
                    float endSlope = max(0.1f, 1.0f / (1.0f + 12.0f * (gain - 1.0f)));
                    float knee = 0.5f / gain;
                    if (y < knee) y *= gain;
                    else {
                        float span = 1.0f - knee;
                        float t = clamp((y - knee) / span, 0.0f, 1.0f);
                        float omt = 1.0f - t;
                        y = (0.5f * (1.0f + 2.0f * t) + t * span * gain) * omt * omt
                          + ((3.0f - 2.0f * t) - omt * span * endSlope) * t * t;
                    }
                    remaining -= segment;
                }
                mapped[endpoint] = pow(clamp(y, 0.0f, 1.0f), 2.2f);
            }
            lin = reconstructOrdered(lin, mapped[0], mapped[1]);
        }

        // 5c. Blacks2012 (0x431a80 / 0x4323d0 / 0x436240 / 0x436280 / 0x431584)
        if (u.flags1.x != 0) {
            lin = float3(lookup4096(blacksLUT, lin.x), lookup4096(blacksLUT, lin.y), lookup4096(blacksLUT, lin.z));
        }
        return clamp01(lin);
    }

    // Exact CameraRaw 0xf4d498 / 0xf4d71c / 0xf4d864 RGB tone kernel (sqrtIndexed=true for Linear Contrast, false for ProPhoto 1.8 Curves)
    inline float3 applyRGBTone(float3 inputRGB, device const float* lut, float s0, bool sqrtIndexed) {
        float3 rgb = clamp01(inputRGB);
        float3 branch1 = rgb;

        if (s0 < 0.9999f) {
            float r = rgb.x, g = rgb.y, b = rgb.z;
            float hi = max(r, max(g, b));
            float lo = min(r, min(g, b));
            float delta = hi - lo;
            if (delta <= 1e-7f) {
                branch1 = float3(sqrtIndexed ? lookup4096(lut, hi) : lookupUniform4096(lut, hi));
            } else {
                float mid = r + g + b - hi - lo;
                float t = (mid - lo) / delta;
                float omt = 1.0f - t;
                float mHi = hi + 0.5f * t * t * (mid - hi);
                float mLo = lo + 0.5f * omt * omt * (mid - lo);
                float mHiN = sqrtIndexed ? lookup4096(lut, mHi) : lookupUniform4096(lut, mHi);
                float mLoN = sqrtIndexed ? lookup4096(lut, mLo) : lookupUniform4096(lut, mLo);

                float t2 = t * t;
                float t3 = t2 * t;
                float denom = 1.0f / (t2 - t + 2.0f);
                float hiN = clamp01(((t2 * (t - 1.0f)) * mLoN - (t3 - 2.0f * t2 + t - 2.0f) * mHiN) * denom);
                float loN = clamp01(((t3 - t2 + 2.0f) * mLoN - (t * omt * omt) * mHiN) * denom);
                float midN = loN + t * (hiN - loN);

                if (r >= g && g >= b) branch1 = float3(hiN, midN, loN);
                else if (g > r && r >= b) branch1 = float3(midN, hiN, loN);
                else if (g >= b && b > r) branch1 = float3(loN, hiN, midN);
                else if (b > g && g > r) branch1 = float3(loN, midN, hiN);
                else if (b > r && r >= g) branch1 = float3(midN, loN, hiN);
                else branch1 = float3(hiN, loN, midN);
            }
            if (s0 <= 1e-4f) return branch1;
        }

        float3 curved = sqrtIndexed
            ? float3(lookup4096(lut, rgb.x), lookup4096(lut, rgb.y), lookup4096(lut, rgb.z))
            : float3(lookupUniform4096(lut, rgb.x), lookupUniform4096(lut, rgb.y), lookupUniform4096(lut, rgb.z));
        float l0 = rec601Y(rgb);
        float l1 = rec601Y(curved);
        float3 p = rgb + float3(l1 - l0);
        float minP = min(p.x, min(p.y, p.z));
        if (minP < 0.0f) {
            float denom = l1 - minP;
            float s = denom > 1e-7f ? (l1 / denom) : 0.0f;
            p = float3(l1) + (p - float3(l1)) * s;
        }
        float maxP = max(p.x, max(p.y, p.z));
        if (maxP > 1.0f) {
            float denom = maxP - l1;
            float s = denom > 1e-7f ? ((1.0f - l1) / denom) : 0.0f;
            p = float3(l1) + (p - float3(l1)) * s;
        }
        float3 branch2 = clamp01(p);
        if (s0 >= 0.9999f) return branch2;
        return clamp01(mix(branch1, branch2, s0));
    }

    inline float3 applyHSLTunerLinear(float3 rgb, constant PostUniforms& u, device const float4* hueLUT) {
        float4 mmhg = rgbToMMHG(rgb);
        float mLo = mmhg.x, mHi = mmhg.y, h = mmhg.z, chroma = mmhg.w;
        if (chroma <= 1e-7f) return rgb;

        float vib = u.tone3.y;
        if (vib > 0.0f) {
            float minV = max(0.0f, mLo), maxV = max(0.0f, mHi);
            float diff = maxV - minV;
            if (diff > 1e-7f && maxV > 1e-7f) {
                float sat = diff / maxV;
                float hr = h + 1.0f;
                if (hr >= 6.0f) hr -= 6.0f;
                float skin = min(clamp01(hr), clamp01(1.0f - 4.0f * (hr - 1.5f))) * (1.0f - sat * sat);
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

        if (u.flags4.y != 0 && u.flags2.y != 0) {
            float4 entry = sampleHueLUT(hueLUT, h);
            float lumAdj = entry.z;
            if (lumAdj != 0.0f) {
                float c = clamp01(mHi - mLo);
                c = c * (2.0f - c);
                c = c * (2.0f - c);
                c = c * (2.0f - c);
                float d = c * lumAdj;
                mLo = max(0.0f, mLo * (1.0f + d * max(0.0f, 1.0f - mLo)));
                mHi = max(0.0f, mHi * (1.0f + d * max(0.0f, 1.0f - mHi)));
                mLo = max(0.0f, mLo * (1.0f + d * (1.0f - clamp01(mLo))));
                mHi = max(0.0f, mHi * (1.0f + d * (1.0f - clamp01(mHi))));
            }
            if (entry.y != 0.0f) { applyMMHGSat(mLo, mHi, entry.y); }
            h += entry.x;
        }
        return clamp01(mmhgToRGB(mLo, mHi, h));
    }

    inline float3 applyPostClarityChain(
        float3 inputLin, uint2 gid, constant PostUniforms& u,
        device const float* contrastLUT,
        device const float* parametricLUT,
        device const float* pointCurveLUT,
        device const float4* rgbCurvesLUT,
        device const float4* hueLUT,
        device const float4* gradeLUT
    ) {
        float3 lin = clamp01(inputLin);

        // Stage 9: cr_stage_HSLTuner (Linear ProPhoto, BEFORE Contrast & Curves!)
        if (u.flags4.x != 0) {
            lin = applyHSLTunerLinear(lin, u, hueLUT);
        }

        // Stage 10: Grayscale Mixer
        if (u.flags0.w != 0) {
            float bw = proPhotoY(lin);
            if (u.flags4.z != 0 && u.flags2.y != 0) {
                float4 mmhg = rgbToMMHG(lin);
                if (mmhg.w > 1e-5f) {
                    float gm = sampleHueLUT(hueLUT, mmhg.z).w;
                    if (gm != 0.0f) {
                        float c = clamp01(mmhg.w);
                        c = c * (2.0f - c);
                        c = c * (2.0f - c);
                        c = c * (2.0f - c);
                        bw = clamp01(bw * (1.0f + c * gm * 0.65f * max(0.0f, 1.0f - bw)));
                    }
                }
            }
            lin = float3(clamp01(bw));
        }

        if (u.flags0.z != 0) {
            lin = applyRGBTone(lin, contrastLUT + 4097, 0.0f, false);
        }

        // Stage 11a: Contrast2012 (0x9548bc + 0xf4cec8 in Linear ProPhoto)
        if (u.flags1.y != 0) {
            lin = applyRGBTone(lin, contrastLUT, 0.0f, true);
        }

        if (u.flags1.z != 0) {
            float3 enc = float3(encodePro18(lin.x), encodePro18(lin.y), encodePro18(lin.z));
            enc = applyRGBTone(enc, parametricLUT, 0.0f, false);
            lin = float3(decodePro18(enc.x), decodePro18(enc.y), decodePro18(enc.z));
        }
        // sRGB transfer only. The primaries stay in ProPhoto throughout.
        if (u.flags1.w != 0 || u.flags2.x != 0) {
            float3 enc = encodeSRGB_3(lin);
            if (u.flags1.w != 0) {
                enc = applyRGBTone(enc, pointCurveLUT, u.tone3.x, false);
            }
            if (u.flags2.x != 0) {
                enc = lookupUniform4096_rgb(rgbCurvesLUT, enc);
            }
            lin = float3(decodeSRGB(enc.x), decodeSRGB(enc.y), decodeSRGB(enc.z));
        }

        // Stage 13: Color Grading (cr_stage_SplitTone in Linear ProPhoto)
        if (u.flags2.z != 0) {
            lin = lookup4096_rgb(gradeLUT, lin);
        }

        // Stage 14: Post-Crop Vignette
        if (u.flags5.x != 0) {
            float w = max(1.0f, u.vig1.y), h = max(1.0f, u.vig1.z);
            float uu = (float(gid.x) + 0.5f) / w * 2.0f - 1.0f;
            float vv = (float(gid.y) + 0.5f) / h * 2.0f - 1.0f;
            float aspect = w / h;
            float round = u.vig0.w;
            float ax = round > 0.0f ? (1.0f + round * (aspect > 1.0f ? aspect - 1.0f : 0.0f)) : 1.0f;
            float ay = round > 0.0f ? (1.0f + round * (aspect < 1.0f ? (1.0f / aspect) - 1.0f : 0.0f)) : 1.0f;
            float px = fabs(uu * ax), py = fabs(vv * ay);
            float pExp = round < 0.0f ? (2.0f + (-round) * 4.5f) : 2.0f;
            float dist = pow(pow(max(px, 1e-7f), pExp) + pow(max(py, 1e-7f), pExp), 1.0f / pExp);
            float mid = 0.20f + u.vig0.y * 0.95f;
            float feather = max(0.05f, u.vig0.z * 0.85f);
            float mask = smoothstep_f(mid - feather * 0.5f, mid + feather * 0.5f + 0.35f, dist);
            if (mask > 1e-5f) {
                float strength = mask * u.vig0.x;
                uint style = u.flags3.w;
                if (style == 3) {
                    float3 e = float3(encodePro18(lin.x), encodePro18(lin.y), encodePro18(lin.z));
                    float3 target = float3(strength >= 0.0f ? 1.0f : 0.0f);
                    float3 mixed = clamp01(e + (target - e) * fabs(strength) * 0.85f);
                    lin = float3(decodePro18(mixed.x), decodePro18(mixed.y), decodePro18(mixed.z));
                } else if (style == 2) {
                    lin = clamp01(lin * exp2(strength * 2.2f));
                } else {
                    float yLin = max(0.0f, proPhotoY(lin));
                    float hlProt = strength < 0.0f ? (1.0f - u.vig1.x * smoothstep_f(0.35f, 1.0f, yLin) * 0.75f) : 1.0f;
                    lin = clamp01(lin * exp2(strength * 2.1f * hlProt));
                }
            }
        }
        return clamp01(lin);
    }

    inline float softFloor(float x) {
        if (x >= 0.04f) return x;
        if (x <= -0.20f) return 0.0f;
        float t = (x + 0.20f) * (1.0f / 0.24f);
        return 0.04f * t * t;
    }

    inline float evalGuided(texture2d<float, access::sample> abTex, float guide, uint2 gid, uint2 fullSize) {
        constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) / float2(fullSize);
        float2 ab = abTex.sample(linSamp, uv).xy;
        return ab.x * guide + ab.y;
    }

    // =========================================================================
    // FAST FUSED NON-SPATIAL KERNELS (Single GPU pass, zero scratch textures)
    // =========================================================================

    inline float3 runFusedCore(
        uint2 gid, device const float* inBuf, constant PostUniforms& u,
        device const float* blacksLUT,
        device const float* contrastLUT,
        device const float* parametricLUT,
        device const float* pointCurveLUT,
        device const float4* rgbCurvesLUT,
        device const float4* hueLUT,
        device const float4* gradeLUT
    ) {
        uint idx = (gid.y * u.flags5.z + gid.x) * 3;
        float3 raw = float3(inBuf[idx], inBuf[idx + 1], inBuf[idx + 2]);
        float3 lin = applyWBAndCal(raw, u, contrastLUT);
        lin = applyExposureWhitesBlacks(lin, u, blacksLUT);
        float sat = u.tone3.z;
        if (sat != 0.0f) {
            float y = proPhotoY(lin);
            lin = max(float3(y) + (lin - float3(y)) * max(0.0f, 1.0f + sat), float3(0.0f));
        }
        return applyPostClarityChain(lin, gid, u, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
    }

    kernel void post_fused_romm(
        device const float* inBuf [[buffer(0)]],
        device float* outBuf [[buffer(1)]],
        constant PostUniforms& u [[buffer(2)]],
        device const float* blacksLUT [[buffer(3)]],
        device const float* contrastLUT [[buffer(4)]],
        device const float* parametricLUT [[buffer(5)]],
        device const float* pointCurveLUT [[buffer(6)]],
        device const float4* rgbCurvesLUT [[buffer(7)]],
        device const float4* hueLUT [[buffer(8)]],
        device const float4* gradeLUT [[buffer(9)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.flags5.z || gid.y >= u.flags5.w) return;
        float3 lin = runFusedCore(gid, inBuf, u, blacksLUT, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 enc = clamp01(encodeROMM3(lin));
        uint idx = (gid.y * u.flags5.z + gid.x) * 3;
        outBuf[idx] = enc.x;
        outBuf[idx + 1] = enc.y;
        outBuf[idx + 2] = enc.z;
    }

    kernel void post_fused_p3_8(
        device const float* inBuf [[buffer(0)]],
        device uchar4* outBuf [[buffer(1)]],
        constant PostUniforms& u [[buffer(2)]],
        device const float* blacksLUT [[buffer(3)]],
        device const float* contrastLUT [[buffer(4)]],
        device const float* parametricLUT [[buffer(5)]],
        device const float* pointCurveLUT [[buffer(6)]],
        device const float4* rgbCurvesLUT [[buffer(7)]],
        device const float4* hueLUT [[buffer(8)]],
        device const float4* gradeLUT [[buffer(9)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.flags5.z || gid.y >= u.flags5.w) return;
        float3 lin = runFusedCore(gid, inBuf, u, blacksLUT, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 p3 = encodeSRGB_3(kProPhotoToDisplayP3 * lin);
        uchar3 q = uchar3(clamp01(p3) * 255.0f + 0.5f);
        outBuf[gid.y * u.flags5.z + gid.x] = uchar4(q.z, q.y, q.x, 255);
    }

    kernel void post_fused_surface(
        device const float* inBuf [[buffer(0)]],
        texture2d<float, access::write> display [[texture(6)]],
        constant PostUniforms& u [[buffer(2)]],
        device const float* blacksLUT [[buffer(3)]],
        device const float* contrastLUT [[buffer(4)]],
        device const float* parametricLUT [[buffer(5)]],
        device const float* pointCurveLUT [[buffer(6)]],
        device const float4* rgbCurvesLUT [[buffer(7)]],
        device const float4* hueLUT [[buffer(8)]],
        device const float4* gradeLUT [[buffer(9)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.flags5.z || gid.y >= u.flags5.w) return;
        float3 lin = runFusedCore(gid, inBuf, u, blacksLUT, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 p3 = encodeSRGB_3(kProPhotoToDisplayP3 * lin);
        display.write(float4(clamp01(p3), 1.0f), gid);
    }

    kernel void post_fused_p3_16(
        device const float* inBuf [[buffer(0)]],
        device ushort4* outBuf [[buffer(1)]],
        constant PostUniforms& u [[buffer(2)]],
        device const float* blacksLUT [[buffer(3)]],
        device const float* contrastLUT [[buffer(4)]],
        device const float* parametricLUT [[buffer(5)]],
        device const float* pointCurveLUT [[buffer(6)]],
        device const float4* rgbCurvesLUT [[buffer(7)]],
        device const float4* hueLUT [[buffer(8)]],
        device const float4* gradeLUT [[buffer(9)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.flags5.z || gid.y >= u.flags5.w) return;
        float3 lin = runFusedCore(gid, inBuf, u, blacksLUT, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 p3 = encodeSRGB_3(kProPhotoToDisplayP3 * lin);
        ushort3 q = ushort3(clamp01(p3) * 65535.0f + 0.5f);
        outBuf[gid.y * u.flags5.z + gid.x] = ushort4(q.x, q.y, q.z, 65535);
    }

    // =========================================================================
    // FULL SPATIAL PV15.4 PIPELINE KERNELS
    // =========================================================================

    kernel void post_stage1(
        device const float* inBuf [[buffer(0)]],
        constant PostUniforms& u [[buffer(1)]],
        device const float* contrastLUT [[buffer(2)]],
        texture2d<float, access::write> workTex [[texture(0)]],
        texture2d<float, access::write> guideTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = workTex.get_width(), h = workTex.get_height();
        if (gid.x >= w || gid.y >= h) return;
        uint idx = (gid.y * w + gid.x) * 3;
        float3 raw = float3(inBuf[idx], inBuf[idx + 1], inBuf[idx + 2]);
        float3 lin = applyWBAndCal(raw, u, contrastLUT);
        float g = encodePro18(max(0.0f, rec601Y(lin)));
        workTex.write(float4(lin, 1.0f), gid);
        guideTex.write(float4(g, 0.0f, 0.0f, 1.0f), gid);
    }

    kernel void post_downsample_moments(
        texture2d<float, access::read> guideTex [[texture(0)]],
        texture2d<float, access::read> inputTex [[texture(1)]],
        texture2d<float, access::write> momTex [[texture(2)]],
        constant GuidedUniforms& gu [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint sw = momTex.get_width(), sh = momTex.get_height();
        if (gid.x >= sw || gid.y >= sh) return;
        int s = gu.radius;
        int x0 = int(gid.x) * s;
        int y0 = int(gid.y) * s;
        int x1 = min(gu.width, x0 + s);
        int y1 = min(gu.height, y0 + s);
        float sumG = 0.0f, sumP = 0.0f, cnt = 0.0f;
        for (int y = y0; y < y1; ++y) {
            for (int x = x0; x < x1; ++x) {
                sumG += clamp01(guideTex.read(uint2(x, y)).x);
                sumP += inputTex.read(uint2(x, y)).x;
                cnt += 1.0f;
            }
        }
        float inv = 1.0f / max(1.0f, cnt);
        float g = sumG * inv;
        float p = sumP * inv;
        momTex.write(float4(g, p, g * g, g * p), gid);
    }

    kernel void post_guided_ab(
        texture2d<float, access::read> mean4 [[texture(0)]],
        texture2d<float, access::write> abOut [[texture(1)]],
        constant GuidedUniforms& gu [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= abOut.get_width() || gid.y >= abOut.get_height()) return;
        float4 m = mean4.read(gid);
        float varI = max(0.0f, m.z - m.x * m.x);
        float covIP = m.w - m.x * m.y;
        float a = covIP / (varI + gu.eps);
        float b = m.y - a * m.x;
        abOut.write(float4(a, b, 0.0f, 1.0f), gid);
    }

    kernel void post_dehaze_prep(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::write> outMin [[texture(1)]],
        constant DehazeUniforms& du [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outMin.get_width() || gid.y >= outMin.get_height()) return;
        float3 lin = clamp01(workTex.read(gid).xyz);
        float3 enc = float3(encodePro18(lin.x), encodePro18(lin.y), encodePro18(lin.z));
        float v = du.airlight.w > 0.0f
            ? min(1.0f, min(enc.x / du.airlight.x, min(enc.y / du.airlight.y, enc.z / du.airlight.z)))
            : min(enc.x, min(enc.y, enc.z));
        outMin.write(float4(v, 0.0f, 0.0f, 1.0f), gid);
    }

    kernel void post_dehaze_apply(
        texture2d<float, access::read_write> workTex [[texture(0)]],
        texture2d<float, access::read_write> guideTex [[texture(1)]],
        texture2d<float, access::sample> transAB [[texture(2)]],
        constant DehazeUniforms& du [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint2 sz = uint2(workTex.get_width(), workTex.get_height());
        if (gid.x >= sz.x || gid.y >= sz.y) return;
        float3 lin = workTex.read(gid).xyz;
        float g = guideTex.read(gid).x;
        float dehaze = du.airlight.w;
        float3 air = du.airlight.xyz;
        float3 enc = float3(encodePro18(lin.x), encodePro18(lin.y), encodePro18(lin.z));
        float3 outEnc;
        if (dehaze > 0.0f) {
            float darkSm = clamp01(evalGuided(transAB, g, gid, sz));
            float t = clamp(1.0f - 0.78f * dehaze * darkSm, du.params.x, 1.0f);
            float3 rec = (enc - air * (1.0f - t)) / t;
            outEnc = float3(softFloor(rec.x), softFloor(rec.y), softFloor(rec.z));
        } else {
            float dSm = clamp01(evalGuided(transAB, g, gid, sz));
            float veil = min(0.85f, du.params.y * (0.65f + 0.35f * dSm));
            float3 fog = air * 0.55f + float3(0.90f) * 0.45f;
            outEnc = enc * (1.0f - veil) + fog * veil;
        }
        float3 outLin = float3(decodePro18(outEnc.x), decodePro18(outEnc.y), decodePro18(outEnc.z));
        workTex.write(float4(outLin, 1.0f), gid);
        guideTex.write(float4(encodePro18(max(0.0f, rec601Y(outLin))), 0.0f, 0.0f, 1.0f), gid);
    }

    inline float evalJointBilateralDelta(
        texture2d<float, access::read> toneMapTex,
        float logL,
        uint2 gid,
        uint2 fullSize,
        float invRangeSigma2
    ) {
        int tw = int(toneMapTex.get_width());
        int th = int(toneMapTex.get_height());
        if (tw == 1 && th == 1) return toneMapTex.read(uint2(0, 0)).x;
        float fx = (float(gid.x) + 0.5f) * float(tw) / float(max(1u, fullSize.x)) - 0.5f;
        float fy = (float(gid.y) + 0.5f) * float(th) / float(max(1u, fullSize.y)) - 0.5f;
        int x0 = clamp(int(floor(fx)), 0, tw - 1);
        int y0 = clamp(int(floor(fy)), 0, th - 1);
        int x1 = min(tw - 1, x0 + 1);
        int y1 = min(th - 1, y0 + 1);
        float tx = clamp(fx - float(x0), 0.0f, 1.0f);
        float ty = clamp(fy - float(y0), 0.0f, 1.0f);

        float2 s00 = toneMapTex.read(uint2(x0, y0)).xy;
        float2 s10 = toneMapTex.read(uint2(x1, y0)).xy;
        float2 s01 = toneMapTex.read(uint2(x0, y1)).xy;
        float2 s11 = toneMapTex.read(uint2(x1, y1)).xy;

        float d00 = logL - s00.y;
        float d10 = logL - s10.y;
        float d01 = logL - s01.y;
        float d11 = logL - s11.y;

        float w00 = (1.0f - tx) * (1.0f - ty) * exp(-d00 * d00 * invRangeSigma2);
        float w10 = tx * (1.0f - ty) * exp(-d10 * d10 * invRangeSigma2);
        float w01 = (1.0f - tx) * ty * exp(-d01 * d01 * invRangeSigma2);
        float w11 = tx * ty * exp(-d11 * d11 * invRangeSigma2);
        float wSum = w00 + w10 + w01 + w11;
        if (wSum > 1e-7f) {
            return (w00 * s00.x + w10 * s10.x + w01 * s01.x + w11 * s11.x) / wSum;
        }
        float top = mix(s00.x, s10.x, tx);
        float bot = mix(s01.x, s11.x, tx);
        return mix(top, bot, ty);
    }

    kernel void post_tone_exposure(
        texture2d<float, access::read_write> workTex [[texture(0)]],
        texture2d<float, access::read_write> guideTex [[texture(1)]],
        texture2d<float, access::read> toneMapTex [[texture(2)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* blacksLUT [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint2 sz = uint2(workTex.get_width(), workTex.get_height());
        if (gid.x >= sz.x || gid.y >= sz.y) return;

        float3 lin = max(workTex.read(gid).xyz, float3(0.0f));

        // Stage 4: Exact CameraRaw PV15.4 `cr_stage_tone_map` (`0x945ea8` + `0xf42850`/`0xf430c0`)
        if (u.flags2.w != 0) {
            float l = max(0.0f, rec601Y(lin));
            const float minL = u.tm2.z;
            if (l > minL) {
                float eps = u.tm0.x;
                float logEps = u.tm0.y;
                float invRangeSig2 = u.tm0.z;
                float mid = u.tm0.w;
                float logL = log2(l + eps);
                float s11 = evalJointBilateralDelta(toneMapTex, logL, gid, sz, invRangeSig2);

                float t = clamp01(logL <= mid
                    ? (u.tm1.x * logL + u.tm1.y)
                    : (u.tm1.z * logL + u.tm1.w));
                float omt = 1.0f - t;
                float omt2 = omt * omt; float omt4 = omt2 * omt2; float omt8 = omt4 * omt4;
                float t2 = t * t; float t4 = t2 * t2; float t8 = t4 * t4;

                float shadows = u.tone1.x;
                float highlights = u.tone0.w;
                float midShift = u.tm2.x;
                float rangeW = u.tm2.y;

                float sFall = shadows > 0.0f ? (0.5f + 0.5f * (1.0f - omt8)) : 1.0f;
                float hFall = (highlights < 0.0f && rangeW > 0.0f)
                    ? (1.0f + rangeW * ((0.5f + 0.5f * (1.0f - t8)) - 1.0f))
                    : 1.0f;
                float denom = max(max(fabs(shadows), fabs(highlights)), minL);
                float mixShift = ((shadows + highlights) / denom) * midShift;
                float hiDelta = (min(s11, 0.0f) * clamp(-highlights, -1.0f, 1.0f) + fabs(highlights) * t * mixShift) * hFall;
                float shDelta = (max(s11, 0.0f) * clamp(shadows, -1.0f, 1.0f) + fabs(shadows) * omt * mixShift) * sFall;
                float delta = shDelta + hiDelta;

                // Exact 0xf43680..0xf436dc soft black/white endpoint protection
                if (delta > 0.0f && logL > -2.0f * delta) {
                    float uW = clamp01((logL + 2.0f * delta) / max(2.0f * delta, 1e-7f));
                    delta *= (1.0f - uW * uW);
                } else if (delta < 0.0f && logL < logEps - 2.0f * delta) {
                    float uB = clamp01((logL - (logEps - 2.0f * delta)) / (2.0f * delta));
                    delta *= (1.0f - uB * uB);
                }

                float outLog = clamp(logL + delta, -120.0f, 120.0f);
                float lNew = max(0.0f, exp2(outLog) - eps);
                lin = max(lin * (lNew / max(l, minL)), float3(0.0f));
            }
        }

        // Stage 5: Exposure2012 + Whites2012 + Blacks2012
        lin = applyExposureWhitesBlacks(lin, u, blacksLUT);
        workTex.write(float4(lin, 1.0f), gid);
        if (u.flags5.y != 0) {
            guideTex.write(float4(encodePro18(max(0.0f, rec601Y(lin))), 0.0f, 0.0f, 1.0f), gid);
        }
    }

    inline float3 runFinishCore(
        uint2 gid,
        texture2d<float, access::read> workTex,
        texture2d<float, access::read> guideTex,
        texture2d<float, access::read> texMedTex,
        texture2d<float, access::read> texFineTex,
        texture2d<float, access::sample> clarAB,
        texture2d<float, access::read> sharpBlurTex,
        constant PostUniforms& u,
        device const float* contrastLUT,
        device const float* parametricLUT,
        device const float* pointCurveLUT,
        device const float4* rgbCurvesLUT,
        device const float4* hueLUT,
        device const float4* gradeLUT
    ) {
        uint2 sz = uint2(workTex.get_width(), workTex.get_height());
        float3 lin = workTex.read(gid).xyz;
        float g = guideTex.read(gid).x;

        float dG = 0.0f;
        float clarSoft = 0.0f;

        if (u.flags3.x != 0) {
            float med = texMedTex.read(gid).x;
            float band = u.flags4.w != 0
                ? (0.65f * (g - med) + 0.35f * (texFineTex.read(gid).x - med))
                : (g - med);
            float soft = band / (1.0f + 4.0f * fabs(band));
            float edgeGuard = smoothstep_f(0.0f, 0.06f, g) * (1.0f - smoothstep_f(0.94f, 1.0f, g));
            dG += u.tone2.x * 0.90f * soft * (0.20f + 0.80f * edgeGuard);
        }
        if (u.flags3.z != 0) {
            float detail = g - sharpBlurTex.read(gid).x;
            float mask = u.tone2.w;
            float edgeW = mask > 1e-4f ? smoothstep_f(mask * 0.02f, mask * 0.12f + 0.01f, fabs(detail)) : 1.0f;
            dG += u.tone2.z * 0.75f * detail * edgeW;
        }
        if (u.flags3.y != 0) {
            float gBase = evalGuided(clarAB, g, gid, sz);
            float detail = g - gBase;
            clarSoft = detail / (1.0f + 2.5f * fabs(detail));
            float midMask = 4.0f * g * (1.0f - g);
            dG += u.tone2.y * 0.78f * clarSoft * (0.25f + 0.75f * midMask);
        }

        if (dG != 0.0f) {
            float gNew = clamp01(g + dG);
            float yOld = decodePro18(g);
            float yNew = decodePro18(gNew);
            if (yOld > 1e-6f) {
                lin = clamp01(lin * clamp(yNew / yOld, 0.1f, 4.0f));
            } else {
                lin = clamp01(lin + float3(yNew));
            }
            if (u.flags3.y != 0) {
                float satBoost = 1.0f + 0.14f * u.tone2.y * clarSoft;
                float yPost = proPhotoY(lin);
                lin = clamp01(float3(yPost) + (lin - float3(yPost)) * satBoost);
            }
        }

        // Stage 7b: Exact Global Saturation (`0x3af3c0` in Linear ProPhoto)
        float sat = u.tone3.z;
        if (sat != 0.0f) {
            float y = proPhotoY(lin);
            lin = max(float3(y) + (lin - float3(y)) * max(0.0f, 1.0f + sat), float3(0.0f));
        }

        return applyPostClarityChain(lin, gid, u, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
    }

    kernel void post_finish_romm(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> guideTex [[texture(1)]],
        texture2d<float, access::read> texMedTex [[texture(2)]],
        texture2d<float, access::read> texFineTex [[texture(3)]],
        texture2d<float, access::sample> clarAB [[texture(4)]],
        texture2d<float, access::read> sharpBlurTex [[texture(5)]],
        device float* outBuf [[buffer(0)]],
        constant PostUniforms& u [[buffer(1)]],
        device const float* contrastLUT [[buffer(2)]],
        device const float* parametricLUT [[buffer(3)]],
        device const float* pointCurveLUT [[buffer(4)]],
        device const float4* rgbCurvesLUT [[buffer(5)]],
        device const float4* hueLUT [[buffer(6)]],
        device const float4* gradeLUT [[buffer(7)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = workTex.get_width(), h = workTex.get_height();
        if (gid.x >= w || gid.y >= h) return;
        float3 lin = runFinishCore(gid, workTex, guideTex, texMedTex, texFineTex, clarAB, sharpBlurTex,
                                   u, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 enc = clamp01(encodeROMM3(lin));
        uint idx = (gid.y * w + gid.x) * 3;
        outBuf[idx] = enc.x;
        outBuf[idx + 1] = enc.y;
        outBuf[idx + 2] = enc.z;
    }

    kernel void post_finish_p3_8(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> guideTex [[texture(1)]],
        texture2d<float, access::read> texMedTex [[texture(2)]],
        texture2d<float, access::read> texFineTex [[texture(3)]],
        texture2d<float, access::sample> clarAB [[texture(4)]],
        texture2d<float, access::read> sharpBlurTex [[texture(5)]],
        device uchar4* outBuf [[buffer(0)]],
        constant PostUniforms& u [[buffer(1)]],
        device const float* contrastLUT [[buffer(2)]],
        device const float* parametricLUT [[buffer(3)]],
        device const float* pointCurveLUT [[buffer(4)]],
        device const float4* rgbCurvesLUT [[buffer(5)]],
        device const float4* hueLUT [[buffer(6)]],
        device const float4* gradeLUT [[buffer(7)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = workTex.get_width(), h = workTex.get_height();
        if (gid.x >= w || gid.y >= h) return;
        float3 lin = runFinishCore(gid, workTex, guideTex, texMedTex, texFineTex, clarAB, sharpBlurTex,
                                   u, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 p3 = encodeSRGB_3(kProPhotoToDisplayP3 * lin);
        uchar3 q = uchar3(clamp01(p3) * 255.0f + 0.5f);
        outBuf[gid.y * w + gid.x] = uchar4(q.z, q.y, q.x, 255);
    }

    kernel void post_finish_surface(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> guideTex [[texture(1)]],
        texture2d<float, access::read> texMedTex [[texture(2)]],
        texture2d<float, access::read> texFineTex [[texture(3)]],
        texture2d<float, access::sample> clarAB [[texture(4)]],
        texture2d<float, access::read> sharpBlurTex [[texture(5)]],
        texture2d<float, access::write> display [[texture(6)]],
        constant PostUniforms& u [[buffer(1)]],
        device const float* contrastLUT [[buffer(2)]],
        device const float* parametricLUT [[buffer(3)]],
        device const float* pointCurveLUT [[buffer(4)]],
        device const float4* rgbCurvesLUT [[buffer(5)]],
        device const float4* hueLUT [[buffer(6)]],
        device const float4* gradeLUT [[buffer(7)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = workTex.get_width(), h = workTex.get_height();
        if (gid.x >= w || gid.y >= h) return;
        float3 lin = runFinishCore(gid, workTex, guideTex, texMedTex, texFineTex, clarAB, sharpBlurTex,
                                   u, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 p3 = encodeSRGB_3(kProPhotoToDisplayP3 * lin);
        display.write(float4(clamp01(p3), 1.0f), gid);
    }

    kernel void post_finish_p3_16(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> guideTex [[texture(1)]],
        texture2d<float, access::read> texMedTex [[texture(2)]],
        texture2d<float, access::read> texFineTex [[texture(3)]],
        texture2d<float, access::sample> clarAB [[texture(4)]],
        texture2d<float, access::read> sharpBlurTex [[texture(5)]],
        device ushort4* outBuf [[buffer(0)]],
        constant PostUniforms& u [[buffer(1)]],
        device const float* contrastLUT [[buffer(2)]],
        device const float* parametricLUT [[buffer(3)]],
        device const float* pointCurveLUT [[buffer(4)]],
        device const float4* rgbCurvesLUT [[buffer(5)]],
        device const float4* hueLUT [[buffer(6)]],
        device const float4* gradeLUT [[buffer(7)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = workTex.get_width(), h = workTex.get_height();
        if (gid.x >= w || gid.y >= h) return;
        float3 lin = runFinishCore(gid, workTex, guideTex, texMedTex, texFineTex, clarAB, sharpBlurTex,
                                   u, contrastLUT, parametricLUT, pointCurveLUT, rgbCurvesLUT, hueLUT, gradeLUT);
        float3 p3 = encodeSRGB_3(kProPhotoToDisplayP3 * lin);
        ushort3 q = ushort3(clamp01(p3) * 65535.0f + 0.5f);
        outBuf[gid.y * w + gid.x] = ushort4(q.x, q.y, q.z, 65535);
    }

    // =========================================================================
    // SINGLE-PASS DUAL-OUTPUT CLIPPING OVERLAYS (Zero CGContext.draw)
    // =========================================================================

    kernel void clip_overlay_both_bgra8(
        device const uchar4* src [[buffer(0)]],
        device uchar4* dstShadow [[buffer(1)]],
        device uchar4* dstHighlight [[buffer(2)]],
        constant uint4& params [[buffer(3)]], // (width, height, srcStridePixels, 0)
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= params.x || gid.y >= params.y) return;
        uchar4 bgra = src[gid.y * params.z + gid.x];
        uint outIdx = gid.y * params.x + gid.x;
        // Premultiplied BGRA8: shadow = crisp blue (#2E7BFF @ 88%), highlight = crisp red (#FF3326 @ 88%)
        bool shClip = (bgra.x <= 1) && (bgra.y <= 1) && (bgra.z <= 1);
        bool hiClip = (bgra.x >= 254) && (bgra.y >= 254) && (bgra.z >= 254);
        dstShadow[outIdx] = shClip ? uchar4(225, 108, 41, 225) : uchar4(0, 0, 0, 0);
        dstHighlight[outIdx] = hiClip ? uchar4(34, 45, 225, 225) : uchar4(0, 0, 0, 0);
    }

    kernel void clip_overlay_both_rgba16(
        device const ushort4* src [[buffer(0)]],
        device uchar4* dstShadow [[buffer(1)]],
        device uchar4* dstHighlight [[buffer(2)]],
        constant uint4& params [[buffer(3)]], // (width, height, srcStridePixels, 0)
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= params.x || gid.y >= params.y) return;
        ushort4 rgba = src[gid.y * params.z + gid.x];
        uint outIdx = gid.y * params.x + gid.x;
        // Threshold matches 8-bit 1/255 (~257) and 254/255 (~65278)
        bool shClip = (rgba.x <= 257) && (rgba.y <= 257) && (rgba.z <= 257);
        bool hiClip = (rgba.x >= 65278) && (rgba.y >= 65278) && (rgba.z >= 65278);
        dstShadow[outIdx] = shClip ? uchar4(225, 108, 41, 225) : uchar4(0, 0, 0, 0);
        dstHighlight[outIdx] = hiClip ? uchar4(34, 45, 225, 225) : uchar4(0, 0, 0, 0);
    }
    """
}
