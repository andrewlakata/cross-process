import AppKit
import DiskArbitration
import Sidecar

/// A drive or network volume the sidebar's folders are on, which can be
/// ejected from the sidebar.
struct EjectableVolume: Equatable, Sendable {
    /// The volume's root, e.g. /Volumes/Photo Archive.
    let url: URL
    let name: String
}

/// Safe eject. Before a volume goes, however it is ejected (Finder, the menu
/// bar, Disk Utility, or the sidebar's Eject button), the app saves the open
/// photo's edits, waits for sidecar writes, and stops reading from it: no
/// more reading ahead, and the folder check in progress stops. Its folders
/// stay in the sidebar and its photos in the grid, shown from the folder
/// index and the thumbnail cache, marked as not connected, until it's back.
extension DevelopModel {
    /// Starts listening for unmounts. Once, at launch.
    func watchUnmounts() {
        guard unmountWatcher == nil else { return }
        unmountWatcher = UnmountWatcher { [weak self] volume in
            self?.prepareForEject(volume)
        }
    }

    /// Finds which sidebar folders are on a volume that can be ejected.
    /// Off the main thread: asking a network volume can be slow.
    func refreshEjectableVolumes() {
        let roots = roots.filter { unreachableRoots[FolderIndex.key($0)] == nil }
        Task.detached(priority: .utility) {
            var found: [String: EjectableVolume] = [:]
            for root in roots {
                if let volume = Self.ejectableVolume(of: root) { found[FolderIndex.key(root)] = volume }
            }
            let result = found
            await MainActor.run {
                if self.ejectableVolumes != result { self.ejectableVolumes = result }
            }
        }
    }

    /// The volume `url` is on, if it's one that can be ejected: a removable
    /// or external drive, a disk image or a network volume; never the
    /// startup disk or another internal one.
    nonisolated static func ejectableVolume(of url: URL) -> EjectableVolume? {
        let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeNameKey, .volumeLocalizedNameKey,
                                         .volumeIsRootFileSystemKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
                                         .volumeIsInternalKey, .volumeIsLocalKey]
        guard let values = try? url.resourceValues(forKeys: keys), let volume = values.volume,
              values.volumeIsRootFileSystem != true, volume.path != "/" else { return nil }
        let ejectable = values.volumeIsEjectable == true || values.volumeIsRemovable == true
            || values.volumeIsLocal == false || values.volumeIsInternal == false
        guard ejectable else { return nil }
        let name = values.volumeLocalizedName ?? values.volumeName ?? volume.lastPathComponent
        return EjectableVolume(url: volume, name: name)
    }

    /// Whether `url` (a photo, a copy or a folder) is on the volume at `volume`.
    nonisolated static func isOn(_ url: URL, volume: URL) -> Bool {
        let base = volume.standardizedFileURL.path
        guard base != "/" else { return false }
        let path = url.standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    /// The volume at `volume` is about to be unmounted: saves what's
    /// pending and stops reading from it. Quick when nothing of the app's
    /// is on it. Safe to call more than once.
    func prepareForEject(_ volume: URL) {
        let on = { (url: URL) in Self.isOn(url, volume: volume) }
        let open = selection.map(on) ?? false
        let hasRoot = roots.contains(where: on)
        guard open || hasRoot || folder.map(on) == true else { return }
        Self.log("eject: \(volume.path): saving edits and stopping reads")
        // The open photo's edits, without waiting for the usual pause.
        if open, let selection {
            saveTask?.cancel()
            saveTask = nil
            saveEdits(for: selection)
        }
        // Every sidecar and XMP write queued so far, on any volume: they
        // share one queue, and this one's are among them.
        sidecars.flush()
        stopReadingAhead(where: on)
        // The check of the sidebar's folders reads every one of them; it
        // starts again once the volume has gone (or if it stays).
        if hasRoot { folderCheckCancel?.value = true }
    }

    /// The sidebar's Eject button: saves and stops reading, then ejects.
    /// If the volume won't go (a file still open, in another app too), says
    /// so; its folders carry on as before.
    func eject(_ volume: EjectableVolume) {
        let path = volume.url.path
        guard !ejecting.contains(path) else { return }
        ejecting.insert(path)
        prepareForEject(volume.url)
        let url = volume.url
        Task.detached(priority: .userInitiated) {
            let failure: String?
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: url)
                failure = nil
            } catch {
                // -47 (file busy): a file on it is open, in this app or another.
                let busy = (error as NSError).code == -47
                failure = busy ? "A file on it is in use, by this app or another. Try again in a moment."
                    : (error as NSError).localizedDescription
            }
            await MainActor.run {
                self.ejecting.remove(path)
                if let failure {
                    Self.log("eject: \(path) failed: \(failure)")
                    self.notify("“\(volume.name)” wasn't ejected. \(failure)", for: 5)
                } else {
                    Self.log("eject: \(path) ejected")
                    self.notify("“\(volume.name)” was ejected. Its photos show as they were last seen.", for: 4)
                }
                self.checkFolders()
                self.refreshEjectableVolumes()
            }
        }
    }
}

/// Tells the app a volume is about to be unmounted, in time to save first.
/// Disk Arbitration asks for approval before any unmount it handles (Finder,
/// the menu bar, Disk Utility, `diskutil`), and waits for the answer, which
/// is always yes once the app is ready. The Finder's "will unmount" notice
/// is heard too, for volumes Disk Arbitration doesn't ask about.
@MainActor
final class UnmountWatcher {
    private let session: DASession?
    private let prepare: (URL) -> Void
    private var observer: NSObjectProtocol?

    init(prepare: @escaping (URL) -> Void) {
        self.prepare = prepare
        session = DASessionCreate(kCFAllocatorDefault)
        if let session {
            let context = Unmanaged.passUnretained(self).toOpaque()
            DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in
                guard let context,
                      let description = DADiskCopyDescription(disk) as? [CFString: Any],
                      let volume = description[kDADiskDescriptionVolumePathKey] as? URL else { return nil }
                let watcher = Unmanaged<UnmountWatcher>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { watcher.prepare(volume) }
                return nil   // approve
            }, context)
            DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willUnmountNotification, object: nil, queue: .main) { [weak self] note in
            guard let path = note.userInfo?["NSDevicePath"] as? String else { return }
            MainActor.assumeIsolated { self?.prepare(URL(fileURLWithPath: path, isDirectory: true)) }
        }
    }
}
