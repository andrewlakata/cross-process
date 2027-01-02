import AppKit
import ColorPipeline
import Foundation
import Lenses
import Import
import Observation
import RawDecode
import Sidecar
import SwiftUI
import os

/// How the preview shows the photo.
enum ViewMode: Sendable {
    /// The photo with its edits.
    case edited
    /// The photo with no edits: as shot, default settings.
    case before
    /// Before on the left, edited on the right.
    case sideBySide

    var needsEdited: Bool { self != .before }
    var needsBefore: Bool { self != .edited }
}

/// Browsing a folder as a grid, or one photo large in the loupe (to develop).
enum LibraryLayout: Sendable { case grid, loupe }

/// One photo's develop controls, as kept in memory and in its edit sidecar.
struct PhotoEdits: Equatable {
    var exposure = 0.0
    var contrast = 0.0
    var highlights = 0.0
    var shadows = 0.0
    var whites = 0.0
    var blacks = 0.0
    var grainAmount = 0.0
    var grainSize = Double(Grain.defaultSize)
    var recovery = true
    var look: Look?
    var lookAmount = 1.0
    var whiteBalancePreset = "As shot"
    var temperature = 5500.0
    var tint = 0.0
    /// A look the sidecar names but this Mac does not have; kept so saving
    /// does not drop it, until a look is chosen or cleared.
    var missingLook: LookReference?
    var colorMixer = ColorMixer()
    var toneCurve = ToneCurve()
    /// Black and white (Lightroom's treatment); a black and white look turns it on.
    var blackAndWhite = false
    var saturation = 0.0
    var vibrance = 0.0
    var splitToning = SplitToning()
    var sharpening = Sharpening()
    /// Luminance and colour noise reduction (raws), from the setting.
    var noiseReduction = RawStartNoise.current
    /// Lens corrections, from what's known of the lens (`DevelopSession.lens`).
    var lens = LensCorrectionOptions()
    /// Straighten and crop; nil is the whole photo.
    var crop: CropGeometry?
    var cropAspect = CropAspect.original
    /// The ratio's vertical form; nil follows the photo.
    var cropPortrait: Bool?
    /// Quarter turns clockwise, 0...3, on top of the camera's orientation.
    var rotation = 0

    /// These edits with no crop, straightening or rotation.
    var withoutCrop: PhotoEdits {
        var e = self
        e.setFraming((nil, .original, nil, 0))
        return e
    }

    /// The same photo framing, kept when edits are pasted or synced.
    var framing: (CropGeometry?, CropAspect, Bool?, Int) { (crop, cropAspect, cropPortrait, rotation) }
    mutating func setFraming(_ f: (CropGeometry?, CropAspect, Bool?, Int)) {
        (crop, cropAspect, cropPortrait, rotation) = f
    }

    /// Turned a quarter, clockwise or not. The crop turns with the photo,
    /// so it keeps framing the same part of it.
    mutating func rotate(clockwise: Bool) {
        rotation = (rotation + (clockwise ? 1 : 3)) % 4
        crop = crop?.quarterTurned(clockwise: clockwise)
        cropPortrait = cropPortrait.map { !$0 }
    }

    /// The same edit: temperature and tint are ignored while both are as
    /// shot, since they only mirror the camera's values then.
    func sameIntent(as other: PhotoEdits) -> Bool {
        var a = self, b = other
        if a.whiteBalancePreset == "As shot" && b.whiteBalancePreset == "As shot" {
            a.temperature = 0; a.tint = 0; b.temperature = 0; b.tint = 0
        }
        return a == b
    }

    /// White balance made for the other kind of photo (a raw's kelvin on a
    /// JPEG, a JPEG's shift on a raw) means nothing here: as shot instead.
    mutating func fitWhiteBalance(toImage image: Bool) {
        guard whiteBalancePreset != "As shot" else { return }
        let named = WhiteBalanceSetting.presets.contains { $0.name == whiteBalancePreset }
        let isShift = WhiteBalanceSetting.shiftRange.contains(temperature)   // kelvin are 2000 and up
        if isShift != image || (image && named) { whiteBalancePreset = "As shot" }
    }

    /// Whether this differs from a photo nobody has touched. Temperature and
    /// tint only count when they are not the as-shot values.
    func isEdited(defaultLook: Look?, defaultLens: LensCorrectionOptions = LensCorrectionOptions()) -> Bool {
        var plain = PhotoEdits(look: defaultLook)
        plain.lens = defaultLens
        if whiteBalancePreset == "As shot" {
            plain.temperature = temperature
            plain.tint = tint
        }
        return self != plain
    }
}

/// State for the preview window: the folders in the sidebar, the photos of
/// the open folder, the selected photo's develop settings, and the render
/// engine behind the preview. Most slider moves only redraw (the develop step
/// runs on the GPU each frame). White balance, highlight recovery, the
/// preview size and a compare need new scene images, built off the main
/// thread; a change made while they build queues exactly one more build.
@MainActor @Observable
final class DevelopModel {
    nonisolated static let rawExtensions: Set<String> = ["nef", "nrw", "raf", "dng", "cr2", "cr3", "arw", "orf", "rw2"]
    /// What the browser lists: raws and JPEGs (a JPEG beside its raw is
    /// left out, see `PairedJPEG`).
    nonisolated static let photoExtensions = rawExtensions.union(ImageDecoder.extensions)

    /// A photo on the GPU: a raw's photosites, or a JPEG's pixels.
    nonisolated static func openSession(_ url: URL, pipeline: ColorPipeline) throws -> DevelopSession {
        if ImageDecoder.isImage(url) {
            return try DevelopSession(pipeline: pipeline, image: try ImageDecoder.decode(url))
        }
        let raw = try RawDecoder.sensorData(try RawDecoder.load(url))
        return try DevelopSession(pipeline: pipeline, raw: raw, lens: lensProfile(for: url, raw: raw))
    }

    /// What's known of a raw's lens: the camera's own corrections (a few
    /// kilobytes of the file, read again) and Lensfun's. Kept for the run.
    nonisolated static func lensProfile(for url: URL, raw: RawSensorData) -> LensProfile? {
        if let known = lensProfiles.withLock({ $0[url] }) { return known }
        let m = raw.metadata
        let profile = LensProfile.find(url: url, make: m.make, model: m.model, lens: m.lens,
                                       focal: Double(m.focalLengthMillimeters), aperture: Double(m.aperture),
                                       width: raw.width, height: raw.height)
        lensProfiles.withLock { $0[url] = .some(profile) }
        return profile
    }

    nonisolated static let lensProfiles = OSAllocatedUnfairLock<[URL: LensProfile?]>(initialState: [:])

    /// A photo's details without decoding it.
    nonisolated static func header(of url: URL) throws -> RawHeader {
        ImageDecoder.isImage(url) ? try ImageDecoder.header(of: url) : try RawDecoder.header(of: url)
    }

    /// The open photo is a JPEG: no camera white balance or profiles, and
    /// temperature and tint move from 0.
    var isDisplayImage: Bool { selection.map(ImageDecoder.isImage) ?? false }

    /// A JPEG's white balance as it was: no shift.
    static let imageAsShot = (kelvin: 0.0, tint: 0.0)
    nonisolated static let customPreset = "Custom"
    private static let rootsKey = "folderRoots"

    // MARK: Folders and photos

    /// Top-level folders in the sidebar, remembered between launches.
    private(set) var roots: [URL] = []
    /// Bumped when folders change on disk (after an import), so the tree relists.
    private(set) var treeRevision = 0
    /// Each sidebar folder's Finder colour, by `FolderIndex.key`, read as rows appear.
    var folderColors: [String: FinderColor] = [:]
    /// Bumped on coming back to the app, so visible rows read their colour again.
    var folderColorsRevision = 0
    /// Where the photos in the grid and film strip come from.
    var source: LibrarySource? {
        didSet {
            // Picking a folder or collection, even the open one, shows it.
            showingWelcome = false
            guard source != oldValue else { return }
            // Undo stays with the folder it was made in.
            clearHistory()
            listFolder()
        }
    }
    /// The folder whose photos are in the film strip; nil for a smart collection.
    var folder: URL? {
        get { if case .folder(let url) = source { url } else { nil } }
        set { source = newValue.map { .folder($0) } }
    }
    /// The smart collection open, if one is.
    var collection: SmartCollection? {
        if case .collection(let c) = source { c } else { nil }
    }
    /// The collection open, if one is.
    var album: UUID? {
        if case .album(let id) = source { id } else { nil }
    }
    /// Collections made by hand, saved with the app's support files.
    var albums = PhotoCollections.load()
    /// The open collection's photos that can't be shown, and why.
    var albumMissing: MissingPhotos?
    /// Background work under way, for the status bar (StatusBar.swift).
    var activities: [Activity] = []
    @ObservationIgnored var activityTexts: [String: String] = [:]
    @ObservationIgnored var activityDelays: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var activityStarts: [String: Date] = [:]
    /// Edited thumbnails being rendered.
    var thumbnailRendersPending = 0 {
        didSet {
            if thumbnailRendersPending > 0 {
                begin("thumbnails", "Rendering edited thumbnails… \(thumbnailRendersPending) left")
            } else {
                end("thumbnails")
            }
        }
    }
    /// The open photo's preview and render times, for the status bar.
    private(set) var renderInfo = ""
    /// A line in the status bar after photos go into a collection, for a moment.
    var albumNotice: String?
    var albumNoticeClear: Task<Void, Never>?
    /// The collection a Delete is waiting to be confirmed for.
    var deletingAlbum: UUID?
    /// The collection whose name is being typed in the sidebar.
    var renamingAlbum: UUID?
    /// Collections shown open in the sidebar, remembered between launches.
    var expandedAlbums = Set((UserDefaults.standard.stringArray(forKey: "expandedCollections") ?? [])
        .compactMap(UUID.init(uuidString:))) {
        didSet { UserDefaults.standard.set(expandedAlbums.map(\.uuidString), forKey: "expandedCollections") }
    }
    /// The library's folders and their counts, saved between launches and
    /// checked for changes in the background (DevelopModel+FolderIndex).
    var folderIndex = FolderIndex.load() { didSet { folderTotals = folderIndex.totals() } }
    /// Each folder's raws with its subfolders', from the index.
    var folderTotals: [String: Int] = [:]
    /// Sidebar folders that can't be read now, by `FolderIndex.key`, and
    /// why. Their photos still show, from the index, marked as unavailable.
    var unreachableRoots: [String: Unavailable] = [:]
    /// Photos in the open collection that are on a volume that isn't connected.
    var unavailablePhotos: [String: Unavailable] = [:]
    var folderCheckCancel: CancelFlag?
    /// Sidebar folders on a drive or network volume that can be ejected,
    /// by `FolderIndex.key` (DevelopModel+Eject).
    var ejectableVolumes: [String: EjectableVolume] = [:]
    /// Volumes being ejected from the sidebar now, by path.
    var ejecting: Set<String> = []
    /// Hears of unmounts in time to save first (DevelopModel+Eject).
    @ObservationIgnored var unmountWatcher: UnmountWatcher?
    /// Watches the sidebar's folders for changes made on this Mac.
    @ObservationIgnored var folderWatcher: FolderWatcher?
    @ObservationIgnored var pendingFolderChanges: [String] = []
    @ObservationIgnored var folderChangeTask: Task<Void, Never>?
    var lastFolderCheck: Date?
    /// How many photos each smart collection holds, once counted.
    var collectionCounts: [SmartCollection: Int] = [:]
    /// Photos edited recently, kept current as edits are saved so the count
    /// in the sidebar follows without listing the library again.
    var recentlyEdited: Set<URL> = []
    /// Photos edited since launch, for Edited This Session.
    var sessionEdits = SessionEdits()
    var collectionsGeneration = 0
    /// Every raw in the folder (and its subfolders, if shown); `visibleFiles`
    /// is what the filter lets through.
    private(set) var files: [URL] = [] {
        // Each photo's virtual copies come right after it.
        didSet {
            let expanded = withVirtualCopies(files)
            if expanded != files { files = expanded }
            listVersion &+= 1
            listing.filesVersion &+= 1
            if wantsPhotoDetails { scheduleDetailsRead() }
        }
    }
    /// The open folder's virtual copies: each photo's copy numbers, from
    /// its sidecar.
    var virtualCopies: [URL: [Int]] = [:]

    /// After `virtualCopies` changes: the list again, with them.
    func placeVirtualCopies() { files = withVirtualCopies(files) }
    /// A new virtual copy into the list, after its photo and the photo's other copies.
    func listAfterItsPhoto(_ copy: URL) {
        let original = copy.originalPhoto
        guard !files.contains(copy), let last = files.lastIndex(where: { $0.originalPhoto == original }) else { return }
        files.insert(copy, at: last + 1)
    }
    /// The folder is being listed in the background.
    private(set) var isListing = false
    /// The selected photo is being decoded, before its first preview.
    private(set) var isLoadingPhoto = false
    /// Which photos have sidecars, from the listing.
    var sidecarHints: FolderContents?
    var includeSubfolders = UserDefaults.standard.object(forKey: "includeSubfolders") as? Bool ?? true {
        didSet {
            guard includeSubfolders != oldValue else { return }
            UserDefaults.standard.set(includeSubfolders, forKey: "includeSubfolders")
            listFolder()
        }
    }
    /// The library window, for telling its keys from the Settings window's.
    weak var mainWindow: NSWindow?
    /// The open photo alone, filling the screen on black (F).
    var fullScreenPreview = false
    /// What the full-screen preview puts back when it closes.
    @ObservationIgnored var layoutBeforeFullScreen: LibraryLayout?
    @ObservationIgnored var enteredWindowFullScreen = false
    @ObservationIgnored var fullScreenExitObserver: NSObjectProtocol?
    /// The grid's width, as laid out.
    var gridWidth: CGFloat = 0
    /// Thumbnails per row in the grid, as LazyVGrid lays out its adaptive
    /// columns (GridView's padding of 18 and spacing of 14).
    var gridColumns: Int { max(1, Int((gridWidth - 36 + 14) / (gridSize + 14))) }
    var listGeneration = 0
    var listCancel: CancelFlag?
    /// Stars and flags, read from the XMP sidecars when the folder opens.
    var ratings: [URL: PhotoRating] = [:] { didSet { listVersion &+= 1 } }
    /// Titles, captions and keywords read so far (DevelopModel+Descriptions).
    var descriptions: [URL: PhotoDescription] = [:]
    /// Photos still being read for the Info panel.
    var descriptionsPending: Set<URL> = []
    @ObservationIgnored var descriptionsGeneration = 0
    /// Described while a read of them was under way: the read doesn't win.
    @ObservationIgnored var describedDuringRead: Set<URL> = []
    var filter = PhotoFilter()
    /// The filter's rows, as Finder's search has them (DevelopModel+Filter).
    var filterRules = FilterRules() { didSet { if filterRules != oldValue { filterRulesChanged() } } }
    /// The rows show above the grid.
    var showsFilterRules = false
    /// How the grid and film strip order the photos, kept between launches.
    var sort = PhotoSort(rawValue: UserDefaults.standard.string(forKey: "photoSort") ?? "") ?? .name {
        didSet {
            guard sort != oldValue else { return }
            UserDefaults.standard.set(sort.rawValue, forKey: "photoSort")
            sortAscending = sort.startsAscending
            if sort == .taken { scheduleDetailsRead() } else if !wantsPhotoDetails { stopReadingDetails() }
        }
    }
    var sortAscending = UserDefaults.standard.object(forKey: "photoSortAscending") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sortAscending, forKey: "photoSortAscending") }
    }
    /// Photo details read so far, loaded from the cache when a rule first
    /// needs them; `detailsVersion` changes as more come in.
    @ObservationIgnored var detailsStore: PhotoDetailsStore?
    var detailsVersion = 0
    /// How far the background read of photo details has got, while it runs.
    var detailsProgress: (done: Int, total: Int)?
    @ObservationIgnored var detailsCancel: CancelFlag?
    @ObservationIgnored var detailsGeneration = 0
    /// Bumped when the photos or their ratings change, and when edits do,
    /// so the filtered list is worked out again only then.
    @ObservationIgnored var listVersion = 0
    @ObservationIgnored var editsVersion = 0
    /// The visible list, worked out in the background for a large library
    /// (DevelopModel+Filter); `visibleRevision` changes when a new one is ready.
    @ObservationIgnored let listing = VisibleListing()
    var visibleRevision = 0
    /// Cameras and lenses among the open photos, for the rows' suggestions.
    @ObservationIgnored var foundDetailsCache: [FilterRule.Field: (list: Int, details: Int, values: [FoundDetail])] = [:]
    /// A problem (a rating or edits not saved, a look not found), shown in
    /// amber in the status bar for a while. Confirmations go to `notify`.
    var sidecarNotice: String? {
        didSet {
            guard sidecarNotice != oldValue else { return }
            sidecarNoticeClear?.cancel()
            guard let shown = sidecarNotice else { return }
            sidecarNoticeClear = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.problemShownFor)
                guard !Task.isCancelled, let self, self.sidecarNotice == shown else { return }
                self.sidecarNotice = nil
            }
        }
    }
    static let problemShownFor = Duration.seconds(12)
    @ObservationIgnored var sidecarNoticeClear: Task<Void, Never>?
    var ratingsGeneration = 0
    /// Stops the ratings read for the folder before.
    var ratingsCancel: CancelFlag?
    /// Photos selected along with the open one, by ⌘- or Shift-click.
    /// `selection` stays the photo shown and edited.
    var extraSelection: Set<URL> = []
    /// Where a Shift-click range starts.
    var rangeAnchor: URL?
    var selection: URL? {
        didSet {
            guard selection != oldValue else { return }
            if let selection, extraSelection.contains(selection) { extraSelection.remove(selection) }
            if let oldValue {
                commitEditStep(for: oldValue)
                edits[oldValue] = currentEdits
                saveEdits(for: oldValue)
                flushThumbnail(for: oldValue)
            }
            restoreEdits(for: selection)
            pickingWhiteBalance = false
            renderer?.recenter()
            load()
            scheduleHistogram()
        }
    }

    // MARK: Preview

    var layout = LibraryLayout.loupe {
        didSet {
            // The grid does not open photos; the loupe does, when it shows.
            if layout == .loupe, oldValue != .loupe, selection != nil, session == nil, !isLoadingPhoto { load() }
        }
    }
    /// Thumbnail width in the grid, in points.
    var gridSize: CGFloat = DevelopModel.defaultGridSize
    static let defaultGridSize: CGFloat = 170
    var showingImport = false
    /// Help ▸ Getting Started: the first-run screen, shown again on request.
    /// Opening a folder, a collection or an import puts the photos back.
    var showingWelcome = false

    var viewMode = ViewMode.edited {
        didSet {
            renderer?.mode = viewMode
            scheduleRender()
        }
    }
    /// nil fits the photo; otherwise screen pixels per photo pixel (1 = 100%).
    var zoom: Double? {
        didSet {
            guard zoom != oldValue else { return }
            renderer?.zoom = zoom
            if zoom == nil { renderer?.recenter() }
            scheduleRender()
        }
    }
    private(set) var hasImage = false
    private(set) var metadata: RawMetadata?
    private(set) var status = "Add a folder of raw files." {
        didSet { if Self.logging, status != oldValue { Self.log(status) } }
    }
    /// CROSSPROCESS_LOG=1 echoes status changes to stderr, for checking the
    /// app from a terminal.
    nonisolated static let logging = ProcessInfo.processInfo.environment["CROSSPROCESS_LOG"] == "1"
    nonisolated static func log(_ message: String) {
        guard logging else { return }
        FileHandle.standardError.write(Data(("cross-process: " + message + "\n").utf8))
    }
    private(set) var asShot: (kelvin: Double, tint: Double)?

    // MARK: Develop controls

    var exposure = 0.0 { didSet { scheduleRender() } }
    var contrast = 0.0 { didSet { scheduleRender() } }
    var highlights = 0.0 { didSet { scheduleRender() } }
    var shadows = 0.0 { didSet { scheduleRender() } }
    var whites = 0.0 { didSet { scheduleRender() } }
    var blacks = 0.0 { didSet { scheduleRender() } }
    var grainAmount = 0.0 { didSet { scheduleRender() } }
    var grainSize = Double(Grain.defaultSize) { didSet { scheduleRender() } }
    var colorMixer = ColorMixer() { didSet { if colorMixer != oldValue { scheduleRender() } } }
    var toneCurve = ToneCurve() { didSet { if toneCurve != oldValue { scheduleRender() } } }
    var blackAndWhite = false { didSet { if blackAndWhite != oldValue { scheduleRender() } } }
    var saturation = 0.0 { didSet { if saturation != oldValue { scheduleRender() } } }
    var vibrance = 0.0 { didSet { if vibrance != oldValue { scheduleRender() } } }
    var splitToning = SplitToning() { didSet { if splitToning != oldValue { scheduleRender() } } }
    var sharpening = Sharpening() { didSet { if sharpening != oldValue { scheduleRender() } } }
    var noiseReduction = RawStartNoise.current { didSet { if noiseReduction != oldValue { scheduleRender() } } }
    var lens = LensCorrectionOptions() { didSet { if lens != oldValue { scheduleRender() } } }
    var recovery = true { didSet { scheduleRender() } }
    var lookAmount = 1.0 { didSet { scheduleRender() } }
    var look: Look? { didSet { scheduleRender() } }
    /// The look raws start with: Standard or none, by the setting (or the
    /// one given at launch). JPEGs always start with none.
    var rawDefaultLook: Look? = RawStartLook.saved.look
    /// Photos whose sidecar names no look, so theirs is whatever raws start
    /// with; photos with no sidecar follow it too.
    @ObservationIgnored var lookFollowsDefault: Set<URL> = []
    /// The lens corrections raws start with, by the setting: all on, or off.
    var rawDefaultLens = RawStartLens.saved
    /// Photos whose sidecar says nothing of lens corrections, so theirs
    /// follow the setting; photos with no sidecar follow it too.
    @ObservationIgnored var lensFollowsDefault: Set<URL> = []
    /// The noise reduction raws start with, by the setting (`RawStartNoise`).
    var rawDefaultNoise = RawStartNoise.current
    /// Photos whose sidecar says nothing of noise reduction, so theirs
    /// follows the setting; photos with no sidecar follow it too.
    @ObservationIgnored var noiseFollowsDefault: Set<URL> = []
    /// Thumbnails on screen now, by how many cells show each.
    @ObservationIgnored var visibleThumbnails: [URL: Int] = [:]

    /// The white balance picker is on: the next click on the photo sets
    /// white balance from what's under it.
    var pickingWhiteBalance = false { didSet { renderer?.picking = pickingWhiteBalance } }
    /// Why the open raw can't be edited (it couldn't be decoded); the loupe
    /// shows the camera's preview and says so, and the edit panel is off.
    var cantEdit: String?
    /// Rejected photos are being moved to the Trash.
    var trashing = false
    /// Auto white balance or exposure is working something out.
    var autoAdjusting = false
    var whiteBalancePreset = "As shot" {
        didSet {
            guard whiteBalancePreset != oldValue, whiteBalancePreset != Self.customPreset, !restoring else { return }
            applyPreset()
        }
    }
    var crop: CropGeometry? {
        didSet {
            guard crop != oldValue else { return }
            if !restoring, cropDrag == nil, let crop {
                Self.log(String(format: "crop %.3f,%.3f %.3f×%.3f %+.1f°",
                                crop.center.x, crop.center.y, crop.size.x, crop.size.y, crop.angle))
            }
            scheduleRender()
        }
    }
    var cropAspect = CropAspect.original { didSet { if cropAspect != oldValue, !restoring { scheduleSave() } } }
    var cropPortrait: Bool? { didSet { if cropPortrait != oldValue, !restoring { scheduleSave() } } }
    /// Quarter turns clockwise on top of the camera's orientation (see
    /// `PhotoEdits.rotation`).
    var rotation = 0 { didSet { if rotation != oldValue { scheduleRender() } } }
    /// The crop tool is open: the loupe shows the whole turned photo, with
    /// the crop drawn over it.
    var cropping = false {
        didSet {
            guard cropping != oldValue else { return }
            if cropping { zoom = nil; pickingWhiteBalance = false }
            renderer?.cropping = cropping
        }
    }
    /// The open photo's upright size in preview pixels, once drawn, as the
    /// camera's orientation turns it.
    var scenePhotoSize: SIMD2<Double>?
    /// The open photo's size as shown, in preview pixels: turned upright and
    /// by its rotation. The crop tool works on it (and its controls wait for it).
    var photoSize: SIMD2<Double>? {
        scenePhotoSize.map { rotation % 2 == 0 ? $0 : SIMD2($0.y, $0.x) }
    }
    /// A drag of the crop frame under way.
    var cropDrag: CropDrag?
    /// The whole turned photo's rectangle in the loupe, in points, while
    /// cropping: where the crop frame is drawn.
    var cropFrameRect: CGRect?
    var temperature = 5500.0 { didSet { slidersMoved(oldValue != temperature) } }
    var tint = 0.0 { didSet { slidersMoved(oldValue != tint) } }

    var edits: [URL: PhotoEdits] = [:] { didSet { editsVersion &+= 1 } }
    /// What each photo's edit sidecar holds, as far as this app knows; no
    /// entry means no sidecar.
    var savedEdits: [URL: PhotoEdits] = [:]
    /// The edits put on the sliders when the photo was selected.
    var restoredBaseline: PhotoEdits?
    /// The open photo's edits at the last undo step (see DevelopModel+Undo).
    @ObservationIgnored var undoBaseline: PhotoEdits?
    @ObservationIgnored var undoSettle: Task<Void, Never>?
    @ObservationIgnored var applyingUndo = false
    /// Photo changes to undo and redo, step by step (DevelopModel+Undo).
    @ObservationIgnored let history: UndoManager = {
        let manager = UndoManager()
        manager.groupsByEvent = false
        manager.levelsOfUndo = 200
        return manager
    }()
    /// Bumped when the history changes, so the Edit menu updates.
    var historyVersion = 0
    /// Only for CROSSPROCESS_UNDO_SELFTEST: nothing is written to disk.
    @ObservationIgnored var savingDisabled = false
    var missingLook: LookReference?
    var saveTask: Task<Void, Never>?
    /// Bumped when a photo's thumbnail changes, so its cells reload it.
    var thumbnailVersions: [URL: Int] = [:]
    /// The edits each edited thumbnail was rendered with.
    var thumbnailEdits: [URL: PhotoEdits] = [:]
    var thumbnailTask: Task<Void, Never>?
    /// The selected photo's histogram, as edited; kept until the next is ready.
    var histogram: Histogram?
    var histogramBusy = false
    var histogramWanted = false
    var editsGeneration = 0
    /// Stops the edits read for the folder before.
    var editsCancel: CancelFlag?
    let sidecars = EditSidecars()
    /// Looks named by sidecars, loaded once per folder path.
    /// Starts with the built-in Standard, so edits that name it find it.
    var lookCache: [String: Look] = Dictionary(uniqueKeysWithValues: Look.builtIns.map { ($0.folder!.path, $0) })
    /// Camera matching profiles found for each camera, by make and model.
    @ObservationIgnored var cameraProfileCache: [String: [CameraProfileLibrary.Entry]] = [:]
    /// Each photo's camera, read from its header when a profile is pasted.
    @ObservationIgnored var photoCameras: [URL: (make: String, model: String)] = [:]
    /// Looks saved in the app, by name.
    var lookLibrary: [Look] = []
    /// The Looks folder as last read (`LookLibrary.signature`).
    @ObservationIgnored var lookLibrarySignature: String?
    /// Writing an export now, and how the last one went.
    var exporting = false
    var exportNotice: String?
    var lastExport: URL?
    private(set) var session: DevelopSession?
    /// The photo `session` holds.
    @ObservationIgnored private var sessionURL: URL?
    /// The photos either side of the open one in the loupe, read ahead so
    /// the arrow keys land on one that is ready (and the one just left, so
    /// going back is as quick).
    @ObservationIgnored private var ready: [URL: DevelopSession] = [:]
    @ObservationIgnored private var readAhead: Task<Void, Never>?
    /// The neighbour being read now: opening it waits for this read.
    @ObservationIgnored private var reading: (url: URL, task: Task<DevelopSession?, Never>)?
    /// The loupe shows the filmstrip's thumbnail while the raw is read.
    private(set) var showingStandIn = false
    let pipeline: ColorPipeline?
    let renderer: PreviewRenderer?
    private var building = false
    private var pendingBuild = false
    private var sceneText = ""
    private var frameText = ""
    /// Preview size before the view reports its own: a 4K-ish long edge.
    private var previewLongEdge = 3000
    private var settingFromPreset = false
    var restoring = false
    private var loadGeneration = 0

    init() {
        pipeline = try? ColorPipeline()
        renderer = pipeline.map { PreviewRenderer(pipeline: $0) }
        if pipeline == nil { status = "Metal is not available." }
        loadLookLibrary()
        loadPresets()
        renderer?.onResize = { [weak self] edge in
            self?.previewLongEdge = edge
            self?.scheduleRender()
        }
        renderer?.onPan = { [weak self] delta in self?.renderer?.pan(by: delta) }
        renderer?.onCropFrame = { [weak self] rect in self?.cropFrameRect = rect }
        renderer?.onCropMouse = { [weak self] event in self?.cropMouse(event) }
        renderer?.onPick = { [weak self] point in self?.pickWhiteBalance(at: point) }
        // Keys the menus cannot take: see DevelopModel+Keys.
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated { self?.endTextEditing(onClick: event) }
            return event
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Typing in a text field: a key without ⌘ or ⌃ goes straight to
            // it, before the menus' single-key shortcuts (stars, P, X, G…)
            // can take it.
            let typed = MainActor.assumeIsolated { () -> Bool in
                guard event.modifierFlags.intersection([.command, .control]).isEmpty,
                      let text = event.window?.firstResponder as? NSTextView, text.isEditable else { return false }
                // A list of suggestions under the field takes the arrows,
                // Return and Esc (FilterRulesView).
                if let suggestions = TextSuggestionKeys.handler, suggestions(event.keyCode) { return true }
                text.keyDown(with: event)
                return true
            }
            if typed { return nil }
            let key = KeyPress(code: event.keyCode,
                               modifiers: event.modifierFlags.intersection([.command, .option, .control, .shift]),
                               characters: event.charactersIgnoringModifiers ?? "",
                               window: event.window.map(ObjectIdentifier.init),
                               isRepeat: event.isARepeat)
            let handled = MainActor.assumeIsolated { self?.handle(key) ?? false }
            if handled { return nil }
            // A list (the sidebar) has the keyboard: a letter or number is a
            // shortcut (P, X, G, the stars…), never the list's type-to-select,
            // which would jump to the folder starting with it. The menus get
            // it first; one that's off (no photo selected) does nothing.
            let listKey = MainActor.assumeIsolated { () -> Bool in
                guard let self, let window = self.mainWindow, event.window === window,
                      !self.showingImport, window.attachedSheet == nil,
                      window.firstResponder is NSTableView,
                      event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                      let typed = event.charactersIgnoringModifiers, typed.count == 1,
                      typed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0)
                          || CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) })
                else { return false }
                if NSApp.mainMenu?.performKeyEquivalent(with: event) != true { NSSound.beep() }
                return true
            }
            return listKey ? nil : event
        }
        renderer?.onMagnify = { [weak self] amount in self?.zoom(by: 1 + amount) }
        renderer?.onFrame = { [weak self] ms in
            guard let self else { return }
            frameText = String(format: "develop %.1f ms", ms)
            updateStatus()
        }
        // All of them, there or not: one on a volume that isn't connected
        // shows marked, with its photos from the index (checkFolders).
        roots = (UserDefaults.standard.stringArray(forKey: Self.rootsKey) ?? [])
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushEdits() }
        }
    }


    // MARK: - Folders

    /// Adds a folder to the sidebar (if it is not already under one there)
    /// and opens it.
    /// Adds a folder to the sidebar (SidebarRoots: one already inside a
    /// sidebar folder is just opened; one holding some takes their place)
    /// and opens it, unless the folder open now is inside it.
    func add(root url: URL) {
        let url = url.standardizedFileURL
        let updated = SidebarRoots.adding(url, to: roots)
        let absorbed = updated.count <= roots.count && updated != roots
        if updated != roots {
            roots = updated
            saveRoots()
            if absorbed { Self.log("sidebar: \(url.lastPathComponent) now holds folders that were listed on their own") }
        }
        if absorbed, let open = folder, SidebarRoots.contains(url, open) { return }
        folder = url
    }

    /// After an import: the library in the sidebar, the newest folder open.
    func finishImport(into folder: URL?, sidebar: [URL]) {
        showingWelcome = false
        treeRevision += 1
        for root in sidebar { add(root: root) }
        if let folder {
            if self.folder == folder { listFolder() } else { self.folder = folder }
            layout = .grid
        }
    }

    func remove(root url: URL) {
        roots.removeAll { $0 == url }
        saveRoots()
        // Collections keep their photos from it: say so, so they aren't a surprise.
        let holding = albums.holding(photosIn: url)
        if !holding.isEmpty {
            let names = holding.count <= 3 ? holding.joined(separator: ", ")
                : holding.prefix(3).joined(separator: ", ") + " and \(holding.count - 3) more"
            notify("\(names) still \(holding.count == 1 ? "has" : "have") photos from \(url.lastPathComponent); "
                   + "they stay in \(holding.count == 1 ? "that collection" : "those collections").")
        }
        if let folder, folder.path == url.path || folder.path.hasPrefix(url.path + "/") { self.folder = nil }
    }

    private func saveRoots() {
        UserDefaults.standard.set(roots.map(\.path), forKey: Self.rootsKey)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        panel.message = "Choose a folder of photos to add to the sidebar."
        if panel.runModal() == .OK, let url = panel.url { add(root: url) }
    }

    /// Lists the folder off the main thread: a library on a NAS can take a
    /// while. A newer listing cancels an older one.
    func listFolder() {
        listCancel?.value = true
        listGeneration += 1
        let generation = listGeneration
        end("list")
        selection = nil             // saves the open photo's edits first
        clearExtraSelection()
        virtualCopies = [:]
        files = []
        sidecarHints = nil
        albumMissing = nil
        unavailablePhotos = [:]
        clearPreview()
        if let collection {
            listCollection(collection, generation: generation)
            return
        }
        if let album {
            listAlbum(album, generation: generation)
            return
        }
        guard let url = folder else {
            isListing = false
            status = "Add a folder of raw files."
            return
        }
        let recursive = includeSubfolders
        // Known from the index: shown at once, then checked against the disk.
        if let known = indexedContents(of: url, recursive: recursive) {
            Self.log("listed \(url.lastPathComponent) from the folder index: \(known.photos.count) photos")
            finishListing(known, of: url, generation: generation)
            recheckOpenFolder(url, recursive: recursive, generation: generation)
            return
        }
        isListing = true
        status = "Finding photos in \(url.lastPathComponent)…"
        begin("list", "Finding photos in \(url.lastPathComponent)…")
        let cancel = CancelFlag()
        listCancel = cancel
        Task.detached(priority: .userInitiated) {
            // Photos show in the grid as they are found; ratings, edits and
            // the first photo come once the whole folder is listed.
            let contents = FolderScan.list(url, recursive: recursive, extensions: Self.photoExtensions,
                                           cancel: cancel) { found in
                Task { @MainActor in
                    guard generation == self.listGeneration, self.isListing else { return }
                    self.begin("list", "Finding photos in \(url.lastPathComponent)… \(found.count.formatted()) found")
                    self.files = found
                }
            }
            await MainActor.run { self.finishListing(contents, of: url, generation: generation) }
        }
    }

    private func finishListing(_ contents: FolderContents?, of url: URL, generation: Int) {
        guard generation == listGeneration, let contents else { return }
        end("list")
        isListing = false
        sidecarHints = contents
        files = contents.photos
        loadRatings()
        loadEditSidecars()
        if files.isEmpty {
            status = unavailability(of: url)?.explain(url.lastPathComponent)
                ?? (includeSubfolders ? "No raw files in \(url.lastPathComponent) or its subfolders."
                    : "No raw files in \(url.lastPathComponent).")
        }
        selection = files.first
    }

    /// After the open folder's check found changes: its photos as they are
    /// now, keeping the open photo if it's still there.
    func updateListing(_ contents: FolderContents) {
        // The grid's list has the virtual copies too.
        guard withVirtualCopies(contents.photos) != files else {
            // The same photos; a rating or edits changed by another app.
            let old = sidecarHints
            sidecarHints = contents
            if let ratings = contents.ratings, ratings != old?.ratings { mergeRatings(ratings) }
            if contents.editedPaths != old?.editedPaths { loadEditSidecars() }
            return
        }
        let kept = selection
        let gone = Set(files).subtracting(contents.photos)
        extraSelection.subtract(gone)
        sidecarHints = contents
        files = contents.photos
        loadRatings()
        loadEditSidecars()
        if let kept, !files.contains(kept) { selection = files.first }
        Self.log("open folder changed on disk: now \(files.count) photos")
    }

    /// Lists a smart collection, like a folder but from the whole library.
    func listCollection(_ collection: SmartCollection, generation: Int) {
        isListing = true
        status = "Finding \(collection.title.lowercased())…"
        begin("list", "Finding \(collection.title.lowercased())…")
        let cancel = CancelFlag()
        listCancel = cancel
        let roots = roots
        let index = folderIndex
        if collection == .editedThisSession {
            listSessionEdits(generation: generation)
            return
        }
        Task.detached(priority: .userInitiated) {
            let record = collection == .lastImport ? ImportRecord.load() : nil
            var found: FolderContents?
            if let indexed = index.photos(under: roots) {
                // From the index: no disk reads.
                let chosen = collection.photos(among: indexed, lastImport: record)
                found = Self.contents(indexed, keeping: chosen)
            } else {
                let contents = Self.listLibrary(roots, cancel: cancel)
                found = contents
                found?.photos = contents.map { c in
                    collection.photos(among: c.photos, hasEdits: c.hasEdits, lastImport: record)
                } ?? []
            }
            await MainActor.run {
                guard let found else { return }
                self.collectionCounts[collection] = found.photos.count
                if collection == .recentlyEdited { self.recentlyEdited = Set(found.photos) }
                self.finishCollection(found, generation: generation)
            }
        }
    }

    /// Edited This Session: from what this run saved, not the disk. The
    /// folder index supplies what it knows of them (ratings, sidecars).
    private func listSessionEdits(generation: Int) {
        let chosen = sessionEdits.newestFirst
        let index = folderIndex
        Task.detached(priority: .userInitiated) {
            let known = Set(chosen.map(\.path))
            let folders = Set(chosen.map(\.photoFolder))
            let indexed = folders.flatMap { index.photos(in: $0, recursive: false) ?? [] }
                .filter { known.contains($0.url.path) }
            var found = Self.contents(indexed, keeping: chosen)
            // Photos the index has not caught up with: edited, all the same.
            let listed = Set(indexed.map(\.url.path))
            for url in chosen where !listed.contains(url.path) {
                found.editedPaths.insert(url.path.lowercased())
                found.ratings = nil
            }
            let contents = found
            await MainActor.run {
                self.collectionCounts[.editedThisSession] = self.sessionEdits.count
                self.finishCollection(contents, generation: generation)
            }
        }
    }

    private func finishCollection(_ contents: FolderContents, generation: Int) {
        guard generation == listGeneration, let collection else { return }
        end("list")
        isListing = false
        sidecarHints = contents
        files = contents.photos
        loadRatings()
        loadEditSidecars()
        if files.isEmpty { status = collection.emptyText + "." }
        selection = files.first
    }

    /// Lists a collection: its photos, and its nested collections' when
    /// subfolders are shown. Photos moved or deleted since are left out.
    func listAlbum(_ id: UUID, generation: Int) {
        guard let c = albums.find(id) else {
            isListing = false
            status = "That collection is gone."
            return
        }
        isListing = true
        status = "Finding the photos in \(c.name)…"
        begin("list", "Finding the photos in \(c.name)…")
        let paths = includeSubfolders ? c.allPaths : c.paths
        let known = albums.taken ?? [:]
        Task.detached(priority: .userInitiated) {
            // A virtual copy is there when its photo's file is.
            var there: [String: Bool] = [:]
            func exists(_ file: String) -> Bool {
                if let known = there[file] { return known }
                let found = FileManager.default.fileExists(atPath: file)
                there[file] = found
                return found
            }
            let foundKeys = paths.filter { exists(PhotoCollections.filePath(ofKey: $0)) }
            let notFound = Set(paths.map(PhotoCollections.filePath(ofKey:))).filter { !exists($0) }
            let missing = MissingPhotos.find(notFound.sorted()) { FileManager.default.fileExists(atPath: $0) }
            // When each was taken, read once per file and kept with the collections.
            var times: [String: String] = [:]
            for file in Set(foundKeys.map(PhotoCollections.filePath(ofKey:))) where known[file] == nil {
                if let time = Self.takenText(URL(fileURLWithPath: file, isDirectory: false)) { times[file] = time }
            }
            let offlineFiles = Set(missing.offline.values.joined())
            let offlineKeys = paths.filter { offlineFiles.contains(PhotoCollections.filePath(ofKey: $0)) }
            let newTimes = times
            await MainActor.run {
                if !newTimes.isEmpty {
                    self.albums.noteTaken(newTimes)
                    self.saveAlbums()
                }
                guard generation == self.listGeneration, self.album == id else { return }
                self.albumMissing = missing.isEmpty ? nil : missing
                // Photos on a volume that isn't connected still show, marked:
                // they come back when it is. Ones gone from a disk that's there don't.
                var unavailable: [String: Unavailable] = [:]
                for (volume, paths) in missing.offline {
                    for path in paths { unavailable[path] = .disconnected(volume: volume) }
                }
                self.unavailablePhotos = unavailable
                let order = self.albums.chronological(foundKeys + offlineKeys)
                let found = order.map(PhotoCollections.url(forKey:))
                self.end("list")
                self.isListing = false
                self.sidecarHints = nil         // read each photo's sidecars
                self.files = found
                self.loadRatings()
                self.loadEditSidecars()
                if found.isEmpty {
                    self.status = paths.isEmpty
                        ? "\(c.name) is empty. Drag photos onto it, or right-click a photo and choose Add to Collection."
                        : "None of the photos in \(c.name) can be shown."
                }
                self.selection = found.first
            }
        }
    }

    /// When a photo was taken, as `PhotoCollections.taken` keeps it: the
    /// camera's clock from its EXIF, else the file's date.
    nonisolated static func takenText(_ url: URL) -> String? {
        let time = ImportScanner.captureTime(url)
            ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate.map { CaptureTime($0) }
        return time.map { String(format: "%04d%02d%02d%02d%02d%02d", $0.year, $0.month, $0.day, $0.hour, $0.minute, $0.second) }
    }

    /// Takes photos out of the grid and film strip without listing again,
    /// opening the next photo if the open one went.
    func dropFromList(_ gone: Set<URL>) {
        guard !gone.isEmpty else { return }
        let visible = visibleFiles
        let next = selection.flatMap { s -> URL? in
            guard gone.contains(s), let i = visible.firstIndex(of: s) else { return s }
            return visible[i...].first { !gone.contains($0) } ?? visible[..<i].last { !gone.contains($0) }
        }
        extraSelection.subtract(gone)
        files.removeAll { gone.contains($0) }
        selection = next
    }

    private func clearPreview() {
        hasImage = false
        isLoadingPhoto = false
        session = nil
        renderer?.scene = nil
        renderer?.beforeScene = nil
        renderer?.standIn = nil
        showingStandIn = false
        metadata = nil
        ready.removeAll()
    }

    // MARK: - Zoom

    static let zoomLevels: [Double] = [0.25, 0.5, 1, 2, 4]

    var zoomText: String { zoom.map { "\(Int(($0 * 100).rounded()))%" } ?? "Fit" }

    func zoomIn() {
        let current = zoom ?? renderer?.fitScale() ?? 0
        if let next = Self.zoomLevels.first(where: { $0 > current * 1.001 }) { zoom = next }
    }

    func zoomOut() {
        guard let current = zoom else { return }
        let fit = renderer?.fitScale() ?? 0
        if let previous = Self.zoomLevels.last(where: { $0 < current * 0.999 }), previous > fit * 1.001 {
            zoom = previous
        } else {
            zoom = nil
        }
    }

    func zoomToFit() { zoom = nil }

    /// Space: 100% from fitting; back to fitting from any zoom.
    func toggleActualSize() { zoom = zoom == nil ? 1 : nil }

    /// Pinching: any zoom between fitting and 400%.
    func zoom(by factor: Double) {
        guard let fit = renderer?.fitScale() else { return }
        let next = (zoom ?? fit) * factor
        zoom = next <= fit ? nil : min(next, Self.zoomLevels.last!)
    }

    func toggleBefore() { viewMode = viewMode == .before ? .edited : .before }
    func toggleCompare() { viewMode = viewMode == .sideBySide ? .edited : .sideBySide }

    /// Opens a photo in the loupe.
    func open(_ url: URL) {
        selection = url
        layout = .loupe
    }

    func selectNext() { move(to: neighbour(by: 1), extending: false) }
    func selectPrevious() { move(to: neighbour(by: -1), extending: false) }

    func isEdited(_ url: URL) -> Bool {
        let e = url == selection ? currentEdits : edits[url]
        return e?.isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url)) ?? false
    }

    // MARK: - Looks

    func loadLook(_ url: URL, asDefault: Bool = false) {
        do {
            let loaded = try Look.load(folder: url)
            missingLook = nil
            look = loaded
            if asDefault { rawDefaultLook = loaded }
        } catch {
            status = "Look: \(error)"
        }
    }

    /// The look a photo starts with: none for a JPEG, which the camera has
    /// already rendered; the setting's for a raw.
    func defaultLook(for url: URL?) -> Look? {
        guard let url, !ImageDecoder.isImage(url) else { return nil }
        return rawDefaultLook
    }

    /// The lens corrections a photo starts with: none for a JPEG (the
    /// camera corrected it already, if it was going to); the setting's for a raw.
    func defaultLens(for url: URL?) -> LensCorrectionOptions {
        guard let url, !ImageDecoder.isImage(url) else { return LensCorrectionOptions() }
        return rawDefaultLens
    }

    /// A photo as it starts, before any edit.
    func startingEdits(for url: URL?) -> PhotoEdits {
        var e = PhotoEdits(look: defaultLook(for: url))
        e.lens = defaultLens(for: url)
        return e
    }

    /// The setting changed: raws left on the old corrections move to the
    /// new ones, on screen and in their thumbnails. Their sidecars need no
    /// change, since they say nothing of lens corrections.
    func changeRawDefaultLens(to new: LensCorrectionOptions) {
        let old = rawDefaultLens
        guard new != old else { return }
        if let selection { saveEdits(for: selection) }
        rawDefaultLens = new
        func follows(_ url: URL) -> Bool {
            !ImageDecoder.isImage(url) && (savedEdits[url] == nil || lensFollowsDefault.contains(url))
        }
        func moved(_ e: PhotoEdits?) -> PhotoEdits? {
            guard var e, e.lens == old else { return e }
            e.lens = new
            return e
        }
        for url in Array(edits.keys) where url != selection && follows(url) {
            guard edits[url]?.lens == old else { continue }
            edits[url] = moved(edits[url])
            savedEdits[url] = moved(savedEdits[url])
            refreshThumbnailIfShown(url)
        }
        guard let url = selection, follows(url), lens == old else { return }
        edits[url] = moved(edits[url])
        savedEdits[url] = moved(savedEdits[url])
        restoredBaseline = moved(restoredBaseline)
        restoring = true
        lens = new
        restoring = false
        resetUndoBaseline()
        scheduleRender()
    }

    /// The setting changed: raws left on the old noise reduction move to the
    /// new, on screen and in their thumbnails. Their sidecars need no
    /// change, since they say nothing of it.
    func changeRawDefaultNoise(to new: NoiseReduction) {
        let old = rawDefaultNoise
        guard new != old else { return }
        if let selection { saveEdits(for: selection) }
        rawDefaultNoise = new
        RawStartNoise.current = new
        func follows(_ url: URL) -> Bool {
            !ImageDecoder.isImage(url) && (savedEdits[url] == nil || noiseFollowsDefault.contains(url))
        }
        func moved(_ e: PhotoEdits?) -> PhotoEdits? {
            guard var e, e.noiseReduction == old else { return e }
            e.noiseReduction = new
            return e
        }
        for url in Array(edits.keys) where url != selection && follows(url) {
            guard edits[url]?.noiseReduction == old else { continue }
            edits[url] = moved(edits[url])
            savedEdits[url] = moved(savedEdits[url])
            refreshThumbnailIfShown(url)
        }
        guard let url = selection, follows(url), noiseReduction == old else { return }
        edits[url] = moved(edits[url])
        savedEdits[url] = moved(savedEdits[url])
        restoredBaseline = moved(restoredBaseline)
        restoring = true
        noiseReduction = new
        restoring = false
        resetUndoBaseline()
        scheduleRender()
    }

    /// The setting changed: raws left on the old start look move to the
    /// new one, on screen and in their thumbnails. Their sidecars need no
    /// change, since they name no look.
    func changeRawDefaultLook(to new: Look?) {
        let old = rawDefaultLook
        guard new != old else { return }
        // Anything waiting to save is written under the old setting first.
        if let selection { saveEdits(for: selection) }
        rawDefaultLook = new
        // Photos on the default follow it, and so do photos whose own look
        // is missing, which show the default in its place.
        func follows(_ url: URL) -> Bool {
            !ImageDecoder.isImage(url)
                && (savedEdits[url] == nil || lookFollowsDefault.contains(url) || edits[url]?.missingLook != nil)
        }
        func moved(_ e: PhotoEdits?) -> PhotoEdits? {
            guard var e, e.look == old else { return e }
            e.look = new
            return e
        }
        for url in Array(edits.keys) where url != selection && follows(url) {
            guard edits[url]?.look == old else { continue }
            edits[url] = moved(edits[url])
            savedEdits[url] = moved(savedEdits[url])
            refreshThumbnailIfShown(url)
        }
        guard let url = selection, !ImageDecoder.isImage(url),
              savedEdits[url] == nil || lookFollowsDefault.contains(url) || missingLook != nil, look == old else { return }
        edits[url] = moved(edits[url])
        savedEdits[url] = moved(savedEdits[url])
        restoredBaseline = moved(restoredBaseline)
        restoring = true
        look = new
        restoring = false
        resetUndoBaseline()
        scheduleRender()
    }

    func clearLook() {
        undoable("Profile", photos: [selection].compactMap { $0 }) {
            missingLook = nil
            look = nil
        }
    }

    /// Whether the photo shows in black and white, by the switch or its look.
    var isBlackAndWhite: Bool { blackAndWhite || look?.monochrome == true }

    /// The Black & White switch. Off with a black and white look takes the
    /// look off too: it can only make grey.
    func setBlackAndWhite(_ on: Bool) {
        guard on != isBlackAndWhite else { return }
        undoable("Black & White", photos: [selection].compactMap { $0 }) {
            if !on, look?.monochrome == true { look = nil }
            blackAndWhite = on
        }
    }

    // MARK: - Loading

    /// After a volume came back: the open photo, if it couldn't be read, is read now.
    func reopenIfAvailable() {
        guard let url = selection, !hasImage, !isLoadingPhoto, unavailability(of: url) == nil else { return }
        load()
    }

    private func load() {
        cantEdit = nil
        guard let url = selection, let pipeline else {
            isLoadingPhoto = false
            return
        }
        // In the grid, only the header: the side panel's details and white
        // balance, from the first megabyte or so. The whole raw (tens of MB,
        // slow from a NAS) waits until the photo is opened in the loupe.
        if layout == .grid {
            loadHeader(of: url)
            return
        }
        isLoadingPhoto = true
        if ImageDecoder.isImage(url) { setImageAsShot() }
        loadGeneration += 1
        let generation = loadGeneration
        keepCurrentSessionReady()
        // Until the new photo is on the GPU, sliders must not develop the old one.
        session = nil
        if let kept = ready.removeValue(forKey: url) {
            Self.log("read ahead: \(url.lastPathComponent) was ready")
            finishLoad(.success(kept), generation: generation)
            return
        }
        status = "Loading \(url.lastPathComponent)…"
        begin("photo", "Opening \(url.lastPathComponent)…")
        showStandIn(for: url, generation: generation)
        if let reading, reading.url == url {
            Self.log("read ahead: \(url.lastPathComponent) being read, waiting for it")
            Task {
                if let read = await reading.task.value {
                    finishLoad(.success(read), generation: generation)
                } else if generation == loadGeneration {
                    decode(url, pipeline: pipeline, generation: generation)
                }
            }
            return
        }
        decode(url, pipeline: pipeline, generation: generation)
    }

    private func decode(_ url: URL, pipeline: ColorPipeline, generation: Int) {
        Task.detached(priority: .userInitiated) {
            // Decode, then upload the photosites once; the CPU copy is dropped.
            let result = Result { () throws -> DevelopSession in
                SlowIO.pause(fraction: 3)   // a whole raw: several thumbnails' worth
                return try Self.openSession(url, pipeline: pipeline)
            }
            await MainActor.run { self.finishLoad(result, generation: generation) }
        }
    }

    private func loadHeader(of url: URL) {
        end("photo")
        loadGeneration += 1
        let generation = loadGeneration
        // The previous photo's image goes, or the loupe would show it; its
        // details stay until these arrive, so the panel does not jump.
        hasImage = false
        isLoadingPhoto = false
        session = nil
        renderer?.scene = nil
        renderer?.beforeScene = nil
        renderer?.standIn = nil
        showingStandIn = false
        status = url.lastPathComponent
        if ImageDecoder.isImage(url) { setImageAsShot() }
        Task.detached(priority: .userInitiated) {
            SlowIO.pause(fraction: 0.2)
            let header = try? Self.header(of: url)
            await MainActor.run {
                guard generation == self.loadGeneration else { return }
                guard let header else {
                    self.metadata = nil
                    return
                }
                self.metadata = header.metadata
                Self.log("header of \(url.lastPathComponent): \(header.metadata.make) \(header.metadata.model)")
                guard !ImageDecoder.isImage(url) else { return }
                self.asShot = WhiteBalanceSolution(xyzToCamera: header.xyzToCamera,
                                                   asShotMultipliers: header.cameraWhiteBalance,
                                                   setting: .asShot).temperatureTint
                if self.whiteBalancePreset == "As shot" { self.applyPreset() }
            }
        }
    }

    private func finishLoad(_ result: Result<DevelopSession, Error>, generation: Int) {
        guard generation == loadGeneration else { return }
        end("photo")
        switch result {
        case .failure(let error):
            isLoadingPhoto = false
            session = nil
            renderer?.scene = nil
            renderer?.beforeScene = nil
            renderer?.standIn = nil
            showingStandIn = false
            hasImage = false
            metadata = nil
            if let url = selection, let why = unavailability(of: url) {
                status = why.explain(url.lastPathComponent)
            } else if let url = selection, !ImageDecoder.isImage(url),
                      let reason = (error as? RawDecodeError)?.reasonCantEdit {
                cantEdit = reason
                status = "\(url.lastPathComponent) can't be opened. \(reason)"
                Self.log("can't decode \(url.lastPathComponent): \(error); showing its preview")
                showPreviewOnly(url, generation: generation)
            } else {
                status = "Could not open: \(error)"
            }
        case .success(let session):
            self.session = session
            sessionURL = selection
            let data = session.info
            metadata = data.metadata
            if session.isDisplayImage {
                // A JPEG left on (or already moved to) its own white balance
                // still needs its first render, or it never shows.
                setImageAsShot()
                if whiteBalancePreset != "As shot" { scheduleRender() }
                scheduleHistogram()
                return
            }
            let solution = WhiteBalanceSolution(xyzToCamera: data.xyzToCamera,
                                                asShotMultipliers: data.cameraWhiteBalance, setting: .asShot)
            asShot = solution.temperatureTint
            if whiteBalancePreset == "As shot" { applyPreset() } else { scheduleRender() }
            // Now from the raw itself, not the thumbnail.
            scheduleHistogram()
        }
    }

    // MARK: - Per-photo edits

    var currentEdits: PhotoEdits {
        PhotoEdits(exposure: exposure, contrast: contrast, highlights: highlights, shadows: shadows,
                   whites: whites, blacks: blacks, grainAmount: grainAmount, grainSize: grainSize, recovery: recovery, look: look, lookAmount: lookAmount,
                   whiteBalancePreset: whiteBalancePreset, temperature: temperature, tint: tint,
                   missingLook: missingLook, colorMixer: colorMixer, toneCurve: toneCurve,
                   blackAndWhite: blackAndWhite, saturation: saturation, vibrance: vibrance,
                   splitToning: splitToning, sharpening: sharpening, noiseReduction: noiseReduction, lens: lens,
                   crop: crop, cropAspect: cropAspect, cropPortrait: cropPortrait, rotation: rotation)
    }

    func restoreEdits(for url: URL?) {
        let e = url.flatMap { edits[$0] } ?? startingEdits(for: url)
        setSliders(e)
        restoredBaseline = e
        undoSettle?.cancel()
        undoBaseline = url == nil ? nil : e
    }

    /// Puts edits on the controls without rendering or saving.
    private func setSliders(_ e: PhotoEdits) {
        restoring = true
        settingFromPreset = true
        defer {
            restoring = false
            settingFromPreset = false
        }
        exposure = e.exposure
        contrast = e.contrast
        highlights = e.highlights
        shadows = e.shadows
        whites = e.whites
        blacks = e.blacks
        grainAmount = e.grainAmount
        grainSize = e.grainSize
        recovery = e.recovery
        look = e.look
        lookAmount = e.lookAmount
        whiteBalancePreset = e.whiteBalancePreset
        temperature = e.temperature
        tint = e.tint
        missingLook = e.missingLook
        colorMixer = e.colorMixer
        toneCurve = e.toneCurve
        blackAndWhite = e.blackAndWhite
        saturation = e.saturation
        vibrance = e.vibrance
        splitToning = e.splitToning
        sharpening = e.sharpening
        noiseReduction = e.noiseReduction
        lens = e.lens
        crop = e.crop
        cropAspect = e.cropAspect
        cropPortrait = e.cropPortrait
        rotation = e.rotation
    }

    // MARK: - Copy and paste

    /// The edits ⌘C took, to paste onto other photos.
    var copiedEdits: PhotoEdits?
    /// The saved presets, from their folder.
    var presets: [PresetEntry] = []

    var canPasteEdits: Bool { copiedEdits != nil && selection != nil }

    /// Every develop setting of the open photo, but not its crop: a crop
    /// belongs to its own frame.
    func copyEdits() {
        guard selection != nil else { return NSSound.beep() }
        copiedEdits = currentEdits.withoutCrop
    }

    /// The copied develop settings. "As shot" white balance stays as shot:
    /// this photo's own camera values, not the other's. Each photo keeps
    /// its own crop. ⌘V: onto every selected photo.
    func pasteEdits() { pasteEdits(onto: nil) }

    /// Edits onto the open photo's controls, as if set there: as shot from
    /// this photo's camera values; renders and saves.
    func putOnOpenPhoto(_ e: PhotoEdits) {
        setSliders(e)
        applyPreset()
    }

    // MARK: - White balance

    /// A JPEG's as shot is no shift; set at once, so its sliders never show
    /// the previous raw's kelvin.
    private func setImageAsShot() {
        asShot = Self.imageAsShot
        if whiteBalancePreset == "As shot" { applyPreset() }
    }

    func applyPreset() {
        settingFromPreset = true
        defer { settingFromPreset = false }
        if whiteBalancePreset == "As shot" {
            if let asShot {
                temperature = asShot.kelvin.rounded()
                tint = asShot.tint.rounded()
            }
        } else if let preset = WhiteBalanceSetting.presets.first(where: { $0.name == whiteBalancePreset }),
                  case .custom(let k, let t) = preset.setting {
            temperature = k
            tint = t
        }
        scheduleRender()
    }

    /// Double-clicking Temp or Tint puts it back to the camera's value; with
    /// both back, white balance is as shot again.
    func resetTemperature() {
        guard let a = asShot else { return }
        temperature = a.kelvin
        if abs(tint - a.tint) < 0.5 { whiteBalancePreset = "As shot" }
    }

    func resetTint() {
        guard let a = asShot else { return }
        tint = a.tint
        if abs(temperature - a.kelvin) < 1 { whiteBalancePreset = "As shot" }
    }

    private func slidersMoved(_ changed: Bool) {
        guard changed, !settingFromPreset else { return }
        whiteBalancePreset = Self.customPreset
        scheduleRender()
    }

    private var whiteBalance: WhiteBalanceSetting {
        whiteBalancePreset == "As shot" ? .asShot
            : isDisplayImage ? .shift(temperature: temperature, tint: tint)
            : .custom(temperatureKelvin: temperature, tint: tint)
    }

    // MARK: - Rendering

    private var settings: DevelopSettings { currentEdits.developSettings(for: selection) }

    private enum Side: Sendable { case edited, before }

    /// Redraws with the current settings, and rebuilds scene images in the
    /// background where the settings, view mode or view size need new ones.
    func scheduleRender() {
        guard !restoring else { return }
        scheduleSave()
        scheduleThumbnail()
        scheduleHistogram()
        guard let session, let renderer else { return }
        let settings = settings
        renderer.settings = settings
        // Zoomed in, a finer scene: at 50% every second pixel, at 100% all of them.
        let fitFactor = session.binFactor(fitting: previewLongEdge)
        let factor = zoom.map { min(fitFactor, max(1, Int(1 / $0))) } ?? fitFactor
        var jobs: [(Side, DevelopSettings)] = []
        if viewMode.needsEdited, !session.isCurrent(renderer.scene, settings: settings, factor: factor) {
            jobs.append((.edited, settings))
        }
        if viewMode.needsBefore,
           !session.isCurrent(renderer.beforeScene, settings: PreviewRenderer.beforeSettings, factor: factor) {
            jobs.append((.before, PreviewRenderer.beforeSettings))
        }
        guard !jobs.isEmpty else {
            // Back on a photo whose session was kept ready and whose scene
            // never left the screen: nothing to build, but it has opened.
            if isLoadingPhoto, let scene = renderer.scene {
                sceneShown(scene)
                updateStatus()
                readNeighbours()
            }
            return
        }
        if building { pendingBuild = true; return }
        building = true
        Task.detached(priority: .userInitiated) {
            let start = ContinuousClock.now
            let results = jobs.map { side, settings in
                (side, Result { try session.scene(settings: settings, factor: factor) })
            }
            let elapsed = ContinuousClock.now - start
            await MainActor.run { self.finishBuild(results, session: session, elapsed: elapsed) }
        }
    }

    /// The open photo's scene is on screen: the stand-in and spinner go.
    private func sceneShown(_ scene: SceneImage) {
        renderer?.standIn = nil
        showingStandIn = false
        let turned = scene.orientation.isSideways
        let size = SIMD2(Double(turned ? scene.height : scene.width), Double(turned ? scene.width : scene.height))
        if scenePhotoSize != size { scenePhotoSize = size }
        hasImage = true
        isLoadingPhoto = false
    }

    private func finishBuild(_ results: [(Side, Result<SceneImage, Error>)], session built: DevelopSession,
                             elapsed: Duration) {
        building = false
        guard built === session else {
            // The selection changed while this one was building.
            scheduleRender()
            return
        }
        for (side, result) in results {
            switch result {
            case .success(let scene):
                if side == .edited { renderer?.scene = scene } else { renderer?.beforeScene = scene }
                sceneShown(scene)
                let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
                sceneText = String(format: "%d × %d preview (1/%d) · scene %.0f ms",
                                   scene.width, scene.height, scene.factor, ms)
                updateStatus()
            case .failure(let error):
                isLoadingPhoto = false
                status = "Render failed: \(error)"
            }
        }
        if pendingBuild {
            pendingBuild = false
            scheduleRender()
        } else {
            readNeighbours()
        }
    }

    // MARK: - Reading ahead

    /// The photos the arrow keys go to next: the one after first.
    private var neighbours: [URL] {
        guard let selection else { return [] }
        let order = visibleFiles
        guard let i = order.firstIndex(of: selection) else { return [] }
        return [i + 1, i - 1].filter(order.indices.contains).map { order[$0] }
    }

    /// A volume is going: photos from it are no longer read ahead or kept
    /// ready. A read already under way finishes; its result is dropped.
    func stopReadingAhead(where isOnVolume: (URL) -> Bool) {
        if let reading, isOnVolume(reading.url) { readAhead?.cancel() }
        if ready.keys.contains(where: isOnVolume) { readAhead?.cancel() }
        ready = ready.filter { !isOnVolume($0.key) }
    }

    /// The open photo, as it is on the GPU, joins the ones kept ready.
    private func keepCurrentSessionReady() {
        if let session, let sessionURL, sessionURL != selection {
            session.trim()
            ready[sessionURL] = session
        }
        sessionURL = nil
    }

    /// Once the open photo shows, reads its neighbours in the background,
    /// one at a time, with the scene image their edits need at this view
    /// size; anything else kept ready is let go.
    private func readNeighbours() {
        guard layout == .loupe, let pipeline, session != nil else { return }
        let wanted = neighbours
        ready = ready.filter { wanted.contains($0.key) }
        let missing = wanted.filter { ready[$0] == nil }
        guard !missing.isEmpty, readAhead == nil else { return }
        let jobs = missing.map { ($0, editsOf($0).developSettings(for: $0)) }
        let longEdge = previewLongEdge
        readAhead = Task { [weak self] in
            for (url, settings) in jobs {
                guard !Task.isCancelled, let self, self.neighbours.contains(url), self.ready[url] == nil,
                      url != self.selection else { continue }
                let start = ContinuousClock.now
                let task = Task.detached(priority: .utility) { () -> DevelopSession? in
                    guard let session = try? Self.openSession(url, pipeline: pipeline) else { return nil }
                    _ = try? session.scene(settings: settings, factor: session.binFactor(fitting: longEdge))
                    session.trim()
                    return session
                }
                self.reading = (url, task)
                let read = await task.value
                self.reading = nil
                guard let read else { continue }
                // Still a neighbour, and not opened meanwhile (that read its own).
                if !Task.isCancelled, self.neighbours.contains(url), url != self.selection {
                    self.ready[url] = read
                    Self.log("read ahead: \(url.lastPathComponent) in \(start.duration(to: .now))")
                }
            }
            self?.readAhead = nil
            // The selection may have moved on while reading.
            if let self, self.session != nil, self.neighbours.contains(where: { self.ready[$0] == nil }) {
                self.readNeighbours()
            }
        }
    }

    /// The filmstrip's thumbnail of the photo being read, fitted in the
    /// loupe until the raw is ready, so the arrow keys answer at once. Only
    /// a thumbnail that shows the edits: an edited photo whose render is
    /// not in memory keeps the last photo up instead.
    /// For a raw that can't be decoded: the camera's own preview, full size
    /// where the raw has one, in place of a render.
    private func showPreviewOnly(_ url: URL, generation: Int) {
        guard let pipeline, let renderer else { return }
        zoom = nil
        Task { [weak self] in
            // The camera's details often still read when its image doesn't.
            let header = await Task.detached(priority: .userInitiated) { try? Self.header(of: url) }.value
            if let self, let header, generation == self.loadGeneration { self.metadata = header.metadata }
            let scene = await Task.detached(priority: .userInitiated) { () -> SceneImage? in
                guard let image = Thumbnails.largestPreview(url), let decoded = ImageDecoder.image(from: image),
                      let session = try? DevelopSession(pipeline: pipeline, image: decoded) else { return nil }
                return try? session.scene(settings: DevelopSettings(), factor: 1)
            }.value
            guard let self, let scene, generation == self.loadGeneration, self.session == nil,
                  self.cantEdit != nil else { return }
            renderer.scene = nil
            renderer.beforeScene = nil
            renderer.standIn = scene
            self.showingStandIn = true
        }
    }

    private func showStandIn(for url: URL, generation: Int) {
        guard let pipeline, let renderer, renderer.zoom == nil else { return }
        let edited = editsOf(url).isEdited(defaultLook: defaultLook(for: url), defaultLens: defaultLens(for: url))
        Task { [weak self] in
            guard let image = await Thumbnails.shared.inMemory(for: url, edited: edited) else { return }
            let scene = await Task.detached(priority: .userInitiated) { () -> SceneImage? in
                guard let decoded = ImageDecoder.image(from: image),
                      let session = try? DevelopSession(pipeline: pipeline, image: decoded) else { return nil }
                return try? session.scene(settings: DevelopSettings(), factor: 1)
            }.value
            guard let self, let scene, generation == self.loadGeneration, self.session == nil,
                  self.isLoadingPhoto, renderer.zoom == nil else { return }
            renderer.scene = nil
            renderer.beforeScene = nil
            renderer.standIn = scene
            self.showingStandIn = true
        }
    }

    private func updateStatus() {
        guard hasImage else { return }
        renderInfo = [selection?.lastPathComponent ?? "", sceneText, frameText]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Whether Reset would change anything: the selected photo differs from
    /// one nobody has touched.
    var canReset: Bool {
        selection != nil && currentEdits.isEdited(defaultLook: defaultLook(for: selection), defaultLens: defaultLens(for: selection))
    }

    func resetDevelop() {
        undoable("Reset", photos: [selection].compactMap { $0 }) { resetOpenPhoto() }
    }

    private func resetOpenPhoto() {
        missingLook = nil
        exposure = 0
        contrast = 0
        highlights = 0
        shadows = 0
        whites = 0
        blacks = 0
        grainAmount = 0
        grainSize = Double(Grain.defaultSize)
        recovery = true
        lookAmount = 1
        look = defaultLook(for: selection)
        colorMixer = ColorMixer()
        toneCurve = ToneCurve()
        blackAndWhite = false
        saturation = 0
        vibrance = 0
        splitToning = SplitToning()
        sharpening = Sharpening()
        noiseReduction = rawDefaultNoise
        lens = defaultLens(for: selection)
        crop = nil
        cropAspect = .original
        cropPortrait = nil
        whiteBalancePreset = "As shot"
        applyPreset()
    }
}
