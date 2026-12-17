import SwiftUI

/// Feedback belongs in the window chrome so that the entire frame stays visible.
struct CanvasView: View {
    @Bindable var session: PhotoSession

    var body: some View {
        ZStack {
            ZoomableCanvas(session: session)
                .opacity(session.isCropping ? 0 : 1)
                .allowsHitTesting(!session.isCropping)
            if session.isCropping {
                CropOverlayView(session: session)
                    .transition(.opacity)
            }
        }
        .animation(Motion.fast, value: session.isCropping)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Photo")
            .accessibilityZoomAction { action in
                session.zoom(action.direction == .zoomIn ? .zoomIn : .zoomOut)
            }
    }
}
