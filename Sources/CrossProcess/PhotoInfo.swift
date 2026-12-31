import RawDecode
import SwiftUI

/// The selected photo's details, for the panel's info view: the file, then
/// how it was taken. Everything comes from the raw's header and the file
/// system, so it shows in the grid without opening the photo.
struct PhotoInfo: View {
    let model: DevelopModel
    @State private var fileSize: Int?

    var body: some View {
        if let url = model.selection {
            TitledSection("File") {
                row("Name", url.photoName)
                row("Folder", folderText(url))
                    .help(url.deletingLastPathComponent().path)
                if let fileSize {
                    row("Size", ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file))
                }
                if let m = model.metadata, m.rawWidth > 0, m.rawHeight > 0 {
                    row("Dimensions", String(format: "%d × %d · %.1f MP", m.rawWidth, m.rawHeight,
                                             Double(m.rawWidth * m.rawHeight) / 1_000_000))
                }
                row("Edits", model.isEdited(url) ? "Edited" : "None")
            }
            .task(id: url) {
                fileSize = nil
                let size = await Task.detached { try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize }.value
                if model.selection == url { fileSize = size }
            }

            if let m = model.metadata {
                TitledSection("Capture") {
                    // The camera's clock, as it was set.
                    if let date = m.captureDate {
                        row("Date", date.formatted(date: .abbreviated, time: .standard))
                    }
                    row("Camera", "\(m.make) \(m.model)")
                    if !m.lens.isEmpty { row("Lens", m.lens) }
                    if m.shutterSeconds > 0 { row("Shutter", Self.shutter(m.shutterSeconds)) }
                    if m.aperture > 0 { row("Aperture", String(format: "f/%.1f", m.aperture)) }
                    if m.iso > 0 { row("ISO", String(format: "%.0f", m.iso)) }
                    if m.focalLengthMillimeters > 0 {
                        row("Focal length", String(format: "%.0f mm", m.focalLengthMillimeters))
                    }
                }
            }

            DescriptionFields(model: model, urls: model.selectedPhotos)
        } else {
            Section {
                Text("No photo selected").foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    /// The photo's folder from the open library folder down.
    private func folderText(_ url: URL) -> String {
        let folder = url.deletingLastPathComponent().standardizedFileURL.path
        // In a smart collection, from the sidebar folder it is in.
        let base = model.folder ?? model.roots.first { folder == $0.path || folder.hasPrefix($0.path + "/") }
        guard let root = base?.standardizedFileURL.path else { return folder }
        let name = base?.lastPathComponent ?? ""
        if folder == root { return name }
        return folder.hasPrefix(root + "/") ? name + "/" + folder.dropFirst(root.count + 1) : folder
    }

    /// As a camera shows it: 1/250, 0.5s, 2s.
    static func shutter(_ seconds: Float) -> String {
        if seconds >= 0.3 {
            return seconds.rounded() == seconds ? String(format: "%.0fs", seconds) : String(format: "%.1fs", seconds)
        }
        return "1/\(Int((1 / seconds).rounded()))"
    }
}
