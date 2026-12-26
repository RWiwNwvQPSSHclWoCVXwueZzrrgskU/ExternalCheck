import CryptoKit
import Darwin
import Foundation

extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// A list of SHA-256 checksums in the standard format that `shasum -a 256 -c`
/// also reads: the checksum, two spaces, then the file's path relative to the
/// folder the list is in.
enum ChecksumFile {
    struct Line {
        let hash: String
        let path: String
    }

    /// Saves beside the copy as "<name> checksums.sha256", or "<name> checksums 2.sha256"
    /// and so on if that name is taken. Never replaces an existing file.
    static func save(_ text: String, in folder: URL, for name: String) throws -> URL {
        let data = Data(text.utf8)
        for number in 1...999 {
            let extra = number == 1 ? "" : " \(number)"
            let url = folder.appendingPathComponent("\(name) checksums\(extra).sha256")
            var details = stat()
            if lstat(url.path, &details) == 0 { continue }
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch {
                if lstat(url.path, &details) == 0 { continue }   // appeared in the meantime
                throw error
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Lines that are not checksums, or that point outside the list's folder, are skipped
    /// and counted, because each may have been a file that now can't be checked.
    static func read(_ url: URL) throws -> (lines: [Line], skipped: Int) {
        let text = try String(contentsOf: url, encoding: .utf8)
        var lines: [Line] = []
        var skipped = 0
        // Only real line endings count. A name may contain rarer ones, or start
        // with a character that joins on to the space before it, so look at bytes.
        for part in text.utf8.split(separator: UInt8(ascii: "\n")) {
            var raw = Array(part)
            if raw.last == UInt8(ascii: "\r") { raw.removeLast() }
            if raw.starts(with: [0xEF, 0xBB, 0xBF]) { raw.removeFirst(3) }   // some editors add this
            if raw.isEmpty { continue }
            let space = UInt8(ascii: " "), star = UInt8(ascii: "*")
            guard raw.count > 66, raw[64] == space, raw[65] == space || raw[65] == star,
                  raw[..<64].allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
            else { skipped += 1; continue }
            let hash = String(decoding: raw[..<64], as: UTF8.self).lowercased()
            let path = String(decoding: raw[66...], as: UTF8.self)
            if path.hasPrefix("/") || path.split(separator: "/").contains("..") {
                skipped += 1
                continue
            }
            lines.append(Line(hash: hash, path: path))
        }
        return (lines, skipped)
    }
}

/// Asks macOS to forget its saved copy of a file's contents, so the next read
/// comes from the drive itself.
func forgetCachedPages(_ file: Int32, size: Int) {
    guard size > 0, let map = mmap(nil, size, PROT_READ, MAP_SHARED, file, 0), map != MAP_FAILED
    else { return }
    _ = msync(map, size, MS_INVALIDATE)
    _ = munmap(map, size)
}
