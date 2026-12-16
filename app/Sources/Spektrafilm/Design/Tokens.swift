import AppKit
import SwiftUI

/// Spacing scale (4 pt base). Views use these roles, never raw numbers.
enum Space {
    static let hairline: CGFloat = 1
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let s: CGFloat = 12
    static let m: CGFloat = 16
    static let l: CGFloat = 24
    static let xl: CGFloat = 32
}

enum Radius {
    static let small: CGFloat = 4
    static let medium: CGFloat = 8
    static let tile: CGFloat = 4
    static let control: CGFloat = 5
    static let card: CGFloat = 8
    static let panel: CGFloat = 16
}

enum Size {
    /// Fixed minimum/default panel width; user can resize up to panelMaxWidth.
    static let panelWidth: CGFloat = 336
    static let panelMinWidth: CGFloat = 336
    static let panelMaxWidth: CGFloat = 480
    static let panelInset: CGFloat = 8
    static let toolButton: CGFloat = 30
    static let labelColumn: CGFloat = 92
    static let valueColumn: CGFloat = 56
    static let fieldHeight: CGFloat = 22
    static let histogramHeight: CGFloat = 84
    static let sliderTrack: CGFloat = 4
    static let sliderThumb: CGFloat = 14
    static let thumbnailHeight: CGFloat = 64
    static let selectionRing: CGFloat = 2
    static let selectionGap: CGFloat = 2
    static let dividerHandle: CGFloat = 28
}

enum Motion {
    static let tactile = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.09)
    static let fast = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.12)
    static let detent = Animation.spring(duration: 0.16, bounce: 0.0)
    static let normal = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.18)
    static let enter = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.22)
}

/// Semantic colours. Each role resolves per appearance; views never use raw values.
extension Color {
    /// Neutral surround for the photo. Kept achromatic so it never tints judgement of colour.
    static let canvas = Color(nsColor: .dynamic(light: 0.86, dark: 0.115))
    /// Support plane for the film strip, one step off the canvas.
    static let support = Color(nsColor: .dynamic(light: 0.93, dark: 0.155))
    static let sliderTrack = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.16))
    static let sliderThumb = Color(nsColor: .dynamic(light: 1.0, dark: 0.92))
    static let trackBorder = Color(nsColor: .dynamic(light: 0.0, lightAlpha: 0.14, dark: 0.0, darkAlpha: 0.42))
    static let thumbBorder = Color(nsColor: .dynamic(light: 0.0, lightAlpha: 0.22, dark: 0.0, darkAlpha: 0.45))
    static let segmentBorder = Color(nsColor: .dynamic(light: 0.0, lightAlpha: 0.10, dark: 1.0, darkAlpha: 0.10))
    static let wheelCenter = Color(nsColor: .dynamic(light: 0.50, dark: 0.42))
    static let thumbnailPlaceholder = Color(nsColor: .dynamic(light: 0.80, dark: 0.22))
    /// Resting fill for scrubbable fields, distinct from the inspector plane.
    static let control = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.07))
    static let controlHover = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.12))
    /// Floating tool panel and the cards inside it.
    static let panel = Color(nsColor: .dynamic(light: 0.965, dark: 0.165))
    static let card = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.055))
    static let panelBorder = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.08))
    /// Recessed well behind the histogram.
    static let well = Color(nsColor: .dynamic(light: 0.0, dark: 0.0, alpha: 0.06))
    /// 18% reflectance gray, the photographic neutral.
    static let surround18 = Color(.sRGB, red: 0.466, green: 0.466, blue: 0.466)
    static let printPaper = Color(.sRGB, red: 0.965, green: 0.962, blue: 0.955)
    /// Attention that needs judgement (clipping).
    static let warning = Color(nsColor: .systemOrange)
    static let selection = Color.accentColor
    static let textPrimary = Color.primary
    static let textMuted = Color.secondary
    /// Values still at their default.
    static let textSubtle = Color(nsColor: .tertiaryLabelColor)
    static let tick = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.22))
    static let sliderFill = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.45))
    static let separator = Color(nsColor: .separatorColor)
    static let textSecondary = Color(nsColor: .dynamic(light: 0.0, dark: 1.0, alpha: 0.62))
    /// The raised thumb of a segmented choice.
    static let segmentSelected = Color(nsColor: .dynamic(light: 1.0, dark: 0.30))

    // Instruments: plots and specimens that are also controls.
    /// The recessed glass an instrument is drawn on.
    static let scope = Color(nsColor: .dynamic(light: 0.13, dark: 0.075))
    static let scopeGrid = Color.white.opacity(0.07)
    static let scopeGridStrong = Color.white.opacity(0.14)
    static let scopeLabel = Color.white.opacity(0.45)
    static let scopeText = Color.white.opacity(0.88)
    /// Film dye layers, tuned to read on the dark scope and to stay distinct for each other.
    static let layerRed = Color(.displayP3, red: 1.0, green: 0.36, blue: 0.30)
    static let layerGreen = Color(.displayP3, red: 0.36, green: 0.86, blue: 0.45)
    static let layerBlue = Color(.displayP3, red: 0.36, green: 0.58, blue: 1.0)
    /// The photo's own distribution drawn inside an instrument.
    static let scopeData = Color.white.opacity(0.16)
    static let scopeHandle = Color.white
    /// Chips drawn over the photo itself.
    static let overlayText = Color.white
    static let overlayScrim = Color.black.opacity(0.45)
}

extension NSColor {
    static func dynamic(light: CGFloat, dark: CGFloat, alpha: CGFloat = 1) -> NSColor {
        dynamic(light: light, lightAlpha: alpha, dark: dark, darkAlpha: alpha)
    }

    static func dynamic(light: CGFloat, lightAlpha: CGFloat, dark: CGFloat, darkAlpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(white: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}

enum TypeStyle {
    static let label = Font.system(size: 12)
    static let panelTitle = Font.system(size: 13, weight: .semibold)
    static let cardTitle = Font.system(size: 12, weight: .semibold)
    static let subheading = Font.system(size: 12, weight: .semibold)
    static let tab = Font.system(size: 12)
    static let tabSelected = Font.system(size: 12, weight: .semibold)
    static let title = Font.system(size: 15, weight: .semibold)
    static let section = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 13)
    static let value = Font.system(size: 11).monospacedDigit()
    static let caption = Font.system(size: 10.5)
    static let captionStrong = Font.system(size: 10.5, weight: .semibold)
}
