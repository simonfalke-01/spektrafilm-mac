import SwiftUI

/// Film format and optical sharpness controls using standard native inspector rows.
struct FormatInstrument: View {
    @Bindable var session: PhotoSession

    var body: some View {
        let camera = $session.cameraSettings
        let matched = FilmFormat.matching(session.cameraSettings.formatMM)
        VStack(alignment: .leading, spacing: Compact.rowSpacing) {
            HStack(spacing: Space.xs) {
                Text("Format")
                    .font(TypeStyle.label)
                    .frame(width: Compact.label, alignment: .leading)
                NativeActionPopUp(
                    title: matched?.label ?? "Custom",
                    entries: FilmFormat.allCases.map { format in
                        .item(format.label, checked: matched == format) {
                            session.cameraSettings.formatMM = format.longEdgeMM
                            session.commitNow(named: "Change Film Format")
                        }
                    },
                    pullsDown: false
                )
                .frame(maxWidth: .infinity)
            }
            .frame(minHeight: Compact.rowHeight)

            SliderRow(title: "Frame width", value: camera.formatMM, range: 8...120, defaultValue: 36,
                      format: .with(1, "mm"), step: 0.5,
                      help: "Long edge of the exposed film frame. Larger formats reduce relative grain and halation scale.")

            SliderRow(title: "Lens softness", value: camera.lensBlurUM, range: 0...20, defaultValue: 0,
                      format: .with(1, "µm"), step: 0.5,
                      help: "Optical point-spread blur projected onto the film plane.")

            if abs(session.cameraSettings.formatMM - 36) > 0.25 {
                Text("Relative grain and halation scale: \(UnitFormat.percent.string(36 / max(session.cameraSettings.formatMM, 1))) of 35 mm.")
                    .font(TypeStyle.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.textMuted)
            }
        }
    }
}
