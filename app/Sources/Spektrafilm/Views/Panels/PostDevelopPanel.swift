import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PostDevelopPanel: View {
    @Bindable var session: PhotoSession
    @State private var presets: [LightroomPreset] = []
    @State private var presetError: String?
    @State private var curveMode = ToneCurveMode.pointRGB
    @State private var mixerMode = MixerMode.all
    @State private var gradeRange = GradeRange.all

    private static let basicKeys = [
        "IncrementalTemperature", "IncrementalTint", "Temperature", "Tint", "WhiteBalance",
        "Exposure2012", "Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012",
        "Texture", "Clarity2012", "Dehaze", "Vibrance", "Saturation"
    ]

    var body: some View {
        AdjustmentCard(title: "Post-Develop", isExpanded: session.cardExpanded("develop.post")) {
            if hasBasicEdits {
                CardResetButton { resetBasic() }
            }
        } content: {
            HStack(spacing: Space.xs) {
                Text("Preset")
                    .font(TypeStyle.label)
                    .frame(width: Compact.label, alignment: .leading)
                NativeActionPopUp(title: session.postDevelop.presetName ?? "None", entries: presetMenuEntries)
                    .frame(maxWidth: .infinity)
            }
            .frame(minHeight: Compact.rowHeight)
            if let presetError {
                Text(presetError).font(TypeStyle.caption).foregroundStyle(Color.textSecondary)
            }

            CardHeading(title: "White Balance")
            control("Temperature", "IncrementalTemperature", style: .temperature)
            control("Tint", "IncrementalTint", style: .tint)

            CardHeading(title: "Tone").padding(.top, Space.xxs)
            control("Exposure", "Exposure2012", range: -5...5, format: .ev, step: 0.01)
            control("Contrast", "Contrast2012")
            Spacer().frame(height: Space.xxs)
            control("Highlights", "Highlights2012")
            control("Shadows", "Shadows2012")
            control("Whites", "Whites2012")
            control("Blacks", "Blacks2012")

            CardHeading(title: "Presence").padding(.top, Space.xxs)
            control("Texture", "Texture")
            control("Clarity", "Clarity2012")
            control("Dehaze", "Dehaze")
            Spacer().frame(height: Space.xxs)
            control("Vibrance", "Vibrance", style: .vibrance)
            control("Saturation", "Saturation", style: .saturation)
        }
        .task {
            presets = await Task.detached(priority: .utility) { LightroomPreset.library() }.value
        }
        AdjustmentCard(title: "Tone Curve", isExpanded: session.cardExpanded("develop.post.curve")) {
            if hasCurveEdits {
                CardResetButton { resetAllCurves() }
            }
        } content: {
            ToneCurveModeSelector(selection: $curveMode, modified: modifiedCurveModes)
            if curveMode == .parametric {
                ParametricCurveEditor(
                    shadows: numberBinding("ParametricShadows"),
                    darks: numberBinding("ParametricDarks"),
                    lights: numberBinding("ParametricLights"),
                    highlights: numberBinding("ParametricHighlights"),
                    shadowSplit: numberBinding("ParametricShadowSplit", fallback: 25),
                    midtoneSplit: numberBinding("ParametricMidtoneSplit", fallback: 50),
                    highlightSplit: numberBinding("ParametricHighlightSplit", fallback: 75),
                    histogram: { curveHistogram },
                    resetParametric: {
                        session.postDevelop.resetParametricCurve()
                        session.commitNow(named: "Reset Parametric Curve")
                    },
                    resetAll: resetAllCurves
                )
                Rectangle().fill(Color.panelBorder).frame(height: 0.5).padding(.vertical, 2)
                control("Highlights", "ParametricHighlights")
                control("Lights", "ParametricLights")
                control("Darks", "ParametricDarks")
                control("Shadows", "ParametricShadows")
            } else {
                let channel = curveMode.channel ?? .all
                let key = "ToneCurvePV2012" + (channel == .all ? "" : channel.label)
                PostCurveEditor(points: Binding {
                    session.postDevelop.curve(key)
                } set: {
                    session.postDevelop.setCurve($0, for: key)
                }, histogram: { curveHistogram },
                siblingCurves: siblingCurves(excluding: channel),
                tint: channel == .all ? Color.scopeText : channel.color,
                channelName: channel == .all ? "Tone" : channel.label,
                resetAll: resetAllCurves)
                .id(curveMode)
                if channel == .all {
                    Rectangle().fill(Color.panelBorder).frame(height: 0.5).padding(.vertical, 2)
                    control("Refine Sat.", "CurveRefineSaturation", range: 0...100, fallback: 100, format: .with(0))
                    HStack(spacing: Space.xs) {
                        Text("Point Curve").font(TypeStyle.label).frame(width: Compact.label, alignment: .leading)
                        let activePreset = PointCurvePreset.matching(session.postDevelop.curve("ToneCurvePV2012"))
                        NativeActionPopUp(
                            title: activePreset.rawValue,
                            entries: PointCurvePreset.selectable.map { preset in
                                .item(preset.rawValue, checked: activePreset == preset) {
                                    if let points = preset.points {
                                        session.postDevelop.setCurve(points, for: "ToneCurvePV2012")
                                        session.postDevelop.values["ToneCurveName2012"] = .text(preset.rawValue)
                                        session.commitNow(named: "Set Point Curve")
                                    }
                                }
                            },
                            pullsDown: false
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .frame(minHeight: Compact.rowHeight)
                }
            }
        }
        AdjustmentCard(title: "Color Mixer", isExpanded: session.cardExpanded("develop.post.mixer", default: hasMixerEdits)) {
            if hasMixerEdits {
                CardResetButton { resetMixer() }
            }
        } content: {
            SegmentRow(title: nil, selection: $mixerMode, options: MixerMode.allCases, label: \.rawValue)
            let modes = mixerMode == .all ? Array(MixerMode.allCases.dropLast()) : [mixerMode]
            ForEach(Array(modes.enumerated()), id: \.element) { modeIndex, mode in
                if mixerMode == .all {
                    if modeIndex > 0 {
                        Rectangle().fill(Color.panelBorder).frame(height: 0.5).padding(.vertical, Space.xxs)
                    }
                    CardHeading(title: mode.rawValue)
                }
                ForEach(Array(PostDevelopSettings.mixerBands.enumerated()), id: \.element) { index, band in
                    control(band, mode.rawValue + "Adjustment" + band, style: mode.track(for: index))
                }
            }
        }
        AdjustmentCard(title: "Color Grading", isExpanded: session.cardExpanded("develop.post.grading", default: hasGradingEdits)) {
            if hasGradingEdits {
                CardResetButton { resetAllGrading() }
            }
        } content: {
            HStack(alignment: .top, spacing: Space.xs) {
                Text("Range")
                    .font(TypeStyle.captionStrong)
                    .foregroundStyle(Color.textMuted)
                    .padding(.top, 4)
                Spacer()
                HStack(alignment: .top, spacing: 2) {
                    GradeRangeButton(range: .all, isSelected: gradeRange == .all, isActive: false) { gradeRange = .all }
                    Rectangle().fill(Color.panelBorder).frame(width: 0.5, height: 12).padding(.horizontal, 4).padding(.top, 4)
                    ForEach([GradeRange.shadow, .midtone, .highlight], id: \.self) { range in
                        GradeRangeButton(range: range, isSelected: gradeRange == range, isActive: isGradeActive(range)) {
                            gradeRange = range
                        }
                    }
                    Rectangle().fill(Color.panelBorder).frame(width: 0.5, height: 12).padding(.horizontal, 4).padding(.top, 4)
                    GradeRangeButton(range: .global, isSelected: gradeRange == .global, isActive: isGradeActive(.global)) {
                        gradeRange = .global
                    }
                }
            }
            ResponsiveWidthContainer { availW in
                let threeWayD = min(172, max(124, floor((availW - Space.m) / 2)))
                // Lock both 3-way and single-wheel views to the exact same stage height so switching
                // ranges never shrinks the card or shifts the scroll position.
                let unitHeight = threeWayD + 34
                let stageHeight = unitHeight * 2 + Space.m + Space.xxs * 2
                Group {
                    if gradeRange == .all {
                        VStack(spacing: Space.m) {
                            gradeUnit(.midtone, diameter: threeWayD)
                            HStack(alignment: .top, spacing: Space.m) {
                                gradeUnit(.shadow, diameter: threeWayD)
                                gradeUnit(.highlight, diameter: threeWayD)
                            }
                        }
                        .padding(.vertical, Space.xxs)
                    } else {
                        let singleHeaderHeight: CGFloat = 16
                        let singleSlidersHeight: CGFloat = Compact.rowHeight * 3 + Compact.rowSpacing * 2 + Space.xs
                        let singleWheelD = min(236, max(156, floor(min(availW * 0.78, stageHeight - singleSlidersHeight - singleHeaderHeight - Space.s))))
                        let activeHue = session.postDevelop.number(gradeRange.hue)
                        let active = isGradeActive(gradeRange)
                        VStack(spacing: Space.xs) {
                            Text(gradeRange.rawValue)
                                .font(TypeStyle.caption)
                                .foregroundStyle(active ? Color.textPrimary : Color.textSecondary)
                                .frame(maxWidth: .infinity, minHeight: singleHeaderHeight)
                                .overlay(alignment: .trailing) {
                                    HoldBypassEye(help: "Hold to preview without \(gradeRange.rawValue.lowercased()) grading") { bypassing in
                                        let keys: Set<String> = [gradeRange.hue, gradeRange.saturation, gradeRange.luminance]
                                        if bypassing {
                                            session.bypassedPostKeys.formUnion(keys)
                                        } else {
                                            session.bypassedPostKeys.subtract(keys)
                                        }
                                    }
                                    .opacity(active ? 1 : 0)
                                    .allowsHitTesting(active)
                                }
                            Spacer(minLength: 0)
                            gradeWheel(gradeRange)
                                .frame(width: singleWheelD, height: singleWheelD)
                                .frame(maxWidth: .infinity)
                            Spacer(minLength: 0)
                            VStack(spacing: Compact.rowSpacing) {
                                control("Hue", gradeRange.hue, range: 0...360, format: .with(0, "°"),
                                        style: .gradient(GradeWheel.sliderColors))
                                control("Saturation", gradeRange.saturation, range: 0...100, format: .with(0),
                                        style: .gradient([Color.wheelCenter,
                                                          Color(hue: (activeHue / 360).truncatingRemainder(dividingBy: 1),
                                                                saturation: 0.76, brightness: 0.70)]))
                                control("Luminance", gradeRange.luminance, style: .luminance)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: stageHeight)
            }
            Rectangle().fill(Color.panelBorder).frame(height: 0.5).padding(.vertical, Space.xxs)
            control("Blending", "ColorGradeBlending", range: 0...100, fallback: 50, format: .with(0))
            control("Balance", "SplitToningBalance")
        }
        if session.showsModule("develop.post.vignette", active: hasVignetteEdits) {
            AdjustmentCard(title: "Vignette", isExpanded: session.cardExpanded("develop.post.vignette")) {
                if hasVignetteEdits {
                    CardResetButton { resetVignette() }
                }
            } content: {
                control("Amount", "PostCropVignetteAmount")
                control("Midpoint", "PostCropVignetteMidpoint", range: 0...100, fallback: 50, format: .with(0))
                control("Roundness", "PostCropVignetteRoundness")
                control("Feather", "PostCropVignetteFeather", range: 0...100, fallback: 50, format: .with(0))
                control("Highlights", "PostCropVignetteHighlightContrast", range: 0...100, fallback: 0, format: .with(0))
            }
        }
        if session.showsModule("develop.post.calibration", active: hasCalibrationEdits) {
            AdjustmentCard(title: "Calibration", isExpanded: session.cardExpanded("develop.post.calibration")) {
                if hasCalibrationEdits {
                    CardResetButton { resetCalibration() }
                }
            } content: {
                control("Shadows Tint", "ShadowTint", style: .tint)
                CardHeading(title: "Red Primary").padding(.top, Space.xxs)
                control("Hue", "RedHue", style: MixerMode.hue.track(for: 0))
                control("Saturation", "RedSaturation", style: MixerMode.saturation.track(for: 0))
                CardHeading(title: "Green Primary").padding(.top, Space.xxs)
                control("Hue", "GreenHue", style: MixerMode.hue.track(for: 3))
                control("Saturation", "GreenSaturation", style: MixerMode.saturation.track(for: 3))
                CardHeading(title: "Blue Primary").padding(.top, Space.xxs)
                control("Hue", "BlueHue", style: MixerMode.hue.track(for: 5))
                control("Saturation", "BlueSaturation", style: MixerMode.saturation.track(for: 5))
            }
        }
    }

    private var hasBasicEdits: Bool {
        Self.basicKeys.contains { session.postDevelop.number($0) != 0 }
    }

    private var hasCurveEdits: Bool {
        !modifiedCurveModes.isEmpty || session.postDevelop.number("CurveRefineSaturation", default: 100) != 100
    }

    private var modifiedCurveModes: Set<ToneCurveMode> {
        var result = Set<ToneCurveMode>()
        if session.postDevelop.hasParametricCurveEdits {
            result.insert(.parametric)
        }
        for mode in [ToneCurveMode.pointRGB, .red, .green, .blue] {
            if let ch = mode.channel {
                let key = "ToneCurvePV2012" + (ch == .all ? "" : ch.label)
                if session.postDevelop.curve(key) != PostDevelopSettings.identityCurve {
                    result.insert(mode)
                }
            }
        }
        return result
    }

    private func numberBinding(_ key: String, fallback: Double = 0) -> Binding<Double> {
        Binding {
            session.postDevelop.number(key, default: fallback)
        } set: {
            session.postDevelop.setNumber($0, for: key)
        }
    }

    private func siblingCurves(excluding active: ChannelChoice) -> [(color: Color, points: [Int])] {
        guard active != .all else { return [] }
        return [ChannelChoice.red, .green, .blue].compactMap { ch in
            guard ch != active else { return nil }
            let pts = session.postDevelop.curve("ToneCurvePV2012" + ch.label)
            guard pts != PostDevelopSettings.identityCurve else { return nil }
            return (ch.color, pts)
        }
    }

    private var hasMixerEdits: Bool {
        for mode in [MixerMode.hue, .saturation, .luminance] {
            for band in PostDevelopSettings.mixerBands {
                if session.postDevelop.number(mode.rawValue + "Adjustment" + band) != 0 { return true }
            }
        }
        return false
    }

    private var hasGradingEdits: Bool {
        [GradeRange.shadow, .midtone, .highlight, .global].contains(where: isGradeActive)
            || session.postDevelop.number("ColorGradeBlending", default: 50) != 50
            || session.postDevelop.number("SplitToningBalance") != 0
    }

    private var hasVignetteEdits: Bool {
        session.postDevelop.number("PostCropVignetteAmount") != 0
    }

    private static let calibrationKeys = [
        "ShadowTint", "RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation"
    ]

    private var hasCalibrationEdits: Bool {
        Self.calibrationKeys.contains { session.postDevelop.number($0) != 0 }
    }

    private func resetVignette() {
        for key in [
            "PostCropVignetteAmount", "PostCropVignetteMidpoint", "PostCropVignetteFeather",
            "PostCropVignetteRoundness", "PostCropVignetteStyle", "PostCropVignetteHighlightContrast"
        ] {
            session.postDevelop.values.removeValue(forKey: key)
        }
        session.commitNow(named: "Reset Vignette")
    }

    private func resetCalibration() {
        for key in Self.calibrationKeys {
            session.postDevelop.values.removeValue(forKey: key)
        }
        session.commitNow(named: "Reset Calibration")
    }

    private func resetBasic() {
        for key in Self.basicKeys { session.postDevelop.values.removeValue(forKey: key) }
        session.commitNow(named: "Reset Post-Develop")
    }

    private func resetAllCurves() {
        session.postDevelop.resetParametricCurve()
        for suffix in ["", "Red", "Green", "Blue"] {
            session.postDevelop.values.removeValue(forKey: "ToneCurvePV2012" + suffix)
        }
        session.postDevelop.values.removeValue(forKey: "ToneCurveName2012")
        session.postDevelop.values.removeValue(forKey: "CurveRefineSaturation")
        session.commitNow(named: "Reset Tone Curve")
    }

    private func resetMixer() {
        for mode in [MixerMode.hue, .saturation, .luminance] {
            for band in PostDevelopSettings.mixerBands {
                session.postDevelop.values.removeValue(forKey: mode.rawValue + "Adjustment" + band)
            }
        }
        session.commitNow(named: "Reset Color Mixer")
    }

    private func resetAllGrading() {
        for range in [GradeRange.shadow, .midtone, .highlight, .global] {
            session.postDevelop.values.removeValue(forKey: range.hue)
            session.postDevelop.values.removeValue(forKey: range.saturation)
            session.postDevelop.values.removeValue(forKey: range.luminance)
        }
        session.postDevelop.values.removeValue(forKey: "ColorGradeBlending")
        session.postDevelop.values.removeValue(forKey: "SplitToningBalance")
        session.commitNow(named: "Reset Color Grading")
    }

    private var presetMenuEntries: [NativeActionPopUp.Entry] {
        var entries: [NativeActionPopUp.Entry] = [
            .item("None", checked: !session.postDevelop.isActive) {
                session.postDevelop = PostDevelopSettings()
                session.commitNow(named: "Clear Post-Develop")
            }
        ]
        let builtIn = BuiltInLooks.preset
        entries.append(.divider)
        entries.append(.header("Built-in"))
        entries.append(.item(BuiltInLooks.presetName, checked: session.postDevelop.presetName == BuiltInLooks.presetName) {
            apply(builtIn)
        })
        if !presets.isEmpty {
            entries.append(.divider)
            entries.append(.header("Lightroom Classic"))
            for preset in presets {
                let title = preset.settings.presetName ?? preset.id.lastPathComponent
                entries.append(.item(title, checked: session.postDevelop.presetName == title) { apply(preset.settings) })
            }
        }
        entries.append(.divider)
        entries.append(.item("Choose Preset Folder…") { choosePresets(folder: true) })
        entries.append(.item("Open XMP Preset…") { choosePresets(folder: false) })
        return entries
    }

    private var curveHistogram: [Double] {
        guard let histogram = session.histogram else { return [] }
        switch curveMode {
        case .parametric, .pointRGB: return histogram.luminance
        case .red: return histogram.red
        case .green: return histogram.green
        case .blue: return histogram.blue
        }
    }

    private func isGradeActive(_ range: GradeRange) -> Bool {
        switch range {
        case .all:
            return [.shadow, .midtone, .highlight].contains(where: isGradeActive)
        default:
            return session.postDevelop.number(range.saturation) != 0
                || session.postDevelop.number(range.luminance) != 0
        }
    }

    private func resetGrade(_ range: GradeRange) {
        session.postDevelop.setNumber(0, for: range.hue)
        session.postDevelop.setNumber(0, for: range.saturation)
        session.postDevelop.setNumber(0, for: range.luminance)
        session.commitNow(named: "Reset \(range.rawValue) Grading")
    }

    private func gradeUnit(_ range: GradeRange, diameter: CGFloat) -> some View {
        GradeUnitView(
            range: range,
            diameter: diameter,
            isActive: isGradeActive(range),
            hue: Binding { session.postDevelop.number(range.hue) } set: { session.postDevelop.setNumber($0, for: range.hue) },
            saturation: Binding { session.postDevelop.number(range.saturation) } set: { session.postDevelop.setNumber($0, for: range.saturation) },
            luminance: Binding { session.postDevelop.number(range.luminance) } set: { session.postDevelop.setNumber($0, for: range.luminance) },
            onSelect: { gradeRange = range },
            onBypass: { bypassing in
                let keys: Set<String> = [range.hue, range.saturation, range.luminance]
                if bypassing {
                    session.bypassedPostKeys.formUnion(keys)
                } else {
                    session.bypassedPostKeys.subtract(keys)
                }
            },
            onReset: { resetGrade(range) }
        )
    }

    private func gradeWheel(_ range: GradeRange) -> some View {
        GradeWheel(title: range.rawValue,
                   hue: Binding { session.postDevelop.number(range.hue) } set: { session.postDevelop.setNumber($0, for: range.hue) },
                   saturation: Binding { session.postDevelop.number(range.saturation) } set: { session.postDevelop.setNumber($0, for: range.saturation) },
                   showLiveHUD: false,
                   resetAll: { resetGrade(range) })
    }

    private func control(_ title: String, _ key: String, range: ClosedRange<Double> = -100...100,
                         fallback: Double = 0, format: UnitFormat = .with(0, signed: true),
                         step: Double = 1, style: TrackStyle = .neutral,
                         labelWidth: CGFloat = Compact.label, valueWidth: CGFloat = Compact.value) -> some View {
        SliderRow(title: title, value: Binding {
            session.postDevelop.number(key, default: fallback)
        } set: {
            session.postDevelop.setNumber($0, for: key)
        }, range: range, defaultValue: fallback, format: format, step: step, style: style,
        labelWidth: labelWidth, valueWidth: valueWidth,
        onScrub: { session.previewPostValue($0, for: key) },
        onScrubEnd: { session.finishPostValue($0, for: key) })
    }

    private func apply(_ preset: PostDevelopSettings) {
        presetError = nil
        session.postDevelop = preset
        session.commitNow(named: "Apply Preset")
    }

    private func choosePresets(folder: Bool) {
        guard let window = session.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = folder
        panel.canChooseFiles = !folder
        panel.allowedContentTypes = folder ? [.folder] : [UTType(filenameExtension: "xmp") ?? .xml]
        Task {
            guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
            if folder {
                let additional = await Task.detached(priority: .utility) { LightroomPreset.library(at: url) }.value
                let known = Set(presets.map(\.id))
                presets += additional.filter { !known.contains($0.id) }
                presetError = additional.isEmpty ? "No Lightroom Develop presets were found in this folder." : nil
            } else {
                do { apply(try LightroomPreset.read(url).settings) }
                catch { presetError = "This XMP file contains no readable Develop settings." }
            }
        }
    }
}

private enum MixerMode: String, CaseIterable {
    case hue = "Hue", saturation = "Saturation", luminance = "Luminance", all = "All"

    func track(for index: Int) -> TrackStyle {
        let hues: [Double] = [0, 28, 58, 120, 180, 228, 276, 326]
        let prev = hues[(index + hues.count - 1) % hues.count]
        let curr = hues[index]
        let next = hues[(index + 1) % hues.count]
        func swatch(_ h: Double, _ saturation: Double = 0.62, _ brightness: Double = 0.62) -> Color {
            Color(hue: (h + 360).truncatingRemainder(dividingBy: 360) / 360,
                  saturation: saturation, brightness: brightness)
        }
        switch self {
        case .hue: return .gradient([swatch(prev), swatch(curr), swatch(next)])
        case .saturation: return .gradient([swatch(curr, 0.04, 0.30), swatch(curr, 0.68, 0.64)])
        case .luminance: return .gradient([swatch(curr, 0.62, 0.14), swatch(curr, 0.54, 0.44), swatch(curr, 0.34, 0.84)])
        case .all: return .neutral
        }
    }
}

private enum PointCurvePreset: String, CaseIterable {
    case linear = "Linear"
    case mediumContrast = "Medium Contrast"
    case strongContrast = "Strong Contrast"
    case custom = "Custom"

    static let selectable: [Self] = [.linear, .mediumContrast, .strongContrast]

    var points: [Int]? {
        switch self {
        case .linear: PostDevelopSettings.identityCurve
        case .mediumContrast: [0, 0, 32, 22, 64, 56, 128, 128, 192, 196, 255, 255]
        case .strongContrast: [0, 0, 32, 16, 64, 50, 128, 128, 192, 202, 255, 255]
        case .custom: nil
        }
    }

    static func matching(_ current: [Int]) -> Self {
        for preset in selectable where preset.points == current {
            return preset
        }
        return .custom
    }
}

/// Measures offered horizontal width cleanly inside PanelColumn without collapsing vertical height.
private struct ResponsiveWidthContainer<Content: View>: View {
    @ViewBuilder var content: (CGFloat) -> Content
    @State private var measuredWidth: CGFloat = Size.panelMinWidth - 36

    var body: some View {
        content(measuredWidth)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if newWidth > 0 { measuredWidth = newWidth }
            }
    }
}

/// Press-and-hold eye icon that temporarily bypasses a grading wheel in preview without polluting undo.
private struct HoldBypassEye: View {
    let help: String
    let onBypass: (Bool) -> Void
    @State private var pressing = false
    @State private var hovering = false

    var body: some View {
        Image(systemName: pressing ? "eye.slash" : "eye")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(pressing || hovering ? Color.textPrimary : Color.textMuted)
            .frame(width: 16, height: 15)
            .background(pressing ? Color.controlHover : .clear, in: Circle())
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                if !pressing { pressing = true; onBypass(true) }
            }.onEnded { _ in
                if pressing { pressing = false; onBypass(false) }
            })
            .sensoryFeedback(.impact(weight: .light, intensity: 0.6), trigger: pressing)
            .onDisappear {
                if pressing { pressing = false; onBypass(false) }
            }
            .help(help)
            .accessibilityLabel(help)
    }
}

/// Complete 3-way wheel unit linking hover and drag states across title, wheel, and luminance bar.
private struct GradeUnitView: View {
    let range: GradeRange
    let diameter: CGFloat
    let isActive: Bool
    @Binding var hue: Double
    @Binding var saturation: Double
    @Binding var luminance: Double
    let onSelect: () -> Void
    let onBypass: (Bool) -> Void
    let onReset: () -> Void
    @State private var isHovered = false
    @State private var isDraggingWheel = false

    var body: some View {
        let trackWidth = max(48, diameter - 16)
        VStack(spacing: 2) {
            Button(range.rawValue, action: onSelect)
                .buttonStyle(.plain)
                .font(TypeStyle.caption)
                .foregroundStyle(isActive || isHovered || isDraggingWheel ? Color.textPrimary : Color.textSecondary)
                .frame(width: diameter, height: 14)
                .overlay(alignment: .trailing) {
                    HoldBypassEye(help: "Hold to preview without \(range.rawValue.lowercased()) grading", onBypass: onBypass)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                }
            GradeWheel(
                title: range.rawValue,
                hue: $hue,
                saturation: $saturation,
                unitHovered: isHovered,
                showLiveHUD: true,
                onDraggingChanged: { isDraggingWheel = $0 },
                resetAll: onReset
            )
            .frame(width: diameter, height: diameter)
            GradeLuminance(title: range.rawValue, value: $luminance)
                .frame(width: trackWidth)
        }
        .onHover { isHovered = $0 }
    }
}

private enum GradeRange: String, CaseIterable {
    case all = "3-Way", shadow = "Shadows", midtone = "Midtones", highlight = "Highlights", global = "Global"
    var symbol: String {
        switch self {
        case .all: "circles.hexagonpath"
        case .shadow: "moon.circle"
        case .midtone: "circle.lefthalf.filled"
        case .highlight: "sun.max.circle"
        case .global: "globe"
        }
    }
    private var stem: String {
        switch self {
        case .shadow: "ColorGradeShadow"
        case .midtone: "ColorGradeMidtone"
        case .highlight: "ColorGradeHighlight"
        case .all, .global: "ColorGradeGlobal"
        }
    }
    var hue: String {
        switch self {
        case .shadow: "SplitToningShadowHue"
        case .highlight: "SplitToningHighlightHue"
        default: stem + "Hue"
        }
    }
    var saturation: String {
        switch self {
        case .shadow: "SplitToningShadowSaturation"
        case .highlight: "SplitToningHighlightSaturation"
        default: stem + "Sat"
        }
    }
    var luminance: String { stem + "Lum" }
}

private struct GradeRangeButton: View {
    let range: GradeRange
    let isSelected: Bool
    let isActive: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: range.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? Color.textPrimary : (hovering ? Color.textPrimary.opacity(0.85) : Color.textSecondary))
                    .frame(width: 24, height: 20)
                    .background(
                        isSelected ? Color.segmentSelected : (hovering ? Color.controlHover : .clear),
                        in: RoundedRectangle(cornerRadius: Radius.small)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.small)
                            .strokeBorder(isSelected ? Color.segmentBorder : .clear, lineWidth: 0.5)
                    )
                Circle()
                    .fill(range != .all && isActive ? Color.textPrimary.opacity(0.7) : .clear)
                    .frame(width: 3, height: 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedbackStyle())
        .onHover { hovering = $0 }
        .sensoryFeedback(.selection, trigger: isSelected)
        .help(range.rawValue)
        .accessibilityLabel(range.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct GradeLuminance: View {
    let title: String
    @Binding var value: Double
    @Environment(\.commitEdit) private var commitEdit
    @State private var fineAnchor: CGFloat?
    @State private var fineStart: Double = 0
    @State private var isDragging = false
    @State private var isFine = false
    @State private var suppressDrag = false
    @State private var isHovering = false
    @State private var snapTrigger = 0
    @State private var resetTrigger = 0

    var body: some View {
        GeometryReader { geometry in
            Track(fraction: min(1, max(0, (value + 100) / 200)), origin: 0.5, style: .luminance,
                  isHovering: isHovering, isDragging: isDragging, isFine: isFine, isAtOrigin: abs(value) < 0.5)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    if !isDragging {
                        isDragging = true
                        if NSApp.currentEvent?.clickCount == 2 {
                            suppressDrag = true
                            let wasNonZero = abs(value) >= 0.5
                            withAnimation(Motion.detent) { value = 0 }
                            if wasNonZero { resetTrigger += 1 }
                            commitEdit()
                            return
                        }
                        suppressDrag = false
                    }
                    guard !suppressDrag else { return }
                    let usable = max(1, geometry.size.width - Track.thumbWidth)
                    let fine = NSEvent.modifierFlags.contains(.option)
                    isFine = fine
                    var next: Double
                    if fine {
                        if fineAnchor == nil { fineAnchor = drag.location.x; fineStart = value }
                        next = fineStart + Double((drag.location.x - (fineAnchor ?? 0)) / usable) * 200 * 0.15
                    } else {
                        fineAnchor = nil
                        let fraction = min(1, max(0, (drag.location.x - Track.thumbWidth / 2) / usable))
                        next = fraction * 200 - 100
                        if abs(next) < 3 {
                            if value != 0 { snapTrigger += 1 }
                            next = 0
                        }
                    }
                    value = min(100, max(-100, next.rounded()))
                }.onEnded { _ in
                    let wasSuppressed = suppressDrag
                    isDragging = false
                    isFine = false
                    suppressDrag = false
                    fineAnchor = nil
                    if !wasSuppressed { commitEdit() }
                })
        }
        .frame(height: 16)
        .focusable(interactions: .activate)
        .onMoveCommand { direction in
            let step = NSEvent.modifierFlags.contains(.shift) ? 10.0 : 1.0
            switch direction {
            case .left, .down: value = max(-100, value - step)
            case .right, .up: value = min(100, value + step)
            @unknown default: break
            }
            commitEdit()
        }
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
        .help("\(title) luminance: \(Int(value)) (double-click to reset)")
        .contextMenu {
            Button("Reset \(title) Luminance") {
                withAnimation(Motion.detent) { value = 0 }
                resetTrigger += 1
                commitEdit()
            }
        }
        .accessibilityRepresentation {
            Slider(value: $value, in: -100...100, step: 1) { Text(title + " luminance") }
        }
    }
}

private struct GradeWheel: View {
    let title: String
    @Binding var hue: Double
    @Binding var saturation: Double
    var unitHovered = false
    var showLiveHUD = false
    var onDraggingChanged: ((Bool) -> Void)?
    let resetAll: () -> Void
    @Environment(\.commitEdit) private var commitEdit
    @State private var dragAnchor: (point: CGPoint, hue: Double, sat: Double)?
    @State private var isDragging = false
    @State private var isFine = false
    @State private var isHueRingDrag = false
    @State private var localHovered = false
    @State private var suppressDrag = false
    @State private var snapTrigger = 0
    @State private var resetTrigger = 0

    /// Clean studio-calibrated hues that stay legible at rest and brighten under interaction.
    static let colors: [Color] = (0...24).map {
        Color(hue: Double($0 % 24) / 24, saturation: 0.78, brightness: 0.70)
    }

    static let sliderColors: [Color] = (0...24).map {
        Color(hue: Double($0 % 24) / 24, saturation: 0.80, brightness: 0.74)
    }

    private var isHovered: Bool { unitHovered || localHovered }

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let center = size / 2
            let outerMargin: CGFloat = 9
            let wheelDiameter = max(24, size - outerMargin * 2)
            let wheelRadius = wheelDiameter / 2
            let radius = max(1, wheelRadius - 6)
            let clampedSat = min(max(saturation, 0), 100)
            let angle = hue * .pi / 180
            let distance = radius * clampedSat / 100
            let handle = CGPoint(x: center + cos(angle) * distance, y: center - sin(angle) * distance)
            let pipRadius = wheelRadius + 4.5
            let pipPoint = CGPoint(x: center + cos(angle) * pipRadius, y: center - sin(angle) * pipRadius)
            let engaged = isHovered || isDragging
            let handleSize: CGFloat = isDragging ? 11.5 : (isHovered ? 10.5 : 10)
            let pipSize: CGFloat = isHueRingDrag ? 8.5 : (isHovered ? 7.5 : 7)
            ZStack {
                // Counter-clockwise hue progression from 3 o'clock Red (matching Lightroom Classic):
                // 0° Red (3:00), 60° Yellow (1:00), 120° Green (11:00), 180° Cyan (9:00), 240° Blue (7:00), 300° Magenta (5:00).
                ZStack {
                    Circle()
                        .fill(AngularGradient(colors: Array(Self.colors.reversed()), center: .center))
                    Circle()
                        .fill(RadialGradient(stops: [
                            .init(color: Color.wheelCenter.opacity(0.92), location: 0),
                            .init(color: Color.wheelCenter.opacity(0.42), location: 0.24),
                            .init(color: Color.wheelCenter.opacity(0.08), location: 0.56),
                            .init(color: .clear, location: 0.88)
                        ], center: .center, startRadius: 0, endRadius: wheelRadius))
                }
                .frame(width: wheelDiameter, height: wheelDiameter)
                .brightness(isDragging ? 0.06 : (isHovered ? 0.04 : 0))
                .animation(Motion.tactile, value: engaged)

                // Precision reticle (faint 50% ring + 4 cardinal ticks), visible only while hovering/dragging
                if engaged {
                    ZStack {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                            .frame(width: wheelDiameter * 0.5, height: wheelDiameter * 0.5)
                        Path { path in
                            let tick: CGFloat = 4
                            path.move(to: CGPoint(x: center, y: outerMargin + 1))
                            path.addLine(to: CGPoint(x: center, y: outerMargin + 1 + tick))
                            path.move(to: CGPoint(x: center, y: size - outerMargin - 1))
                            path.addLine(to: CGPoint(x: center, y: size - outerMargin - 1 - tick))
                            path.move(to: CGPoint(x: outerMargin + 1, y: center))
                            path.addLine(to: CGPoint(x: outerMargin + 1 + tick, y: center))
                            path.move(to: CGPoint(x: size - outerMargin - 1, y: center))
                            path.addLine(to: CGPoint(x: size - outerMargin - 1 - tick, y: center))
                        }
                        .stroke(Color.white.opacity(0.26), lineWidth: 0.75)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                Circle()
                    .strokeBorder(Color.black.opacity(0.5), lineWidth: 1)
                    .frame(width: wheelDiameter, height: wheelDiameter)
                Circle()
                    .inset(by: 1)
                    .strokeBorder(Color.white.opacity(isDragging ? 0.34 : (isHovered ? 0.22 : 0.10)), lineWidth: 0.75)
                    .frame(width: wheelDiameter, height: wheelDiameter)
                    .animation(Motion.tactile, value: engaged)

                // Orbiting outer hue indicator pip
                Circle()
                    .fill(clampedSat > 0
                          ? Color(hue: (hue / 360).truncatingRemainder(dividingBy: 1), saturation: 0.78, brightness: 0.74)
                          : (engaged ? Color(white: 0.58) : Color(white: 0.42)))
                    .overlay(Circle().strokeBorder(engaged ? Color.white.opacity(0.55) : Color.black.opacity(0.45), lineWidth: 0.75))
                    .frame(width: pipSize, height: pipSize)
                    .position(pipPoint)
                    .animation(Motion.tactile, value: engaged)
                    .animation(Motion.tactile, value: isHueRingDrag)

                // Center neutral anchor; illuminates when locked at neutral during interaction
                Circle()
                    .strokeBorder(engaged && clampedSat < 1 ? Color.white.opacity(0.75) : Color.black.opacity(0.45), lineWidth: 1)
                    .frame(width: 5.5, height: 5.5)
                    .position(x: center, y: center)

                // Tether from neutral center to active handle (extends to rim during hue-ring lock)
                if clampedSat > 1 || isHueRingDrag {
                    let rayEnd = isHueRingDrag
                        ? CGPoint(x: center + cos(angle) * wheelRadius, y: center - sin(angle) * wheelRadius)
                        : handle
                    Path { path in
                        path.move(to: CGPoint(x: center, y: center))
                        path.addLine(to: rayEnd)
                    }
                    .stroke(Color.white.opacity(isHueRingDrag ? 0.42 : 0.34), lineWidth: 1)
                }

                // Active color handle
                Circle()
                    .fill(clampedSat > 0
                          ? Color(hue: (hue / 360).truncatingRemainder(dividingBy: 1),
                                  saturation: clampedSat / 100 * 0.80, brightness: 0.74)
                          : (engaged ? Color(white: 0.56) : Color(white: 0.46)))
                    .overlay {
                        if isFine {
                            Circle().fill(Color.white).frame(width: 2.5, height: 2.5)
                        }
                    }
                    .overlay(Circle().strokeBorder(Color.white.opacity(engaged ? 0.98 : 0.88), lineWidth: isDragging ? 1.75 : 1.5))
                    .shadow(color: .black.opacity(0.5), radius: isDragging ? 2 : 1.2, y: 0.5)
                    .frame(width: handleSize, height: handleSize)
                    .position(handle)
                    .animation(Motion.tactile, value: isDragging)
                    .animation(Motion.tactile, value: isHovered)

                // Transient live readout while dragging in 3-way view (zero resting clutter)
                if showLiveHUD && isDragging {
                    let text = clampedSat < 1 ? "Neutral" : "\(Int(hue.rounded()))° · \(Int(clampedSat.rounded()))"
                    ScopeChip { Text(text) }
                        .position(x: center, y: handle.y > center ? outerMargin + 14 : size - outerMargin - 14)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .onHover { localHovered = $0 }
            .pointerStyle(isDragging ? .grabActive : .grabIdle)
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                if !isDragging {
                    isDragging = true
                    onDraggingChanged?(true)
                    if NSApp.currentEvent?.clickCount == 2 {
                        suppressDrag = true
                        let wasEdited = saturation > 0 || hue != 0
                        withAnimation(Motion.detent) { hue = 0; saturation = 0 }
                        if wasEdited { resetTrigger += 1 }
                        commitEdit()
                        return
                    }
                    suppressDrag = false
                }
                guard !suppressDrag else { return }
                let flags = NSEvent.modifierFlags
                isFine = flags.contains(.option)
                let dx = drag.location.x - center
                let dy = drag.location.y - center
                let startedOutside = hypot(drag.startLocation.x - center, drag.startLocation.y - center) > wheelRadius - 2
                isHueRingDrag = startedOutside || flags.contains(.command)
                if flags.contains(.option) {
                    if dragAnchor == nil { dragAnchor = (drag.location, hue, saturation) }
                    let anchor = dragAnchor!
                    let startAngle = anchor.hue * .pi / 180
                    let startDist = radius * anchor.sat / 100
                    let sx = startDist * cos(startAngle) + (drag.location.x - anchor.point.x) * 0.2
                    let sy = -startDist * sin(startAngle) + (drag.location.y - anchor.point.y) * 0.2
                    let nextSat = min(100, (hypot(sx, sy) * 100 / radius).rounded())
                    saturation = nextSat
                    if nextSat > 0 {
                        hue = ((atan2(-sy, sx) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)).rounded()
                    }
                } else {
                    dragAnchor = nil
                    let rawSat = min(100, (hypot(dx, dy) * 100 / radius).rounded())
                    let rawHue = ((atan2(-dy, dx) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)).rounded()
                    if flags.contains(.shift) {
                        saturation = rawSat < 2 ? 0 : rawSat
                    } else if flags.contains(.command) || startedOutside {
                        if hypot(dx, dy) > 2 {
                            hue = rawHue
                            if startedOutside && saturation == 0 { saturation = 25 }
                        }
                    } else {
                        if rawSat < 2 {
                            if saturation != 0 { snapTrigger += 1 }
                            saturation = 0
                        } else {
                            saturation = rawSat
                            hue = rawHue
                        }
                    }
                }
            }.onEnded { _ in
                let wasSuppressed = suppressDrag
                isDragging = false
                isFine = false
                isHueRingDrag = false
                suppressDrag = false
                dragAnchor = nil
                onDraggingChanged?(false)
                if !wasSuppressed { commitEdit() }
            })
        }
        .aspectRatio(1, contentMode: .fit)
        .sensoryFeedback(.alignment, trigger: snapTrigger)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
        .help("\(title): Hue \(Int(hue))°, Saturation \(Int(saturation)) (double-click to reset, ⌥ fine, ⇧ lock hue, ⌘ lock sat)")
        .contextMenu {
            Button("Reset \(title)") {
                withAnimation(Motion.detent) { resetAll() }
                resetTrigger += 1
            }
        }
        .accessibilityLabel(title + " color wheel")
        .accessibilityValue("\(Int(hue)) degrees, \(Int(saturation)) saturation")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: saturation = min(100, saturation + 1)
            case .decrement: saturation = max(0, saturation - 1)
            @unknown default: break
            }
            commitEdit()
        }
    }
}

/// Compact inline scrubbable/editable coordinate pair (`Input 255`) attached directly beneath the curve plot.
private struct InlineCurveCoordinate: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    @Environment(\.commitEdit) private var commitEdit
    @State private var startValue: Double?
    @State private var isHovering = false
    @State private var resetTrigger = 0

    var body: some View {
        HStack(spacing: Space.xxs) {
            Text(title)
                .font(TypeStyle.caption)
                .foregroundStyle(startValue != nil || isHovering ? Color.textPrimary : Color.textMuted)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
                .onTapGesture(count: 2) {
                    value = defaultValue
                    resetTrigger += 1
                    commitEdit()
                }
                .gesture(scrub)
                .pointerStyle(.columnResize)
            EditableValue(value: $value, range: range, defaultValue: defaultValue,
                          format: .with(0), alignment: .leading, isEmphasized: startValue != nil)
                .frame(width: 36)
                .gesture(scrub)
        }
        .frame(height: Compact.rowHeight)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
    }

    private var scrub: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { drag in
                if startValue == nil { startValue = value }
                let fine = NSEvent.modifierFlags.contains(.option) ? 0.2 : 1.0
                let next = (startValue ?? value) + Double(drag.translation.width) * 0.7 * fine
                value = min(max(next.rounded(), range.lowerBound), range.upperBound)
            }
            .onEnded { _ in
                startValue = nil
                commitEdit()
            }
    }
}

private struct PostCurveEditor: View {
    @Binding var points: [Int]
    let histogram: () -> [Double]
    let siblingCurves: [(color: Color, points: [Int])]
    let tint: Color
    let channelName: String
    let resetAll: () -> Void

    @State private var selection = 0
    @State private var dragging = false
    @State private var selectedExistingOnDown = false
    @State private var movedDuringDrag = false
    @State private var suppressDrag = false
    @State private var removingPoint = false
    @State private var hoverLocation: CGPoint?
    @State private var fineAnchor: (point: CGPoint, x: Double, y: Double)?
    @State private var lastTap: (time: Date, index: Int, location: CGPoint)?
    @State private var addTrigger = 0
    @State private var detachTrigger = 0
    @State private var resetTrigger = 0
    @FocusState private var isFocused: Bool
    @Environment(\.commitEdit) private var commitEdit

    private var inset: CGFloat { 10 }
    private var hitRadius: CGFloat { 12 }
    private var detachMargin: CGFloat { 24 }

    private var count: Int { points.count / 2 }
    private var index: Int { min(max(selection, 0), max(0, count - 1)) }
    private var isIdentity: Bool { points == PostDevelopSettings.identityCurve }

    private var displayedPoints: [Int] {
        guard removingPoint, index > 0, index < count - 1 else { return points }
        var copy = points
        copy.removeSubrange((index * 2)...(index * 2 + 1))
        return copy
    }

    private var xRange: ClosedRange<Double> {
        let lower = index > 0 ? Double(points[(index - 1) * 2] + 1) : 0
        let upper = index < count - 1 ? Double(points[(index + 1) * 2] - 1) : 255
        return lower...max(lower, upper)
    }

    private var defaultPoint: (x: Double, y: Double) {
        if index == 0 { return (0, 0) }
        if index == count - 1 { return (255, 255) }
        let x = Double(points[index * 2])
        return (x, x)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ResponsiveWidthContainer { availW in
                let side = min(320, max(180, floor(availW)))
                GeometryReader { geometry in
                    let histogram = histogram()
                    let size = geometry.size
                    let plot = plotRect(for: size)
                    Canvas { context, _ in
                        // Subtle recessed well directly on the plot bounds
                        context.fill(Path(plot), with: .color(Color.black.opacity(0.24)))

                        // Subtle vertical-gradient histogram inside the plot rect
                        if let peak = histogram.max(), peak > 0, histogram.count > 1 {
                            var silhouette = Path()
                            silhouette.move(to: CGPoint(x: plot.minX, y: plot.maxY))
                            for (i, bin) in histogram.enumerated() {
                                let hx = plot.minX + plot.width * Double(i) / Double(histogram.count - 1)
                                let hy = plot.maxY - plot.height * sqrt(bin / peak) * 0.82
                                silhouette.addLine(to: CGPoint(x: hx, y: hy))
                            }
                            silhouette.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
                            silhouette.closeSubpath()
                            context.fill(
                                silhouette,
                                with: .linearGradient(
                                    Gradient(colors: [tint.opacity(0.16), tint.opacity(0.04)]),
                                    startPoint: CGPoint(x: plot.midX, y: plot.minY),
                                    endPoint: CGPoint(x: plot.midX, y: plot.maxY)
                                )
                            )
                        }

                        // Subtle 16x16 minor subdivisions + 4x4 major grid inside plot
                        var minorGrid = Path()
                        for i in 1..<16 where !i.isMultiple(of: 4) {
                            let gx = plot.minX + plot.width * Double(i) / 16
                            let gy = plot.minY + plot.height * Double(i) / 16
                            minorGrid.move(to: CGPoint(x: gx, y: plot.minY)); minorGrid.addLine(to: CGPoint(x: gx, y: plot.maxY))
                            minorGrid.move(to: CGPoint(x: plot.minX, y: gy)); minorGrid.addLine(to: CGPoint(x: plot.maxX, y: gy))
                        }
                        context.stroke(minorGrid, with: .color(Color.white.opacity(0.035)), lineWidth: 1)

                        var majorGrid = Path()
                        for i in 1..<4 {
                            let gx = plot.minX + plot.width * Double(i) / 4
                            let gy = plot.minY + plot.height * Double(i) / 4
                            majorGrid.move(to: CGPoint(x: gx, y: plot.minY)); majorGrid.addLine(to: CGPoint(x: gx, y: plot.maxY))
                            majorGrid.move(to: CGPoint(x: plot.minX, y: gy)); majorGrid.addLine(to: CGPoint(x: plot.maxX, y: gy))
                        }
                        context.stroke(majorGrid, with: .color(Color.white.opacity(0.10)), lineWidth: 1)

                        // Crisp plot border (subtly emphasized on keyboard focus)
                        context.stroke(Path(plot),
                                       with: .color(Color.white.opacity(isFocused ? 0.36 : 0.18)),
                                       lineWidth: 1)

                        // Diagonal identity reference line aligned to exact plot corners
                        var reference = Path()
                        reference.move(to: CGPoint(x: plot.minX, y: plot.maxY))
                        reference.addLine(to: CGPoint(x: plot.maxX, y: plot.minY))
                        context.stroke(reference, with: .color(Color.white.opacity(0.22)), lineWidth: 1)

                        // Oscilloscope axis crosshairs ONLY while actively dragging a knot
                        if dragging && !removingPoint {
                            let activePt = location(index, in: plot)
                            var cross = Path()
                            cross.move(to: CGPoint(x: activePt.x, y: plot.minY))
                            cross.addLine(to: CGPoint(x: activePt.x, y: plot.maxY))
                            cross.move(to: CGPoint(x: plot.minX, y: activePt.y))
                            cross.addLine(to: CGPoint(x: plot.maxX, y: activePt.y))
                            context.stroke(cross, with: .color(Color.white.opacity(0.16)),
                                           style: StrokeStyle(lineWidth: 0.75, dash: [2, 2]))
                        }

                        // Faint sibling RGB channel curves for visual cross-channel balancing
                        for sibling in siblingCurves {
                            let sibSamples = PostDevelopSettings.sampleCurve(sibling.points)
                            var sibPath = Path()
                            for (sampleIndex, value) in sibSamples.enumerated() {
                                let pt = CGPoint(x: plot.minX + plot.width * Double(sampleIndex) / 255,
                                                 y: plot.maxY - plot.height * Double(value))
                                if sampleIndex == 0 { sibPath.move(to: pt) } else { sibPath.addLine(to: pt) }
                            }
                            context.stroke(sibPath, with: .color(sibling.color.opacity(0.24)),
                                           style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
                        }

                        // Smooth Natural Cubic Spline curve
                        let samples = PostDevelopSettings.sampleCurve(displayedPoints)
                        var curve = Path()
                        for (sampleIndex, value) in samples.enumerated() {
                            let pt = CGPoint(x: plot.minX + plot.width * Double(sampleIndex) / 255,
                                             y: plot.maxY - plot.height * Double(value))
                            if sampleIndex == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
                        }
                        context.stroke(curve, with: .color(tint),
                                       style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))

                        // Find hovered knot (if any) for pre-grab bloom
                        let hoveredKnot: Int? = {
                            guard let hover = hoverLocation, !dragging else { return nil }
                            guard let nearest = (0..<count).min(by: {
                                let p0 = location($0, in: plot), p1 = location($1, in: plot)
                                return hypot(p0.x - hover.x, p0.y - hover.y) < hypot(p1.x - hover.x, p1.y - hover.y)
                            }) else { return nil }
                            let p = location(nearest, in: plot)
                            return hypot(p.x - hover.x, p.y - hover.y) <= hitRadius ? nearest : nil
                        }()

                        // Subtle hover preview dot on the curve when pointer is not near an existing knot
                        if let hover = hoverLocation, !dragging, hoveredKnot == nil,
                           plot.insetBy(dx: -6, dy: -6).contains(hover) {
                            let sampleX = Int((255 * min(max((hover.x - plot.minX) / plot.width, 0), 1)).rounded())
                            let cy = plot.maxY - plot.height * Double(samples[min(255, max(0, sampleX))])
                            let cx = plot.minX + plot.width * Double(sampleX) / 255
                            let preview = Path(ellipseIn: CGRect(x: cx - 3.5, y: cy - 3.5, width: 7, height: 7))
                            context.stroke(preview, with: .color(tint.opacity(0.65)), lineWidth: 1.25)
                        }

                        // Circular control point handles centered on plot (unclipped at all corners)
                        for i in 0..<count {
                            let point = location(i, in: plot)
                            let isSelected = i == index
                            let isHoveredKnot = i == hoveredKnot
                            let isRemoving = isSelected && removingPoint
                            let diameter: CGFloat = (isSelected && dragging) ? 10 : (isSelected || isHoveredKnot ? 9 : 8)
                            let radius = diameter / 2
                            let marker = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius,
                                                                width: diameter, height: diameter))
                            let opacity: Double = isRemoving ? 0.3 : 1.0
                            if isHoveredKnot || (isSelected && dragging && !removingPoint) {
                                let halo = Path(ellipseIn: CGRect(x: point.x - radius - 3, y: point.y - radius - 3,
                                                                  width: diameter + 6, height: diameter + 6))
                                context.stroke(halo, with: .color(tint.opacity(0.35)), lineWidth: 1.25)
                            }
                            if isSelected {
                                context.fill(marker, with: .color(Color.white.opacity(opacity)))
                                context.stroke(marker, with: .color(Color.black.opacity(0.65 * opacity)), lineWidth: 1.25)
                            } else {
                                context.fill(marker, with: .color(Color(white: 0.08).opacity(opacity)))
                                context.stroke(marker, with: .color(Color.scopeText.opacity(opacity)), lineWidth: 1.4)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case let .active(loc): hoverLocation = loc
                        case .ended: hoverLocation = nil
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag($0, plot: plot) }.onEnded { endDrag($0) })
                    .accessibilityHidden(true)
                }
                .frame(width: side, height: side)
                .focusable(interactions: .activate)
                .focused($isFocused)
                .onKeyPress(keys: [.delete, .deleteForward]) { _ in
                    guard removeSelectedPoint() else { return .ignored }
                    return .handled
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    let step = press.modifiers.contains(.shift) ? 10 : 1
                    switch press.key {
                    case .leftArrow: update(0, value: points[index * 2] - step)
                    case .rightArrow: update(0, value: points[index * 2] + step)
                    case .upArrow: update(1, value: points[index * 2 + 1] + step)
                    default: update(1, value: points[index * 2 + 1] - step)
                    }
                    commitEdit()
                    return .handled
                }
                .contextMenu {
                    Button("Delete Point") { _ = removeSelectedPoint() }
                        .disabled(index == 0 || index == count - 1)
                    Divider()
                    Button("Reset \(channelName) Curve") { resetChannel() }
                        .disabled(isIdentity)
                    Button("Reset All Curves", action: resetAll)
                }
                .help("Click to add a point, drag to shape, double-click, press Delete, or drag off the graph to remove. ⌥ for fine control.")
            }

            // Selected knot coordinates directly attached to the curve plot, aligned to the plot frame
            HStack(spacing: Space.m) {
                InlineCurveCoordinate(title: "In", value: coordinate(0), range: xRange, defaultValue: defaultPoint.x)
                InlineCurveCoordinate(title: "Out", value: coordinate(1), range: 0...255, defaultValue: defaultPoint.y)
                Spacer(minLength: 0)
                Button { resetChannel() } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isIdentity ? Color.textSubtle : Color.textSecondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressFeedbackStyle())
                .disabled(isIdentity)
                .help("Reset \(channelName) curve")
                .accessibilityLabel("Reset \(channelName) curve")
            }
            .padding(.horizontal, inset)
        }
        .sensoryFeedback(.selection, trigger: addTrigger)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.65), trigger: detachTrigger)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
        .onChange(of: points) { selection = min(selection, max(0, count - 1)) }
    }

    private func plotRect(for size: CGSize) -> CGRect {
        CGRect(x: inset, y: inset, width: max(1, size.width - inset * 2), height: max(1, size.height - inset * 2))
    }

    private func location(_ i: Int, in plot: CGRect) -> CGPoint {
        CGPoint(x: plot.minX + plot.width * Double(points[i * 2]) / 255,
                y: plot.maxY - plot.height * Double(points[i * 2 + 1]) / 255)
    }

    private func curveValue(for position: CGPoint, in plot: CGRect) -> (Int, Int) {
        (Int((255 * min(max((position.x - plot.minX) / plot.width, 0), 1)).rounded()),
         Int((255 * min(max((plot.maxY - position.y) / plot.height, 0), 1)).rounded()))
    }

    private func coordinate(_ component: Int) -> Binding<Double> {
        Binding { Double(points[index * 2 + component]) } set: { update(component, value: Int($0.rounded())) }
    }

    private func update(_ component: Int, value: Int) {
        var edited = points
        let current = index * 2 + component
        let lower = component == 0 && index > 0 ? edited[current - 2] + 1 : 0
        let upper = component == 0 && index < count - 1 ? edited[current + 2] - 1 : 255
        edited[current] = min(max(value, lower), upper)
        points = edited
    }

    private func drag(_ gesture: DragGesture.Value, plot: CGRect) {
        guard plot.width > 0, plot.height > 0 else { return }
        if !dragging {
            dragging = true
            isFocused = true
            movedDuringDrag = false
            selectedExistingOnDown = false
            removingPoint = false
            suppressDrag = false
            fineAnchor = nil
            if let nearest = (0..<count).min(by: {
                let p0 = location($0, in: plot), p1 = location($1, in: plot)
                return hypot(p0.x - gesture.startLocation.x, p0.y - gesture.startLocation.y)
                    < hypot(p1.x - gesture.startLocation.x, p1.y - gesture.startLocation.y)
            }), hypot(location(nearest, in: plot).x - gesture.startLocation.x,
                      location(nearest, in: plot).y - gesture.startLocation.y) <= hitRadius {
                if let prev = lastTap,
                   prev.index == nearest,
                   Date().timeIntervalSince(prev.time) < 0.35,
                   hypot(prev.location.x - gesture.startLocation.x, prev.location.y - gesture.startLocation.y) < 8 {
                    selection = nearest
                    lastTap = nil
                    suppressDrag = true
                    handleDoubleClick(on: nearest)
                    return
                }
                selection = nearest
                selectedExistingOnDown = true
            } else {
                lastTap = nil
                let (x, rawY) = curveValue(for: gesture.startLocation, in: plot)
                let samples = PostDevelopSettings.sampleCurve(points)
                let curveY = Int((Double(samples[min(255, max(0, x))]) * 255).rounded())
                let curveScreenY = plot.maxY - plot.height * Double(curveY) / 255
                let initialY = abs(gesture.startLocation.y - curveScreenY) <= 14 ? curveY : rawY
                insert(x: x, y: initialY)
            }
        }
        guard !suppressDrag else { return }
        if hypot(gesture.translation.width, gesture.translation.height) > 2 {
            movedDuringDrag = true
        }
        // Selecting an existing point never teleports it until the pointer actually moves.
        if selectedExistingOnDown && !movedDuringDrag { return }
        // Dragging an interior point well outside the graph detaches & removes it (Lightroom convention)
        let interior = index > 0 && index < count - 1
        if interior && !plot.insetBy(dx: -detachMargin, dy: -detachMargin).contains(gesture.location) {
            if !removingPoint { detachTrigger += 1 }
            removingPoint = true
            return
        }
        removingPoint = false
        if NSEvent.modifierFlags.contains(.option) {
            if fineAnchor == nil {
                fineAnchor = (gesture.location, Double(points[index * 2]), Double(points[index * 2 + 1]))
            }
            let anchor = fineAnchor!
            let dx = Double((gesture.location.x - anchor.point.x) / plot.width) * 255 * 0.2
            let dy = Double((anchor.point.y - gesture.location.y) / plot.height) * 255 * 0.2
            update(0, value: Int((anchor.x + dx).rounded()))
            update(1, value: Int((anchor.y + dy).rounded()))
        } else {
            fineAnchor = nil
            let (x, y) = curveValue(for: gesture.location, in: plot)
            update(0, value: x)
            update(1, value: y)
        }
    }

    private func endDrag(_ gesture: DragGesture.Value) {
        let shouldCommit = !selectedExistingOnDown || movedDuringDrag
        if !suppressDrag {
            if removingPoint {
                _ = removeSelectedPoint()
            } else if !movedDuringDrag {
                lastTap = (Date(), index, gesture.startLocation)
            } else {
                lastTap = nil
            }
        }
        dragging = false
        selectedExistingOnDown = false
        removingPoint = false
        suppressDrag = false
        fineAnchor = nil
        if shouldCommit {
            commitEdit()
        }
    }

    private func handleDoubleClick(on pointIndex: Int) {
        if pointIndex > 0 && pointIndex < count - 1 {
            _ = removeSelectedPoint()
        } else if pointIndex == 0 {
            var edited = points
            edited[0] = 0; edited[1] = 0
            points = edited
        } else if pointIndex == count - 1 {
            var edited = points
            edited[edited.count - 2] = 255; edited[edited.count - 1] = 255
            points = edited
        }
    }

    @discardableResult
    private func removeSelectedPoint() -> Bool {
        guard index > 0, index < count - 1 else { return false }
        points.removeSubrange((index * 2)...(index * 2 + 1))
        selection = max(0, index - 1)
        commitEdit()
        return true
    }

    private func resetChannel() {
        points = PostDevelopSettings.identityCurve
        selection = 0
        resetTrigger += 1
        commitEdit()
    }

    private func insert(x: Int, y: Int) {
        let values = stride(from: 0, to: points.count, by: 2).map { points[$0] }
        if let existing = values.firstIndex(of: x) { selection = existing; return }
        let position = values.firstIndex(where: { $0 > x }) ?? count
        points.insert(contentsOf: [x, y], at: position * 2)
        selection = position
        addTrigger += 1
    }
}

// MARK: - Tone Curve Mode Switcher & Exact Lightroom Classic Parametric Curve Editor

private enum ToneCurveMode: String, CaseIterable, Hashable {
    case parametric = "Parametric"
    case pointRGB = "Point RGB"
    case red = "Red"
    case green = "Green"
    case blue = "Blue"

    var channel: ChannelChoice? {
        switch self {
        case .parametric: nil
        case .pointRGB: .all
        case .red: .red
        case .green: .green
        case .blue: .blue
        }
    }
}

private struct ToneCurveModeSelector: View {
    @Binding var selection: ToneCurveMode
    var modified: Set<ToneCurveMode> = []

    var body: some View {
        HStack(alignment: .top, spacing: Space.xs) {
            Text("Adjust")
                .font(TypeStyle.captionStrong)
                .foregroundStyle(Color.textMuted)
                .padding(.top, 4)
            Spacer()
            HStack(alignment: .top, spacing: 3) {
                modeButton(.parametric)
                Rectangle()
                    .fill(Color.panelBorder)
                    .frame(width: 0.5, height: 12)
                    .padding(.horizontal, 3)
                    .padding(.top, 4)
                modeButton(.pointRGB)
                modeButton(.red)
                modeButton(.green)
                modeButton(.blue)
            }
        }
    }

    @ViewBuilder
    private func modeButton(_ mode: ToneCurveMode) -> some View {
        let isSelected = selection == mode
        let isModified = modified.contains(mode)
        Button {
            selection = mode
        } label: {
            VStack(spacing: 2) {
                ZStack {
                    if mode == .parametric {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isSelected ? Color.textPrimary : Color.textSecondary)
                            .frame(width: 20, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(isSelected ? Color.white.opacity(0.14) : .clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(isSelected ? Color.white.opacity(0.28) : .clear, lineWidth: 0.75)
                            )
                    } else if mode == .pointRGB {
                        Circle()
                            .fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                            .frame(width: 11, height: 11)
                            .overlay(Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 0.5))
                            .padding(3)
                            .overlay(Circle().strokeBorder(isSelected ? Color.textPrimary : .clear, lineWidth: 1.25))
                            .frame(width: 18, height: 18)
                    } else {
                        let dotColor: Color = mode == .red ? ChannelChoice.red.color
                            : (mode == .green ? ChannelChoice.green.color : ChannelChoice.blue.color)
                        Circle()
                            .fill(dotColor)
                            .frame(width: 10, height: 10)
                            .padding(3.5)
                            .overlay(Circle().strokeBorder(isSelected ? Color.textPrimary : .clear, lineWidth: 1.25))
                            .frame(width: 18, height: 18)
                    }
                }
                Circle()
                    .fill(isModified ? Color.textSecondary : .clear)
                    .frame(width: 3, height: 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(mode.rawValue + " Curve")
        .accessibilityLabel(mode.rawValue + " Curve")
    }
}

private struct ParametricCurveEditor: View {
    @Binding var shadows: Double
    @Binding var darks: Double
    @Binding var lights: Double
    @Binding var highlights: Double
    @Binding var shadowSplit: Double
    @Binding var midtoneSplit: Double
    @Binding var highlightSplit: Double
    let histogram: () -> [Double]
    let resetParametric: () -> Void
    let resetAll: () -> Void

    @Environment(\.commitEdit) private var commitEdit
    @State private var hoverLocation: CGPoint?
    @State private var draggingRegion: Int? = nil       // 0=Shadows, 1=Darks, 2=Lights, 3=Highlights
    @State private var dragRegionAnchor: (y: CGFloat, value: Double)?
    @State private var draggingSplit: Int? = nil        // 0=ShadowSplit, 1=MidtoneSplit, 2=HighlightSplit
    @State private var resetTrigger = 0

    private let inset: CGFloat = 10
    private let splitBarHeight: CGFloat = 16

    private var isIdentity: Bool {
        abs(shadows) < 0.001 && abs(darks) < 0.001 && abs(lights) < 0.001 && abs(highlights) < 0.001
            && abs(shadowSplit - 25) < 0.001 && abs(midtoneSplit - 50) < 0.001 && abs(highlightSplit - 75) < 0.001
    }

    private func regionFor(_ xNorm: Double) -> Int {
        let s0 = shadowSplit / 100.0
        let s1 = midtoneSplit / 100.0
        let s2 = highlightSplit / 100.0
        if xNorm < s0 { return 0 }
        if xNorm < s1 { return 1 }
        if xNorm < s2 { return 2 }
        return 3
    }

    private func regionBounds(_ region: Int) -> (Double, Double) {
        let s0 = shadowSplit / 100.0
        let s1 = midtoneSplit / 100.0
        let s2 = highlightSplit / 100.0
        switch region {
        case 0: return (0, s0)
        case 1: return (s0, s1)
        case 2: return (s1, s2)
        default: return (s2, 1)
        }
    }

    private func regionName(_ region: Int) -> String {
        switch region {
        case 0: "Shadows"
        case 1: "Darks"
        case 2: "Lights"
        default: "Highlights"
        }
    }

    private func regionValue(_ region: Int) -> Double {
        switch region {
        case 0: shadows
        case 1: darks
        case 2: lights
        default: highlights
        }
    }

    private func setRegionValue(_ region: Int, _ val: Double) {
        let clamped = min(100, max(-100, val.rounded()))
        switch region {
        case 0: shadows = clamped
        case 1: darks = clamped
        case 2: lights = clamped
        default: highlights = clamped
        }
    }

    var body: some View {
        VStack(spacing: Space.xs) {
            ResponsiveWidthContainer { availW in
                let side = min(320, max(180, floor(availW)))
                VStack(spacing: 0) {
                    GeometryReader { geometry in
                        let histogram = histogram()
                        let plot = CGRect(x: inset, y: inset,
                                          width: max(1, geometry.size.width - inset * 2),
                                          height: max(1, geometry.size.height - inset * 2))
                        let activeRegion: Int? = {
                            if let r = draggingRegion { return r }
                            guard let hover = hoverLocation, plot.contains(hover) else { return nil }
                            return regionFor(Double((hover.x - plot.minX) / plot.width))
                        }()

                        Canvas { context, _ in
                            context.fill(Path(plot), with: .color(Color.black.opacity(0.24)))

                            // Histogram backdrop
                            if !histogram.isEmpty {
                                let peak = max(histogram.max() ?? 1, 1e-6)
                                var fill = Path()
                                fill.move(to: CGPoint(x: plot.minX, y: plot.maxY))
                                for (i, v) in histogram.enumerated() {
                                    let x = plot.minX + plot.width * Double(i) / Double(max(1, histogram.count - 1))
                                    let y = plot.maxY - plot.height * min(1, v / peak) * 0.85
                                    fill.addLine(to: CGPoint(x: x, y: y))
                                }
                                fill.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
                                fill.closeSubpath()
                                context.fill(fill, with: .color(Color.white.opacity(0.09)))
                            }

                            // 8x8 subtle grid
                            var grid = Path()
                            for step in 1..<8 {
                                let frac = Double(step) / 8.0
                                grid.move(to: CGPoint(x: plot.minX + plot.width * frac, y: plot.minY))
                                grid.addLine(to: CGPoint(x: plot.minX + plot.width * frac, y: plot.maxY))
                                grid.move(to: CGPoint(x: plot.minX, y: plot.minY + plot.height * frac))
                                grid.addLine(to: CGPoint(x: plot.maxX, y: plot.minY + plot.height * frac))
                            }
                            context.stroke(grid, with: .color(Color.white.opacity(0.06)), lineWidth: 0.75)

                            // Hovered / dragged tonal region shading
                            if let region = activeRegion {
                                let (lo, hi) = regionBounds(region)
                                let bandRect = CGRect(
                                    x: plot.minX + plot.width * lo,
                                    y: plot.minY,
                                    width: plot.width * max(0, hi - lo),
                                    height: plot.height
                                )
                                context.fill(Path(bandRect), with: .color(Color.white.opacity(draggingRegion != nil ? 0.08 : 0.045)))
                            }

                            // Vertical dashed region split lines
                            for split in [shadowSplit, midtoneSplit, highlightSplit] {
                                let sx = plot.minX + plot.width * (split / 100.0)
                                var line = Path()
                                line.move(to: CGPoint(x: sx, y: plot.minY))
                                line.addLine(to: CGPoint(x: sx, y: plot.maxY))
                                context.stroke(line, with: .color(Color.white.opacity(0.18)),
                                               style: StrokeStyle(lineWidth: 0.75, dash: [2, 3]))
                            }

                            // Plot border + identity diagonal
                            context.stroke(Path(plot), with: .color(Color.white.opacity(0.18)), lineWidth: 1)
                            var ref = Path()
                            ref.move(to: CGPoint(x: plot.minX, y: plot.maxY))
                            ref.addLine(to: CGPoint(x: plot.maxX, y: plot.minY))
                            context.stroke(ref, with: .color(Color.white.opacity(0.22)), lineWidth: 1)

                            // Exact CameraRaw 0x94e660 / 0x94edcc Parametric Curve
                            let samples = PostDevelopSettings.sampleParametricCurve(
                                shadows: shadows, darks: darks, lights: lights, highlights: highlights,
                                shadowSplit: shadowSplit, midtoneSplit: midtoneSplit, highlightSplit: highlightSplit
                            )
                            var curve = Path()
                            for (i, v) in samples.enumerated() {
                                let pt = CGPoint(x: plot.minX + plot.width * Double(i) / 255.0,
                                                 y: plot.maxY - plot.height * Double(v))
                                if i == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
                            }
                            context.stroke(curve, with: .color(Color.scopeText),
                                           style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        }
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case let .active(loc): hoverLocation = loc
                            case .ended: hoverLocation = nil
                            }
                        }
                        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                            guard plot.width > 0, plot.height > 0 else { return }
                            if draggingRegion == nil {
                                let xNorm = min(1, max(0, Double((drag.startLocation.x - plot.minX) / plot.width)))
                                let region = regionFor(xNorm)
                                if NSApp.currentEvent?.clickCount == 2 {
                                    setRegionValue(region, 0)
                                    resetTrigger += 1
                                    commitEdit()
                                    return
                                }
                                draggingRegion = region
                                dragRegionAnchor = (drag.startLocation.y, regionValue(region))
                            }
                            guard let region = draggingRegion, let anchor = dragRegionAnchor else { return }
                            let fine: Double = NSEvent.modifierFlags.contains(.option) ? 0.25 : 1.0
                            let delta = Double((anchor.y - drag.location.y) / plot.height) * 200.0 * fine
                            setRegionValue(region, anchor.value + delta)
                        }.onEnded { _ in
                            if draggingRegion != nil {
                                draggingRegion = nil
                                dragRegionAnchor = nil
                                commitEdit()
                            }
                        })
                        .overlay(alignment: .topLeading) {
                            if let region = activeRegion {
                                let val = Int(regionValue(region).rounded())
                                Text("\(regionName(region)) \(val > 0 ? "+\(val)" : "\(val)")")
                                    .font(TypeStyle.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(Color.textSecondary)
                                    .padding(.leading, inset + 6)
                                    .padding(.top, inset + 4)
                                    .allowsHitTesting(false)
                            }
                        }
                        .contextMenu {
                            Button("Reset Parametric Curve", action: resetParametric)
                                .disabled(isIdentity)
                            Button("Reset All Curves", action: resetAll)
                        }
                    }
                    .frame(width: side, height: side)

                    // 3 draggable split-point triangle handles on the bottom axis (matching Lightroom Classic)
                    GeometryReader { geo in
                        let plotW = max(1, geo.size.width - inset * 2)
                        ZStack(alignment: .topLeading) {
                            splitHandle(index: 0, value: $shadowSplit, minVal: 10, maxVal: min(70, midtoneSplit - 10),
                                        defaultVal: 25, label: "Shadow Split", plotW: plotW)
                            splitHandle(index: 1, value: $midtoneSplit, minVal: max(20, shadowSplit + 10),
                                        maxVal: min(80, highlightSplit - 10),
                                        defaultVal: 50, label: "Midtone Split", plotW: plotW)
                            splitHandle(index: 2, value: $highlightSplit, minVal: max(30, midtoneSplit + 10), maxVal: 90,
                                        defaultVal: 75, label: "Highlight Split", plotW: plotW)
                        }
                        .coordinateSpace(name: "paramSplitTrack")
                    }
                    .frame(width: side, height: splitBarHeight)
                }
            }

            HStack(spacing: Space.m) {
                if let idx = draggingSplit {
                    let labels = ["Shadow Split", "Midtone Split", "Highlight Split"]
                    let vals = [shadowSplit, midtoneSplit, highlightSplit]
                    Text("\(labels[idx]): \(Int(vals[idx].rounded()))")
                        .font(TypeStyle.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.textSecondary)
                } else {
                    Text("Splits \(Int(shadowSplit.rounded())) · \(Int(midtoneSplit.rounded())) · \(Int(highlightSplit.rounded()))")
                        .font(TypeStyle.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.textMuted)
                }
                Spacer(minLength: 0)
                Button {
                    resetParametric()
                    resetTrigger += 1
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isIdentity ? Color.textSubtle : Color.textSecondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressFeedbackStyle())
                .disabled(isIdentity)
                .help("Reset Parametric Curve")
                .accessibilityLabel("Reset Parametric Curve")
            }
            .padding(.horizontal, inset)
        }
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: resetTrigger)
    }

    @ViewBuilder
    private func splitHandle(
        index: Int,
        value: Binding<Double>,
        minVal: Double,
        maxVal: Double,
        defaultVal: Double,
        label: String,
        plotW: CGFloat
    ) -> some View {
        let xPos = inset + plotW * (value.wrappedValue / 100.0)
        let active = draggingSplit == index
        Path { p in
            p.move(to: CGPoint(x: 6, y: 1))
            p.addLine(to: CGPoint(x: 11, y: 10))
            p.addLine(to: CGPoint(x: 1, y: 10))
            p.closeSubpath()
        }
        .fill(active ? Color.textPrimary : Color.textSecondary.opacity(0.85))
        .overlay {
            Path { p in
                p.move(to: CGPoint(x: 6, y: 1))
                p.addLine(to: CGPoint(x: 11, y: 10))
                p.addLine(to: CGPoint(x: 1, y: 10))
                p.closeSubpath()
            }
            .stroke(Color.black.opacity(0.55), lineWidth: 0.75)
        }
        .frame(width: 12, height: 12)
        .contentShape(Rectangle().inset(by: -4))
        .position(x: xPos, y: 7)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("paramSplitTrack")).onChanged { drag in
            if draggingSplit == nil {
                if NSApp.currentEvent?.clickCount == 2 {
                    value.wrappedValue = defaultVal
                    resetTrigger += 1
                    commitEdit()
                    return
                }
                draggingSplit = index
            }
            let pct = Double((drag.location.x - inset) / plotW) * 100.0
            value.wrappedValue = min(maxVal, max(minVal, pct.rounded()))
        }.onEnded { _ in
            if draggingSplit != nil {
                draggingSplit = nil
                commitEdit()
            }
        })
        .help("\(label): \(Int(value.wrappedValue.rounded())) (double-click to reset)")
    }
}

