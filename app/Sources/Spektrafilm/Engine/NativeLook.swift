import Foundation
import SpektraEngine

extension ChannelOrder {
    var channels: [Int] { rawValue.map { $0 == "r" ? 0 : ($0 == "g" ? 1 : 2) } }
}

private extension RGBValue { var values: [Double] { [r,g,b] } }
private extension PairValue { var values: [Double] { [first,second] } }
private extension KneeValue { var values: [Double] { [threshold, max(limit,threshold+0.0001), max(power,0.001)] } }

private extension BaseTuning {
    var native: Parameters.BaseDensity {
        var b = Parameters().filmRender.base
        b.active = on
        b.scale = scale
        b.cyan = cyan
        b.magenta = magenta
        b.yellow = yellow
        b.tilt = tilt
        return b
    }
}

private extension Chemistry {
    func applied(to morph: Parameters.PrintCurvesMorph) -> Parameters.PrintCurvesMorph {
        var m = morph
        m.active = on
        m.gammaFactor = gamma
        m.gammaFactorFast = fastLayer
        m.gammaFactorSlow = slowLayers
        m.gammaFactorRed = channelGamma.r
        m.gammaFactorGreen = channelGamma.g
        m.gammaFactorBlue = channelGamma.b
        m.developerExhaustion = exhaustion
        return m
    }
}

extension PrintSettings {
    /// `enlarger.illuminant` for the lamp: a named source, or `BB<kelvin>`.
    var illuminant: String { lamp == .blackBody ? "BB\(Int(lampKelvin.rounded()))" : lamp.rawValue }
}

private extension DiffusionSettings {
    var native: Parameters.DiffusionFilter {
        var d = Parameters().camera.diffusionFilter
        d.active = on
        d.filterFamily = .init(rawValue: family.rawValue) ?? .blackProMist
        d.strength = strength
        d.spatialScale = spatialScale
        d.haloWarmth = haloWarmth
        d.coreIntensity = coreIntensity
        d.coreSize = coreSize
        d.haloIntensity = haloIntensity
        d.haloSize = haloSize
        d.bloomIntensity = bloomIntensity
        d.bloomSize = bloomSize
        return d
    }
}

extension Look {
    /// The engine's parameters for this look, and for `source`, the photo it's on: a film scan is
    /// converted (`workflow.route` through `convert-film`).
    func parameters(for pipeline: FilmPipeline, exact: Bool, preview: Bool = false,
                    output: ColorSpaceOption = .displayP3, linear: Bool = false,
                    source: SourceSettings = SourceSettings()) throws -> Parameters {
        var p = Parameters()
        p.io.inputColorSpace = "ITU-R BT.2020"
        p.io.inputCctfDecoding = false
        p.io.outputColorSpace = output.rawValue
        p.io.outputCctfEncoding = !linear
        if !hasFilm {
            p.workflow.route = "input"
            return p
        }
        let scansFilm = pipeline.film.info.type == .positive || scan.scansNegative
        if source.kind == .scene {
            p.workflow.route = scansFilm ? "input > film > scan" : "input > film > print > scan"
        } else {
            // A slide can't be printed: its scan is inverted to the slide itself.
            p.workflow.route = source.kind == .negativePrinted && pipeline.film.info.type == .positive
                ? SourceKind.negativeScanned.route : source.kind.route
            p.filmRender.convert.scanIlluminant = source.filmScan.light.rawValue
            p.filmRender.convert.exposureCompensationEv = source.filmScan.exposureEV
            p.filmRender.convert.calibration = source.filmScan.calibration
        }
        p.io.scanFilm = !p.workflow.route.contains(" > print > ")
        p.io.inputGamutCompress.active = camera.inputGamutOn
        p.io.inputGamutCompress.algorithm = camera.inputGamutAlgorithm.rawValue
        p.io.inputGamutCompress.boundary = camera.inputGamutBoundary.rawValue
        p.io.inputGamutCompress.hullDetail = camera.inputGamutHullDetail
        p.io.inputGamutCompress.knee = camera.inputGamutKnee.values
        p.io.outputGamutCompress.algorithm = scan.outputGamut.rawValue
        p.io.outputGamutCompress.knee = scan.outputGamutKnee.values
        p.io.outputGamutCompress.lightnessCompression = scan.outputLightnessOn ? scan.outputLightnessKnee.values : nil
        p.settings.rgbToRawMethod = camera.spectralMethod.rawValue
        p.settings.applyHanatos2025AdaptationWindow = camera.adaptationWindow
        p.settings.applyHanatos2025AdaptationSurface = camera.adaptationSurface
        p.settings.spectralGaussianBlur = camera.spectralBlurNM
        p.settings.useFastStats = !exact
        p.settings.useScannerLut = !exact
        p.settings.useEnlargerLut = !exact
        p.camera.autoExposure = camera.autoExposure
        p.camera.autoExposureMethod = camera.metering.rawValue
        p.camera.exposureCompensationEv = camera.compensationEV
        p.camera.lensBlurUm = camera.lensBlurUM
        p.camera.filmFormatMm = camera.formatMM
        p.camera.diffusionFilter = camera.diffusion.native
        p.camera.colorFilter = camera.colorFilter.rawValue
        // Before the digest: the neutral print filters are the lamp's.
        p.enlarger.illuminant = print.illuminant
        try p.digest(film: pipeline.film, paper: pipeline.paper)
        p.filmRender.chemistry = film.chemistry.applied(to: p.filmRender.chemistry)
        p.filmRender.base = film.base.native
        p.printRender.base = print.base.native
        let g = film.grain
        var grain = p.filmRender.grain
        grain.active = g.on
        grain.sublayersActive = g.sublayers
        grain.particleAreaUm2 = g.particleArea
        grain.particleScale = g.particleScale.values
        // Left alone, these keep what the engine's presets gave the stock.
        if let v = g.sublayerScale { grain.particleScaleLayers = v.values }
        if let v = g.densityMin { grain.densityMin = v.values }
        if let v = g.uniformity { grain.uniformity = v.values }
        if let v = g.blur { grain.blur = v }
        if let v = g.dyeCloudBlurUM { grain.blurDyeCloudsUm = v }
        if let v = g.rmsGranularity { grain.rmsGranularity = v.values }
        grain.multUsmSigma = g.sharpenSigma
        grain.multUsmAmount = g.sharpenAmount
        grain.microStructure = g.microStructure.values
        p.filmRender.grain = grain
        let h = film.halation
        var halo = p.filmRender.halation
        halo.active = h.on
        halo.scatterAmount = h.scatterAmount
        halo.scatterSpatialScale = h.scatterScale
        halo.halationAmount = h.halationAmount
        halo.halationSpatialScale = h.halationScale
        halo.boostEv = h.boostEV
        halo.protectEv = h.protectEV
        halo.boostRange = h.boostRange
        halo.scatterCoreUm = h.scatterCoreUM.values
        halo.scatterTailUm = h.scatterTailUM.values
        halo.scatterTailWeight = h.scatterTailWeight.values
        if let v = h.strength { halo.halationStrength = v.values }
        if let v = h.firstSigmaUM { halo.halationFirstSigmaUm = v.values }
        halo.halationNBounces = h.bounces
        halo.halationBounceDecay = h.bounceDecay
        halo.halationRenormalize = h.renormalize
        p.filmRender.halation = halo
        let c = film.couplers
        var dir = p.filmRender.dirCouplers
        dir.active = c.on
        dir.amount = c.amount
        dir.inhibitionSamelayer = c.sameLayer
        dir.inhibitionInterlayer = c.interLayer
        dir.diffusionSizeUm = c.diffusionUM
        dir.diffusionTailUm = c.diffusionTailUM
        dir.diffusionTailWeight = c.diffusionTailWeight
        dir.langmuirDonorKRgb = c.donorSaturation.values
        dir.langmuirReceiverKRgb = c.receiverSaturation.values
        if let v = c.gammaSameLayer { dir.gammaSamelayerRgb = v.values }
        if let v = c.redToGreenBlue { dir.gammaInterlayerRToGb = v.values }
        if let v = c.greenToRedBlue { dir.gammaInterlayerGToRb = v.values }
        if let v = c.blueToRedGreen { dir.gammaInterlayerBToRg = v.values }
        p.filmRender.dirCouplers = dir
        p.enlarger.printExposure = exp2(print.exposureStops)
        p.enlarger.printExposureCompensation = print.followsCamera
        p.enlarger.yFilterShift = -print.filterY
        p.enlarger.mFilterShift = -print.filterM
        p.enlarger.preflashExposure = print.preflashEV
        p.enlarger.preflashYFilterShift = -print.preflashY
        p.enlarger.preflashMFilterShift = -print.preflashM
        p.enlarger.lensBlur = print.lensBlur
        p.enlarger.diffusionFilter = print.diffusion.native
        p.printRender.densityCurvesMorph = print.chemistry.applied(to: p.printRender.densityCurvesMorph)
        p.printRender.glare.active = print.glare.on
        p.printRender.glare.percent = print.glare.amount
        p.printRender.glare.roughness = print.glare.roughness
        p.printRender.glare.blur = print.glare.blur
        p.scanner.whiteCorrection = scan.whitePointOn
        p.scanner.whiteLevel = scan.whiteLevel
        p.scanner.blackCorrection = scan.blackPointOn
        p.scanner.blackLevel = scan.blackLevel
        p.scanner.unsharpMask = [scan.sharpenRadius,scan.sharpenAmount]
        p.scanner.lensBlur = scan.lensBlur
        if preview { p.applyPreviewMode() }
        return p
    }
}
