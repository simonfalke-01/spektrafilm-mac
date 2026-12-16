import CoreGraphics
import Foundation
import Metal
import simd
import SpektraEngine

/// Native Apple Silicon Metal GPU compute engine for Lightroom Classic PV2012 / PV6 Post-Develop.
/// Runs the entire spatial, tonal, curve, HSL, color-grading, calibration, vignette, and
/// ProPhoto-to-Display-P3 conversion pipeline in GPU VRAM with cached input textures.
final class NativePostDevelopMetal: @unchecked Sendable {
    static let shared: NativePostDevelopMetal? = NativePostDevelopMetal()

    private let lock = NSLock()
    private let device: MTLDevice
    private let queue: MTLCommandQueue

    private let pStage1: MTLComputePipelineState
    private let pDownsample: MTLComputePipelineState
    private let pBoxH4: MTLComputePipelineState
    private let pBoxV4: MTLComputePipelineState
    private let pGuidedAB: MTLComputePipelineState
    private let pBoxH2: MTLComputePipelineState
    private let pBoxV2: MTLComputePipelineState
    private let pBoxH1: MTLComputePipelineState
    private let pBoxV1: MTLComputePipelineState
    private let pMinH: MTLComputePipelineState
    private let pMinV: MTLComputePipelineState
    private let pDehazePrep: MTLComputePipelineState
    private let pDehazeApply: MTLComputePipelineState
    private let pBasicTone: MTLComputePipelineState
    private let pFinishROMM: MTLComputePipelineState
    private let pFinishP3_8: MTLComputePipelineState
    private let pFinishP3_16: MTLComputePipelineState

    // 2-slot VRAM input texture cache (live proxy + full-res) keyed by content identity.
    private struct CachedInput {
        let cacheKey: Int
        let width: Int
        let height: Int
        let texture: MTLTexture
    }
    private var inputCache: [CachedInput] = []

    // Scratch textures reused across frames when dimensions match (zero per-frame allocation!).
    private var scratchW = 0
    private var scratchH = 0
    private var workTex: MTLTexture?
    private var lumTex: MTLTexture?
    private var auxA: MTLTexture?
    private var auxB: MTLTexture?
    private var texMedTex: MTLTexture?
    private var texFineTex: MTLTexture?
    private var sharpBlurTex: MTLTexture?
    private var outROMMTex: MTLTexture?
    private var outP3_8Tex: MTLTexture?
    private var outP3_16Tex: MTLTexture?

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
        // vig1: (highlights, width, height, 0)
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
              let pBoxH4 = pipe("post_box_h_f4"),
              let pBoxV4 = pipe("post_box_v_f4"),
              let pGuidedAB = pipe("post_guided_ab"),
              let pBoxH2 = pipe("post_box_h_f2"),
              let pBoxV2 = pipe("post_box_v_f2"),
              let pBoxH1 = pipe("post_box_h_f1"),
              let pBoxV1 = pipe("post_box_v_f1"),
              let pMinH = pipe("post_min_h"),
              let pMinV = pipe("post_min_v"),
              let pDehazePrep = pipe("post_dehaze_prep"),
              let pDehazeApply = pipe("post_dehaze_apply"),
              let pBasicTone = pipe("post_basic_tone"),
              let pFinishROMM = pipe("post_finish_romm"),
              let pFinishP3_8 = pipe("post_finish_p3_8"),
              let pFinishP3_16 = pipe("post_finish_p3_16"),
              let blacksBuf = device.makeBuffer(length: 1025 * MemoryLayout<Float>.stride, options: .storageModeShared),
              let contrastBuf = device.makeBuffer(length: 1025 * MemoryLayout<Float>.stride, options: .storageModeShared),
              let masterCurveBuf = device.makeBuffer(length: 1025 * MemoryLayout<Float>.stride, options: .storageModeShared),
              let rgbCurvesBuf = device.makeBuffer(length: 256 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let hueMixerBuf = device.makeBuffer(length: 512 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let colorGradeBuf = device.makeBuffer(length: 256 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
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
        self.pBoxH4 = pBoxH4
        self.pBoxV4 = pBoxV4
        self.pGuidedAB = pGuidedAB
        self.pBoxH2 = pBoxH2
        self.pBoxV2 = pBoxV2
        self.pBoxH1 = pBoxH1
        self.pBoxV1 = pBoxV1
        self.pMinH = pMinH
        self.pMinV = pMinV
        self.pDehazePrep = pDehazePrep
        self.pDehazeApply = pDehazeApply
        self.pBasicTone = pBasicTone
        self.pFinishROMM = pFinishROMM
        self.pFinishP3_8 = pFinishP3_8
        self.pFinishP3_16 = pFinishP3_16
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
        guard let inTex = uploadOrCached(image, cacheKey: cacheKey),
              ensureScratch(width: width, height: height) else { return nil }

        let targetTex = bits == 16 ? outP3_16Tex : outP3_8Tex
        let finishPipe = bits == 16 ? pFinishP3_16 : pFinishP3_8
        guard let outTex = targetTex else { return nil }

        guard encodePipeline(input: inTex, output: outTex, finishPipe: finishPipe,
                             width: width, height: height, params: params, frameLUTs: frameLUTs)
        else { return nil }

        let space = ColorSpaceOption.displayP3.space
        if bits == 16 {
            let bpr = width * 8
            var data = Data(count: bpr * height)
            data.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                outTex.getBytes(base, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                           bytesPerRow: bpr, space: space, bitmapInfo: bitmapInfo,
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        } else {
            let bpr = width * 4
            var data = Data(count: bpr * height)
            data.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                outTex.getBytes(base, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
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
        guard let inTex = uploadOrCached(image, cacheKey: cacheKey),
              ensureScratch(width: width, height: height),
              let outTex = outROMMTex else { return nil }

        guard encodePipeline(input: inTex, output: outTex, finishPipe: pFinishROMM,
                             width: width, height: height, params: params, frameLUTs: frameLUTs)
        else { return nil }

        let pixelCount = width * height
        var rgba = [Float](repeating: 0, count: pixelCount * 4)
        rgba.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            outTex.getBytes(base, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        var rgb = [Float](repeating: 0, count: pixelCount * 3)
        for i in 0..<pixelCount {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return RGBImage(width: width, height: height, pixels: rgb)
    }

    // MARK: - Internal GPU Execution

    private func uploadOrCached(_ image: RGBImage, cacheKey: Int) -> MTLTexture? {
        if cacheKey != 0, let hit = inputCache.first(where: { $0.cacheKey == cacheKey && $0.width == image.width && $0.height == image.height }) {
            return hit.texture
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float, width: image.width, height: image.height, mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let count = image.width * image.height
        var rgba = [Float](repeating: 1, count: count * 4)
        image.pixels.withUnsafeBufferPointer { src in
            rgba.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for i in 0..<count {
                    d[i * 4] = s[i * 3]
                    d[i * 4 + 1] = s[i * 3 + 1]
                    d[i * 4 + 2] = s[i * 3 + 2]
                }
            }
        }
        rgba.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, image.width, image.height),
                        mipmapLevel: 0, withBytes: base, bytesPerRow: image.width * 16)
        }
        if cacheKey != 0 {
            inputCache.removeAll { $0.cacheKey == cacheKey }
            if inputCache.count >= 3 { inputCache.removeFirst() }
            inputCache.append(CachedInput(cacheKey: cacheKey, width: image.width, height: image.height, texture: tex))
        }
        return tex
    }

    private func makeTex(_ format: MTLPixelFormat, width: Int, height: Int, shared: Bool = false) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, width), height: max(1, height), mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = shared ? .shared : .private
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
        outROMMTex = makeTex(.rgba32Float, width: width, height: height, shared: true)
        outP3_8Tex = makeTex(.bgra8Unorm, width: width, height: height, shared: true)
        outP3_16Tex = makeTex(.rgba16Unorm, width: width, height: height, shared: true)
        scratchW = width
        scratchH = height
        return workTex != nil && lumTex != nil && outROMMTex != nil && outP3_8Tex != nil && outP3_16Tex != nil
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

    /// Runs a fast subsampled GPU guided filter returning an `rg32Float` `(a, b)` coefficient texture.
    private func runGuidedFilter(
        cmd: MTLCommandBuffer,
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

        guard let mom = makeTex(.rgba32Float, width: sw, height: sh),
              let tmp4 = makeTex(.rgba32Float, width: sw, height: sh),
              let mean4 = makeTex(.rgba32Float, width: sw, height: sh),
              let abRaw = makeTex(.rg32Float, width: sw, height: sh),
              let tmp2 = makeTex(.rg32Float, width: sw, height: sh),
              let abSmooth = makeTex(.rg32Float, width: sw, height: sh),
              let enc = cmd.makeComputeCommandEncoder() else { return nil }

        var u = GuidedUniforms(radius: Int32(s), eps: eps, width: Int32(fullW), height: Int32(fullH))
        enc.setTexture(guide, index: 0)
        enc.setTexture(input, index: 1)
        enc.setTexture(mom, index: 2)
        enc.setBytes(&u, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pDownsample, width: sw, height: sh)

        var ub = GuidedUniforms(radius: Int32(rSub), eps: eps, width: Int32(sw), height: Int32(sh))
        enc.setTexture(mom, index: 0)
        enc.setTexture(tmp4, index: 1)
        enc.setBytes(&ub, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pBoxH4, width: sw, height: sh)

        enc.setTexture(tmp4, index: 0)
        enc.setTexture(mean4, index: 1)
        enc.setBytes(&ub, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pBoxV4, width: sw, height: sh)

        enc.setTexture(mean4, index: 0)
        enc.setTexture(abRaw, index: 1)
        enc.setBytes(&ub, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pGuidedAB, width: sw, height: sh)

        enc.setTexture(abRaw, index: 0)
        enc.setTexture(tmp2, index: 1)
        enc.setBytes(&ub, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pBoxH2, width: sw, height: sh)

        enc.setTexture(tmp2, index: 0)
        enc.setTexture(abSmooth, index: 1)
        enc.setBytes(&ub, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pBoxV2, width: sw, height: sh)

        enc.endEncoding()
        return abSmooth
    }

    private func runBoxBlur1(
        cmd: MTLCommandBuffer, src: MTLTexture, tmp: MTLTexture, dst: MTLTexture,
        width: Int, height: Int, radius: Int
    ) {
        guard let enc = cmd.makeComputeCommandEncoder() else { return }
        var u = GuidedUniforms(radius: Int32(max(1, radius)), eps: 0, width: Int32(width), height: Int32(height))
        enc.setTexture(src, index: 0)
        enc.setTexture(tmp, index: 1)
        enc.setBytes(&u, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pBoxH1, width: width, height: height)

        enc.setTexture(tmp, index: 0)
        enc.setTexture(dst, index: 1)
        enc.setBytes(&u, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
        dispatch(enc, pBoxV1, width: width, height: height)
        enc.endEncoding()
    }

    private func encodePipeline(
        input: MTLTexture,
        output: MTLTexture,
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
            vig1: SIMD4(params.vignetteHighlights, Float(width), Float(height), 0)
        )

        // Stage 1: ROMM -> Linear -> WB -> Calibration -> Exposure -> MelissaRGB + Lum + minChan
        guard let enc1 = cmd.makeComputeCommandEncoder() else { return false }
        enc1.setTexture(input, index: 0)
        enc1.setTexture(workTex, index: 1)
        enc1.setTexture(lumTex, index: 2)
        enc1.setTexture(auxA, index: 3)
        enc1.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 0)
        dispatch(enc1, pStage1, width: width, height: height)
        enc1.endEncoding()

        // Stage 2: GPU Dark Channel Prior Dehaze (when active)
        if params.dehaze != 0 {
            let minDim = min(width, height)
            let patchR = max(1, minDim / 96)
            if let enc = cmd.makeComputeCommandEncoder() {
                var uMin = GuidedUniforms(radius: Int32(patchR), eps: 0, width: Int32(width), height: Int32(height))
                enc.setTexture(auxA, index: 0)
                enc.setTexture(auxB, index: 1)
                enc.setBytes(&uMin, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
                dispatch(enc, pMinH, width: width, height: height)
                enc.setTexture(auxB, index: 0)
                enc.setTexture(auxA, index: 1)
                enc.setBytes(&uMin, length: MemoryLayout<GuidedUniforms>.stride, index: 0)
                dispatch(enc, pMinV, width: width, height: height)
                // Compute raw transmission (positive dehaze) or dark channel veil (negative dehaze)
                var du = DehazeUniforms(
                    airlight: SIMD4(0.92, 0.92, 0.92, params.dehaze),
                    params: SIMD4(0.20 + 0.14 * (1 - abs(params.dehaze)), abs(params.dehaze) * 0.62, Float(width), Float(height))
                )
                enc.setTexture(auxA, index: 0)
                enc.setTexture(auxB, index: 1)
                enc.setBytes(&du, length: MemoryLayout<DehazeUniforms>.stride, index: 0)
                dispatch(enc, pDehazePrep, width: width, height: height)
                enc.endEncoding()
            }
            let guideR = max(2, minDim / 24)
            let guideSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            if let dGuide = runGuidedFilter(cmd: cmd, guide: lumTex, input: auxB, fullW: width, fullH: height,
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

        // Stage 3: GPU Multi-Scale Guided Filter Highlights & Shadows + Whites + Blacks + Contrast
        var hsCoarse: MTLTexture = dummyRG
        var hsMid: MTLTexture = dummyRG
        if hasHS {
            let minDim = min(width, height)
            let coarseR = max(3, minDim / 20)
            let midR = max(2, minDim / 64)
            let coarseSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            let midSub = minDim >= 16 ? 2 : 1
            if let c = runGuidedFilter(cmd: cmd, guide: lumTex, input: lumTex, fullW: width, fullH: height,
                                       radius: coarseR, eps: 0.020, subsample: coarseSub) { hsCoarse = c }
            if let m = runGuidedFilter(cmd: cmd, guide: lumTex, input: lumTex, fullW: width, fullH: height,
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

        // Stage 4: GPU Bandpass Texture, Guided Clarity, and Edge-Masked Sharpening
        if hasTex {
            let maxDim = max(width, height)
            let medR = max(1, Int((Float(maxDim) / 300.0).rounded()))
            runBoxBlur1(cmd: cmd, src: lumTex, tmp: auxA, dst: auxB, width: width, height: height, radius: medR)
            runBoxBlur1(cmd: cmd, src: auxB, tmp: auxA, dst: texMedTex, width: width, height: height, radius: medR)
            if min(width, height) >= 8 {
                runBoxBlur1(cmd: cmd, src: lumTex, tmp: auxA, dst: texFineTex, width: width, height: height, radius: 1)
            }
        }

        var clarGuide: MTLTexture = dummyRG
        if hasClar {
            let minDim = min(width, height)
            let clarR = max(2, minDim / 36)
            let clarSub = minDim >= 32 ? 4 : (minDim >= 8 ? 2 : 1)
            if let g = runGuidedFilter(cmd: cmd, guide: lumTex, input: lumTex, fullW: width, fullH: height,
                                       radius: clarR, eps: 0.025, subsample: clarSub) { clarGuide = g }
        }

        if hasSharp {
            let sr = max(1, Int(params.sharpenRadius.rounded()))
            runBoxBlur1(cmd: cmd, src: lumTex, tmp: auxA, dst: sharpBlurTex, width: width, height: height, radius: sr)
        }

        // Stage 5: Fused Finishing (Presence + Curves + HSL + Vibrance/Sat + Color Grading + Vignette + Output Encode)
        guard let encFin = cmd.makeComputeCommandEncoder() else { return false }
        encFin.setTexture(workTex, index: 0)
        encFin.setTexture(lumTex, index: 1)
        encFin.setTexture(hasTex ? texMedTex : dummyR, index: 2)
        encFin.setTexture(hasTex ? texFineTex : dummyR, index: 3)
        encFin.setTexture(clarGuide, index: 4)
        encFin.setTexture(hasSharp ? sharpBlurTex : dummyR, index: 5)
        encFin.setTexture(output, index: 6)
        encFin.setBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 0)
        encFin.setBuffer(masterCurveBuf, offset: 0, index: 1)
        encFin.setBuffer(rgbCurvesBuf, offset: 0, index: 2)
        encFin.setBuffer(hueMixerBuf, offset: 0, index: 3)
        encFin.setBuffer(colorGradeBuf, offset: 0, index: 4)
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
        float4 vig1;  // highlights, width, height, 0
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
        float f = sector - float(idx);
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
        float weight = pow(1.0f - l, 2.4f);
        return pow(l, 1.0f - 0.55f * shadows * weight);
    }

    inline float mapHighlightsBase(float l, float highlights) {
        if (highlights == 0.0f || l <= 0.0f) return max(0.0f, l);
        if (highlights < 0.0f) {
            float g = l <= 1.0f ? pow(l, 2.2f) * (1.45f - 0.45f * l) : (1.0f + 1.15f * (l - 1.0f));
            return max(0.0f, l + highlights * 0.26f * g);
        } else {
            if (l >= 1.0f) return l;
            return l + highlights * 0.24f * l * l * (1.0f - l) * 3.8f;
        }
    }

    inline float whitesCurve(float x, float whites) {
        if (x <= 0.0f) return 0.0f;
        float u = min(x, 1.0f);
        float w = 0.25f + 0.75f * (u * u * (3.0f - 2.0f * u));
        if (whites >= 0.0f) {
            float sc = 1.0f / (1.0f - 0.28f * whites);
            return x * (1.0f + (sc - 1.0f) * w);
        } else {
            return x * (1.0f + 0.24f * whites * w);
        }
    }

    inline float softFloor(float x) {
        if (x >= 0.04f) return x;
        if (x <= -0.20f) return 0.0f;
        float t = (x + 0.20f) * (1.0f / 0.24f);
        return 0.04f * t * t;
    }

    // MARK: - Stage 1: ROMM -> Linear (WB + Calibration + Exposure) -> MelissaRGB + Lum

    kernel void post_stage1(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> workTex [[texture(1)]],
        texture2d<float, access::write> lumTex [[texture(2)]],
        texture2d<float, access::write> minTex [[texture(3)]],
        constant PostUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= inTex.get_width() || gid.y >= inTex.get_height()) return;
        float3 raw = clamp(inTex.read(gid).rgb, 0.0f, 1.0f);
        float3 lin = decodeROMM(raw);
        if (u.flags0.x != 0) {
            lin = max(float3(dot(u.wbRow0.xyz, lin), dot(u.wbRow1.xyz, lin), dot(u.wbRow2.xyz, lin)), 0.0f);
        }
        if (u.flags0.y != 0) {
            lin = max(float3(dot(u.calRow0.xyz, lin), dot(u.calRow1.xyz, lin), dot(u.calRow2.xyz, lin)), 0.0f);
            float st = u.tone0.y;
            if (abs(st) > 1e-5f) {
                float y = clamp(proPhotoLight(lin), 0.0f, 1.0f);
                float w = (1.0f - y) * (1.0f - y) * st * 0.08f;
                lin = max(float3(lin.x * (1.0f + w * 0.5f), lin.y * (1.0f - w), lin.z * (1.0f + w * 0.5f)), 0.0f);
            }
        }
        if (u.flags0.z != 0) {
            lin *= u.tone0.x;
        }
        float3 mel = encodeMelissa(lin);
        float lum = encodeMelissa1(max(0.0f, proPhotoLight(lin)));
        workTex.write(float4(mel, 1.0f), gid);
        lumTex.write(float4(lum, 0.0f, 0.0f, 1.0f), gid);
        minTex.write(float4(min(clamp(mel.x, 0.0f, 1.0f), min(clamp(mel.y, 0.0f, 1.0f), clamp(mel.z, 0.0f, 1.0f))), 0.0f, 0.0f, 1.0f), gid);
    }

    // MARK: - Guided Filter & Box Blur Helpers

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
        float sumI = 0.0f, sumP = 0.0f;
        float cnt = 0.0f;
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

    kernel void post_box_h_f4(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float4 sum = float4(0.0f);
        for (int k = -r; k <= r; ++k) {
            int sx = clamp(int(gid.x) + k, 0, u.width - 1);
            sum += src.read(uint2(sx, gid.y));
        }
        dst.write(sum / float(2 * r + 1), gid);
    }

    kernel void post_box_v_f4(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float4 sum = float4(0.0f);
        for (int k = -r; k <= r; ++k) {
            int sy = clamp(int(gid.y) + k, 0, u.height - 1);
            sum += src.read(uint2(gid.x, sy));
        }
        dst.write(sum / float(2 * r + 1), gid);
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

    kernel void post_box_h_f2(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float2 sum = float2(0.0f);
        for (int k = -r; k <= r; ++k) {
            int sx = clamp(int(gid.x) + k, 0, u.width - 1);
            sum += src.read(uint2(sx, gid.y)).xy;
        }
        dst.write(float4(sum / float(2 * r + 1), 0.0f, 0.0f), gid);
    }

    kernel void post_box_v_f2(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float2 sum = float2(0.0f);
        for (int k = -r; k <= r; ++k) {
            int sy = clamp(int(gid.y) + k, 0, u.height - 1);
            sum += src.read(uint2(gid.x, sy)).xy;
        }
        dst.write(float4(sum / float(2 * r + 1), 0.0f, 0.0f), gid);
    }

    kernel void post_box_h_f1(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float sum = 0.0f;
        for (int k = -r; k <= r; ++k) {
            int sx = clamp(int(gid.x) + k, 0, u.width - 1);
            sum += src.read(uint2(sx, gid.y)).x;
        }
        dst.write(float4(sum / float(2 * r + 1), 0.0f, 0.0f, 1.0f), gid);
    }

    kernel void post_box_v_f1(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float sum = 0.0f;
        for (int k = -r; k <= r; ++k) {
            int sy = clamp(int(gid.y) + k, 0, u.height - 1);
            sum += src.read(uint2(gid.x, sy)).x;
        }
        dst.write(float4(sum / float(2 * r + 1), 0.0f, 0.0f, 1.0f), gid);
    }

    // MARK: - Dehaze

    kernel void post_min_h(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float m = 1e6f;
        for (int k = -r; k <= r; ++k) {
            int sx = clamp(int(gid.x) + k, 0, u.width - 1);
            m = min(m, src.read(uint2(sx, gid.y)).x);
        }
        dst.write(float4(m, 0.0f, 0.0f, 1.0f), gid);
    }

    kernel void post_min_v(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        constant GuidedUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (int(gid.x) >= u.width || int(gid.y) >= u.height) return;
        int r = u.radius;
        float m = 1e6f;
        for (int k = -r; k <= r; ++k) {
            int sy = clamp(int(gid.y) + k, 0, u.height - 1);
            m = min(m, src.read(uint2(gid.x, sy)).x);
        }
        dst.write(float4(m, 0.0f, 0.0f, 1.0f), gid);
    }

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
            float3 perChan = float3(whitesCurve(rgb.x, whites), whitesCurve(rgb.y, whites), whitesCurve(rgb.z, whites));
            float l = max(0.0f, proPhotoLight(rgb));
            rgb = (l > 1e-5f) ? (perChan * 0.5f + rgb * (whitesCurve(l, whites) / l) * 0.5f) : perChan;
        }

        if (u.flags1.x != 0) {
            rgb = float3(
                rgb.x >= 1.0f ? rgb.x : lookup1024(blacksLUT, rgb.x),
                rgb.y >= 1.0f ? rgb.y : lookup1024(blacksLUT, rgb.y),
                rgb.z >= 1.0f ? rgb.z : lookup1024(blacksLUT, rgb.z)
            );
        }

        if (u.flags1.y != 0) {
            float3 c = clamp(rgb, 0.0f, 1.0f);
            float3 perChan = float3(lookup1024(contrastLUT, c.x), lookup1024(contrastLUT, c.y), lookup1024(contrastLUT, c.z));
            float l = proPhotoLight(c);
            rgb = (l > 1e-5f) ? (perChan * 0.65f + clamp(c * (lookup1024(contrastLUT, l) / l), 0.0f, 1.0f) * 0.35f) : perChan;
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

        // Master Tone Curve (Parametric + Point + CurveRefineSaturation)
        if (u.flags1.z != 0) {
            float3 curved = float3(
                lookup1024(masterCurveLUT, rgb.x),
                lookup1024(masterCurveLUT, rgb.y),
                lookup1024(masterCurveLUT, rgb.z)
            );
            float refine = u.tone2.y;
            if (refine >= 0.9999f) {
                rgb = curved;
            } else {
                float lm = proPhotoLight(rgb);
                float lTarget = lookup1024(masterCurveLUT, lm);
                float3 cv = rgb - float3(lm);
                float3 preserved;
                if (lTarget <= 1e-5f) preserved = float3(0.0f);
                else if (lTarget >= 1.0f - 1e-5f) preserved = float3(1.0f);
                else if (lm <= 1e-5f || lm >= 1.0f - 1e-5f) preserved = float3(lTarget);
                else {
                    float kSat = (lTarget <= lm)
                        ? (lTarget / lm)
                        : min(lTarget / lm, (lTarget * (1.0f - lTarget)) / max(1e-5f, lm * (1.0f - lm)));
                    float kClamped = min(kSat, maxGamutChromaScale(lTarget, cv));
                    preserved = clamp(float3(lTarget) + cv * kClamped, 0.0f, 1.0f);
                }
                rgb = mix(preserved, curved, refine);
            }
        }

        // Per-channel R / G / B Point Curves
        if (u.flags1.w != 0) {
            rgb = lookupRGB256(rgbCurvesLUT, rgb);
        }

        // 8-Band HSL Color Mixer, B&W GrayMixer, Vibrance & Saturation
        if (u.color0.w != 0) {
            float lm = proPhotoLight(rgb);
            float maxVal = max(rgb.x, max(rgb.y, rgb.z));
            float minVal = min(rgb.x, min(rgb.y, rgb.z));
            float chroma = maxVal - minVal;

            if (u.flags0.w != 0) {
                float bw = lm;
                if (u.color0.y != 0 && chroma > 1e-5f && u.flags2.x != 0) {
                    float hue = rgbToHue(rgb, maxVal, chroma);
                    float pos = hue * (512.0f / 360.0f);
                    int i0 = int(pos) & 511;
                    float grayMix = mix(hueMixerLUT[i0].w, hueMixerLUT[(i0 + 1) & 511].w, pos - floor(pos));
                    if (grayMix != 0.0f) {
                        float satW = smoothstepC(0.0f, 0.30f, chroma / max(maxVal, 1e-5f));
                        float dG = grayMix * satW * 0.50f;
                        bw = dG >= 0.0f
                            ? clamp(bw + dG * (1.0f - bw) * smoothstepC(0.0f, 0.12f, bw), 0.0f, 1.0f)
                            : clamp(bw * (1.0f + dG * 0.85f), 0.0f, 1.0f);
                    }
                }
                rgb = float3(clamp(bw, 0.0f, 1.0f));
            } else if (chroma > 1e-5f) {
                float hue = rgbToHue(rgb, maxVal, chroma);
                float satHSV = clamp(chroma / max(maxVal, 1e-5f), 0.0f, 1.0f);
                float hueShift = 0.0f;
                float hslSatScale = 1.0f;
                float lTarget = lm;

                if (u.color0.x != 0 && u.flags2.x != 0) {
                    float pos = hue * (512.0f / 360.0f);
                    int i0 = int(pos) & 511;
                    float4 entry = mix(hueMixerLUT[i0], hueMixerLUT[(i0 + 1) & 511], pos - floor(pos));
                    float satW = smoothstepC(0.0f, 0.25f, satHSV);
                    hueShift = entry.x * satW;
                    hslSatScale = entry.y;
                    if (entry.z != 0.0f) {
                        float dL = entry.z * satW * 0.45f;
                        lTarget = dL >= 0.0f
                            ? clamp(lm + dL * (1.0f - lm) * smoothstepC(0.0f, 0.15f, lm), 0.0f, 1.0f)
                            : clamp(lm * (1.0f + dL * 0.85f), 0.0f, 1.0f);
                    }
                }

                float vibScale = 1.0f;
                float vib = u.tone2.z;
                if (vib != 0.0f) {
                    if (vib > 0.0f) {
                        float skinDist = min(abs(hue - 25.0f), 360.0f - abs(hue - 25.0f));
                        float skinProtect = 1.0f - 0.60f * (1.0f - smoothstepC(0.0f, 32.0f, skinDist));
                        vibScale = 1.0f + vib * 0.95f * pow(1.0f - satHSV, 1.35f) * skinProtect;
                    } else {
                        vibScale = 1.0f + vib * (0.55f + 0.20f * satHSV);
                    }
                }

                float sat = u.tone2.w;
                float globSatScale = sat >= 0.0f ? (1.0f + sat * 0.90f) : max(0.0f, 1.0f + sat);
                float totalSat = max(0.0f, hslSatScale * vibScale * globSatScale);
                if (totalSat <= 1e-5f) {
                    rgb = float3(lTarget);
                } else {
                    float3 baseRGB = hueShift != 0.0f ? hueChromaToRGB(hue + hueShift, chroma, minVal) : rgb;
                    float3 cv = baseRGB - float3(proPhotoLight(baseRGB));
                    float kEff = min(totalSat, maxGamutChromaScale(lTarget, cv));
                    rgb = clamp(float3(lTarget) + cv * kEff, 0.0f, 1.0f);
                }
            }
        }

        // 3-Way + Global Color Grading
        if (u.flags2.y != 0) {
            float lg = clamp(proPhotoLight(rgb), 0.0f, 1.0f);
            float pos = lg * 255.0f;
            int i = min(254, int(pos));
            float4 entry = mix(colorGradeLUT[i], colorGradeLUT[i + 1], pos - float(i));
            float3 shift = entry.xyz;
            float targetL = entry.w;
            float3 graded;
            if (abs(targetL - lg) > 1e-5f) {
                if (lg > 1e-4f) {
                    float3 cv = rgb - float3(lg);
                    float kSat = (targetL <= lg)
                        ? (targetL / lg)
                        : min(targetL / lg, (targetL * (1.0f - targetL)) / max(1e-5f, lg * (1.0f - lg)));
                    float kClamped = min(kSat, maxGamutChromaScale(targetL, cv));
                    graded = float3(targetL) + cv * kClamped;
                } else {
                    graded = float3(targetL);
                }
            } else {
                graded = rgb;
            }
            float3 combined = (graded - float3(targetL)) + shift;
            float kMax = maxGamutChromaScale(targetL, combined);
            rgb = clamp(float3(targetL) + combined * min(1.0f, kMax), 0.0f, 1.0f);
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
        texture2d<float, access::write> outTex [[texture(6)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* masterCurveLUT [[buffer(1)]],
        device const float4* rgbCurvesLUT [[buffer(2)]],
        device const float4* hueMixerLUT [[buffer(3)]],
        device const float4* colorGradeLUT [[buffer(4)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float3 mel = computeFinishedMelissa(gid, workTex, lumTex, texMed, texFine, clarGuide, sharpBlur,
                                            u, masterCurveLUT, rgbCurvesLUT, hueMixerLUT, colorGradeLUT);
        float3 romm = clamp(encodeROMM(decodeMelissa(mel)), 0.0f, 1.0f);
        outTex.write(float4(romm, 1.0f), gid);
    }

    kernel void post_finish_p3_8(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> lumTex [[texture(1)]],
        texture2d<float, access::read> texMed [[texture(2)]],
        texture2d<float, access::read> texFine [[texture(3)]],
        texture2d<float, access::read> clarGuide [[texture(4)]],
        texture2d<float, access::read> sharpBlur [[texture(5)]],
        texture2d<float, access::write> outTex [[texture(6)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* masterCurveLUT [[buffer(1)]],
        device const float4* rgbCurvesLUT [[buffer(2)]],
        device const float4* hueMixerLUT [[buffer(3)]],
        device const float4* colorGradeLUT [[buffer(4)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float3 mel = computeFinishedMelissa(gid, workTex, lumTex, texMed, texFine, clarGuide, sharpBlur,
                                            u, masterCurveLUT, rgbCurvesLUT, hueMixerLUT, colorGradeLUT);
        float3 linPP = decodeMelissa(mel);
        float3 linP3 = clamp(kProPhotoToDisplayP3 * linPP, 0.0f, 1.0f);
        float3 p3 = clamp(encodeMelissa(linP3), 0.0f, 1.0f);
        outTex.write(float4(p3, 1.0f), gid);
    }

    kernel void post_finish_p3_16(
        texture2d<float, access::read> workTex [[texture(0)]],
        texture2d<float, access::read> lumTex [[texture(1)]],
        texture2d<float, access::read> texMed [[texture(2)]],
        texture2d<float, access::read> texFine [[texture(3)]],
        texture2d<float, access::read> clarGuide [[texture(4)]],
        texture2d<float, access::read> sharpBlur [[texture(5)]],
        texture2d<float, access::write> outTex [[texture(6)]],
        constant PostUniforms& u [[buffer(0)]],
        device const float* masterCurveLUT [[buffer(1)]],
        device const float4* rgbCurvesLUT [[buffer(2)]],
        device const float4* hueMixerLUT [[buffer(3)]],
        device const float4* colorGradeLUT [[buffer(4)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float3 mel = computeFinishedMelissa(gid, workTex, lumTex, texMed, texFine, clarGuide, sharpBlur,
                                            u, masterCurveLUT, rgbCurvesLUT, hueMixerLUT, colorGradeLUT);
        float3 linPP = decodeMelissa(mel);
        float3 linP3 = clamp(kProPhotoToDisplayP3 * linPP, 0.0f, 1.0f);
        float3 p3 = clamp(encodeMelissa(linP3), 0.0f, 1.0f);
        outTex.write(float4(p3, 1.0f), gid);
    }
    """#
}
