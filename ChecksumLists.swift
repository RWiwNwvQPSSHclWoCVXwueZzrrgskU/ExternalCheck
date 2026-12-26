import Foundation

struct ImportReport: Equatable {
    var added = 0
    var disagreed = 0          // two lists gave different checksums, so the newer list was used
    var alreadyRecorded = 0
    var outside = 0            // for files that aren't in this location
    var skippedLines = 0       // lines that could not be read
    var unreadableLists: [String] = []
}

struct ExportReport {
    let file: URL
    let saved: Int
    let awkwardNames: Int      // left out because the format can't hold their names
}

/// Moves checksums between External Check's records and files in Copy Done's format.
enum ChecksumLists {
    /// Lists that cover this location, oldest first. Copy Done saves a list
    /// beside the folder it copied, so look there as well as inside.
    static func find(for root: URL) -> [URL] {
        var folders = [root]
        let parent = root.deletingLastPathComponent()
        if parent.path != root.path { folders.append(parent) }
        var found: [(url: URL, date: Date)] = []
        for folder in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where name.lowercased().hasSuffix(".sha256") && !name.hasPrefix("._") {
                let url = folder.appendingPathComponent(name)
                if folder != root {
                    guard let lines = try? ChecksumFile.read(url).lines,
                          lines.contains(where: { $0.path.hasPrefix(root.lastPathComponent + "/") }) else { continue }
                }
                let details = try? FileManager.default.attributesOfItem(atPath: url.path)
                found.append((url, details?[.modificationDate] as? Date ?? .distantPast))
            }
        }
        return found.sorted { ($0.date, $0.url.path) < ($1.date, $1.url.path) }.map { $0.url }
    }

    /// Give the lists oldest first, because later ones win. Checksums that
    /// External Check worked out itself are never replaced.
    static func load(_ lists: [URL], into records: Records, for location: Location, at root: URL) throws -> ImportReport {
        var report = ImportReport()
        let base = DriveFiles.basePath(root)
        try records.transaction {
            var known: [String: (id: Int64?, hash: String?, own: Bool)] = [:]
            for file in try records.files(in: location) {
                known[file.path] = (file.id, file.hash, !(file.imported && file.lastChecked == nil))
            }
            var wanted: [String: String] = [:]
            for list in lists {
                guard let parsed = try? ChecksumFile.read(list) else {
                    report.unreadableLists.append(list.lastPathComponent)
                    continue
                }
                report.skippedLines += parsed.skipped
                let folder = DriveFiles.basePath(list.deletingLastPathComponent())
                for line in parsed.lines {
                    let tidy = line.path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
                    let full = folder + tidy
                    guard full.hasPrefix(base) else { report.outside += 1; continue }
                    let path = String(full.dropFirst(base.count))
                    if path.isEmpty || DriveFiles.isIgnored(path) { continue }
                    if known[path]?.own == true { report.alreadyRecorded += 1; continue }
                    if let before = wanted[path] ?? known[path]?.hash, before != line.hash { report.disagreed += 1 }
                    wanted[path] = line.hash
                }
            }
            for (path, hash) in wanted {
                if let id = known[path]?.id {
                    try records.replaceImported(id, hash: hash)
                } else {
                    try records.insertImported(path, hash: hash, in: location)
                    report.added += 1
                }
            }
        }
        return report
    }

    /// Saves the record as "<name> checksums.sha256" in the location's folder,
    /// never replacing a file. These are the checksums the files should have,
    /// so one that is damaged now will still show up as changed.
    static func save(_ records: Records, for location: Location, at root: URL) throws -> ExportReport {
        var lines: [String] = []
        var awkward = 0
        for file in try records.files(in: location) {
            guard let hash = file.hash, file.outcome != .missing else { continue }
            if file.path.contains("\\") || file.path.utf8.contains(10) || file.path.utf8.contains(13) {
                awkward += 1
                continue
            }
            lines.append("\(hash)  \(file.path)")
        }
        guard !lines.isEmpty else { throw RecordsError(message: "There are no checksums to save yet.") }
        let name = location.name.replacingOccurrences(of: "/", with: "-")
        let file = try ChecksumFile.save(lines.joined(separator: "\n") + "\n", in: root, for: name)
        return ExportReport(file: file, saved: lines.count, awkwardNames: awkward)
    }
}
