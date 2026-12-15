import SwiftUI

/// The zoomable photo with labels for the comparison states.
struct CanvasView: View {
    @Bindable var session: PhotoSession

    var body: some View {
        ZoomableCanvas(session: session)
            .overlay(alignment: .top) {
                HStack {
                    if session.isPeekingOriginal || session.isSplitComparing {
                        Chip(text: "Original")
                    }
                    Spacer()
                    if session.isSplitComparing && !session.isPeekingOriginal {
                        Chip(text: session.film?.shortName ?? "")
                    }
                }
                .padding(Space.s)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) {
                RenderStatusLabel(session: session)
                    .padding(Space.s)
                    .allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Photo")
            .accessibilityZoomAction { action in
                session.zoom(action.direction == .zoomIn ? .zoomIn : .zoomOut)
            }
    }
}

/// What the canvas is still working on. The preview is never final without saying so.
private struct RenderStatusLabel: View {
    let session: PhotoSession

    private var text: String? {
        if session.renderStatus == .developing { return "Developing RAW" }
        if session.isRenderingDetail { return "Rendering full resolution" }
        if session.renderStatus == .refining { return "Rendering grain and halation" }
        return nil
    }

    var body: some View {
        if let text {
            HStack(spacing: Space.xs) {
                ProgressView().controlSize(.small)
                Text(text)
            }
            .font(TypeStyle.label)
            .padding(.leading, Space.s - 2)
            .padding(.trailing, Space.s + 2)
            .padding(.vertical, Space.xs - 1)
            .glassEffect(.regular, in: Capsule())
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        }
    }
}

private struct Chip: View {
    let text: String
    var body: some View {
        Text(text)
            .font(TypeStyle.captionStrong)
            .padding(.horizontal, Space.s)
            .padding(.vertical, Space.xxs + 1)
            .glassEffect(.regular, in: Capsule())
    }
}
