import Sidecar
import SwiftUI

/// Above an open collection whose photos can't all be shown: how many, and
/// why. Photos on a disk that isn't connected come back when it is; for
/// photos that are gone, a button takes them out of the collection.
struct MissingPhotosBar: View {
    let missing: MissingPhotos
    let removeGone: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: missing.gone.isEmpty ? "externaldrive.badge.xmark" : "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            Text(missing.summary ?? "")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            if !missing.gone.isEmpty {
                Button("Remove Missing Photos", action: removeGone)
                    .controlSize(.small)
                    .help("Takes the photos that can't be found out of this collection; Undo puts them back")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}
