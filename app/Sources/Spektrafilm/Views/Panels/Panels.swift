import SwiftUI

// MARK: - Shared helpers

extension PhotoSession {
    /// Shows the stock's default until the user overrides it.
    func override<Value>(_ path: ReferenceWritableKeyPath<PhotoSession, Value?>, default fallback: Value) -> Binding<Value> {
        Binding { self[keyPath: path] ?? fallback } set: { self[keyPath: path] = $0 }
    }

    /// Card expansion. Cards with a switch start open only when switched on.
    func cardExpanded(_ id: String, default fallback: Bool = true) -> Binding<Bool> {
        Binding { self.cardExpansion[id] ?? fallback } set: { self.cardExpansion[id] = $0 }
    }

    func advanced(_ id: String) -> Binding<Bool> {
        Binding { self.expandedGroups.contains(id) } set: { open in
            if open { self.expandedGroups.insert(id) } else { self.expandedGroups.remove(id) }
        }
    }
}

private let presetColumns = Array(repeating: GridItem(.flexible(), spacing: Space.xs), count: 4)

// MARK: - Film

struct FilmPanel: View {
    @Bindable var session: PhotoSession
    private var camera: Binding<CameraSettings> { $session.cameraSettings }

    var body: some View {
        AdjustmentCard(title: "Film Stock", isExpanded: session.cardExpanded("film.stocks")) {
            // collapsed, the header still names the stock
            if !session.cardExpanded("film.stocks").wrappedValue, let stock = session.film {
                Text(stock.shortName).font(TypeStyle.label).foregroundStyle(Color.textMuted).lineLimit(1)
            }
        } content: {
            SegmentRow(title: nil, selection: $session.filmCategory, options: StockFamily.allCases, label: \.shortLabel)
            LazyVGrid(columns: presetColumns, spacing: Space.xs) {
                PresetTile(title: "No Film", image: session.original, isSelected: !session.hasFilm) {
                    session.removeFilm()
                }
                ForEach(session.catalog.films(in: session.filmCategory)) { stock in
                    PresetTile(title: stock.shortName, image: session.filmThumbnails[stock.id],
                               isSelected: stock.id == session.filmStock) {
                        session.selectFilm(stock.id)
                    }
                    .help(stock.displayName)
                }
            }
            .transaction { $0.animation = nil }
            if let stock = session.film {
                Text("\(stock.displayName), \(stock.summary.prefix(1).lowercased() + stock.summary.dropFirst())")
                    .font(TypeStyle.caption)
                    .foregroundStyle(Color.textMuted)
            }
        }

        filmControls
            .disabled(!session.hasFilm)
            .allowsHitTesting(session.hasFilm)
            .opacity(session.hasFilm ? 1 : 0.45)
    }

    @ViewBuilder private var filmControls: some View {
        AdjustmentCard(title: "Exposure", isExpanded: session.cardExpanded("film.basic")) {
            ExposureInstrument(session: session)
        }

        development
        grain
        halation

        if session.showsModule("film.format", active: abs(session.cameraSettings.formatMM - Look().camera.formatMM) > 0.01 || session.cameraSettings.lensBlurUM > 0.001) {
            AdjustmentCard(title: "Format", isExpanded: session.cardExpanded("film.format")) {
                FormatInstrument(session: session)
            }
        }
        if session.showsModule("film.base", active: session.filmTone.base.on) {
            base
        }
        if session.showsModule("film.couplers", active: session.filmCouplers.on) {
            couplers
        }
        if session.showsModule("camera.filter", active: session.cameraSettings.colorFilter != .none) {
            AdjustmentCard(title: "Lens Color Filter", isExpanded: session.cardExpanded("camera.filter")) {
                MenuRow("Filter", selection: camera.colorFilter)
                Text("Applies an optical color filter before film exposure. Strongest on black-and-white and slide stocks.")
                    .font(TypeStyle.caption).foregroundStyle(Color.textMuted)
            }
        }
        if session.showsModule("camera.diffusion", active: session.cameraSettings.diffusion.on) {
            DiffusionCard(id: "camera.diffusion", title: "Lens Diffusion Filter", settings: camera.diffusion, session: session)
        }
    }

    /// The film's development (`film_render.chemistry`): contrast by layer and channel, and exhaustion.
    private var development: some View {
        let chemistry = $session.filmTone.chemistry
        return AdjustmentCard(title: "Development", isExpanded: session.cardExpanded("film.development")) {
            SliderRow(title: "Contrast", value: chemistry.gamma, range: 0.5...1.5, defaultValue: 1, step: 0.01,
                      help: "Adjusts density curve gamma across all layers.")
            SliderRow(title: "Fast layer", value: chemistry.fastLayer, range: 0.5...2, defaultValue: 1,
                      help: "Adjusts shadow contrast in the fast emulsion layer.")
            SliderRow(title: "Slow layers", value: chemistry.slowLayers, range: 0.5...2, defaultValue: 1,
                      help: "Adjusts highlight contrast in the slow emulsion layers.")
            SliderRow(title: "Developer exhaustion", value: chemistry.exhaustion, range: 0...1, defaultValue: 0,
                      help: "Softens highlight shoulder roll-off while preserving mid-gray density.")
            AdvancedSection(isExpanded: session.advanced("film.chemistry")) {
                SliderRow(title: "Red contrast", value: chemistry.channelGamma.r, range: 0.5...2, defaultValue: 1,
                          style: .channel(ChannelChoice.red.color))
                SliderRow(title: "Green contrast", value: chemistry.channelGamma.g, range: 0.5...2, defaultValue: 1,
                          style: .channel(ChannelChoice.green.color))
                SliderRow(title: "Blue contrast", value: chemistry.channelGamma.b, range: 0.5...2, defaultValue: 1,
                          style: .channel(ChannelChoice.blue.color))
            }
        }
    }

    private var base: some View {
        let base = $session.filmTone.base
        return AdjustmentCard(title: "Film Base", isOn: base.on, isExpanded: session.cardExpanded("film.base", default: session.filmTone.base.on)) {
            BaseSliders(base: base, film: true)
        }
    }

    private var grain: some View {
        let grain = $session.filmGrain
        return AdjustmentCard(title: "Grain", isOn: grain.on,
                              isExpanded: session.cardExpanded("film.grain", default: session.filmGrain.on)) {
            GrainInstrument(session: session)
            AdvancedSection(isExpanded: session.advanced("grain")) {
                CheckRow(title: "Fast, medium, and slow emulsions", isOn: grain.sublayers,
                         detail: "Simulates three crystal-size sublayers per emulsion for realistic latitude.")
                let defaults = Look().film.grain
                let stock = session.film?.defaults ?? .engine
                let sublayerDefault = RGBValue(stock.grainSublayerScale)
                let sublayers = session.override(\.filmGrain.sublayerScale, default: sublayerDefault)
                Group {
                    SliderRow(title: "Fast crystals", value: sublayers.channel(.red), range: 0.1...4,
                              defaultValue: sublayerDefault.r, help: "Crystal size of the fast sublayer, relative to the layer.")
                    SliderRow(title: "Medium", value: sublayers.channel(.green), range: 0.1...4, defaultValue: sublayerDefault.g)
                    SliderRow(title: "Slow", value: sublayers.channel(.blue), range: 0.1...4, defaultValue: sublayerDefault.b)
                }
                .disabled(!session.filmGrain.sublayers)
                ChannelSelector(title: "Dye layer", selection: $session.grainChannel, dyes: true)
                let channel = session.grainChannel
                let uniformityDefault = RGBValue(stock.grainUniformity)
                let densityDefault = RGBValue(stock.grainDensityMin)
                SliderRow(title: "Uniformity", value: session.override(\.filmGrain.uniformity, default: uniformityDefault).channel(channel),
                          range: 0.8...1, defaultValue: uniformityDefault.value(channel), format: .with(3), step: 0.001, style: channel.dyeTrackStyle,
                          help: "Controls crystal size uniformity. Lower values produce clumpier grain.")
                SliderRow(title: "Base density", value: session.override(\.filmGrain.densityMin, default: densityDefault).channel(channel),
                          range: 0...0.2, defaultValue: densityDefault.value(channel),
                          format: .with(3), step: 0.001, style: channel.dyeTrackStyle)
                let rmsDefault = RGBValue(stock.grainRMS)
                SliderRow(title: "Granularity", value: session.override(\.filmGrain.rmsGranularity, default: rmsDefault).channel(channel),
                          range: 0...40, defaultValue: rmsDefault.value(channel), format: .with(1, "RMS"), step: 0.1,
                          style: channel.dyeTrackStyle, help: "Film stock RMS granularity (×1000).")
                SliderRow(title: "Crystal size", value: grain.particleScale.channel(channel), range: 0.1...6,
                          defaultValue: defaults.particleScale.value(channel), style: channel.dyeTrackStyle)
                    .disabled(session.filmGrain.sublayers)
                CardHeading(title: "Sharpening")
                SliderRow(title: "Amount", value: grain.sharpenAmount, range: 0...4, defaultValue: 1.5, format: .percent,
                          help: "Sharpens grain structure without altering density.")
                SliderRow(title: "Radius", value: grain.sharpenSigma, range: 0...3, defaultValue: 0.7, format: .with(2, "px"), step: 0.05)
                CardHeading(title: "Micro-structure")
                SliderRow(title: "Clump blur", value: grain.microStructure.first, range: 0...2, defaultValue: 0.2,
                          format: .with(2, "µm"))
                SliderRow(title: "Clump size", value: grain.microStructure.second, range: 1...100, defaultValue: 30,
                          format: .with(0, "nm"), step: 1)
            }
        }
    }

    private var halation: some View {
        let halation = $session.filmHalation
        let stock = session.film?.defaults
        return AdjustmentCard(title: "Halation", isOn: halation.on,
                              isExpanded: session.cardExpanded("film.halation", default: session.filmHalation.on)) {
            HalationInstrument(session: session)
            AdvancedSection(isExpanded: session.advanced("halation")) {
                CardHeading(title: "Emulsion Scatter")
                SliderRow(title: "Scatter", value: halation.scatterAmount, range: 0...1, defaultValue: 1, format: .percent,
                          help: "Lateral light diffusion within the emulsion prior to base reflection.")
                SliderRow(title: "Scatter size", value: halation.scatterScale, range: 0.25...4, defaultValue: 1, format: .percent)
                CardHeading(title: "Highlight Boost")
                SliderRow(title: "Boost", value: halation.boostEV, range: 0...10, defaultValue: 0, format: .ev, step: 0.1,
                          help: "Reconstructs clipped source highlights before applying halation scatter.")
                SliderRow(title: "Onset", value: halation.protectEV, range: 0...8, defaultValue: 4, format: .ev, step: 0.1,
                          help: "Stops above mid-gray where highlight reconstruction begins.")
                SliderRow(title: "Ramp", value: halation.boostRange, range: 0...1, defaultValue: 0.3)
                CardHeading(title: "Bounces")
                SliderRow(title: "Count", value: Binding { Double(session.filmHalation.bounces) }
                          set: { session.filmHalation.bounces = Int($0.rounded()) },
                          range: 1...5, defaultValue: 3, format: .with(0), step: 1)
                SliderRow(title: "Decay", value: halation.bounceDecay, range: 0...1, defaultValue: 0.5)
                CheckRow(title: "Preserve mid-gray", isOn: halation.renormalize)
                CardHeading(title: "All layers")
                SliderRow(title: "Strength ×", value: halation.halationAmount, range: 0...10, defaultValue: 1, format: .percent,
                          help: "Multiplies every layer's strength.")
                SliderRow(title: "Spread ×", value: halation.halationScale, range: 0.25...4, defaultValue: 1, format: .percent,
                          help: "Multiplies every layer's spread.")
                ChannelSelector(title: "Layer", selection: $session.halationChannel)
                let channel = session.halationChannel
                let strengthDefault = RGBValue(stock?.halationStrength ?? [0.015, 0.005, 0])
                let sigmaDefault = RGBValue(stock?.halationFirstSigma ?? [65, 65, 65])
                SliderRow(title: "Strength", value: session.override(\.filmHalation.strength, default: strengthDefault).channel(channel),
                          range: 0...0.4, defaultValue: strengthDefault.value(channel), format: UnitFormat(decimals: 1, unit: "%", scale: 100),
                          step: 0.001, style: channel.trackStyle)
                SliderRow(title: "Spread", value: session.override(\.filmHalation.firstSigmaUM, default: sigmaDefault).channel(channel),
                          range: 10...200, defaultValue: sigmaDefault.value(channel), format: .with(0, "µm"), step: 1,
                          style: channel.trackStyle)
                SliderRow(title: "Scatter core", value: halation.scatterCoreUM.channel(channel), range: 0...10,
                          defaultValue: Look().film.halation.scatterCoreUM.value(channel), format: .with(1, "µm"), step: 0.1, style: channel.trackStyle)
                SliderRow(title: "Scatter tail", value: halation.scatterTailUM.channel(channel), range: 0...40,
                          defaultValue: Look().film.halation.scatterTailUM.value(channel), format: .with(1, "µm"), step: 0.1, style: channel.trackStyle)
                SliderRow(title: "Tail weight", value: halation.scatterTailWeight.channel(channel), range: 0...1,
                          defaultValue: Look().film.halation.scatterTailWeight.value(channel), style: channel.trackStyle)
            }
        }
    }

    private var couplers: some View {
        AdjustmentCard(title: "Couplers", isOn: $session.filmCouplers.on,
                       isExpanded: session.cardExpanded("film.couplers", default: session.filmCouplers.on)) {
            CouplerInstrument(session: session)
            AdvancedSection(isExpanded: session.advanced("couplers")) {
                let couplers = $session.filmCouplers
                CouplerMatrixSliders(session: session)
                CardHeading(title: "Diffusion Tail").padding(.top, Space.xxs)
                SliderRow(title: "Reach", value: couplers.diffusionTailUM, range: 0...500, defaultValue: 200,
                          format: .with(0, "µm"), step: 5, help: "Exponential diffusion reach of released development inhibitors.")
                SliderRow(title: "Weight", value: couplers.diffusionTailWeight, range: 0...0.2, defaultValue: 0.03,
                          format: .with(3), step: 0.001)
                CardHeading(title: "Saturation").padding(.top, Space.xxs)
                ChannelSelector(title: "Dye layer", selection: $session.couplerDyeChannel, dyes: true)
                let channel = session.couplerDyeChannel
                SliderRow(title: "Release", value: couplers.donorSaturation.channel(channel), range: 0.1...4, defaultValue: 1,
                          style: channel.dyeTrackStyle, help: "Langmuir saturation constant for inhibitor release in this layer.")
                SliderRow(title: "Uptake", value: couplers.receiverSaturation.channel(channel), range: 0.1...4, defaultValue: 1,
                          style: channel.dyeTrackStyle, help: "Langmuir saturation constant for inhibitor uptake in this layer.")
            }
        }
    }
}

/// Base density tuning: level, colour and, for film, the tilt of its spectrum.
private struct BaseSliders: View {
    @Binding var base: BaseTuning
    let film: Bool
    var body: some View {
        SliderRow(title: "Density", value: $base.scale, range: 0...2, defaultValue: 1, format: .percent,
                  help: film ? "Scales film base orange-mask density." : "Scales paper base density.")
        SliderRow(title: "Cyan", value: $base.cyan, range: 0...2, defaultValue: 1, format: .percent, style: .channel(ChannelChoice.red.dyeColor))
        SliderRow(title: "Magenta", value: $base.magenta, range: 0...2, defaultValue: 1, format: .percent, style: .channel(ChannelChoice.green.dyeColor))
        SliderRow(title: "Yellow", value: $base.yellow, range: 0...2, defaultValue: 1, format: .percent, style: .channel(ChannelChoice.blue.dyeColor))
        if film {
            SliderRow(title: "Tilt", value: $base.tilt, range: -1...1, defaultValue: 0, format: .with(2, signed: true),
                      help: "Shifts spectral base density balance between blue and red wavelengths.")
        }
    }
}

/// A diffusion filter on the camera or enlarger lens.
struct DiffusionCard: View {
    let id: String
    let title: String
    @Binding var settings: DiffusionSettings
    @Bindable var session: PhotoSession

    var body: some View {
        AdjustmentCard(title: title, isOn: $settings.on, isExpanded: session.cardExpanded(id, default: settings.on)) {
            MenuRow("Filter", selection: $settings.family)
            SegmentRow(title: "Grade", selection: Binding {
                DiffusionGrade(rawValue: settings.strength) ?? .half
            } set: { settings.strength = $0.rawValue }, options: DiffusionGrade.allCases, label: \.label)
            SliderRow(title: "Size", value: $settings.spatialScale, range: 0.25...4, defaultValue: 1, format: .percent)
            SliderRow(title: "Halo warmth", value: $settings.haloWarmth, range: -1.5...1.5, defaultValue: 0,
                      format: .with(2, signed: true), style: .warmth)
            AdvancedSection(isExpanded: session.advanced(id)) {
                SegmentRow(title: nil, selection: $session.diffusionPart, options: DiffusionPart.allCases, label: \.label)
                switch session.diffusionPart {
                case .core:
                    SliderRow(title: "Core intensity", value: $settings.coreIntensity, range: 0...4, defaultValue: 1, format: .percent)
                    SliderRow(title: "Core size", value: $settings.coreSize, range: 0.1...4, defaultValue: 1, format: .percent)
                case .halo:
                    SliderRow(title: "Halo intensity", value: $settings.haloIntensity, range: 0...4, defaultValue: 1, format: .percent)
                    SliderRow(title: "Halo size", value: $settings.haloSize, range: 0.1...4, defaultValue: 1, format: .percent)
                case .bloom:
                    SliderRow(title: "Bloom intensity", value: $settings.bloomIntensity, range: 0...4, defaultValue: 1, format: .percent)
                    SliderRow(title: "Bloom size", value: $settings.bloomSize, range: 0.1...4, defaultValue: 1, format: .percent)
                }
            }
        }
    }
}

// MARK: - Print

struct PrintPanel: View {
    @Bindable var session: PhotoSession
    private var print: Binding<PrintSettings> { $session.printSettings }

    var body: some View {
        if !session.printApplies {
            Label("Slide film is scanned directly and bypasses optical printing.", systemImage: "info.circle")
                .font(TypeStyle.label)
                .foregroundStyle(Color.textMuted)
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.card, in: RoundedRectangle(cornerRadius: Radius.card))
        } else {
            AdjustmentCard(title: "Paper", isExpanded: session.cardExpanded("print.papers")) {
                if !session.cardExpanded("print.papers").wrappedValue, let paper = session.paper {
                    Text(paper.shortName).font(TypeStyle.label).foregroundStyle(Color.textMuted).lineLimit(1)
                }
            } content: {
                SegmentRow(title: nil, selection: $session.paperIsCine, options: [false, true],
                           label: { $0 ? "Motion picture print" : "Photographic paper" })
                LazyVGrid(columns: presetColumns, spacing: Space.xs) {
                    ForEach(session.catalog.papers.filter { $0.isCine == session.paperIsCine }) { paper in
                        PresetTile(title: paper.shortName, image: session.paperThumbnails[paper.id],
                                   isSelected: paper.id == session.printSettings.paper) {
                            session.selectPaper(paper.id)
                        }
                        .help(paper.displayName)
                    }
                }
                .transaction { $0.animation = nil }
            }

            AdjustmentCard(title: "Basic", isExpanded: session.cardExpanded("print.basic")) {
                // brighter to the right, as everywhere else in the app; in the darkroom a brighter
                // print means a shorter enlarger exposure, so the stored stops are the negative
                SliderRow(title: "Brightness", value: Binding { -session.printSettings.exposureStops }
                          set: { session.printSettings.exposureStops = -$0 },
                          range: -2...2, defaultValue: 0, format: .ev, step: 0.05,
                          help: "Print brightness in stops. Positive values shorten enlarger exposure.")
                CheckRow(title: "Compensate for camera exposure", isOn: print.followsCamera,
                         detail: "Adjusts enlarger exposure so camera exposure changes negative tonality without shifting print brightness.")
                CardHeading(title: "Color")
                FiltrationPad(yellow: print.filterY, magenta: print.filterM)
                    .help("Print color in Kodak CC filtration units from neutral.")
                SliderRow(title: "Contrast", value: printContrast, range: 0.5...2, defaultValue: 1, step: 0.01,
                          help: "Gamma of the paper's density curves.")
            }

            if session.showsModule("print.preflash", active: session.printSettings.preflashEV > 0) {
                AdjustmentCard(title: "Preflash", isOn: preflashOn,
                               isExpanded: session.cardExpanded("print.preflash", default: session.printSettings.preflashEV > 0)) {
                    SliderRow(title: "Exposure", value: print.preflashEV, range: 0...2, defaultValue: 0.25, step: 0.01,
                              help: "Uniform pre-exposure flash to preserve paper highlight detail.")
                    CardHeading(title: "Preflash Color")
                    FiltrationPad(yellow: print.preflashY, magenta: print.preflashM)
                }
            }

            if session.showsModule("print.chemistry", active: session.printSettings.chemistry.on) {
                AdjustmentCard(title: "Chemistry", isOn: print.chemistry.on,
                               isExpanded: session.cardExpanded("print.chemistry", default: session.printSettings.chemistry.on)) {
                    SliderRow(title: "Fast layer", value: print.chemistry.fastLayer, range: 0.5...2, defaultValue: 1)
                    SliderRow(title: "Slow layers", value: print.chemistry.slowLayers, range: 0.5...2, defaultValue: 1)
                    SliderRow(title: "Developer exhaustion", value: print.chemistry.exhaustion, range: 0...1, defaultValue: 0,
                              help: "Softens highlight shoulder roll-off while preserving mid-gray density.")
                    AdvancedSection(isExpanded: session.advanced("chemistry")) {
                        SliderRow(title: "Red contrast", value: print.chemistry.channelGamma.r, range: 0.5...2, defaultValue: 1,
                                  style: .channel(ChannelChoice.red.color))
                        SliderRow(title: "Green contrast", value: print.chemistry.channelGamma.g, range: 0.5...2, defaultValue: 1,
                                  style: .channel(ChannelChoice.green.color))
                        SliderRow(title: "Blue contrast", value: print.chemistry.channelGamma.b, range: 0.5...2, defaultValue: 1,
                                  style: .channel(ChannelChoice.blue.color))
                    }
                }
            }

            if session.showsModule("print.glare", active: session.printSettings.glare.on) {
                AdjustmentCard(title: "Glare", isOn: print.glare.on,
                               isExpanded: session.cardExpanded("print.glare", default: session.printSettings.glare.on)) {
                    SliderRow(title: "Amount", value: print.glare.amount, range: 0...0.25, defaultValue: 0.03,
                              format: UnitFormat(decimals: 1, unit: "%", scale: 100), step: 0.005)
                    SliderRow(title: "Roughness", value: print.glare.roughness, range: 0...1, defaultValue: 0.7)
                    SliderRow(title: "Blur", value: print.glare.blur, range: 0...3, defaultValue: 0.5, format: .with(2, "px"), step: 0.05)
                }
            }

            if session.showsModule("print.diffusion", active: session.printSettings.diffusion.on) {
                DiffusionCard(id: "print.diffusion", title: "Enlarger Diffusion Filter", settings: print.diffusion, session: session)
            }

            if session.showsModule("print.lens", active: session.printSettings.lensBlur > 0.001) {
                AdjustmentCard(title: "Enlarger Lens", isExpanded: session.cardExpanded("print.lens")) {
                    SliderRow(title: "Softness", value: print.lensBlur, range: 0...5, defaultValue: 0, format: .with(2, "px"), step: 0.05)
                }
            }

            if session.showsModule("print.lamp", active: session.printSettings.lamp != Look().print.lamp) {
                AdjustmentCard(title: "Enlarger Lamp", isExpanded: session.cardExpanded("print.lamp")) {
                    MenuRow("Lamp", selection: print.lamp)
                    if session.printSettings.lamp == .blackBody {
                        SliderRow(title: "Temperature", value: print.lampKelvin, range: 2000...10000, defaultValue: 3200,
                                  format: .with(0, "K"), step: 50, style: .temperature,
                          onScrub: { session.previewWhiteBalance($0, at: \.temperature) },
                          onScrubEnd: { session.finishWhiteBalance($0, at: \.temperature) })
                    }
                    Text("Neutral filtration is calibrated for tungsten-halogen illumination; other lamps default to C0 M50 Y50.")
                        .font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                }
            }

            if session.showsModule("print.base", active: session.printSettings.base.on) {
                AdjustmentCard(title: "Paper Base", isOn: print.base.on, isExpanded: session.cardExpanded("print.base", default: session.printSettings.base.on)) {
                    BaseSliders(base: print.base, film: false)
                }
            }
        }
    }

    private var preflashOn: Binding<Bool> {
        Binding { session.printSettings.preflashEV > 0 } set: { on in
            session.printSettings.preflashEV = on ? max(session.printSettings.preflashEV, 0.25) : 0
        }
    }

    /// Print contrast lives in the chemistry model; changing it switches that model on.
    private var printContrast: Binding<Double> {
        Binding { session.printSettings.chemistry.gamma } set: { value in
            session.printSettings.chemistry.gamma = value
            if !session.printSettings.chemistry.on { session.printSettings.chemistry.on = true }
        }
    }
}

// MARK: - Scan

struct ScanPanel: View {
    @Bindable var session: PhotoSession
    private var scan: Binding<ScanSettings> { $session.scanSettings }

    var body: some View {
        AdjustmentCard(title: "Scan", isExpanded: session.cardExpanded("scan.what")) {
            if session.printApplies {
                SegmentRow(title: nil, selection: scan.scansNegative, options: [false, true], label: { $0 ? "Negative" : "Print" })
                Text(session.scanSettings.scansNegative ? "Outputs the developed negative including the orange base mask."
                                                                 : "Outputs the finished optical print.")
                    .font(TypeStyle.caption)
                    .foregroundStyle(Color.textMuted)
            } else {
                Text("Slide film is scanned directly.").font(TypeStyle.label).foregroundStyle(Color.textMuted)
            }
        }

        AdjustmentCard(title: "Levels", isExpanded: session.cardExpanded("scan.levels")) {
            LevelsControl(histogram: session.histogram, black: scan.blackLevel, white: scan.whiteLevel,
                          blackOn: scan.blackPointOn, whiteOn: scan.whitePointOn)
        }

        AdjustmentCard(title: "Sharpening", isExpanded: session.cardExpanded("scan.sharpen")) {
            SliderRow(title: "Amount", value: scan.sharpenAmount, range: 0...2, defaultValue: 0.7, format: .percent)
            SliderRow(title: "Radius", value: scan.sharpenRadius, range: 0...3, defaultValue: 0.7, format: .with(2, "px"), step: 0.05)
        }

        if session.showsModule("scan.lens", active: session.scanSettings.lensBlur > 0.001) {
            AdjustmentCard(title: "Scanner Lens", isExpanded: session.cardExpanded("scan.lens")) {
                SliderRow(title: "Softness", value: scan.lensBlur, range: 0...3, defaultValue: 0, format: .with(2, "px"), step: 0.05)
            }
        }

        AdjustmentCard(title: "Resolution", isExpanded: session.cardExpanded("scan.resolution")) {
            SegmentRow(title: nil, selection: scan.resolution, options: ScanResolution.allCases, label: \.label)
            if let size = session.exportPixelSize {
                Text("Exports at \(size).")
                    .font(TypeStyle.caption)
                    .foregroundStyle(Color.textMuted)
            }
        }
    }

}

// MARK: - Develop

struct DevelopPanel: View {
    @Bindable var session: PhotoSession
    private var source: Binding<SourceSettings> { $session.sourceSettings }

    var body: some View {
        if session.isRaw {
            AdjustmentCard(title: "White Balance", isExpanded: session.cardExpanded("develop.wb")) {
                MenuRow("Mode", selection: source.whiteBalance)
                SliderRow(title: "Temperature", value: custom(\.temperature), range: 2000...12000, defaultValue: 5500,
                          format: .with(0, "K"), step: 50, style: .temperature,
                          onScrub: { session.previewWhiteBalance($0, at: \.temperature) },
                          onScrubEnd: { session.finishWhiteBalance($0, at: \.temperature) })
                SliderRow(title: "Tint", value: custom(\.tint), range: 0.8...1.2, defaultValue: 1, format: .with(3), step: 0.005, style: .tint,
                          onScrub: { session.previewWhiteBalance($0, at: \.tint) },
                          onScrubEnd: { session.finishWhiteBalance($0, at: \.tint) })
            }
            LensCorrectionCard(session: session)
        } else {
            AdjustmentCard(title: "Color Profile", isExpanded: session.cardExpanded("develop.profile")) {
                MenuRow(title: "Profile", selection: source.inputColorSpace, options: [nil] + ColorSpaceOption.allCases.filter { !$0.isLog }.map(Optional.some),
                        label: { $0?.label ?? "Embedded" })
                CheckRow(title: "Linear data", isOn: Binding { session.sourceSettings.inputIsLinear ?? false }
                         set: { session.sourceSettings.inputIsLinear = $0 },
                         detail: "For files without a transfer curve, such as scene-linear TIFF or EXR.")
            }
        }
        if session.hasFilm && session.sourceSettings.kind != .scene {
            AdjustmentCard(title: "Film Scan", isExpanded: session.cardExpanded("develop.source")) {
                MenuRow("Input", selection: source.kind)
                Text("Scan of developed \(session.film?.displayName ?? "film"). Inverts the selected film profile back to scene exposure.")
                    .font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                MenuRow("Scan light", selection: source.filmScan.light)
                SliderRow(title: "Exposure", value: source.filmScan.exposureEV, range: -3...3, defaultValue: 0, format: .ev, step: 0.05)
                HStack(spacing: Space.xs) {
                    Text("Calibration").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
                    TextField("1 0 0  0 1 0  0 0 1", text: source.filmScan.calibration)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(.caption, design: .monospaced))
                        .onSubmit { session.commitNow(named: "Change Calibration") }
                }
                .frame(minHeight: Compact.rowHeight)
                .help("Row-major 3×3 calibration matrix applied to scan RGB values.")
            }
        }
        PostDevelopPanel(session: session)
    }

    /// Dragging temperature or tint switches white balance to Custom, as in any RAW developer.
    private func custom(_ path: WritableKeyPath<SourceSettings, Double>) -> Binding<Double> {
        Binding { session.sourceSettings[keyPath: path] } set: { value in
            session.finishWhiteBalance(value, at: path)
        }
    }
}

/// Contextual Crop & Straighten inspector shown only while Crop mode is active (R or toolbar Crop button).
struct CropInspectorPanel: View {
    @Bindable var session: PhotoSession

    var body: some View {
        AdjustmentCard(title: "Transform", isExpanded: .constant(true)) {
            if !session.activeTransform.isIdentity || session.activeQuarterTurns != 0 {
                CardResetButton { session.resetCropAndOrientation() }
            }
        } content: {
            HStack(spacing: Space.xs) {
                Text("Orientation").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
                ControlGroup {
                    Button { session.rotate(clockwise: false) } label: {
                        Label("Rotate Left", systemImage: "rotate.left")
                    }
                    .help("Rotate Left (⌘[)")
                    Button { session.rotate(clockwise: true) } label: {
                        Label("Rotate Right", systemImage: "rotate.right")
                    }
                    .help("Rotate Right (⌘])")
                    Toggle(isOn: Binding { session.displayedFlippedHorizontally } set: { _ in session.flipHorizontal() }) {
                        Label("Flip Horizontally", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .help("Flip Horizontally (⌘⇧[)")
                    Toggle(isOn: Binding { session.displayedFlippedVertically } set: { _ in session.flipVertical() }) {
                        Label("Flip Vertically", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                    }
                    .help("Flip Vertically (⌘⇧])")
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
            }
            .frame(minHeight: Compact.rowHeight)

            SliderRow(title: "Straighten", value: Binding {
                session.cropDraft.straighten
            } set: { angle in
                session.cropDraft.straighten = angle
            }, range: -45...45, defaultValue: 0,
            format: .with(1, "°", signed: true), step: 0.1,
            help: "Straightens the horizon and crops to stay within image bounds.",
            onEditingChanged: { session.isStraightening = $0 })

            HStack(spacing: Space.xs) {
                Text("Aspect").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
                NativePopUpButton(
                    selection: Binding {
                        session.cropAspect
                    } set: { aspect in
                        session.applyCropAspect(aspect)
                    },
                    options: Array(CropAspect.allCases),
                    label: \.label
                )
                .frame(maxWidth: .infinity)

                ControlGroup {
                    Toggle(isOn: Binding {
                        session.cropAspectLocked && session.cropAspect != .free
                    } set: { locked in
                        session.cropAspectLocked = locked
                        if locked { session.applyLockedAspectToDraft() }
                    }) {
                        Label("Lock aspect ratio",
                              systemImage: session.cropAspectLocked && session.cropAspect != .free ? "lock.fill" : "lock.open")
                    }
                    .disabled(session.cropAspect == .free)
                    .help(session.cropAspectLocked ? "Aspect ratio locked (hold ⇧ while dragging to unlock)" : "Aspect ratio unlocked")

                    Button { session.toggleCropAspectOrientation() } label: {
                        Label("Swap aspect orientation", systemImage: "rectangle.portrait.rotate")
                    }
                    .disabled(session.cropAspect == .free || session.cropAspect == .square)
                    .help("Swap portrait / landscape aspect (X)")
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
                .fixedSize()
            }
            .frame(minHeight: Compact.rowHeight)
        }
    }
}

/// Consistent quiet Reset button in AdjustmentCard headers with generous hit area and hover chrome.
struct CardResetButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text("Reset")
                .font(TypeStyle.caption)
                .foregroundStyle(hovering ? Color.textPrimary : Color.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(hovering ? Color.controlHover : .clear, in: RoundedRectangle(cornerRadius: Radius.small))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedbackStyle())
        .onHover { hovering = $0 }
    }
}

// MARK: - Looks

private struct SavedLookPreview: View {
    let session: PhotoSession
    let saved: SavedLook
    let isDefault: Bool
    let renderer: NativeRenderer
    @State private var preview: NSImage?

    var body: some View {
        let edits = saved.applied(to: session.adjustments)
        PresetTile(title: saved.name, image: preview, isSelected: session.shows(saved),
                   badge: isDefault ? "Default" : nil) {
            session.apply(saved)
        }
        .task(id: edits, priority: .utility) {
            let photo = LibraryPhoto(id: saved.id.uuidString, source: "", path: session.fileURL.path,
                                     orientation: session.catalogOrientation)
            do {
                let image = try await renderer.catalogPreview(photo, edits: edits, edge: 256)
                guard !Task.isCancelled else { return }
                preview = NSImage(frameImage: image)
            } catch {
                if !Task.isCancelled { preview = session.original }
            }
        }
    }
}

struct LooksPanel: View {
    @Bindable var session: PhotoSession
    @State private var store = LooksStore.shared
    @State private var name = ""
    @State private var renaming: SavedLook?
    @State private var renderer = NativeRenderer(allowLightroom: false)

    var body: some View {
        Group {
            LazyVGrid(columns: presetColumns, spacing: Space.xs) {
                ForEach(store.looks) { saved in
                    SavedLookPreview(session: session, saved: saved, isDefault: store.defaultLookID == saved.id,
                                     renderer: renderer)
                    .draggable(saved)
                    .contextMenu {
                        Button("Apply") { session.apply(saved) }
                        if saved.id != BuiltInLooks.look.id {
                            Button("Update with Current Settings") {
                                store.update(saved.id, look: session.adjustments.look, lens: session.sourceSettings.lens.correction)
                            }
                            .disabled(session.shows(saved) && saved.lens != nil)
                            Button("Rename…") { name = saved.name; renaming = saved }
                        }
                        Divider()
                        Toggle("Default for Open Photo", isOn: Binding { store.defaultLookID == saved.id }
                               set: { store.defaultLookID = $0 ? saved.id : nil })
                        if saved.id != BuiltInLooks.look.id {
                            Divider()
                            Button("Delete", role: .destructive) { store.delete(saved.id) }
                        }
                    }
                }
                Button { session.isNamingLook = true } label: {
                    VStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: Radius.tile)
                            .strokeBorder(Color.separator, lineWidth: 1)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(Image(systemName: "plus").font(.system(size: 16, weight: .medium)).foregroundStyle(Color.textMuted))
                        Text("Save Look").font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                            .lineLimit(2, reservesSpace: true)
                    }
                    .padding(2)
                }
                .buttonStyle(PressFeedbackStyle())
                .help("Save current look (⌘⇧L)")
            }
        }
        .alert("Save Look", isPresented: $session.isNamingLook) {
            TextField("Name", text: $name)
            Button("Save") { store.save(session.adjustments.look, lens: session.sourceSettings.lens.correction, named: name); name = "" }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { name = "" }
        }
        .alert("Rename Look", isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } }) {
            TextField("Name", text: $name)
            Button("Rename") { if let renaming { store.rename(renaming.id, to: name) }; renaming = nil }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }
}

// MARK: - Color science

struct SciencePanel: View {
    @Bindable var session: PhotoSession
    private var camera: Binding<CameraSettings> { $session.cameraSettings }
    private var scan: Binding<ScanSettings> { $session.scanSettings }

    var body: some View {
        AdjustmentCard(title: "Spectral Reconstruction", isExpanded: session.cardExpanded("science.spectral")) {
            MenuRow("Method", selection: camera.spectralMethod)
            CheckRow(title: "Adaptation window", isOn: camera.adaptationWindow)
            CheckRow(title: "Adaptation surface", isOn: camera.adaptationSurface)
            SliderRow(title: "Spectral blur", value: camera.spectralBlurNM, range: 0...20, defaultValue: 0, format: .with(1, "nm"), step: 0.5)
        }
        AdjustmentCard(title: "Input Gamut", isOn: camera.inputGamutOn,
                       isExpanded: session.cardExpanded("science.input", default: session.cameraSettings.inputGamutOn)) {
            MenuRow("Method", selection: camera.inputGamutAlgorithm)
            if session.cameraSettings.inputGamutAlgorithm == .xy {
                MenuRow("Boundary", selection: camera.inputGamutBoundary)
                SliderRow(title: "Hull detail", value: camera.inputGamutHullDetail, range: 1...20, defaultValue: 5, format: .with(1), step: 0.5)
                    .disabled(session.cameraSettings.inputGamutBoundary != .inscribedHull)
            }
            KneeSliders(knee: camera.inputGamutKnee, defaults: .input)
        }
        AdjustmentCard(title: "Output Gamut", isExpanded: session.cardExpanded("science.output")) {
            MenuRow("Method", selection: scan.outputGamut)
            Group {
                KneeSliders(knee: scan.outputGamutKnee, defaults: .output)
                CheckRow(title: "Compress lightness", isOn: scan.outputLightnessOn,
                         detail: "Applies independent knee compression to lightness values above white.")
                if session.scanSettings.outputLightnessOn {
                    KneeSliders(knee: scan.outputLightnessKnee, defaults: .output)
                }
            }
            .disabled(session.scanSettings.outputGamut == .off)
        }
        AdjustmentCard(title: "Experimental", isExpanded: session.cardExpanded("science.experimental")) {
            MenuRow("Film layers", selection: $session.filmTone.channelOrder)
            MenuRow("Paper layers", selection: $session.printSettings.channelOrder)
        }
    }
}

private struct KneeSliders: View {
    @Binding var knee: KneeValue
    let defaults: KneeValue
    var body: some View {
        SliderRow(title: "Threshold", value: $knee.threshold, range: 0...1, defaultValue: defaults.threshold, format: .with(3), step: 0.005)
        SliderRow(title: "Limit", value: $knee.limit, range: 0.5...2, defaultValue: defaults.limit)
        SliderRow(title: "Power", value: $knee.power, range: 0.5...12, defaultValue: defaults.power, format: .with(1), step: 0.1)
    }
}

/// Lensfun profile correction: automatic match from the file, or a chosen profile, with amounts.
struct LensCorrectionCard: View {
    @Bindable var session: PhotoSession
    private var lens: Binding<LensSettings> { $session.sourceSettings.lens }

    private var info: LensInfo? { session.lensInfo }

    private var activeProfile: LensInfo.Profile? {
        guard let info else { return nil }
        let settings = session.sourceSettings.lens
        if settings.automatic { return info.automatic }
        return info.lenses.first { $0.model == settings.lensModel && (settings.lensMaker == nil || $0.maker == settings.lensMaker) }
    }

    var body: some View {
        AdjustmentCard(title: "Lens Correction", isOn: lens.enabled,
                       isExpanded: session.cardExpanded("develop.lens", default: session.sourceSettings.lens.enabled)) {
            if let info {
                if let camera = info.camera {
                    SegmentRow(title: "Profile", selection: automatic, options: [true, false], label: { $0 ? "Auto" : "Custom" })
                    if session.sourceSettings.lens.automatic {
                        if let match = info.automatic {
                            LabeledProfile(label: match.label)
                                .help("\(camera.maker) \(camera.model) · \(Int(info.shot.focal)) mm, f/\(info.shot.aperture.formatted())")
                        } else {
                            Label("No profile matches this lens. Choose one under Custom.", systemImage: "exclamationmark.triangle.fill")
                                .font(TypeStyle.caption).foregroundStyle(Color.warning)
                        }
                    } else {
                        lensMenu(info)
                    }
                    CheckRow(title: "Remove chromatic aberration", isOn: lens.chromaticAberration,
                             detail: activeProfile?.chromaticAberration == false ? "This profile has no chromatic aberration data." : nil)
                        .padding(.top, Space.xxs)
                        .disabled(activeProfile?.chromaticAberration != true)
                    SliderRow(title: "Distortion", value: lens.distortion, range: 0...2, defaultValue: 1, format: .percent,
                              help: activeProfile?.distortion == false ? "This profile has no distortion data." : "100% is the profile's full correction.")
                        .disabled(activeProfile?.distortion != true)
                    SliderRow(title: "Vignetting", value: lens.vignetting, range: 0...2, defaultValue: 1, format: .percent,
                              help: activeProfile?.vignetting == false ? "This profile has no vignetting data." : "100% is the profile's full correction.")
                        .disabled(activeProfile?.vignetting != true)
                } else {
                    Label("\(info.shot.make) \(info.shot.model) is not available in the lens database.", systemImage: "exclamationmark.triangle.fill")
                        .font(TypeStyle.caption).foregroundStyle(Color.warning)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    /// Switching to Custom starts from the automatic match.
    private var automatic: Binding<Bool> {
        Binding { session.sourceSettings.lens.automatic } set: { isAutomatic in
            if !isAutomatic, session.sourceSettings.lens.lensModel == nil, let match = info?.automatic {
                session.sourceSettings.lens.lensMaker = match.maker
                session.sourceSettings.lens.lensModel = match.model
            }
            session.sourceSettings.lens.automatic = isAutomatic
        }
    }

    private func lensMenu(_ info: LensInfo) -> some View {
        let makers = Array(Set(info.lenses.map(\.maker))).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let selectedID = activeProfile?.id ?? ""
        var entries: [NativeActionPopUp.Entry] = []
        for (makerIdx, maker) in makers.enumerated() {
            if makerIdx > 0 { entries.append(.divider) }
            entries.append(.header(maker))
            for profile in info.lenses.filter({ $0.maker == maker }) {
                entries.append(.item(profile.label, checked: profile.id == selectedID) {
                    session.sourceSettings.lens.lensMaker = profile.maker
                    session.sourceSettings.lens.lensModel = profile.model
                    session.commitNow(named: "Choose Lens Profile")
                })
            }
        }
        return HStack(spacing: Space.xs) {
            Text("Lens").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
            NativeActionPopUp(title: activeProfile?.label ?? "None", entries: entries, pullsDown: false)
                .frame(maxWidth: .infinity)
        }
        .frame(height: Compact.rowHeight)
    }
}

private struct LabeledProfile: View {
    let label: String
    var body: some View {
        HStack(spacing: Space.xs) {
            Text("Lens").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
            Text(label)
                .font(TypeStyle.label)
                .foregroundStyle(Color.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: Compact.rowHeight)
    }
}
