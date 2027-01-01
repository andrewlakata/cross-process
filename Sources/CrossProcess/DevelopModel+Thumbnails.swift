import ColorPipeline
import CoreGraphics
import Sidecar
import ImageIO
import Foundation
import Lenses
import RawDecode

extension PhotoEdits {
    /// The pipeline's settings for these edits on the photo at `url`, whose
    /// name picks its grain pattern.
    func developSettings(for url: URL?) -> DevelopSettings {
        var settings = DevelopSettings(exposureEV: Float(exposure), contrast: Float(contrast),
                        whiteBalance: whiteBalancePreset == "As shot" ? .asShot
                            : url.map(ImageDecoder.isImage) == true ? .shift(temperature: temperature, tint: tint)
                            : .custom(temperatureKelvin: temperature, tint: tint),
                        highlightRecovery: recovery, look: look, lookAmount: Float(lookAmount))
            .with(highlights: highlights, shadows: shadows, whites: whites, blacks: blacks)
        settings.grainAmount = Float(grainAmount)
        settings.grainSize = Float(grainSize)
        settings.grainSeed = Grain.seed(forName: url?.lastPathComponent ?? "")
        settings.crop = crop
        settings.rotation = rotation
        settings.colorMixer = colorMixer
        settings.toneCurve = toneCurve
        settings.blackAndWhite = blackAndWhite
        settings.saturation = Float(saturation)
        settings.vibrance = Float(vibrance)
        settings.splitToning = splitToning
        settings.sharpening = sharpening
        settings.noiseReduction = noiseReduction
        settings.lens = lens
        return settings
    }
}

extension DevelopSettings {
    func with(highlights: Double, shadows: Double, whites: Double, blacks: Double) -> DevelopSettings {
        var s = self
        (s.highlights, s.shadows, s.whites, s.blacks) = (Float(highlights), Float(shadows), Float(whites), Float(blacks))
        return s
    }
}

/// Thumbnails of edited photos show the edits: rendered by the pipeline at
/// thumbnail size, one at a time in the background. The photo being edited
/// refreshes a second after the sliders rest, from the image already on the
/// GPU; other edited photos are rendered from their raws as their thumbnails
/// come into view. Unedited photos keep the camera's embedded preview.
extension DevelopModel {
    nonisolated static let thumbnailQueue = DispatchQueue(label: "cross-process.edited-thumbnails", qos: .utility)
    static let thumbnailDelay = Duration.seconds(1)

    func thumbnailVersion(_ url: URL) -> Int { thumbnailVersions[url] ?? 0 }

    /// After a develop change: refresh the selected photo's thumbnail once
    /// the sliders have rested.
    func scheduleThumbnail() {
        guard let url = selection else { return }
        let edits = currentEdits
        thumbnailTask?.cancel()
        guard !thumbnailShows(edits, for: url) else { return }
        thumbnailTask = Task { [weak self] in
            try? await Task.sleep(for: Self.thumbnailDelay)
            guard !Task.isCancelled, let self, self.selection == url else { return }
            self.renderThumbnail(url, edits: self.currentEdits, session: self.session)
        }
    }

    /// When the selection moves on before the delay is up.
    func flushThumbnail(for url: URL) {
        guard thumbnailTask != nil else { return }
        thumbnailTask?.cancel()
        thumbnailTask = nil
        let edits = edits[url] ?? currentEdits
        if !thumbnailShows(edits, for: url) { renderThumbnail(url, edits: edits, session: session) }
    }

    /// After edits changed without the photo being open (paste, sync, reset
    /// on a selection): draw them, or go back to the camera's preview.
    func refreshThumbnail(_ url: URL) {
        let edits = editsOf(url)
        if !thumbnailShows(edits, for: url) {
            renderThumbnail(url, edits: edits, session: url == selection ? session : nil)
        }
    }

    /// A thumbnail cell came into view (true) or left it (false). Counted:
    /// the grid and the filmstrip can both show a photo.
    func thumbnail(_ url: URL, isVisible: Bool) {
        let count = (visibleThumbnails[url] ?? 0) + (isVisible ? 1 : -1)
        visibleThumbnails[url] = count > 0 ? count : nil
    }

    /// After a change to many photos at once (a default, a paste, an undo):
    /// only thumbnails on screen render now. The rest render as they come
    /// into view (`ensureThumbnail`), so thousands of photos don't queue
    /// thousands of renders. One going back to the camera's preview costs
    /// nothing, so that happens at once wherever it is.
    func refreshThumbnailIfShown(_ url: URL) {
        let shown = visibleThumbnails[url] != nil
        if shown || !editsOf(url).isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url)) {
            refreshThumbnail(url)
        }
    }

    /// A thumbnail came into view: render its edits if it has any and they
    /// are not drawn yet.
    func ensureThumbnail(_ url: URL) {
        guard let edits = url == selection ? currentEdits : edits[url],
              edits.isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url)), !thumbnailShows(edits, for: url) else { return }
        renderThumbnail(url, edits: edits, session: url == selection ? session : nil)
    }

    /// Whether the thumbnail already shows these edits (or, for none, the
    /// embedded preview).
    private func thumbnailShows(_ edits: PhotoEdits, for url: URL) -> Bool {
        guard edits.isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url)) else { return thumbnailEdits[url] == nil }
        return thumbnailEdits[url]?.sameIntent(as: edits) == true
    }

    private func renderThumbnail(_ url: URL, edits: PhotoEdits, session: DevelopSession?) {
        guard edits.isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url)) else {
            // Back to the camera's preview.
            thumbnailEdits[url] = nil
            Task {
                await Thumbnails.shared.setEdited(nil, for: url)
                self.thumbnailVersions[url, default: 0] += 1
            }
            return
        }
        guard let pipeline = renderer?.pipeline else { return }
        thumbnailEdits[url] = edits
        let settings = edits.developSettings(for: url)
        let variant = edits.cacheVariant
        thumbnailRendersPending += 1
        Self.thumbnailQueue.async {
            let key = variant.flatMap { DiskCache.key(for: url, variant: $0) }
            let image = autoreleasepool { () -> CGImage? in
                if let key, let cached = DiskCache.shared.image(for: key) {
                    DiskCache.shared.remember(key, for: url, variant: "edited")
                    return cached
                }
                do {
                    let developing = try session ?? DevelopModel.openSession(url, pipeline: pipeline)
                    let image = try developing.thumbnail(settings: settings, longEdge: Thumbnails.maxPixels)
                        .upright().cropped(settings.crop).cgImage
                    if let image, let key {
                        DiskCache.shared.store(image, for: key)
                        DiskCache.shared.remember(key, for: url, variant: "edited")
                    }
                    return image
                } catch {
                    DevelopModel.log("thumbnail for \(url.lastPathComponent) failed: \(error)")
                    return nil
                }
            }
            Task { @MainActor in
                self.thumbnailRendersPending -= 1
                guard let image else {
                    // Try again next time it comes into view.
                    if self.thumbnailEdits[url]?.sameIntent(as: edits) == true { self.thumbnailEdits[url] = nil }
                    return
                }
                // A newer render was queued after this one: it will land last.
                guard self.thumbnailEdits[url]?.sameIntent(as: edits) == true else { return }
                Self.dump(image, for: url)
                await Thumbnails.shared.setEdited(image, for: url)
                self.thumbnailVersions[url, default: 0] += 1
            }
        }
    }
}

extension PhotoEdits {
    /// What the disk cache keys an edited thumbnail by: the edits as the
    /// sidecar writes them, and the pipeline that rendered them.
    var cacheVariant: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let json = try? encoder.encode(sidecarSettings) else { return nil }
        var variant = "edit|\(ColorPipeline.version)|" + String(decoding: json, as: UTF8.self)
        // The sidecar names a missing look; what's drawn is the look standing in.
        if missingLook != nil { variant += "|showing:" + (look?.folder?.path ?? "none") }
        return variant
    }
}

extension DevelopModel {
    /// CROSSPROCESS_DUMP_THUMBNAILS=<folder> writes each edited thumbnail
    /// there as a PNG, for checking renders from a terminal.
    nonisolated static func dump(_ image: CGImage, for url: URL) {
        guard let folder = ProcessInfo.processInfo.environment["CROSSPROCESS_DUMP_THUMBNAILS"],
              let destination = CGImageDestinationCreateWithURL(
                URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(url.lastPathComponent + ".png", isDirectory: false) as CFURL,
                "public.png" as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}

extension RenderedImage {
    /// 16-bit Display P3, as the pipeline writes it.
    var cgImage: CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let provider = CGDataProvider(data: pixels.withUnsafeBufferPointer { Data(buffer: $0) } as CFData)
        else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 48,
                       bytesPerRow: width * 6, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue
                                                | CGBitmapInfo.byteOrder16Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
