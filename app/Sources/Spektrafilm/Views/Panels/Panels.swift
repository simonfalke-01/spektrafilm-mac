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
        SegmentRow(title: nil, selection: $session.filmCategory, options: StockFamily.allCases, label: \.shortLabel)
        LazyVGrid(columns: presetColumns, spacing: Space.xs) {
            ForEach(session.catalog.films(in: session.filmCategory)) { stock in
                PresetTile(title: stock.shortName, image: session.filmThumbnails[stock.id],
                           isSelected: stock.id == session.filmStock) {
                    session.selectFilm(stock.id)
                }
                .help(stock.displayName)
            }
        }
        if let stock = session.film {
            Text("\(stock.displayName), \(stock.summary.prefix(1).lowercased() + stock.summary.dropFirst())")
                .font(TypeStyle.caption)
                .foregroundStyle(Color.textMuted)
        }

        AdjustmentCard(title: "Exposure", isExpanded: session.cardExpanded("film.basic")) {
            ExposureInstrument(session: session)
        }

        AdjustmentCard(title: "Format", isExpanded: session.cardExpanded("film.format", default: false)) {
            FormatInstrument(session: session)
        }

        grain
        halation
        couplers
        DiffusionCard(id: "camera.diffusion", title: "Lens Diffusion Filter", settings: camera.diffusion, session: session)
    }

    private var grain: some View {
        let grain = $session.filmGrain
        return AdjustmentCard(title: "Grain", isOn: grain.on,
                              isExpanded: session.cardExpanded("film.grain", default: session.filmGrain.on)) {
            GrainInstrument(session: session)
            AdvancedSection(isExpanded: session.advanced("grain")) {
                CheckRow(title: "Fast, medium and slow emulsions", isOn: grain.sublayers,
                         detail: "Colour film coats each layer three times, with large, medium and small crystals, for latitude.")
                let defaults = Look().film.grain
                Group {
                    SliderRow(title: "Fast crystals", value: grain.sublayerScale.r, range: 0.1...4,
                              defaultValue: defaults.sublayerScale.r, help: "Crystal size of the fast sublayer, relative to the layer.")
                    SliderRow(title: "Medium", value: grain.sublayerScale.g, range: 0.1...4, defaultValue: defaults.sublayerScale.g)
                    SliderRow(title: "Slow", value: grain.sublayerScale.b, range: 0.1...4, defaultValue: defaults.sublayerScale.b)
                }
                .disabled(!session.filmGrain.sublayers)
                ChannelSelector(title: "Dye layer", selection: $session.grainChannel, dyes: true)
                let channel = session.grainChannel
                SliderRow(title: "Uniformity", value: grain.uniformity.channel(channel), range: 0.8...1,
                          defaultValue: defaults.uniformity.value(channel), format: .with(3), step: 0.001, style: channel.dyeTrackStyle,
                          help: "How alike the crystals are. Lower values give clumpier grain.")
                SliderRow(title: "Base density", value: grain.densityMin.channel(channel), range: 0...0.2, defaultValue: 0.03,
                          format: .with(3), step: 0.001, style: channel.dyeTrackStyle)
                SliderRow(title: "Crystal size", value: grain.particleScale.channel(channel), range: 0.1...6,
                          defaultValue: defaults.particleScale.value(channel), style: channel.dyeTrackStyle)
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
                CardHeading(title: "Scatter in the emulsion")
                SliderRow(title: "Scatter", value: halation.scatterAmount, range: 0...1, defaultValue: 1, format: .percent,
                          help: "Light diffusing sideways inside the emulsion before it reaches the base: a soft skirt on edges.")
                SliderRow(title: "Scatter size", value: halation.scatterScale, range: 0.25...4, defaultValue: 1, format: .percent)
                CardHeading(title: "Highlight boost")
                SliderRow(title: "Boost", value: halation.boostEV, range: 0...10, defaultValue: 0, format: .ev, step: 0.1,
                          help: "Restores light lost to clipping in the source before it spreads, so bright lights glow as on film.")
                SliderRow(title: "Onset", value: halation.protectEV, range: 0...8, defaultValue: 4, format: .ev, step: 0.1,
                          help: "Stops above mid-gray where the boost begins.")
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
                       isExpanded: session.cardExpanded("film.couplers", default: false)) {
            CouplerInstrument(session: session)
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
            Label("Slide film is scanned directly, so there is no print to adjust.", systemImage: "info.circle")
                .font(TypeStyle.label)
                .foregroundStyle(Color.textMuted)
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.card, in: RoundedRectangle(cornerRadius: Radius.card))
        } else {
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

            AdjustmentCard(title: "Basic", isExpanded: session.cardExpanded("print.basic")) {
                // brighter to the right, as everywhere else in the app; in the darkroom a brighter
                // print means a shorter enlarger exposure, so the stored stops are the negative
                SliderRow(title: "Brightness", value: Binding { -session.printSettings.exposureStops }
                          set: { session.printSettings.exposureStops = -$0 },
                          range: -2...2, defaultValue: 0, format: .ev, step: 0.05,
                          help: "Print brightness in stops. A brighter print gets a shorter enlarger exposure.")
                CheckRow(title: "Compensate for camera exposure", isOn: print.followsCamera,
                         detail: "Adjusts the enlarger so camera exposure changes the negative's tonality but not the print's brightness.")
                CardHeading(title: "Colour")
                FiltrationPad(yellow: print.filterY, magenta: print.filterM)
                    .help("Print colour in Kodak CC filtration units from the neutral pack.")
                SliderRow(title: "Contrast", value: printContrast, range: 0.5...2, defaultValue: 1, step: 0.01,
                          help: "Gamma of the paper's density curves.")
            }

            AdjustmentCard(title: "Preflash", isOn: preflashOn,
                           isExpanded: session.cardExpanded("print.preflash", default: session.printSettings.preflashEV > 0)) {
                SliderRow(title: "Exposure", value: print.preflashEV, range: 0...2, defaultValue: 0.25, step: 0.01,
                          help: "Flashes the paper before printing to hold highlight detail.")
                CardHeading(title: "Preflash colour")
                FiltrationPad(yellow: print.preflashY, magenta: print.preflashM)
            }

            AdjustmentCard(title: "Chemistry", isOn: print.chemistry.on,
                           isExpanded: session.cardExpanded("print.chemistry", default: session.printSettings.chemistry.on)) {
                SliderRow(title: "Fast layer", value: print.chemistry.fastLayer, range: 0.5...2, defaultValue: 1)
                SliderRow(title: "Slow layers", value: print.chemistry.slowLayers, range: 0.5...2, defaultValue: 1)
                SliderRow(title: "Developer exhaustion", value: print.chemistry.exhaustion, range: 0...1, defaultValue: 0,
                          help: "A softer shoulder with mid-gray held.")
                AdvancedSection(isExpanded: session.advanced("chemistry")) {
                    SliderRow(title: "Red contrast", value: print.chemistry.channelGamma.r, range: 0.5...2, defaultValue: 1,
                              style: .channel(ChannelChoice.red.color))
                    SliderRow(title: "Green contrast", value: print.chemistry.channelGamma.g, range: 0.5...2, defaultValue: 1,
                              style: .channel(ChannelChoice.green.color))
                    SliderRow(title: "Blue contrast", value: print.chemistry.channelGamma.b, range: 0.5...2, defaultValue: 1,
                              style: .channel(ChannelChoice.blue.color))
                }
            }

            AdjustmentCard(title: "Glare", isOn: print.glare.on,
                           isExpanded: session.cardExpanded("print.glare", default: false)) {
                SliderRow(title: "Amount", value: print.glare.amount, range: 0...0.25, defaultValue: 0.03,
                          format: UnitFormat(decimals: 1, unit: "%", scale: 100), step: 0.005)
                SliderRow(title: "Roughness", value: print.glare.roughness, range: 0...1, defaultValue: 0.7)
                SliderRow(title: "Blur", value: print.glare.blur, range: 0...3, defaultValue: 0.5, format: .with(2, "px"), step: 0.05)
            }

            DiffusionCard(id: "print.diffusion", title: "Enlarger Diffusion Filter", settings: print.diffusion, session: session)

            AdjustmentCard(title: "Enlarger Lens", isExpanded: session.cardExpanded("print.lens", default: false)) {
                SliderRow(title: "Softness", value: print.lensBlur, range: 0...5, defaultValue: 0, format: .with(2, "px"), step: 0.05)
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
                Text(session.scanSettings.scansNegative ? "Shows the developed negative, orange mask and all."
                                                                 : "Shows the finished print.")
                    .font(TypeStyle.caption)
                    .foregroundStyle(Color.textMuted)
            } else {
                Text("Slides are scanned directly.").font(TypeStyle.label).foregroundStyle(Color.textMuted)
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

        AdjustmentCard(title: "Scanner Lens", isExpanded: session.cardExpanded("scan.lens", default: false)) {
            SliderRow(title: "Softness", value: scan.lensBlur, range: 0...3, defaultValue: 0, format: .with(2, "px"), step: 0.05)
        }

        AdjustmentCard(title: "Resolution", isExpanded: session.cardExpanded("scan.resolution")) {
            SegmentRow(title: nil, selection: scan.resolution, options: ScanResolution.allCases, label: \.label)
            if let width = session.info.pixelWidth, let height = session.info.pixelHeight {
                let factor = session.scanSettings.resolution.rawValue
                Text("Exports at \(Int(Double(width) * factor)) × \(Int(Double(height) * factor)) pixels.")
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
                          format: .with(0, "K"), step: 50, style: .temperature)
                SliderRow(title: "Tint", value: custom(\.tint), range: 0.8...1.2, defaultValue: 1, format: .with(3), step: 0.005, style: .tint)
            }
            LensCorrectionCard(session: session)
        } else {
            AdjustmentCard(title: "Color Profile", isExpanded: session.cardExpanded("develop.profile")) {
                MenuRow(title: "Profile", selection: source.inputColorSpace, options: [nil] + ColorSpaceOption.allCases.map(Optional.some),
                        label: { $0?.label ?? "Embedded" })
                CheckRow(title: "Linear data", isOn: Binding { session.sourceSettings.inputIsLinear ?? false }
                         set: { session.sourceSettings.inputIsLinear = $0 },
                         detail: "For files without a transfer curve, such as scene-linear TIFF or EXR.")
            }
        }
        AdjustmentCard(title: "Orientation", isExpanded: session.cardExpanded("develop.orientation")) {
            HStack(spacing: Space.s) {
                Button { session.rotate(clockwise: false) } label: {
                    Label("Rotate Left", systemImage: "rotate.left").frame(maxWidth: .infinity)
                }
                Button { session.rotate(clockwise: true) } label: {
                    Label("Rotate Right", systemImage: "rotate.right").frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
        }
    }

    /// Dragging temperature or tint switches white balance to Custom, as in any RAW developer.
    private func custom(_ path: WritableKeyPath<SourceSettings, Double>) -> Binding<Double> {
        Binding { session.sourceSettings[keyPath: path] } set: { value in
            if session.sourceSettings.whiteBalance != .custom { session.sourceSettings.whiteBalance = .custom }
            session.sourceSettings[keyPath: path] = value
        }
    }
}

// MARK: - Looks

struct LooksPanel: View {
    @Bindable var session: PhotoSession
    @State private var store = LooksStore.shared
    @State private var name = ""
    @State private var renaming: SavedLook?

    var body: some View {
        LazyVGrid(columns: presetColumns, spacing: Space.xs) {
            ForEach(store.looks) { saved in
                PresetTile(title: saved.name, image: session.filmThumbnails[saved.look.film.stock],
                           isSelected: session.shows(saved),
                           badge: store.defaultLookID == saved.id ? "Default" : nil) {
                    session.apply(saved)
                }
                .draggable(saved)
                .contextMenu {
                    Button("Apply") { session.apply(saved) }
                    Button("Update with Current Settings") {
                        store.update(saved.id, look: session.adjustments.look, lens: session.sourceSettings.lens.correction)
                    }
                    .disabled(session.shows(saved) && saved.lens != nil)
                    Divider()
                    Button("Rename…") { name = saved.name; renaming = saved }
                    Toggle("Default Look", isOn: Binding { store.defaultLookID == saved.id }
                           set: { store.defaultLookID = $0 ? saved.id : nil })
                    Divider()
                    Button("Delete", role: .destructive) { store.delete(saved.id) }
                }
            }
            Button { session.isNamingLook = true } label: {
                VStack(spacing: Space.xxs) {
                    RoundedRectangle(cornerRadius: Radius.tile)
                        .strokeBorder(Color.separator, lineWidth: 1)
                        .aspectRatio(1, contentMode: .fit)
                        .overlay(Image(systemName: "plus").font(.system(size: 18)).foregroundStyle(Color.textMuted))
                    Text("Save Look").font(TypeStyle.caption).foregroundStyle(Color.textMuted)
                        .lineLimit(2, reservesSpace: true)
                }
                .padding(3)
            }
            .buttonStyle(PressFeedbackStyle())
        }
        if store.looks.isEmpty {
            Text("A look keeps the film, print and scan settings so you can apply them to other photos.")
                .font(TypeStyle.caption)
                .foregroundStyle(Color.textMuted)
        }
        Button { session.isNamingLook = true } label: {
            Text("Save Current Look").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .alert("Save Look", isPresented: $session.isNamingLook) {
            TextField("Name", text: $name)
            Button("Save") { store.save(session.adjustments.look, lens: session.sourceSettings.lens.correction, named: name); name = "" }
            Button("Cancel", role: .cancel) { name = "" }
        }
        .alert("Rename Look", isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } }) {
            TextField("Name", text: $name)
            Button("Rename") { if let renaming { store.rename(renaming.id, to: name) }; renaming = nil }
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
                       isExpanded: session.cardExpanded("science.input", default: false)) {
            MenuRow("Method", selection: camera.inputGamutAlgorithm)
            KneeSliders(knee: camera.inputGamutKnee)
        }
        AdjustmentCard(title: "Output Gamut", isExpanded: session.cardExpanded("science.output", default: false)) {
            MenuRow("Method", selection: scan.outputGamut)
            KneeSliders(knee: scan.outputGamutKnee)
                .disabled(session.scanSettings.outputGamut == .off)
        }
        AdjustmentCard(title: "Experimental", isExpanded: session.cardExpanded("science.experimental", default: false)) {
            MenuRow("Film layers", selection: $session.filmTone.channelOrder)
            MenuRow("Paper layers", selection: $session.printSettings.channelOrder)
            HStack {
                Text("Enlarger lamp").font(TypeStyle.label)
                Spacer()
                Text("Tungsten-halogen").font(TypeStyle.label).foregroundStyle(Color.textMuted)
            }
        }
    }
}

private struct KneeSliders: View {
    @Binding var knee: KneeValue
    var body: some View {
        SliderRow(title: "Threshold", value: $knee.threshold, range: 0...1, defaultValue: 0)
        SliderRow(title: "Limit", value: $knee.limit, range: 0.5...2, defaultValue: 1)
        SliderRow(title: "Power", value: $knee.power, range: 1...12, defaultValue: 6, format: .with(1), step: 0.1)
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
                    Text("\(camera.maker) \(camera.model), \(info.shot.lensModel.isEmpty ? "no lens in file" : info.shot.lensModel)")
                        .font(TypeStyle.caption).foregroundStyle(Color.textMuted).lineLimit(2)
                        .help("\(Int(info.shot.focal)) mm, f/\(info.shot.aperture.formatted()). \(camera.mount) mount.")
                    SegmentRow(title: "Profile", selection: automatic, options: [true, false], label: { $0 ? "Auto" : "Custom" })
                    if session.sourceSettings.lens.automatic {
                        if let match = info.automatic {
                            LabeledProfile(label: match.label)
                        } else {
                            Label("No profile matches this lens. Choose one under Custom.", systemImage: "exclamationmark.triangle.fill")
                                .font(TypeStyle.caption).foregroundStyle(Color.warning)
                        }
                    } else {
                        lensMenu(info)
                    }
                    CheckRow(title: "Remove chromatic aberration", isOn: lens.chromaticAberration,
                             detail: activeProfile?.chromaticAberration == false ? "This profile has no chromatic aberration data." : nil)
                        .disabled(activeProfile?.chromaticAberration != true)
                    SliderRow(title: "Distortion", value: lens.distortion, range: 0...2, defaultValue: 1, format: .percent,
                              help: activeProfile?.distortion == false ? "This profile has no distortion data." : "100% is the profile's full correction.")
                        .disabled(activeProfile?.distortion != true)
                    SliderRow(title: "Vignetting", value: lens.vignetting, range: 0...2, defaultValue: 1, format: .percent,
                              help: activeProfile?.vignetting == false ? "This profile has no vignetting data." : "100% is the profile's full correction.")
                        .disabled(activeProfile?.vignetting != true)
                } else {
                    Label("\(info.shot.make) \(info.shot.model) isn't in the lens database.", systemImage: "exclamationmark.triangle.fill")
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
        return HStack(spacing: Space.xs) {
            Text("Lens").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
            Picker("Lens", selection: Binding<String> {
                activeProfile?.id ?? ""
            } set: { id in
                guard let profile = info.lenses.first(where: { $0.id == id }) else { return }
                session.sourceSettings.lens.lensMaker = profile.maker
                session.sourceSettings.lens.lensModel = profile.model
                session.commitNow(named: "Choose Lens Profile")
            }) {
                Text("Choose a lens").tag("")
                ForEach(makers, id: \.self) { maker in
                    Section(maker) {
                        ForEach(info.lenses.filter { $0.maker == maker }) { Text($0.label).tag($0.id) }
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
        }
        .frame(minHeight: Compact.rowHeight)
    }
}

private struct LabeledProfile: View {
    let label: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            Text("Lens").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
            Text(label).font(TypeStyle.label).foregroundStyle(Color.textMuted).lineLimit(2)
        }
        .frame(minHeight: Compact.rowHeight)
    }
}
