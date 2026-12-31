import CryptoKit
import Foundation

/// What happened to one file.
public enum ImportOutcome: Sendable, Equatable {
    case imported
    case skipped
    case failed(String)
}

public struct ImportProgress: Sendable {
    public var filesDone: Int
    public var fileCount: Int
    public var bytesDone: Int64
    public var byteCount: Int64
    public var current: String
}

public enum ImportError: Error, CustomStringConvertible {
    case read(String)
    case write(String)
    case mismatch(String)
    case exists(String)

    public var description: String {
        switch self {
        case .read(let m): "could not read \(m)"
        case .write(let m): "could not write \(m)"
        case .mismatch(let m): "the copy of \(m) does not match the original"
        case .exists(let m): "\(m) appeared at the destination during the import"
        }
    }
}

/// Copies planned files into the library (and a backup, if set), checking
/// each copy against the original before it counts. Never deletes or
/// changes anything at the source.
public enum ImportCopier {
    static let chunk = 8 << 20

    /// Copies every `.new` file; `alreadyImported` ones are skipped. Stops
    /// between files once `isCancelled` returns true. `fetch` brings a
    /// file that isn't on this Mac (a camera's) into a temporary file,
    /// which is copied as any other and then deleted.
    public static func run(_ plan: [PlannedFile], libraryRoot: URL, backupRoot: URL?,
                           fetch: ((ImportCandidate) throws -> URL)? = nil,
                           progress: (ImportProgress) -> Void = { _ in },
                           isCancelled: () -> Bool = { false }) -> [URL: ImportOutcome] {
        let work = plan.filter { $0.status == .new }
        var state = ImportProgress(filesDone: 0, fileCount: work.count, bytesDone: 0,
                                   byteCount: work.reduce(0) { $0 + $1.candidate.size }, current: "")
        var outcomes: [URL: ImportOutcome] = [:]
        for file in plan where file.status != .new { outcomes[file.id] = .skipped }
        for file in work {
            if isCancelled() { break }
            state.current = file.candidate.source.lastPathComponent
            progress(state)
            do {
                let source = try fetch?(file.candidate) ?? file.candidate.source
                defer { if source != file.candidate.source { try? FileManager.default.removeItem(at: source) } }
                let digest = try copyVerified(source, to: libraryRoot.appendingPathComponent(file.relativePath, isDirectory: false))
                if let backupRoot {
                    let backupDigest = try copyVerified(source,
                                                        to: backupRoot.appendingPathComponent(file.relativePath, isDirectory: false))
                    guard backupDigest == digest else { throw ImportError.mismatch(file.name + " (backup)") }
                }
                outcomes[file.id] = .imported
            } catch {
                outcomes[file.id] = .failed(String(describing: error))
            }
            state.filesDone += 1
            state.bytesDone += file.candidate.size
            progress(state)
        }
        return outcomes
    }

    /// Streams source into a hidden temporary file beside the destination,
    /// hashing as it goes; reads the copy back and compares; then renames it
    /// into place, so a cut-off copy never looks imported. Returns the hash.
    @discardableResult
    public static func copyVerified(_ source: URL, to destination: URL) throws -> SHA256.Digest {
        let fm = FileManager.default
        let folder = destination.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw ImportError.write(folder.path)
        }
        guard !fm.fileExists(atPath: destination.path) else { throw ImportError.exists(destination.lastPathComponent) }
        let temp = folder.appendingPathComponent(".\(destination.lastPathComponent).importing", isDirectory: false)
        try? fm.removeItem(at: temp)

        guard let input = InputStream(url: source) else { throw ImportError.read(source.path) }
        guard fm.createFile(atPath: temp.path, contents: nil), let output = try? FileHandle(forWritingTo: temp) else {
            throw ImportError.write(temp.path)
        }
        var succeeded = false
        defer { if !succeeded { try? fm.removeItem(at: temp) } }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunk)
        input.open()
        defer { input.close() }
        while true {
            let n = input.read(&buffer, maxLength: chunk)
            if n < 0 { throw ImportError.read(source.lastPathComponent) }
            if n == 0 { break }
            let data = Data(buffer[0..<n])
            hasher.update(data: data)
            do { try output.write(contentsOf: data) } catch { throw ImportError.write(destination.lastPathComponent) }
        }
        do {
            try output.synchronize()
            try output.close()
        } catch {
            throw ImportError.write(destination.lastPathComponent)
        }
        let digest = hasher.finalize()
        guard try hash(temp) == digest else { throw ImportError.mismatch(destination.lastPathComponent) }

        if let date = (try? source.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: temp.path)
        }
        guard !fm.fileExists(atPath: destination.path) else { throw ImportError.exists(destination.lastPathComponent) }
        do { try fm.moveItem(at: temp, to: destination) } catch { throw ImportError.write(destination.lastPathComponent) }
        succeeded = true
        return digest
    }

    public static func hash(_ url: URL) throws -> SHA256.Digest {
        guard let input = InputStream(url: url) else { throw ImportError.read(url.path) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunk)
        input.open()
        defer { input.close() }
        while true {
            let n = input.read(&buffer, maxLength: chunk)
            if n < 0 { throw ImportError.read(url.lastPathComponent) }
            if n == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        }
        return hasher.finalize()
    }
}
