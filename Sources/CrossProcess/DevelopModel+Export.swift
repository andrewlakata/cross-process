import AppKit
import ColorPipeline
import Foundation
import RawDecode
import Sidecar

/// Exporting the selected photo as edited: rendered at full resolution from
/// its raw, turned upright, scaled to the chosen size and written as JPEG,
/// HEIC or TIFF in Display P3 or sRGB, with the raw's EXIF carried over.
extension DevelopModel {
    static let exportFolderKey = "exportFolder"

    /// Exports the selected photos, or `target` and those selected with it:
    /// one asks where to save it, several ask for a folder.
    func exportSelected(_ options: ExportOptions, for target: URL? = nil) {
        let urls = targets(for: target)
        if urls.count > 1 { return exportPhotos(urls, options) }
        guard let url = urls.first, let pipeline, !exporting else { return NSSound.beep() }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.exportName(url, options) + "." + options.format.fileExtension
        panel.allowedContentTypes = [options.format.type]
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        // Where the last export went, or beside the raw.
        panel.directoryURL = UserDefaults.standard.url(forKey: Self.exportFolderKey) ?? url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        UserDefaults.standard.set(destination.deletingLastPathComponent(), forKey: Self.exportFolderKey)

        exporting = true
        exportNotice = "Exporting \(destination.lastPathComponent)…"
        let settings = editsOf(url).developSettings(for: url)
        let rating = exportRating(of: url)
        // The open photo is already on the GPU; one in the grid is read now.
        let session = url == selection ? self.session : nil
        Task.detached(priority: .userInitiated) {
            let started = Date()
            let result = Result {
                try autoreleasepool {
                    let developing = try session ?? DevelopModel.openSession(url, pipeline: pipeline)
                    let image = try developing.export(settings: settings).upright().cropped(settings.crop)
                    try ImageExport.write(image, options: options, metadata: ImageExport.metadata(ofRaw: url),
                                          rating: rating, to: destination)
                }
            }
            let seconds = Date().timeIntervalSince(started)
            await MainActor.run {
                self.exporting = false
                switch result {
                case .success:
                    self.lastExport = destination
                    self.exportNotice = "Exported \(destination.lastPathComponent)"
                    Self.log(String(format: "exported %@ in %.1f s", destination.lastPathComponent, seconds))
                case .failure(let error):
                    self.exportNotice = "Export failed: \(error)"
                }
            }
        }
    }

    /// The name (without extension) a photo is exported as: its own, or as
    /// the File Name settings make it, `index` of `count` in the export.
    nonisolated static func exportName(_ url: URL, _ options: ExportOptions, exported: Date = Date(),
                                       index: Int = 0, count: Int = 1) -> String {
        let naming = options.naming
        guard !naming.isPlain else { return url.photoStem }
        return naming.name(stem: url.photoStem, captured: naming.usesCaptureDate ? captureDate(url) : nil,
                           exported: exported, index: index, count: count)
    }

    /// When a photo was taken, as its camera recorded it; its file's
    /// creation date for one that says nothing.
    nonisolated static func captureDate(_ url: URL) -> Date? {
        PhotoDetailsStore.read(url)?.taken
            ?? (try? url.originalPhoto.resourceValues(forKeys: [.creationDateKey]).creationDate)
    }

    /// Several photos into one folder, one after another, each named as
    /// the File Name settings say, in the grid's order (with -2, -3 …
    /// where a file of that name is already there).
    func exportPhotos(_ urls: [URL], _ options: ExportOptions) {
        guard let pipeline, !exporting else { return NSSound.beep() }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export \(urls.count) Photos"
        panel.message = "Choose a folder for \(urls.count) photos as \(options.format.fileExtension.uppercased())."
        panel.directoryURL = UserDefaults.standard.url(forKey: Self.exportFolderKey)
            ?? urls[0].deletingLastPathComponent()
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        UserDefaults.standard.set(folder, forKey: Self.exportFolderKey)

        let jobs = urls.map { (raw: $0, settings: editsOf($0).developSettings(for: $0),
                               rating: exportRating(of: $0), session: $0 == selection ? session : nil) }
        exporting = true
        exportNotice = "Exporting 1 of \(jobs.count)…"
        Task.detached(priority: .userInitiated) {
            let started = Date()
            var written: [URL] = []
            var failures: [String] = []
            for (n, job) in jobs.enumerated() {
                await MainActor.run { self.exportNotice = "Exporting \(n + 1) of \(jobs.count)…" }
                let stem = Self.exportName(job.raw, options, exported: started, index: n, count: jobs.count)
                var destination = folder.appendingPathComponent(stem + "." + options.format.fileExtension)
                var copy = 2
                while FileManager.default.fileExists(atPath: destination.path) || written.contains(destination) {
                    destination = folder.appendingPathComponent("\(stem)-\(copy).\(options.format.fileExtension)")
                    copy += 1
                }
                do {
                    try autoreleasepool {
                        let developing = try job.session ?? DevelopModel.openSession(job.raw, pipeline: pipeline)
                        let image = try developing.export(settings: job.settings).upright()
                            .cropped(job.settings.crop)
                        try ImageExport.write(image, options: options, metadata: ImageExport.metadata(ofRaw: job.raw),
                                              rating: job.rating, to: destination)
                    }
                    written.append(destination)
                } catch {
                    failures.append("\(job.raw.lastPathComponent): \(error)")
                }
            }
            let seconds = Date().timeIntervalSince(started)
            let done = written, failed = failures
            await MainActor.run {
                self.exporting = false
                self.lastExport = done.last
                var notice = "Exported \(done.count) of \(jobs.count) photos to \(folder.lastPathComponent)"
                if !failed.isEmpty { notice += " · \(failed.count) failed: " + failed.prefix(2).joined(separator: "; ") }
                self.exportNotice = notice
                Self.log(String(format: "exported %d photos in %.1f s", done.count, seconds))
            }
        }
    }

    /// The photo's stars and flag as the export writes them.
    func exportRating(of url: URL) -> ExportRating {
        let r = rating(of: url)
        return ExportRating(stars: r.stars, pick: r.flag == .pick, reject: r.flag == .reject)
    }

    func showLastExport() {
        if let lastExport { NSWorkspace.shared.activateFileViewerSelecting([lastExport]) }
    }
}
