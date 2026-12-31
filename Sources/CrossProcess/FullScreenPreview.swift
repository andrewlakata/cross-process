import SwiftUI

/// The open photo alone, filling the screen on black (F). The renderer draws
/// here while it shows; zoom, pan and the photo keys work as in the loupe.
struct FullScreenPreview: View {
    @Bindable var model: DevelopModel

    var body: some View {
        ZStack {
            Color.black
            if let renderer = model.renderer {
                MetalPreview(renderer: renderer)
            }
        }
        .overlay(alignment: .topTrailing) {
            if model.isLoadingPhoto {
                ProgressView().controlSize(.small).padding(14).help("Opening photo…")
            }
        }
        .overlay(alignment: .top) {
            if model.hasImage {
                switch model.viewMode {
                case .edited: EmptyView()
                case .before: ViewBadge(text: "Before").padding(.top, 8)
                case .sideBySide:
                    HStack(spacing: 0) {
                        ViewBadge(text: "Before").frame(maxWidth: .infinity)
                        ViewBadge(text: "After").frame(maxWidth: .infinity)
                    }
                    .padding(.top, 8)
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }
}
