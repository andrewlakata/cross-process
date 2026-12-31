import AppKit
import SwiftUI

/// What the window shows until a folder is added: what a library folder
/// is, and the way in. A folder dropped on it is added too.
struct WelcomeView: View {
    let addFolder: () -> Void
    let importPhotos: () -> Void
    let dropFolders: ([URL]) -> Void
    /// Back to the photos, when there are folders to go back to.
    var close: (() -> Void)? = nil

    @State private var targeted = false

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .accessibilityHidden(true)
                    Text("Welcome to Cross Process")
                        .font(.system(size: 22, weight: .semibold))
                    Text("Add a folder of photos to get started.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 14) {
                    point("Your photos stay where they are",
                          "The folder is read in place. Nothing is copied or moved into a library, "
                            + "so it can be on this Mac, an external disk or a network drive.")
                    point("Folders inside it come too",
                          "Add the folder that holds all your shoots, and browse each one from the sidebar. "
                            + "You can add more folders later.")
                    point("Edits are saved in an XMP sidecar beside each photo",
                          "Most standard RAW photo apps read it, and the raw file is never changed.")
                    point("Raws from most cameras, and JPEGs",
                          "Nikon, Canon, Sony, Fujifilm, Olympus, Panasonic and DNG.")
                }
                .frame(maxWidth: 420, alignment: .leading)

                VStack(spacing: 10) {
                    Button(action: addFolder) {
                        Text("Add Folder…").frame(minWidth: 160)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    Text("or drop a folder here")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Button("Import Photos from a Card…", action: importPhotos)
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                        .padding(.top, 4)
                }
            }
            .padding(40)
            .frame(maxWidth: .infinity, minHeight: 0)
        }
        .defaultScrollAnchor(.center)
        .scrollBounceBehavior(.basedOnSize)
        .background(Surface.canvas.color)
        .overlay(alignment: .topTrailing) {
            if let close {
                Button("Back to Photos", action: close)
                    .keyboardShortcut(.cancelAction)
                    .padding(12)
            }
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            guard !folders.isEmpty else { return false }
            dropFolders(folders)
            return true
        } isTargeted: { targeted = $0 }
    }

    private func point(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
