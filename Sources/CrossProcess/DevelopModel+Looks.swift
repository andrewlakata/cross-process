import AppKit
import UniformTypeIdentifiers
import RawDecode
import ColorPipeline
import Foundation

/// The looks saved in the app (LookLibrary): listed in the develop panel's
/// look menu, added from a converted look folder, removed to the Trash.
extension DevelopModel {
    func loadLookLibrary() {
        Task.detached(priority: .utility) {
            let signature = LookLibrary.standard.signature()
            let looks = LookLibrary.standard.looks()
            await MainActor.run { self.setLookLibrary(looks, signature: signature) }
        }
    }

    /// Back in the app: looks added, removed, renamed or edited in Finder
    /// meanwhile show in the menu. Reads the looks again only if the
    /// folder changed.
    func refreshLookLibrary() {
        let known = lookLibrarySignature
        Task.detached(priority: .utility) {
            let signature = LookLibrary.standard.signature()
            guard signature != known else { return }
            let looks = LookLibrary.standard.looks()
            await MainActor.run {
                Self.log("looks changed in Finder: now \(looks.count)")
                self.setLookLibrary(looks, signature: signature)
            }
        }
    }

    func setLookLibrary(_ looks: [Look], signature: String? = nil) {
        // Looks no longer in the folder (removed in Finder) go as Remove
        // does: photos showing one keep it for now; once the app is
        // reopened they show without it, as with any missing look.
        let kept = Set(looks.compactMap { $0.folder?.path })
        for old in lookLibrary {
            if let path = old.folder?.path, !kept.contains(path) { lookCache[path] = nil }
        }
        lookLibrary = looks
        if let signature { lookLibrarySignature = signature }
        // Photos whose edits name a saved look find it here.
        for look in looks { if let path = look.folder?.path { lookCache[path] = look } }
    }

    /// Opens the folder the saved looks are kept in, to rename, remove or
    /// add looks in Finder; the app follows when you come back to it.
    func showLooksInFinder() {
        let folder = LookLibrary.standard.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    /// Asks for converted look folders, or a folder of them (a pack), and
    /// saves a copy of each in the app. A single look also goes on the
    /// selected photo.
    func addLook() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.folder] + [UTType(filenameExtension: "xmp")].compactMap { $0 }
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Looks"
        panel.message = "Choose profiles (.xmp) made for other editors, converted look folders (each with "
            + "preset.json), or a folder of either. A copy of each is saved in Cross Process."
        guard panel.runModal() == .OK else { return }
        let picked = panel.urls
        begin("add-looks", "Adding looks…")
        Task.detached(priority: .userInitiated) {
            let folders = picked.flatMap(LookLibrary.lookFolders(in:))
            let profileFiles = picked.flatMap(LookLibrary.profiles(in:))
            var added: [Look] = [], failed: [String] = []
            for folder in folders {
                do { added.append(try LookLibrary.standard.add(from: folder)) }
                catch { failed.append("\(folder.lastPathComponent): \(error)") }
            }
            let profiles = Self.addProfiles(profileFiles)
            added += profiles.added
            failed += profiles.failed.map { "\($0.name): \($0.reason)" }
            let signature = LookLibrary.standard.signature()
            let looks = LookLibrary.standard.looks()
            await MainActor.run {
                self.setLookLibrary(looks, signature: signature)
                if added.count == 1 { self.use(added[0]) }
                self.end("add-looks")
                if added.count > 1 { self.notify("Added \(added.count) looks", for: 4) }
                var problems: [String] = []
                if folders.isEmpty, profileFiles.isEmpty {
                    problems.append("No looks found there (a profile .xmp, or a look folder with preset.json)")
                }
                if let first = profiles.notes.first {
                    problems.append(profiles.notes.count == 1
                        ? "\(first.name) may not match as made: \(first.notes.joined(separator: "; "))"
                        : "\(profiles.notes.count) looks may not match as made (\(first.name): \(first.notes[0]))")
                }
                if !failed.isEmpty {
                    problems.append("Could not add \(failed.count): " + failed.prefix(3).joined(separator: "; "))
                }
                if !problems.isEmpty { self.sidecarNotice = problems.joined(separator: " · ") }
            }
        }
    }

    /// The look on the selected photo, by its folder's path; nil for none.
    var lookPath: String? { look?.folder?.path ?? missingLook?.path }

    func useLook(path: String?) {
        guard let path else { return clearLook() }
        if let look = lookLibrary.first(where: { $0.folder?.path == path }) ?? lookCache[path] { use(look) }
    }

    /// Lightroom's camera matching profiles for the open photo's camera.
    var cameraProfiles: [CameraProfileLibrary.Entry] {
        guard let m = metadata, !m.model.isEmpty, !isDisplayImage else { return [] }
        return cameraProfiles(make: m.make, model: m.model)
    }

    func cameraProfiles(make: String, model: String) -> [CameraProfileLibrary.Entry] {
        let key = "\(make)|\(model)"
        if let cached = cameraProfileCache[key] { return cached }
        let found = CameraProfileLibrary.installed.profiles(make: make, model: model)
        cameraProfileCache[key] = found
        return found
    }

    /// The camera that took the photo at `url`, from its raw's header.
    func camera(of url: URL) -> (make: String, model: String)? {
        if url == selection, let m = metadata, !m.model.isEmpty { return (m.make, m.model) }
        if let known = photoCameras[url] { return known }
        guard let header = try? Self.header(of: url), !header.metadata.model.isEmpty else { return nil }
        let camera = (header.metadata.make, header.metadata.model)
        photoCameras[url] = camera
        return camera
    }

    /// A camera profile is made for one camera: on a photo from another,
    /// the same profile for that camera instead (see
    /// `CameraProfileLibrary.counterpart`). Other looks pass unchanged.
    func look(_ look: Look?, forCameraOf url: URL) -> Look? {
        guard let look, look.cameraProfile != nil else { return look }
        // A camera profile is for raws; a JPEG has its camera's look already.
        if ImageDecoder.isImage(url) { return nil }
        guard let camera = camera(of: url) else { return look }
        let entries = cameraProfiles(make: camera.make, model: camera.model)
        guard let entry = CameraProfileLibrary.counterpart(of: look.name, in: entries) else { return look }
        if entry.url.path == look.folder?.path { return look }
        if let cached = lookCache[entry.url.path] { return cached }
        guard let loaded = try? Look.load(folder: entry.url) else { return look }
        lookCache[entry.url.path] = loaded
        Self.log("\(look.name) on \(url.lastPathComponent): \(camera.model)'s \(loaded.name)")
        return loaded
    }

    /// Reads a camera profile from where it is installed and puts it on the photo.
    func useCameraProfile(_ entry: CameraProfileLibrary.Entry) {
        let path = entry.url.path
        if let look = lookCache[path] { return use(look) }
        do {
            let look = try Look.load(folder: entry.url)
            lookCache[path] = look
            use(look)
        } catch {
            sidecarNotice = "Could not read \(entry.name): \(error)"
        }
    }

    func use(_ look: Look) {
        undoable("Profile", photos: [selection].compactMap { $0 }) {
            missingLook = nil
            self.look = look
            // As in Lightroom: a black and white look switches to black and
            // white, a colour look back to colour.
            blackAndWhite = look.monochrome
        }
    }

    /// Takes a saved look out of the app, to the Trash. Photos that use it
    /// keep it for now; once it is gone they show without it, as with any
    /// look that is missing, until it is added again.
    func removeLook(_ look: Look) {
        do {
            try LookLibrary.standard.remove(look)
            if let path = look.folder?.path { lookCache[path] = nil }
            lookLibrary.removeAll { $0.folder == look.folder }
        } catch {
            sidecarNotice = "Could not remove the look: \(error.localizedDescription)"
        }
    }
}
