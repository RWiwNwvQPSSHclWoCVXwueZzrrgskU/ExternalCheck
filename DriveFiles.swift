import CryptoKit
import Darwin
import Foundation

/// A file as it is on the drive now. Paths are relative to the location's folder.
struct FoundFile {
    let path: String
    let size: Int64
    let modified: Int64      // nanoseconds since 1970
    let onlyInCloud: Bool    // reading it would download it
}

/// A file or folder at the top level of a drive.
struct TopItem: Equatable {
    let name: String
    let isFolder: Bool
}

/// Everything in a location, and what could not be looked at.
struct DriveListing {
    var files: [FoundFile] = []
    /// Folders and items that could not be read, with the reason. A file that
    /// was recorded inside one of these is not missing: nobody could look.
    var unread: [String: String] = [:]

    func couldNotLook(at path: String) -> String? {
        if unread.isEmpty { return nil }
        if let reason = unread[""] ?? unread[path] { return reason }
        var folder = path
        while let slash = folder.lastIndex(of: "/") {
            folder = String(folder[..<slash])
            if let reason = unread[folder] { return reason }
        }
        return nil
    }
}

/// Knows whether the same folder on the same drive is still there. If a drive
/// is unplugged, an empty folder can be left where it was.
struct DriveMark {
    private let path: String
    private let device: dev_t
    private let item: ino_t

    init?(_ root: URL) {
        var details = stat()
        guard lstat(root.path, &details) == 0, details.st_mode & S_IFMT == S_IFDIR else { return nil }
        path = root.path
        device = details.st_dev
        item = details.st_ino
    }

    var isStillThere: Bool {
        var details = stat()
        return lstat(path, &details) == 0 && details.st_dev == device && details.st_ino == item
    }
}

enum DriveFiles {
    /// Kept by macOS or Windows for their own use. They change all the time.
    private static let ignoredAtTop: Set<String> = [
        ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
        ".PKInstallSandboxManager", ".apdisk", "$RECYCLE.BIN", "System Volume Information"
    ]

    /// True for files that are never recorded, wherever they are.
    static func isIgnored(_ path: String) -> Bool {
        let first = path.prefix { $0 != "/" }
        if ignoredAtTop.contains(String(first)) { return true }
        let name = path.split(separator: "/").last ?? ""
        return name == ".DS_Store" || (name.hasPrefix(".copydone-") && name.hasSuffix(".partial"))
    }

    /// Lists every ordinary file. Links are not followed and other drives are
    /// not entered. Returns nil if told to stop.
    static func list(_ root: URL, shouldStop: () -> Bool, onFolder: (String, Int) -> Void) -> DriveListing? {
        var listing = DriveListing()
        let base = basePath(root)
        let companions = ["exfat", "msdos", "nfs"].contains(format(of: root))
        var top = stat()
        guard lstat(root.path, &top) == 0 else {
            listing.unread[""] = lastError().localizedDescription
            return listing
        }

        var waiting = [""]
        while let folder = waiting.popLast() {
            if shouldStop() { return nil }
            onFolder(folder, listing.files.count)
            let names: [String]
            do {
                names = try everyName(in: base + folder)
            } catch {
                listing.unread[folder] = error.localizedDescription
                continue
            }
            let present = companions ? Set(names) : []
            for name in names {
                let path = folder.isEmpty ? name : folder + "/" + name
                if isIgnored(path) { continue }
                var details = stat()
                guard lstat(base + path, &details) == 0 else {
                    listing.unread[path] = lastError().localizedDescription
                    continue
                }
                switch details.st_mode & S_IFMT {
                case S_IFDIR:
                    if details.st_dev == top.st_dev { waiting.append(path) }
                case S_IFREG:
                    if companions, name.hasPrefix("._"), present.contains(String(name.dropFirst(2))),
                       isCompanion(base + path) { continue }
                    listing.files.append(FoundFile(path: path, size: Int64(details.st_size),
                                                   modified: modified(details),
                                                   onlyInCloud: details.st_flags & 0x4000_0000 != 0))   // SF_DATALESS
                default:
                    break
                }
            }
        }
        return listing
    }

    /// What you would see on opening the drive in Finder, folders first. Nil if it can't be opened.
    static func topLevel(of root: URL) -> [TopItem]? {
        guard let names = try? everyName(in: root.path) else { return nil }
        let base = basePath(root)
        var items: [TopItem] = []
        for name in names where !name.hasPrefix(".") && !isIgnored(name) {
            var details = stat()
            guard lstat(base + name, &details) == 0, details.st_flags & 0x8000 == 0 else { continue }   // UF_HIDDEN
            items.append(TopItem(name: name, isFolder: details.st_mode & S_IFMT == S_IFDIR))
        }
        items.sort { a, b in
            a.isFolder == b.isFolder ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.isFolder
        }
        return Array(items.prefix(1000))
    }

    static func basePath(_ root: URL) -> String { root.path.hasSuffix("/") ? root.path : root.path + "/" }

    static func modified(_ details: stat) -> Int64 {
        Int64(details.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(details.st_mtimespec.tv_nsec)
    }

    /// Such as "apfs" or "exfat".
    static func format(of root: URL) -> String {
        var volume = statfs()
        guard statfs(root.path, &volume) == 0 else { return "" }
        return withUnsafeBytes(of: &volume.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Reads the folder directly. FileManager leaves out names starting with
    /// "._" on every kind of drive, without saying so.
    private static func everyName(in path: String) throws -> [String] {
        guard let folder = opendir(path) else { throw lastError() }
        defer { closedir(folder) }
        let start = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(folder) else {
                if errno != 0 { throw lastError() }
                return names
            }
            let name = String(cString: (UnsafeRawPointer(item) + start).assumingMemoryBound(to: CChar.self))
            if name != "." && name != ".." { names.append(name) }
        }
    }

    /// FAT and exFAT drives can't store tags and similar details with a file, so
    /// macOS keeps them in a second, hidden file that starts with these bytes.
    private static func isCompanion(_ path: String) -> Bool {
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var start = [UInt8](repeating: 0, count: 8)
        return read(file, &start, 8) == 8 && start == [0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]
    }
}

func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

/// Lets a window stop or pause a check that is running on another thread.
final class CheckControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var stopped = false
    private var paused = false

    func stop() { change { stopped = true } }
    func pause() { change { paused = true } }
    func resume() { change { paused = false } }

    var isStopped: Bool { condition.lock(); defer { condition.unlock() }; return stopped }
    var isPaused: Bool { condition.lock(); defer { condition.unlock() }; return paused && !stopped }

    func waitWhilePaused() {
        condition.lock()
        while paused && !stopped { condition.wait() }
        condition.unlock()
    }

    private func change(_ what: () -> Void) {
        condition.lock()
        what()
        condition.broadcast()
        condition.unlock()
    }
}

enum ReadResult: Equatable {
    case hash(String)
    case changing            // it was being edited
    case gone
    case denied(String)      // no permission
    case failed(String)      // the drive reported an error
    case stopped
}

/// Reads whole files from the drive, rather than from the Mac's memory, and works out their SHA-256.
final class DriveReader {
    private static let chunk = 4 * 1024 * 1024
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: DriveReader.chunk, alignment: 16_384)
    private let control: CheckControl

    init(control: CheckControl) { self.control = control }
    deinit { buffer.deallocate() }

    /// `isSameDrive` is asked after a pause, when the drive could have been swapped for another.
    func read(_ path: String, expecting found: FoundFile, isSameDrive: () -> Bool, onBytes: (Int) -> Void) -> ReadResult {
        var file = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return problem() }
        defer { if file >= 0 { close(file) } }

        func isUnchanged() -> Bool {
            var details = stat()
            return fstat(file, &details) == 0 && Int64(details.st_size) == found.size
                && DriveFiles.modified(details) == found.modified
        }
        func readFromDrive() {
            _ = fcntl(file, F_NOCACHE, 1)
            forgetCachedPages(file, size: Int(found.size))
        }
        /// Tells this file from any other, and from itself after a change that kept its size and date.
        func identity() -> [Int64] {
            var details = stat()
            guard fstat(file, &details) == 0 else { return [] }
            return [Int64(details.st_dev), Int64(bitPattern: UInt64(details.st_ino)),
                    Int64(details.st_ctimespec.tv_sec), Int64(details.st_ctimespec.tv_nsec)]
        }
        guard isUnchanged() else { return .changing }
        let start = identity()
        readFromDrive()

        var hasher = SHA256()
        var position: Int64 = 0
        while true {
            if control.isStopped { return .stopped }
            if control.isPaused {
                // Let go of the file, so a paused drive can be ejected.
                close(file)
                control.waitWhilePaused()
                file = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                if control.isStopped { return .stopped }
                guard file >= 0 else { return problem() }
                guard isSameDrive() else { return .gone }
                guard isUnchanged() else { return .changing }
                readFromDrive()
                if start.isEmpty || identity() != start {
                    // It may be another file with the same name, size and date, so start again.
                    hasher = SHA256()
                    position = 0
                }
                guard lseek(file, off_t(position), SEEK_SET) >= 0 else { return problem() }
            }
            let count = Darwin.read(file, buffer, DriveReader.chunk)
            if count < 0 {
                if errno == EINTR { continue }
                return problem()
            }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            position += Int64(count)
            onBytes(count)
        }
        guard position == found.size, isUnchanged() else { return .changing }
        return .hash(hasher.finalize().hex)
    }

    private func problem() -> ReadResult {
        let error = lastError()
        switch error.code {
        case .ENOENT, .ENOTDIR, .ELOOP: return .gone
        case .EACCES, .EPERM: return .denied(error.localizedDescription)
        default: return .failed(error.localizedDescription)
        }
    }
}
