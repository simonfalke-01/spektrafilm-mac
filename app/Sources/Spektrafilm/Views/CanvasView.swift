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
            // status floats over the photo, so nothing in the window moves when it comes and goes
            .overlay(alignment: .bottomLeading) {
                RenderStatusLabel(session: session)
                    .padding(Space.s)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Photo")
            .accessibilityZoomAction { action in
                session.zoom(action.direction == .zoomIn ? .zoomIn : .zoomOut)
            }
    }
}

/// What the window is working on: a save or export, then the render. The preview is never final
/// without saying so. A failed render stays as a warning that shows the engine's message.
private struct RenderStatusLabel: View {
    let session: PhotoSession
    @State private var showsError = false

    private var text: String? {
        if let activity = session.activity { return activity.title }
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
            .capsule()
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        } else if let error = session.engineError {
            Button { showsError = true } label: {
                Label("Rendering failed", systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .capsule()
            }
            .buttonStyle(.plain)
            .help("Show what went wrong")
            .popover(isPresented: $showsError) {
                Text(error).font(TypeStyle.label).padding(Space.m).frame(width: 280, alignment: .leading)
            }
            .transition(.opacity)
        }
    }
}

private extension View {
    func capsule() -> some View {
        font(TypeStyle.label)
            .padding(.leading, Space.s - 2)
            .padding(.trailing, Space.s + 2)
            .padding(.vertical, Space.xs - 1)
            .glassEffect(.regular, in: Capsule())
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
