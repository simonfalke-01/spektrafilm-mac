import Foundation

/// Compiled into the app so the starter grade is available without a Lightroom library.
enum BuiltInLooks {
    // All settings supported by LightroomPreset from Portra 800 Post.
    static let presetName = "Nice preset 1"
    static let preset = PostDevelopSettings(presetName: presetName, values: [
        "ProcessVersion": .text("15.4"),
        "WhiteBalance": .text("Custom"),
        "IncrementalTemperature": .number(10),
        "IncrementalTint": .number(0),
        "Exposure2012": .number(0),
        "Contrast2012": .number(0),
        "Highlights2012": .number(-15),
        "Shadows2012": .number(31),
        "Whites2012": .number(39),
        "Blacks2012": .number(-20),
        "Texture": .number(0),
        "Clarity2012": .number(0),
        "Dehaze": .number(0),
        "Vibrance": .number(15),
        "Saturation": .number(-15),
        "ParametricShadows": .number(0),
        "ParametricDarks": .number(0),
        "ParametricLights": .number(0),
        "ParametricHighlights": .number(0),
        "ParametricShadowSplit": .number(25),
        "ParametricMidtoneSplit": .number(50),
        "ParametricHighlightSplit": .number(75),
        "Sharpness": .number(0),
        "HueAdjustmentRed": .number(-29),
        "HueAdjustmentOrange": .number(-9),
        "HueAdjustmentYellow": .number(1),
        "HueAdjustmentGreen": .number(0),
        "HueAdjustmentAqua": .number(2),
        "HueAdjustmentBlue": .number(-11),
        "HueAdjustmentPurple": .number(0),
        "HueAdjustmentMagenta": .number(0),
        "SaturationAdjustmentRed": .number(17),
        "SaturationAdjustmentOrange": .number(-17),
        "SaturationAdjustmentYellow": .number(-11),
        "SaturationAdjustmentGreen": .number(0),
        "SaturationAdjustmentAqua": .number(0),
        "SaturationAdjustmentBlue": .number(10),
        "SaturationAdjustmentPurple": .number(0),
        "SaturationAdjustmentMagenta": .number(0),
        "LuminanceAdjustmentRed": .number(21),
        "LuminanceAdjustmentOrange": .number(36),
        "LuminanceAdjustmentYellow": .number(35),
        "LuminanceAdjustmentGreen": .number(0),
        "LuminanceAdjustmentAqua": .number(0),
        "LuminanceAdjustmentBlue": .number(41),
        "LuminanceAdjustmentPurple": .number(0),
        "LuminanceAdjustmentMagenta": .number(0),
        "SplitToningShadowHue": .number(0),
        "SplitToningShadowSaturation": .number(0),
        "SplitToningHighlightHue": .number(0),
        "SplitToningHighlightSaturation": .number(0),
        "SplitToningBalance": .number(0),
        "ColorGradeMidtoneHue": .number(52),
        "ColorGradeMidtoneSat": .number(12),
        "ColorGradeShadowLum": .number(0),
        "ColorGradeMidtoneLum": .number(0),
        "ColorGradeHighlightLum": .number(0),
        "ColorGradeBlending": .number(50),
        "ColorGradeGlobalHue": .number(0),
        "ColorGradeGlobalSat": .number(0),
        "ColorGradeGlobalLum": .number(0),
        "PostCropVignetteAmount": .number(0),
        "ShadowTint": .number(0),
        "RedHue": .number(0),
        "RedSaturation": .number(0),
        "GreenHue": .number(0),
        "GreenSaturation": .number(0),
        "BlueHue": .number(0),
        "BlueSaturation": .number(0),
        "CurveRefineSaturation": .number(100),
        "ConvertToGrayscale": .boolean(false),
        "ToneCurveName2012": .text("Custom"),
        "CameraProfile": .text("Default Color"),
        "ToneCurvePV2012": .integers([0, 20, 77, 67, 170, 174, 255, 255]),
        "ToneCurvePV2012Red": .integers([0, 0, 255, 255]),
        "ToneCurvePV2012Green": .integers([0, 0, 255, 255]),
        "ToneCurvePV2012Blue": .integers([0, 0, 255, 255]),
    ])

    static let look: SavedLook = {
        var look = Look()
        look.film.stock = "kodak_portra_800"
        look.print.paper = "kodak_portra_endura"
        look.print.exposureStops = -0.3
        look.print.followsCamera = true
        look.post = preset
        return SavedLook(
            id: UUID(uuidString: "19CE49D6-DAFF-4AD7-9783-555F0A9C0F2E")!,
            name: "Nice look 1", look: look,
            lens: LensSettings(enabled: true).correction,
            created: Date(timeIntervalSinceReferenceDate: 0)
        )
    }()
}
