import ColorPipeline
import Foundation
import Lenses
import RawDecode
import Sidecar

/// Reads and writes edit sidecars on one serial queue, in order, so each
/// write knows the hash of the file the previous one left. A sidecar that
/// changed on disk since it was read (another Mac, a sync service) is not
/// overwritten; nor is one this app cannot read.
final class EditSidecars: @unchecked Sendable {
    enum SaveError: Error, CustomStringConvertible {
        case changedOnDisk
        case unreadable

        var description: String {
            switch self {
            case .changedOnDisk: "it changed on disk elsewhere"
            case .unreadable: "the sidecar there is not one this app can read, so it was left alone"
            }
        }
    }

    private let queue = DispatchQueue(label: "cross-process.edit-sidecars", qos: .utility)
    /// Owned by `queue`.
    private var known: [URL: LoadedSidecar] = [:]
    private var unreadable: Set<URL> = []
    /// Each raw's size and orientation, for the crop in its XMP. Owned by `queue`.
    private var frames: [URL: CameraRawXMP.Frame] = [:]

    /// Reads the sidecars of these photos. Photos without one are left out.
    /// One photo at a time on the queue, so a save waits for one read, not
    /// for a whole folder: on a network volume a big folder's read takes
    /// minutes. Stops early once `cancel` is set (another folder opened).
    /// A virtual copy's document is its original's, with the copy's
    /// settings in place of the photo's (and no copies of its own).
    func read(_ urls: [URL], cancel: CancelFlag? = nil) -> [URL: EditDocument] {
        var found: [URL: EditDocument] = [:]
        var originals: [URL: EditDocument?] = [:]
        for url in urls {
            if cancel?.value == true { break }
            let original = url.originalPhoto
            let document: EditDocument?
            if let known = originals[original] {
                document = known
            } else {
                document = queue.sync(execute: { readOne(original) })
                originals[original] = .some(document)
            }
            guard let document else { continue }
            if let number = url.virtualCopy {
                guard let settings = document.settings(ofCopy: number) else { continue }
                found[url] = EditDocument(pipelineVersion: document.pipelineVersion, settings: settings)
            } else {
                found[url] = document
            }
        }
        return found
    }

    /// On `queue`.
    private func readOne(_ url: URL) -> EditDocument? {
        do {
            if let loaded = try SidecarStore.read(for: url) {
                known[url] = loaded
                unreadable.remove(url)
                return loaded.document
            }
            known[url] = nil
            unreadable.remove(url)
        } catch {
            known[url] = nil
            unreadable.insert(url)
        }
        return nil
    }

    /// Runs `work` once every write queued so far has finished.
    func afterPendingWrites(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// Writes these settings into the photo's sidecar, keeping any other
    /// fields already in it (snapshots, settings from a newer version). A
    /// virtual copy's go into its original's sidecar, among its copies.
    /// `noiseDefault` is what no noise reduction means, written out in full
    /// for other raw editors.
    func save(_ settings: EditSettings, for url: URL, noiseDefault: NoiseReductionSettings = .standard,
              completion: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            do {
                if let number = url.virtualCopy {
                    try change(url.originalPhoto) { document in
                        // A copy removed meanwhile stays removed.
                        if document.copies?[String(number)] != nil { document.copies?[String(number)] = settings }
                    }
                    completion(nil)
                    return
                }
                guard !unreadable.contains(url) else { throw SaveError.unreadable }
                let previous = known[url]
                if previous == nil, SidecarStore.hasSidecar(for: url) {
                    // Written since the folder was read: someone else's.
                    throw SaveError.changedOnDisk
                }
                var document = previous?.document ?? EditDocument(pipelineVersion: ColorPipeline.version)
                document.pipelineVersion = ColorPipeline.version
                document.settings.exposureEV = settings.exposureEV
                document.settings.contrast = settings.contrast
                document.settings.highlights = settings.highlights
                document.settings.shadows = settings.shadows
                document.settings.whites = settings.whites
                document.settings.blacks = settings.blacks
                document.settings.grainAmount = settings.grainAmount
                document.settings.grainSize = settings.grainSize
                document.settings.whiteBalance = settings.whiteBalance
                document.settings.whiteBalancePreset = settings.whiteBalancePreset
                document.settings.highlightRecovery = settings.highlightRecovery
                document.settings.look = settings.look
                document.settings.lookAmount = settings.lookAmount
                document.settings.crop = settings.crop
                document.settings.colorMixer = settings.colorMixer
                document.settings.toneCurve = settings.toneCurve
                document.settings.blackAndWhite = settings.blackAndWhite
                document.settings.saturation = settings.saturation
                document.settings.vibrance = settings.vibrance
                document.settings.splitToning = settings.splitToning
                document.settings.sharpening = settings.sharpening
                document.settings.noiseReduction = settings.noiseReduction
                document.settings.lensCorrection = settings.lensCorrection
                do {
                    let hash = try SidecarStore.write(document, for: url, expectedHash: previous?.contentHash)
                    known[url] = LoadedSidecar(document: document, contentHash: hash)
                } catch SidecarError.changedOnDisk {
                    throw SaveError.changedOnDisk
                }
                var xmp = document.settings
                if xmp.noiseReduction == nil { xmp.noiseReduction = noiseDefault }
                writeXMP(xmp, for: url)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    /// Adds a virtual copy of `original` with these settings; its number
    /// comes back.
    func addCopy(_ settings: EditSettings, of original: URL,
                 completion: @escaping @Sendable (Result<Int, Error>) -> Void) {
        queue.async { [self] in
            completion(Result {
                var number = 0
                try change(original) { document in
                    number = document.nextCopyNumber
                    document.copies = (document.copies ?? [:]).merging([String(number): settings]) { _, new in new }
                }
                return number
            })
        }
    }

    /// Removes these virtual copies of `original` from its sidecar.
    func removeCopies(_ numbers: [Int], of original: URL, completion: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            do {
                try change(original) { document in
                    for number in numbers { document.copies?[String(number)] = nil }
                    if document.copies?.isEmpty == true { document.copies = nil }
                }
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    /// On `queue`: changes the document in the photo's sidecar, read first
    /// if it hasn't been (a sidecar the folder listing skipped), and
    /// written only if it's still the version read.
    private func change(_ original: URL, _ edit: (inout EditDocument) -> Void) throws {
        if known[original] == nil, !unreadable.contains(original) { _ = readOne(original) }
        guard !unreadable.contains(original) else { throw SaveError.unreadable }
        let previous = known[original]
        var document = previous?.document ?? EditDocument(pipelineVersion: ColorPipeline.version)
        edit(&document)
        guard document != previous?.document else { return }
        do {
            let hash = try SidecarStore.write(document, for: original, expectedHash: previous?.contentHash)
            known[original] = LoadedSidecar(document: document, contentHash: hash)
        } catch SidecarError.changedOnDisk {
            throw SaveError.changedOnDisk
        }
    }

    /// The edits again as Camera Raw settings in the photo's XMP sidecar,
    /// for other raw editors. The edit sidecar is the record, so a failure
    /// here is logged, not reported.
    private func writeXMP(_ settings: EditSettings, for url: URL) {
        // Lightroom applies a shared sidecar's settings to the raw of a raw + JPEG pair.
        guard !Self.notRaw.contains(url.pathExtension.lowercased()) else { return }
        var frame: CameraRawXMP.Frame?
        if settings.crop != nil || settings.rotation != nil {
            if frames[url] == nil, let m = try? DevelopModel.header(of: url).metadata, m.imageWidth > 0 {
                frames[url] = CameraRawXMP.Frame(width: m.imageWidth, height: m.imageHeight, orientation: m.exifOrientation)
            }
            frame = frames[url]
        }
        do {
            if try CameraRawXMP.write(settings, frame: frame, for: url) == .keptAnotherAppsSettings {
                DevelopModel.log("XMP: \(url.lastPathComponent) has another app's develop settings; left as they are")
            }
        } catch {
            DevelopModel.log("XMP: could not write develop settings for \(url.lastPathComponent): \(error)")
        }
    }

    static let notRaw: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "webp", "avif"]

    /// Waits for every write queued so far.
    func flush() { queue.sync {} }
}

extension PhotoEdits {
    /// Only what differs from a fresh photo is written.
    var sidecarSettings: EditSettings {
        var s = EditSettings(
            exposureEV: exposure == 0 ? nil : exposure,
            contrast: contrast == 0 ? nil : contrast,
            highlights: highlights == 0 ? nil : highlights,
            shadows: shadows == 0 ? nil : shadows,
            whites: whites == 0 ? nil : whites,
            blacks: blacks == 0 ? nil : blacks,
            grainAmount: grainAmount == 0 ? nil : grainAmount,
            grainSize: grainSize == Double(Grain.defaultSize) ? nil : grainSize,
            whiteBalance: whiteBalancePreset == "As shot"
                ? nil : .custom(temperatureKelvin: temperature, tint: tint),
            crop: crop.map {
                Crop(x: $0.center.x - $0.size.x / 2, y: $0.center.y - $0.size.y / 2,
                     width: $0.size.x, height: $0.size.y, angleDegrees: $0.angle,
                     aspect: cropAspect.rawValue, portrait: cropPortrait)
            },
            highlightRecovery: recovery ? nil : false,
            // A missing look stays named until another is chosen; the
            // default showing in its place is never written over it.
            look: missingLook ?? look.map { LookReference(name: $0.name, path: $0.folder?.path ?? "") },
            lookAmount: lookAmount == 1 ? nil : lookAmount,
            whiteBalancePreset: whiteBalancePreset == "As shot" || whiteBalancePreset == DevelopModel.customPreset
                ? nil : whiteBalancePreset)
        if blackAndWhite { s.blackAndWhite = true }
        if saturation != 0 { s.saturation = saturation }
        if vibrance != 0 { s.vibrance = vibrance }
        if sharpening.isOn {
            s.sharpening = SharpeningSettings(amount: sharpening.amount, radius: sharpening.radius)
        }
        // Left out at the setting, which is what nil means.
        if noiseReduction != RawStartNoise.current {
            s.noiseReduction = NoiseReductionSettings(luminance: noiseReduction.luminance, color: noiseReduction.color)
        }
        if lens.isOn {
            s.lensCorrection = LensCorrectionSettings(profile: lens.profile, vignette: lens.vignette,
                                                      vignetteAmount: lens.vignetteAmount)
        }
        if rotation != 0 { s.rotation = rotation }
        if !splitToning.isNeutral {
            s.splitToning = SplitToningSettings(highlightHue: splitToning.highlightHue,
                                                highlightSaturation: splitToning.highlightSaturation,
                                                shadowHue: splitToning.shadowHue,
                                                shadowSaturation: splitToning.shadowSaturation,
                                                balance: splitToning.balance)
        }
        if !colorMixer.isNeutral {
            s.colorMixer = ColorMixerSettings(hue: colorMixer.hue, saturation: colorMixer.saturation,
                                              luminance: colorMixer.luminance)
        }
        if !toneCurve.isIdentity {
            func points(_ p: ToneCurve.Points) -> [[Double]]? {
                ToneCurve.isStraight(p) ? nil : p.map { [$0.x, $0.y] }
            }
            s.toneCurve = ToneCurveSettings(master: points(toneCurve.master), red: points(toneCurve.red),
                                            green: points(toneCurve.green), blue: points(toneCurve.blue))
        }
        return s
    }

    /// As the photo at `url` keeps them: a JPEG's temperature and tint as a
    /// shift, and the look only where it differs from what the photo starts
    /// with (`defaultLook`), so photos left on it follow the setting.
    func sidecarSettings(for url: URL, defaultLook: Look?,
                         defaultLens: LensCorrectionOptions = LensCorrectionOptions()) -> EditSettings {
        var s = sidecarSettings
        if missingLook == nil {
            if look == defaultLook { s.look = nil } else if look == nil { s.look = LookReference.none }
        }
        // Lens corrections are written as they are, off included, once the
        // photo is edited at all, so Lightroom reads what's shown; left out
        // only while they're all the photo's edits would say and match the
        // setting, so an unedited photo still has nothing to write.
        s.lensCorrection = nil
        if lens != defaultLens || s != EditSettings() {
            s.lensCorrection = LensCorrectionSettings(profile: lens.profile, vignette: lens.vignette,
                                                      vignetteAmount: lens.vignetteAmount)
        }
        if ImageDecoder.isImage(url), case .custom(let t, let tint)? = s.whiteBalance {
            s.whiteBalance = .shift(temperature: t, tint: tint)
            s.whiteBalancePreset = nil
        }
        return s
    }

    init(sidecar s: EditSettings, looks: [String: Look], defaultLook: Look?,
         defaultLens: LensCorrectionOptions = LensCorrectionOptions()) {
        self.init()
        lens = defaultLens
        exposure = s.exposureEV ?? 0
        contrast = s.contrast ?? 0
        highlights = s.highlights ?? 0
        shadows = s.shadows ?? 0
        whites = s.whites ?? 0
        blacks = s.blacks ?? 0
        grainAmount = s.grainAmount ?? 0
        grainSize = s.grainSize ?? Double(Grain.defaultSize)
        recovery = s.highlightRecovery ?? true
        lookAmount = s.lookAmount ?? 1
        blackAndWhite = s.blackAndWhite ?? false
        saturation = s.saturation ?? 0
        vibrance = s.vibrance ?? 0
        if let t = s.sharpening {
            sharpening = Sharpening(amount: min(max(t.amount, 0), 150), radius: min(max(t.radius, 0.5), 3))
        }
        if let n = s.noiseReduction {
            noiseReduction = NoiseReduction(luminance: min(max(n.luminance, 0), 100), color: min(max(n.color, 0), 100))
        }
        if let t = s.lensCorrection {
            // With vignetting off its amount means nothing: the starting one,
            // so a photo saved when that was 100 doesn't read as changed.
            lens = LensCorrectionOptions(profile: t.profile, vignette: t.vignette,
                                         vignetteAmount: t.vignette ? min(max(t.vignetteAmount, 0), 100)
                                             : LensCorrectionOptions.defaultVignetteAmount)
        }
        if let t = s.splitToning {
            splitToning.highlightHue = t.highlightHue
            splitToning.highlightSaturation = t.highlightSaturation
            splitToning.shadowHue = t.shadowHue
            splitToning.shadowSaturation = t.shadowSaturation
            splitToning.balance = t.balance
        }
        if let m = s.colorMixer, m.hue.count == 8, m.saturation.count == 8, m.luminance.count == 8 {
            colorMixer.hue = m.hue
            colorMixer.saturation = m.saturation
            colorMixer.luminance = m.luminance
        }
        if let t = s.toneCurve {
            func points(_ p: [[Double]]?) -> ToneCurve.Points {
                let parsed = (p ?? []).compactMap { $0.count == 2 ? SIMD2($0[0], $0[1]) : nil }.sorted { $0.x < $1.x }
                return parsed.count >= 2 ? parsed : ToneCurve.straight
            }
            toneCurve.master = points(t.master)
            toneCurve.red = points(t.red)
            toneCurve.green = points(t.green)
            toneCurve.blue = points(t.blue)
        }
        rotation = ((s.rotation ?? 0) % 4 + 4) % 4
        if let c = s.crop {
            crop = CropGeometry(center: SIMD2(c.x + c.width / 2, c.y + c.height / 2),
                                size: SIMD2(c.width, c.height), angle: c.angleDegrees)
            cropAspect = c.aspect.flatMap(CropAspect.init(rawValue:)) ?? .original
            cropPortrait = c.portrait
        }
        if let reference = s.look {
            if reference.isNone {
                look = nil
            } else if let loaded = looks[reference.path] {
                look = loaded
            } else {
                // Not on this Mac (removed, or never added here): the photo
                // shows with what raws start with, and keeps naming its own
                // look, which it gets back once that look is added again.
                missingLook = reference
                look = defaultLook
            }
        } else {
            look = defaultLook
        }
        if case .shift(let shift, let t)? = s.whiteBalance {
            temperature = shift
            tint = t
            whiteBalancePreset = DevelopModel.customPreset
        }
        if case .custom(let kelvin, let t)? = s.whiteBalance {
            temperature = kelvin
            tint = t
            // The named preset if its values still match, else any preset with these values.
            let matching = WhiteBalanceSetting.presets.filter {
                if case .custom(let k2, let t2) = $0.setting { return k2 == kelvin && t2 == t }
                return false
            }
            whiteBalancePreset = matching.first { $0.name == s.whiteBalancePreset }?.name
                ?? matching.first?.name ?? DevelopModel.customPreset
        }
    }
}

/// Each photo's develop settings live in its XMP sidecar. Read
/// when a folder opens; written half a second after the last change, and at
/// once when another photo is selected or the app quits.
extension DevelopModel {
    static let saveDelay = Duration.milliseconds(500)

    func loadEditSidecars() {
        editsGeneration += 1
        let generation = editsGeneration
        let urls = files
        let toRead = sidecarHints.map { hints in urls.filter(hints.hasEdits) } ?? urls
        let sidecars = self.sidecars
        let cached = lookCache
        // A read still going for the folder before stops here.
        editsCancel?.value = true
        let cancel = CancelFlag()
        editsCancel = cancel
        end("edits")
        if !toRead.isEmpty { begin("edits", "Reading edits…") }
        Task.detached(priority: .utility) {
            let documents = sidecars.read(toRead, cancel: cancel)
            guard !cancel.value else { return }
            let paths = Set(documents.values.compactMap { $0.settings.look }.filter { !$0.isNone }.map(\.path))
            var looks = cached
            for path in paths where looks[path] == nil {
                if let look = try? Look.load(folder: URL(fileURLWithPath: path, isDirectory: true)) {
                    looks[path] = look
                }
            }
            let loadedLooks = looks
            await MainActor.run {
                self.finishLoadingEdits(documents, of: urls, looks: loadedLooks, generation: generation)
            }
        }
    }

    private func finishLoadingEdits(_ documents: [URL: EditDocument], of urls: [URL], looks: [String: Look],
                                    generation: Int) {
        guard generation == editsGeneration else { return }
        end("edits")
        lookCache.merge(looks) { old, _ in old }
        for url in urls where documents[url] == nil { savedEdits[url] = nil }
        var missing: Set<String> = []
        for (url, document) in documents {
            let loaded = PhotoEdits(sidecar: document.settings, looks: lookCache, defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url))
            noteLookFollowsDefault(url, document.settings)
            if let name = loaded.missingLook?.name { missing.insert(name) }
            savedEdits[url] = loaded
            if url == selection {
                // Unless the sliders were moved while this was reading.
                guard let baseline = restoredBaseline, currentEdits.sameIntent(as: baseline) else { continue }
                edits[url] = loaded
                restoreEdits(for: url)
                applyPreset()
            } else if edits[url] == nil {
                edits[url] = loaded
            }
        }
        if folder != nil { noteVirtualCopies(documents, of: urls) }
        if !missing.isEmpty {
            sidecarNotice = "Look not found on this Mac: \(missing.sorted().joined(separator: ", ")). Photos using it show without it."
        }
    }

    /// Called on every develop change; saves once the sliders rest.
    func scheduleSave() {
        noteEditChange()
        guard let url = selection, needsSaving(url, currentEdits) else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled, let self, self.selection == url else { return }
            self.saveEdits(for: url)
        }
    }

    /// Saves now, if the photo's edits differ from its sidecar.
    func saveEdits(for url: URL) {
        guard !savingDisabled else { return }
        let current = url == selection ? currentEdits : edits[url]
        guard let current, needsSaving(url, current) else { return }
        if url == selection { saveTask?.cancel() }
        let previous = savedEdits[url]
        savedEdits[url] = current
        let settings = current.sidecarSettings(for: url, defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url))
        noteLookFollowsDefault(url, settings)
        let edited = settings != EditSettings()
        let noise = NoiseReductionSettings(luminance: rawDefaultNoise.luminance, color: rawDefaultNoise.color)
        sidecars.save(settings, for: url, noiseDefault: noise) { error in
            Task { @MainActor in
                if let error { self.saveFailed(url, previous: previous, error: error) }
                else {
                    self.noteEdited(url, edited: edited)
                    self.folderIndex.noteXMP(of: url)
                }
            }
        }
    }

    /// A photo with no sidecar gets one only once it is actually edited.
    private func needsSaving(_ url: URL, _ edits: PhotoEdits) -> Bool {
        if let saved = savedEdits[url] { return !saved.sameIntent(as: edits) }
        return edits.isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url))
    }

    /// Whether the photo's sidecar leaves its look to the setting.
    func noteLookFollowsDefault(_ url: URL, _ settings: EditSettings) {
        if settings.look == nil { lookFollowsDefault.insert(url) } else { lookFollowsDefault.remove(url) }
        if settings.lensCorrection == nil { lensFollowsDefault.insert(url) } else { lensFollowsDefault.remove(url) }
        if settings.noiseReduction == nil { noiseFollowsDefault.insert(url) } else { noiseFollowsDefault.remove(url) }
    }

    private func saveFailed(_ url: URL, previous: PhotoEdits?, error: Error) {
        savedEdits[url] = previous
        let name = url.lastPathComponent
        guard case EditSidecars.SaveError.changedOnDisk = error else {
            sidecarNotice = "Could not save edits for \(name): \(error)"
            return
        }
        // Someone else's version wins; ours is not written over it.
        guard let document = sidecars.read([url])[url] else { return }
        let theirs = PhotoEdits(sidecar: document.settings, looks: lookCache, defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url))
        noteLookFollowsDefault(url, document.settings)
        savedEdits[url] = theirs
        edits[url] = theirs
        if url == selection {
            restoreEdits(for: url)
            applyPreset()
        }
        notify("Edits for \(name) changed on disk elsewhere; showing that version.", for: 4)
    }

    /// Before quitting: write what is pending and wait for it.
    func flushEdits() {
        if let selection { saveEdits(for: selection) }
        sidecars.flush()
    }
}
