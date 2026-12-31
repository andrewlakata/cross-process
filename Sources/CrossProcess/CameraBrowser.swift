import AppKit
import ImageCaptureCore
import Import

/// Cameras plugged in over USB, through ImageCaptureCore: the ones that
/// don't show up as a card (most new cameras talk PTP, not mass storage).
/// A camera's session opens when it's picked as the import source and
/// closes when another source is picked or the import sheet closes, so the
/// camera isn't held while unused.
///
/// ImageCaptureCore calls its delegates on the main thread; everything here
/// but `ends`, `download` and `thumbnail` runs there. Those three block
/// a background thread on the camera's answer and are never called on main.
final class CameraBrowser: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate, @unchecked Sendable {
    private let browser = ICDeviceBrowser()
    /// By id (the device's UUID, lowercased). Main thread.
    private var devices: [String: ICCameraDevice] = [:]
    private var order: [String] = []
    private var ready: Set<String> = []
    /// Told whether the camera came ready (false: it couldn't be read).
    private var waiting: [String: [@MainActor (Bool) -> Void]] = [:]
    /// Why a camera couldn't be read, by id. Main thread.
    private(set) var problems: [String: String] = [:]
    /// The camera's files by their URL; read off the main thread too.
    private let lock = NSLock()
    private var files: [URL: ICCameraFile] = [:]
    private var thumbnails: [URL: CGImage] = [:]

    /// Told when cameras come and go.
    var onChange: (@MainActor () -> Void)?

    func start() {
        browser.delegate = self
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: mask) ?? .camera
        browser.start()
    }

    /// The cameras, as import sources. Main thread.
    var sources: [ImportSource] {
        order.compactMap { id in devices[id].map { ImportSource.camera(id: id, name: $0.name ?? "Camera") } }
    }

    // MARK: - Photos

    /// The camera's photos, once its session is open and it has listed
    /// them all; nil if it can't be read. Main thread.
    func photos(of source: ImportSource, includeJPEGs: Bool,
                completion: @escaping @MainActor ([ImportCandidate]?) -> Void) {
        MainActor.assumeIsolated {
            guard let id = source.url.host, let device = devices[id] else { return completion(nil) }
            let found: @MainActor (Bool) -> Void = { [self] ok in
                guard ok, let device = devices[id] else { return completion(nil) }
                completion(candidates(of: device, id: id, includeJPEGs: includeJPEGs))
            }
            if ready.contains(id), device.hasOpenSession { return found(true) }
            waiting[id, default: []].append(found)
            problems[id] = nil
            if !device.hasOpenSession {
                device.delegate = self
                DevelopModel.log("camera: opening \(device.name ?? id)")
                device.requestOpenSession()
            }
        }
    }

    /// Closes the camera's session, if open. Main thread.
    func close(_ source: ImportSource) {
        guard let id = source.url.host, let device = devices[id] else { return }
        ready.remove(id)
        if device.hasOpenSession { device.requestCloseSession() }
    }

    func closeAll() {
        for (id, device) in devices where device.hasOpenSession {
            ready.remove(id)
            device.requestCloseSession()
        }
    }

    private func candidates(of device: ICCameraDevice, id: String, includeJPEGs: Bool) -> [ImportCandidate] {
        var found: [(URL, ICCameraFile)] = []
        var out: [ImportCandidate] = []
        for case let file as ICCameraFile in device.mediaFiles ?? [] {
            guard let name = file.name, !name.hasPrefix(".") else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            let isRaw = ImportScanner.rawExtensions.contains(ext)
            guard isRaw || (includeJPEGs && ImportScanner.jpegExtensions.contains(ext)), file.fileSize > 0 else { continue }
            let url = ImportSource.cameraFile(camera: id, path: Self.path(of: file, name: name))
            found.append((url, file))
            // The camera keeps the wall-clock time it was set to; the Mac
            // reads it as its own time zone's, which gives it back as is.
            let taken = file.exifCreationDate ?? file.creationDate
            out.append(ImportCandidate(source: url, size: Int64(file.fileSize), captureTime: taken.map { CaptureTime($0) },
                                       fileTime: CaptureTime(file.fileCreationDate ?? file.creationDate ?? Date()),
                                       isRaw: isRaw))
        }
        lock.withLock { for (url, file) in found { files[url] = file } }
        DevelopModel.log("camera: \(out.count) photos on \(device.name ?? id)")
        return out
    }

    /// The file's folders on the camera and its name: /DCIM/100NZ_F/DSC_0001.NEF.
    private static func path(of file: ICCameraFile, name: String) -> String {
        var parts = [name]
        var folder = file.parentFolder
        while let f = folder {
            if let n = f.name, !n.isEmpty { parts.insert(n, at: 0) }
            folder = f.parentFolder
        }
        return "/" + parts.joined(separator: "/")
    }

    private func file(_ url: URL) -> ICCameraFile? { lock.withLock { files[url] } }

    // MARK: - Reading (off the main thread)

    /// The first and last bytes `LibraryIndex` compares, read from the camera.
    func ends(of candidate: ImportCandidate) -> Data? {
        guard !Thread.isMainThread, let file = file(candidate.source) else { return nil }
        var data = Data()
        for range in LibraryIndex.endRanges(size: candidate.size) {
            guard let part = read(file, offset: range.offset, length: range.length) else { return nil }
            data.append(part)
        }
        return data
    }

    private func read(_ file: ICCameraFile, offset: Int64, length: Int64) -> Data? {
        let done = DispatchSemaphore(value: 0)
        let result = Locked<Data?>(nil)
        file.requestReadData(atOffset: off_t(offset), length: off_t(length)) { data, _ in
            result.value = data
            done.signal()
        }
        guard done.wait(timeout: .now() + 60) == .success else { return nil }
        return result.value
    }

    enum DownloadError: Error, CustomStringConvertible {
        case gone, timedOut, failed(String)
        var description: String {
            switch self {
            case .gone: "the camera was disconnected"
            case .timedOut: "the camera stopped answering"
            case .failed(let why): "the camera couldn't send it (\(why))"
            }
        }
    }

    /// Downloads the camera's file into `folder`, under a name of its own.
    func download(_ candidate: ImportCandidate, into folder: URL) throws -> URL {
        guard !Thread.isMainThread, let file = file(candidate.source) else { throw DownloadError.gone }
        let name = UUID().uuidString + "-" + candidate.source.lastPathComponent
        let done = DispatchSemaphore(value: 0)
        let result = Locked<Result<URL, Error>>(.failure(DownloadError.timedOut))
        let options: [ICDownloadOption: Any] = [.downloadsDirectoryURL: folder, .saveAsFilename: name, .overwrite: true]
        _ = file.requestDownload(options: options) { saved, error in
            if let error {
                result.value = .failure(DownloadError.failed(error.localizedDescription))
            } else {
                result.value = .success(folder.appendingPathComponent(saved ?? name, isDirectory: false))
            }
            done.signal()
        }
        // A big raw over a slow cable can take a while; a stuck camera can't.
        guard done.wait(timeout: .now() + 600) == .success else { throw DownloadError.timedOut }
        let saved = try result.value.get()
        // The camera's date for the file, which the copy keeps, not the download's.
        if let date = file.fileCreationDate ?? file.creationDate {
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: saved.path)
        }
        return saved
    }

    /// The camera's thumbnail of a photo, upright.
    func thumbnail(_ url: URL) async -> CGImage? {
        if let hit = lock.withLock({ thumbnails[url] }) { return hit }
        guard let file = file(url) else { return nil }
        let data: Data? = await withCheckedContinuation { continuation in
            let size = ICCameraItemThumbnailOption(rawValue: kCGImageSourceThumbnailMaxPixelSize as String)
            file.requestThumbnailData(options: [size: 264]) { data, _ in continuation.resume(returning: data) }
        }
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 264,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        lock.withLock { thumbnails[url] = image }
        return image
    }

    // MARK: - Device browser

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        // A camera that mounts as a disk is listed with the cards.
        guard let camera = device as? ICCameraDevice, device.transportType != ICDeviceTransport.transportTypeMassStorage.rawValue,
              let id = device.uuidString?.lowercased() else { return }
        onMain { [self] in
            guard devices[id] == nil else { return }
            devices[id] = camera
            order.append(id)
            DevelopModel.log("camera: found \(camera.name ?? id)")
            changed()
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        onMain { [self] in removed(device) }
    }

    func didRemove(_ device: ICDevice) { onMain { [self] in removed(device) } }

    /// ImageCaptureCore calls delegates on the main thread; if one ever
    /// isn't, its work still runs there.
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { return work() }
        let box = Locked(work)
        DispatchQueue.main.async { box.value() }
    }

    private func removed(_ device: ICDevice) {
        guard let id = device.uuidString?.lowercased(), devices[id] != nil else { return }
        devices[id] = nil
        order.removeAll { $0 == id }
        ready.remove(id)
        lock.withLock {
            files = files.filter { $0.key.host != id }
            thumbnails = thumbnails.filter { $0.key.host != id }
        }
        DevelopModel.log("camera: \(device.name ?? id) went away")
        finishWaiting(id, false)
        changed()
    }

    private func changed() {
        MainActor.assumeIsolated { onChange?() }
    }

    private func finishWaiting(_ id: String, _ ok: Bool) {
        let calls = waiting.removeValue(forKey: id) ?? []
        MainActor.assumeIsolated { for call in calls { call(ok) } }
    }

    // MARK: - Device

    func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        guard let error, let id = device.uuidString?.lowercased() else { return }
        let why = error.localizedDescription
        onMain { [self] in
            DevelopModel.log("camera: couldn't open \(device.name ?? id): \(why)")
            problems[id] = why
            finishWaiting(id, false)
            changed()
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        guard let id = device.uuidString?.lowercased() else { return }
        onMain { [self] in _ = ready.remove(id) }
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        guard let id = device.uuidString?.lowercased() else { return }
        onMain { [self] in
            ready.insert(id)
            finishWaiting(id, true)
        }
    }

    func device(_ device: ICDevice, didEncounterError error: (any Error)?) {
        if let error { DevelopModel.log("camera: \(device.name ?? "camera"): \(error.localizedDescription)") }
    }

    // Required by the protocol; the import lists the camera once it's ready.
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem,
                      error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem,
                      error: (any Error)?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}

/// A value set on one thread and read on another, behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
