import Foundation
import SQLite3

/// What the last check found out about a file.
enum Outcome: String, CaseIterable {
    case good            // same contents
    case new             // recorded for the first time
    case moved           // same contents, now somewhere else
    case edited          // contents changed, and so did the date or size
    case damaged         // contents changed, but the date and size didn't
    case unreliable      // read wrongly once, then correctly
    case differs         // doesn't match an imported checksum, and there is nothing to say why
    case missing
    case unreadable      // the drive reported an error
    case notChecked      // no permission, or only in the cloud

    /// Things to tell someone about, and to look at again in every check.
    static let problems: Set<Outcome> = [.edited, .damaged, .unreliable, .differs, .missing, .unreadable]
}

/// A drive, or a folder on one.
struct Location: Equatable {
    let id: Int64
    var name: String
    let volumeID: String?
    let path: String           // where it was when it was added
    let pathOnVolume: String
    var reminderMonths: Int
    var lastFullCheck: Date?
}

/// A drive you own, whether or not it is plugged in and whether or not it is checked.
struct Drive: Equatable {
    let id: Int64
    var volumeID: String?      // nil if it was typed in and hasn't been plugged in since
    var name: String
    var note: String           // what is on it, in your own words
    var capacity: Int64?
    var lastConnected: Date?   // nil if External Check has never seen it
    var free: Int64?           // the space that was left then
    var place: String          // where it's kept
    var isPinned: Bool         // kept at the top of the list
    var top: [TopItem]         // what was at its top level then
}

/// A recorded file, on whichever drive.
struct PlacedFile: Equatable {
    let location: Int64
    let path: String
    let size: Int64?
    var isOnSameDisk = false   // for a good copy: it would be lost along with the original
    var checked: Date? = nil   // for a good copy: when it was last read
}

/// Files that are on one drive only, in one of its top-level folders.
struct SingleFolder {
    static let limit = 200
    let volume: String
    let name: String           // empty for files that aren't in a folder
    var count = 0
    var bytes: Int64 = 0
    var files: [PlacedFile] = []   // the largest ones
}

struct Singles {
    var folders: [SingleFolder] = []
    var volumesCompared: Set<String> = []
    var foldersOnly: Set<String> = []     // of those, the ones where only some folders are recorded
    var disksCompared = 0                 // two drives on one disk would be lost together
    var notCompared = 0                   // files that are missing, damaged or not read successfully
    var incomplete: Set<String> = []      // volumes with files that may not be recorded yet

    /// Every file it knows of was compared, and none is on one disk only.
    var everythingIsCopied: Bool { folders.isEmpty && disksCompared >= 2 && notCompared == 0 && incomplete.isEmpty }
}

/// A file as it was when it was last known to be right, and as it was last seen.
struct FileRecord {
    let id: Int64
    var path: String
    var hash: String?          // nil if it has never been read
    var size: Int64?           // nil if it came from a checksums file and hasn't matched yet
    var modified: Int64?
    var imported: Bool
    var lastChecked: Date?
    var lastCheck: Int64?
    var outcome: Outcome?
    var detail: String?
    var seenHash: String?
    var seenSize: Int64?
    var seenModified: Int64?
    var failedTry: String?     // why the last try at reading it failed, when `outcome` is from an earlier one
    var absentSince: Int64?    // the first run that found it gone
    var arrived: Int64?        // the run that recorded it
    var isDoubted = false      // something has shown that it may not be as recorded. Only reading it clears this
}

struct SavedCheck {
    let id: Int64
    let part: Double?          // such as 0.1 for a tenth of the drive, nil for all of it
    var routineBytes: Int64    // how much of that part has been read
}

struct RecordsError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// What External Check remembers, kept in one database on this Mac. Each result is
/// saved as it is made, so quitting or crashing loses at most the file being read.
final class Records: @unchecked Sendable {
    private var database: OpaquePointer?
    private var prepared: [String: OpaquePointer] = [:]
    private let lock = NSRecursiveLock()
    /// For the self-test: called between adding a row and finding out its number.
    var afterInsert: (() -> Void)?

    static var standardFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("External Check/records.sqlite")
    }

    /// `version` is for the self-test, to make records as an older External Check did.
    init(file: URL, version wanted: Int = Records.steps.count) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(file.path, &database, flags, nil) == SQLITE_OK else {
            let error = failure()
            sqlite3_close_v2(database)
            throw error
        }
        sqlite3_busy_timeout(database, 5000)
        try script("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;")
        try transaction {
            var version: Int64 = 0
            try rows("PRAGMA user_version") { version = $0.int(0) ?? 0 }
            guard version <= Records.steps.count else {
                throw RecordsError(message: "These records were made by a newer version of External Check.")
            }
            for step in Int(version)..<max(Int(version), wanted) {
                try script(Records.steps[step] + "PRAGMA user_version = \(step + 1);")
            }
        }
    }

    deinit {
        for statement in prepared.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(database)
    }

    /// Each new version adds a step, so records made by an older one are kept.
    static let steps = [
        """
        CREATE TABLE drives (
            id INTEGER PRIMARY KEY AUTOINCREMENT, volume TEXT UNIQUE, name TEXT NOT NULL,
            note TEXT NOT NULL DEFAULT '', capacity INTEGER, last_connected REAL);
        CREATE TABLE locations (
            id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, volume TEXT, path TEXT NOT NULL,
            path_on_volume TEXT NOT NULL, reminder_months INTEGER NOT NULL DEFAULT 6, last_full_check REAL);
        CREATE TABLE checks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            location INTEGER NOT NULL REFERENCES locations(id) ON DELETE CASCADE,
            started REAL NOT NULL, ended REAL, finished INTEGER NOT NULL DEFAULT 0, part REAL,
            routine_bytes INTEGER NOT NULL DEFAULT 0,
            files_read INTEGER NOT NULL DEFAULT 0, bytes_read INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE files (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            location INTEGER NOT NULL REFERENCES locations(id) ON DELETE CASCADE,
            path TEXT NOT NULL, hash TEXT, size INTEGER, modified INTEGER,
            imported INTEGER NOT NULL DEFAULT 0, first_recorded REAL NOT NULL,
            last_checked REAL, last_check INTEGER, outcome TEXT, detail TEXT,
            seen_hash TEXT, seen_size INTEGER, seen_modified INTEGER,
            unsettled INTEGER NOT NULL DEFAULT 0,
            UNIQUE (location, path));
        CREATE INDEX files_by_outcome ON files (location, outcome);
        """,
        """
        ALTER TABLE drives ADD COLUMN free INTEGER;
        ALTER TABLE drives ADD COLUMN place TEXT NOT NULL DEFAULT '';
        ALTER TABLE drives ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;
        CREATE TABLE top_items (
            drive INTEGER NOT NULL REFERENCES drives(id) ON DELETE CASCADE,
            position INTEGER NOT NULL, name TEXT NOT NULL, is_folder INTEGER NOT NULL,
            PRIMARY KEY (drive, position)) WITHOUT ROWID;
        CREATE INDEX files_by_hash ON files (hash);
        """,
        """
        ALTER TABLE locations ADD COLUMN unopened INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE locations ADD COLUMN unopened_example TEXT;
        ALTER TABLE drives ADD COLUMN disk TEXT;
        """,
        """
        ALTER TABLE files ADD COLUMN looked INTEGER;
        UPDATE files SET looked = last_check;
        CREATE INDEX files_by_look ON files (looked);
        ALTER TABLE files ADD COLUMN failed_try TEXT;
        ALTER TABLE files ADD COLUMN absent_since INTEGER;
        ALTER TABLE files ADD COLUMN arrived INTEGER;
        ALTER TABLE locations ADD COLUMN runs INTEGER NOT NULL DEFAULT 0;
        """,
        // Where an older version has two records of one file that don't agree,
        // there is no telling which came last, so neither is relied on.
        """
        ALTER TABLE files ADD COLUMN doubted INTEGER NOT NULL DEFAULT 0;
        UPDATE files SET doubted = 1 WHERE outcome IN ('good', 'new', 'moved', 'unreliable', 'edited') AND absent_since IS NOT NULL;
        CREATE TEMP TABLE pairs AS
            SELECT i.id AS one, o.id AS other FROM
                (SELECT lo.id AS outer_id, li.id AS inner_id,
                    CASE WHEN lo.path_on_volume = '' THEN li.path_on_volume
                        ELSE substr(li.path_on_volume, length(lo.path_on_volume) + 2) END || '/' AS folder
                 FROM locations lo JOIN locations li ON li.volume = lo.volume AND li.id != lo.id
                 WHERE (lo.path_on_volume = '' AND li.path_on_volume != '')
                    OR substr(li.path_on_volume, 1, length(lo.path_on_volume) + 1) = lo.path_on_volume || '/')
                JOIN files i ON i.location = inner_id
                JOIN files o ON o.location = outer_id AND o.path = folder || i.path
            WHERE i.outcome IS NOT NULL AND o.outcome IS NOT NULL
                AND NOT (i.outcome IN ('good', 'new', 'moved') AND o.outcome IN ('good', 'new', 'moved') AND i.hash = o.hash);
        UPDATE files SET doubted = 1 WHERE outcome IN ('good', 'new', 'moved', 'unreliable', 'edited')
            AND id IN (SELECT one FROM temp.pairs UNION SELECT other FROM temp.pairs);
        DROP TABLE temp.pairs;
        """,
    ]

    // MARK: - Drive list

    /// Every drive, connected or not. Pinned ones come first, then in order of name.
    func drives() throws -> [Drive] {
        var top: [Int64: [TopItem]] = [:]
        try rows("SELECT drive, name, is_folder FROM top_items ORDER BY drive, position") {
            top[$0.int(0)!, default: []].append(TopItem(name: $0.text(1)!, isFolder: $0.int(2) == 1))
        }
        var found: [Drive] = []
        try rows("""
            SELECT id, volume, name, note, capacity, last_connected, free, place, pinned FROM drives
            ORDER BY pinned DESC, name COLLATE NOCASE, id
            """) {
            found.append(Drive(id: $0.int(0)!, volumeID: $0.text(1), name: $0.text(2)!, note: $0.text(3)!,
                               capacity: $0.int(4), lastConnected: $0.date(5), free: $0.int(6),
                               place: $0.text(7)!, isPinned: $0.int(8) == 1, top: top[$0.int(0)!] ?? []))
        }
        return found
    }

    /// Notes that a drive is plugged in now, adding it if it's new. Call this
    /// when a drive appears, now and then while it stays, and when it leaves.
    @discardableResult
    func noteConnected(_ connected: ConnectedDrive, at date: Date = Date()) throws -> Drive {
        var result: Drive?
        try transaction {
            let all = try drives()
            // One that was typed in by hand is taken to be the drive with the same name.
            let known = all.first { $0.volumeID == connected.volumeID }
                ?? all.first { $0.volumeID == nil && $0.name.lowercased() == connected.name.lowercased() }
            if let known = known {
                try run("""
                    UPDATE drives SET volume = ?, name = ?, capacity = coalesce(?, capacity), free = coalesce(?, free),
                        last_connected = ? WHERE id = ?
                    """, connected.volumeID, connected.name, connected.capacity, connected.free, date, known.id)
            } else {
                try run("INSERT INTO drives (volume, name, capacity, free, last_connected) VALUES (?, ?, ?, ?, ?)",
                        connected.volumeID, connected.name, connected.capacity, connected.free, date)
            }
            result = try drives().first { $0.volumeID == connected.volumeID }
        }
        guard let noted = result else { throw RecordsError(message: "The drive couldn't be added to the list.") }
        return noted
    }

    /// Remembers which drives are on the same disk, for when they are unplugged.
    /// Each group is a list of volume IDs.
    func noteDisks(_ groups: [[String]]) throws {
        for group in groups where group.count > 1 {
            try transaction {
                var marks: [String?] = []
                for volume in group {
                    try rows("SELECT disk FROM drives WHERE volume = ?", volume) { marks.append($0.text(0)) }
                }
                let mark = marks.compactMap { $0 }.first ?? UUID().uuidString
                guard marks.contains(where: { $0 != mark }) else { return }
                for volume in group { try run("UPDATE drives SET disk = ? WHERE volume = ?", mark, volume) }
            }
        }
    }

    /// Adds a drive that isn't here to be plugged in.
    func addDrive(named name: String, note: String) throws {
        try run("INSERT INTO drives (name, note) VALUES (?, ?)", name, note)
    }

    /// Remembers what is at the top level of a drive on the list.
    func setTop(_ items: [TopItem], ofVolume volume: String) throws {
        try transaction {
            guard let drive = try drives().first(where: { $0.volumeID == volume }), drive.top != items else { return }
            try run("DELETE FROM top_items WHERE drive = ?", drive.id)
            for (position, item) in items.enumerated() {
                try run("INSERT INTO top_items (drive, position, name, is_folder) VALUES (?, ?, ?, ?)",
                        drive.id, Int64(position), item.name, Int64(item.isFolder ? 1 : 0))
            }
        }
    }

    func setPlace(_ place: String, for drive: Drive) throws {
        try run("UPDATE drives SET place = ? WHERE id = ?", place, drive.id)
    }

    func setPinned(_ isPinned: Bool, for drive: Drive) throws {
        try run("UPDATE drives SET pinned = ? WHERE id = ?", Int64(isPinned ? 1 : 0), drive.id)
    }

    func setNote(_ note: String, for drive: Drive) throws {
        try run("UPDATE drives SET note = ? WHERE id = ?", note, drive.id)
    }

    /// Takes a drive off the list, along with the checksums recorded for it.
    /// Nothing on the drive is touched. If it is plugged in again, it counts as new.
    func remove(_ drive: Drive) throws {
        try transaction {
            if let volume = drive.volumeID { try run("DELETE FROM locations WHERE volume = ?", volume) }
            try run("DELETE FROM drives WHERE id = ?", drive.id)
        }
    }

    // MARK: - Locations

    /// Adds a location, or returns the one that is already there.
    func add(_ folder: URL, name: String) throws -> Location {
        let volume = Volume.id(of: folder), inside = Volume.pathOnVolume(folder)
        var result: Location?
        try transaction {
            result = try locations().first {
                $0.volumeID == volume && (volume == nil ? $0.path == folder.path : $0.pathOnVolume == inside)
            }
            if result != nil { return }
            let id = try insertRow("INSERT INTO locations (name, volume, path, path_on_volume) VALUES (?, ?, ?, ?)",
                                   name, volume, folder.path, inside)
            result = try locations().first { $0.id == id }
        }
        guard let location = result else { throw RecordsError(message: "“\(name)” couldn't be added to the records.") }
        return location
    }

    /// What couldn't be opened the last time the whole location was looked through.
    func noteUnopened(_ count: Int, example: String?, in location: Location) throws {
        try run("UPDATE locations SET unopened = ?, unopened_example = ? WHERE id = ?", Int64(count), example, location.id)
    }

    func locations() throws -> [Location] {
        var found: [Location] = []
        try rows("SELECT id, name, volume, path, path_on_volume, reminder_months, last_full_check FROM locations ORDER BY id") {
            found.append(Location(id: $0.int(0)!, name: $0.text(1)!, volumeID: $0.text(2), path: $0.text(3)!,
                                  pathOnVolume: $0.text(4)!, reminderMonths: Int($0.int(5)!), lastFullCheck: $0.date(6)))
        }
        return found
    }

    func setReminder(_ months: Int, for location: Location) throws {
        try run("UPDATE locations SET reminder_months = ? WHERE id = ?", Int64(months), location.id)
    }

    /// Forgets a location and everything recorded about it. Its files are not touched.
    func remove(_ location: Location) throws { try run("DELETE FROM locations WHERE id = ?", location.id) }

    // MARK: - Checks

    func beginCheck(of location: Location, part: Double?) throws -> SavedCheck {
        let id = try insertRow("INSERT INTO checks (location, started, part) VALUES (?, ?, ?)", location.id, Date(), part)
        return SavedCheck(id: id, part: part, routineBytes: 0)
    }

    func unfinishedCheck(of location: Location) throws -> SavedCheck? {
        var found: SavedCheck?
        try rows("SELECT id, part, routine_bytes FROM checks WHERE location = ? AND ended IS NULL ORDER BY id DESC LIMIT 1",
                 location.id) {
            found = SavedCheck(id: $0.int(0)!, part: $0.double(1), routineBytes: $0.int(2)!)
        }
        return found
    }

    func noteProgress(_ check: SavedCheck, bytes: Int64) throws {
        try run("UPDATE checks SET routine_bytes = ?, files_read = files_read + 1, bytes_read = bytes_read + ? WHERE id = ?",
                check.routineBytes, bytes, check.id)
    }

    func finish(_ check: SavedCheck, of location: Location, full: Bool) throws {
        try transaction {
            try run("UPDATE checks SET ended = ?, finished = 1 WHERE id = ?", Date(), check.id)
            if full { try run("UPDATE locations SET last_full_check = ? WHERE id = ?", Date(), location.id) }
        }
    }

    /// Gives up on a check that was stopped, so the next one starts afresh.
    func abandonCheck(of location: Location) throws {
        try run("UPDATE checks SET ended = ? WHERE location = ? AND ended IS NULL", Date(), location.id)
    }

    // MARK: - Files

    private static let columns = """
        id, path, hash, size, modified, imported, last_checked, last_check, outcome, detail, \
        seen_hash, seen_size, seen_modified, failed_try, absent_since, arrived, doubted
        """

    /// Numbers each look at a file, successful or not, in the order they
    /// happened. Checks can't give the order, because an old one can be carried
    /// on after a newer one.
    private static let nextLook = "(SELECT coalesce(max(looked), 0) + 1 FROM files)"

    func files(in location: Location, _ outcome: Outcome? = nil, limit: Int = -1) throws -> [FileRecord] {
        var found: [FileRecord] = []
        let only = outcome == nil ? "" : " AND outcome = ?"
        let values: [Any?] = outcome == nil ? [location.id, Int64(limit)] : [location.id, outcome!.rawValue, Int64(limit)]
        try rows("SELECT \(Records.columns) FROM files WHERE location = ?\(only) ORDER BY path LIMIT ?", list: values) {
            found.append(Records.file($0))
        }
        return found
    }

    /// Files recorded since moved files were last looked for.
    func unsettledFiles(in location: Location) throws -> [FileRecord] {
        var found: [FileRecord] = []
        try rows("SELECT \(Records.columns) FROM files WHERE location = ? AND unsettled = 1 AND hash IS NOT NULL ORDER BY path",
                 location.id) { found.append(Records.file($0)) }
        return found
    }

    /// `except` are ones that couldn't be compared this time.
    func settle(_ location: Location, except unsure: [Int64]) throws {
        try transaction {
            try run("UPDATE files SET unsettled = 0 WHERE location = ? AND unsettled = 1", location.id)
            for id in unsure { try run("UPDATE files SET unsettled = 1 WHERE id = ?", id) }
        }
    }

    private static func file(_ row: Row) -> FileRecord {
        // Nearly always the same, so keep one copy: it adds up over many files.
        let hash = row.text(2), seen = row.text(10)
        return FileRecord(id: row.int(0)!, path: row.text(1)!, hash: hash, size: row.int(3), modified: row.int(4),
                   imported: row.int(5) == 1, lastChecked: row.date(6), lastCheck: row.int(7),
                   outcome: row.text(8).flatMap(Outcome.init), detail: row.text(9),
                   seenHash: seen == hash ? hash : seen, seenSize: row.int(11), seenModified: row.int(12),
                   failedTry: row.text(13), absentSince: row.int(14), arrived: row.int(15),
                   isDoubted: row.int(16) == 1)
    }

    func file(_ id: Int64) throws -> FileRecord? {
        var found: FileRecord?
        try rows("SELECT \(Records.columns) FROM files WHERE id = ?", id) { found = Records.file($0) }
        return found
    }

    /// Numbers each look through a location, and notes which files weren't there.
    /// `doubted` are ones that can't be relied on until they are read, in any
    /// location. All this is saved before any reading, which can be cut off.
    func beginRun(of location: Location, absent: [FileRecord], present: [FileRecord], doubted: [FileRecord]) throws -> Int64 {
        var number: Int64 = 0
        try transaction {
            try run("UPDATE locations SET runs = runs + 1 WHERE id = ?", location.id)
            try rows("SELECT runs FROM locations WHERE id = ?", location.id) { number = $0.int(0)! }
            for file in absent where file.absentSince == nil {
                try run("UPDATE files SET absent_since = ? WHERE id = ?", number, file.id)
            }
            for file in present where file.absentSince != nil {
                try run("UPDATE files SET absent_since = NULL WHERE id = ?", file.id)
            }
            for file in doubted where !file.isDoubted {
                try run("UPDATE files SET doubted = 1 WHERE id = ?", file.id)
            }
        }
        return number
    }

    /// Every location that shares files with this one, and how to turn a path
    /// there into a path here. That gives nil for files this one doesn't cover.
    func sharing(_ location: Location) throws -> [(location: Location, path: (String) -> String?)] {
        try overlaps().compactMap { pair in
            if pair.outer.id == location.id { return (pair.inner, { pair.folder + $0 }) }
            if pair.inner.id == location.id {
                return (pair.outer, { $0.hasPrefix(pair.folder) ? String($0.dropFirst(pair.folder.count)) : nil })
            }
            return nil
        }
    }

    /// Other records of the same file no longer say how it is, unless they
    /// expect the contents it was just found to have.
    private func doubtOthers(_ path: String, in location: Int64, unless hash: String? = nil) throws {
        for pair in try overlaps() {
            let other: (location: Int64, path: String)
            if pair.inner.id == location {
                other = (pair.outer.id, pair.folder + path)
            } else if pair.outer.id == location, path.hasPrefix(pair.folder) {
                other = (pair.inner.id, String(path.dropFirst(pair.folder.count)))
            } else { continue }
            try run("UPDATE files SET doubted = 1 WHERE location = ? AND path = ? AND doubted = 0 AND hash IS NOT ?",
                    other.location, other.path, hash)
        }
    }

    /// How many files a check has dealt with, by what it found.
    func counts(_ check: SavedCheck, in location: Location) throws -> [Outcome: Int] {
        var counts: [Outcome: Int] = [:]
        try rows("SELECT outcome, count(*) FROM files WHERE location = ? AND last_check = ? GROUP BY outcome",
                 location.id, check.id) {
            if let outcome = $0.text(0).flatMap(Outcome.init) { counts[outcome] = Int($0.int(1)!) }
        }
        return counts
    }

    /// Where a location stands, going by the last look at each of its files.
    func summary(of location: Location) throws -> Summary {
        lock.lock()                 // so that it all describes the same moment
        defer { lock.unlock() }
        var summary = Summary()
        try rows("SELECT outcome, count(*) FROM files WHERE location = ? GROUP BY outcome", location.id) {
            let count = Int($0.int(1)!)
            summary.files += count
            if let outcome = $0.text(0).flatMap(Outcome.init) { summary.counts[outcome] = count } else { summary.notYetRead += count }
        }
        // Files that can't be read have no date of their own, and are reported separately.
        try rows("""
            SELECT min(last_checked) FROM files WHERE location = ? AND last_checked IS NOT NULL
                AND (outcome IS NULL OR outcome NOT IN ('missing', 'unreadable', 'notChecked'))
            """, location.id) { summary.oldestCheck = $0.date(0) }
        try rows("SELECT count(*) FROM files WHERE location = ? AND doubted = 1 AND outcome IN ('good', 'new', 'moved')",
                 location.id) { summary.doubted = Int($0.int(0)!) }
        summary.unfinished = try unfinishedCheck(of: location) != nil
        try rows("SELECT unopened, unopened_example FROM locations WHERE id = ?", location.id) {
            summary.unopened = Int($0.int(0) ?? 0)
            summary.unopenedExample = $0.text(1) ?? ""
        }
        return summary
    }

    func insertImported(_ path: String, hash: String, in location: Location) throws {
        try run("INSERT INTO files (location, path, hash, imported, first_recorded) VALUES (?, ?, ?, 1, ?)",
                location.id, path, hash, Date())
    }

    func replaceImported(_ id: Int64, hash: String) throws {
        try run("UPDATE files SET hash = ? WHERE id = ?", hash, id)
    }

    /// Records a file's contents as the ones to expect from now on. `replacing`
    /// is an entry for a file that couldn't be read until now.
    func insert(_ found: FoundFile, hash: String?, outcome: Outcome, detail: String? = nil,
                replacing: FileRecord? = nil, in location: Location, check: SavedCheck, run number: Int64? = nil) throws {
        try transaction {
            if let replacing = replacing { try delete(replacing.id) }
            let read = hash != nil
            try run("""
                INSERT INTO files (location, path, hash, size, modified, first_recorded, last_checked, last_check,
                    outcome, detail, seen_hash, seen_size, seen_modified, unsettled, arrived, looked)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, \(Records.nextLook))
                """, location.id, found.path, hash, read ? found.size : nil, read ? found.modified : nil,
                Date(), read ? Date() : nil, check.id, outcome.rawValue, detail, hash, found.size, found.modified,
                Int64(read ? 1 : 0), number)
            try doubtOthers(found.path, in: location.id, unless: hash)
        }
    }

    /// The contents are the ones expected.
    func confirm(_ record: FileRecord, as found: FoundFile, _ outcome: Outcome, check: SavedCheck) throws {
        let changed = try runCounting("""
            UPDATE files SET path = ?, size = ?, modified = ?, last_checked = ?, last_check = ?, outcome = ?, detail = NULL,
                failed_try = NULL, absent_since = NULL, doubted = 0, looked = \(Records.nextLook), seen_hash = hash, seen_size = ?, seen_modified = ? WHERE id = ?
            """, found.path, found.size, found.modified, Date(), check.id, outcome.rawValue,
            found.size, found.modified, record.id)
        // Better to stop, and undo the step, than to lose track of a file.
        guard changed == 1 else { throw RecordsError(message: "The record of “\(found.path)” couldn't be updated.") }
    }

    /// It couldn't be read this time. What was wrong with it still stands, but
    /// what it held then can't be relied on any more.
    func keep(_ record: FileRecord, because reason: String, check: SavedCheck) throws {
        try run("UPDATE files SET last_check = ?, failed_try = ?, looked = \(Records.nextLook) WHERE id = ?",
                check.id, reason, record.id)
    }

    /// Something is wrong. What was expected is kept until it is accepted.
    func report(_ record: FileRecord, _ outcome: Outcome, seen: FoundFile?, hash: String? = nil,
                detail: String? = nil, check: SavedCheck) throws {
        try transaction {
            try run("""
                UPDATE files SET outcome = ?, detail = ?, failed_try = NULL, doubted = 0, looked = \(Records.nextLook), last_check = ?, last_checked = coalesce(?, last_checked),
                    seen_hash = ?, seen_size = ?, seen_modified = ? WHERE id = ?
                """, outcome.rawValue, detail, check.id, hash == nil ? nil : Date(), hash, seen?.size, seen?.modified, record.id)
            var location: Int64?
            try rows("SELECT location FROM files WHERE id = ?", record.id) { location = $0.int(0) }
            if let location = location { try doubtOthers(record.path, in: location) }
        }
    }

    func delete(_ id: Int64) throws { try run("DELETE FROM files WHERE id = ?", id) }

    /// Takes a file as it is now to be right. A missing file is forgotten.
    /// Returns false if there is nothing to accept, or
    /// it has to be read again first.
    @discardableResult
    func accept(_ record: FileRecord) throws -> Bool {
        guard record.failedTry == nil, !record.isDoubted else { return false }
        switch record.outcome {
        case .missing:
            return try runCounting("DELETE FROM files WHERE id = ? AND outcome = 'missing' AND failed_try IS NULL AND doubted = 0", record.id) == 1
        case .edited, .damaged, .differs:
            guard record.seenHash != nil else { return false }
            return try runCounting("""
                UPDATE files SET hash = seen_hash, size = seen_size, modified = seen_modified, imported = 0,
                    outcome = 'good', detail = NULL WHERE id = ? AND seen_hash = ? AND failed_try IS NULL AND doubted = 0
                """, record.id, record.seenHash) == 1
        default:
            return false
        }
    }

    // MARK: - Across drives

    /// Files whose path has every one of these words, on any drive.
    func search(_ words: [String], limit: Int) throws -> [PlacedFile] {
        guard !words.isEmpty else { return [] }
        var values: [Any?] = []
        let tests = words.map { word -> String in
            // An accented letter can be stored in either of two ways.
            for form in [word.precomposedStringWithCanonicalMapping, word.decomposedStringWithCanonicalMapping] {
                var plain = form.replacingOccurrences(of: "\\", with: "\\\\")
                plain = plain.replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
                values.append("%" + plain + "%")
            }
            return "(path LIKE ? ESCAPE '\\' OR path LIKE ? ESCAPE '\\')"
        }
        values.append(Int64(limit))
        var found: [PlacedFile] = []
        try rows("""
            SELECT location, path, coalesce(seen_size, size) FROM files
            WHERE outcome IS NOT 'missing' AND \(tests.joined(separator: " AND ")) ORDER BY path LIMIT ?
            """, list: values) {
            found.append(PlacedFile(location: $0.int(0)!, path: $0.text(1)!, size: $0.int(2)))
        }
        return found
    }

    /// Outcomes that mean a file was there and as it should be, on the first try.
    private static let sound = "('good', 'new', 'moved')"
    /// What would be lost together: a disk, or a drive if it isn't known to share one.
    private static let unit = "coalesce(d.disk, l.volume, 'location ' || l.id)"
    private static let joined = "files f JOIN locations l ON l.id = f.location LEFT JOIN drives d ON d.volume = l.volume"

    /// Pairs of locations where one is a folder inside the other, so the same
    /// file is recorded twice. `folder` is the path from the outer to the inner, ending in a slash.
    private func overlaps() throws -> [(outer: Location, inner: Location, folder: String)] {
        let all = try locations()
        var found: [(outer: Location, inner: Location, folder: String)] = []
        for outer in all {
            let top = outer.pathOnVolume.isEmpty ? "" : outer.pathOnVolume + "/"
            for inner in all where inner.id != outer.id && inner.volumeID == outer.volumeID && inner.volumeID != nil
                && inner.pathOnVolume != outer.pathOnVolume && inner.pathOnVolume.hasPrefix(top) {
                found.append((outer, inner, String(inner.pathOnVolume.dropFirst(top.count)) + "/"))
            }
        }
        return found
    }

    /// Another file with the contents that this one should have, if there is
    /// one. One on another disk is preferred, then the one read most recently.
    func goodCopy(of record: FileRecord) throws -> PlacedFile? {
        guard let hash = record.hash, record.size != 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let overlaps = try self.overlaps()
        /// The same file's other records, as "location path".
        func otherRecords(_ location: Int64, _ path: String) -> [(location: Int64, path: String)] {
            var others: [(location: Int64, path: String)] = []
            for pair in overlaps {
                if pair.inner.id == location { others.append((pair.outer.id, pair.folder + path)) }
                if pair.outer.id == location, path.hasPrefix(pair.folder) {
                    others.append((pair.inner.id, String(path.dropFirst(pair.folder.count))))
                }
            }
            return others
        }
        var own: (location: Int64, unit: String)?
        try rows("SELECT f.location, \(Records.unit) FROM \(Records.joined) WHERE f.id = ?", record.id) {
            own = ($0.int(0)!, $0.text(1)!)
        }
        guard let own = own else { return nil }
        let itself = otherRecords(own.location, record.path)

        var candidates: [(file: PlacedFile, look: Int64)] = []
        try rows("""
            SELECT f.location, f.path, f.size, \(Records.unit) = ? AS same, f.last_checked, coalesce(f.looked, 0)
            FROM \(Records.joined) WHERE f.hash = ? AND f.id != ? AND f.outcome IN \(Records.sound) AND f.doubted = 0
            ORDER BY same, f.last_checked DESC LIMIT 200
            """, own.unit, hash, record.id) {
            candidates.append((PlacedFile(location: $0.int(0)!, path: $0.text(1)!, size: $0.int(2),
                                          isOnSameDisk: $0.int(3) == 1, checked: $0.date(4)), $0.int(5)!))
        }
        for (file, look) in candidates {
            if itself.contains(where: { $0.location == file.location && $0.path == file.path }) { continue }
            // Recorded twice: go by whichever was looked at last.
            var newest = look
            for other in otherRecords(file.location, file.path) {
                try rows("SELECT coalesce(looked, 0) FROM files WHERE location = ? AND path = ?", other.location, other.path) {
                    newest = max(newest, $0.int(0)!)
                }
            }
            if newest == look { return file }
        }
        return nil
    }

    /// Files whose contents are on one disk only, wherever they are on it and
    /// whatever they are called. Damaged and unread files don't count as copies,
    /// nor do ones that were read wrongly the first time. Empty and hidden files
    /// aren't listed, though a hidden one does count as a copy.
    func singles() throws -> Singles {
        var result = Singles()
        try transaction(readOnly: true) { result = try findSingles() }
        return result
    }

    private func findSingles() throws -> Singles {
        var result = Singles()
        var inside: [Int64: String] = [:]
        var volumes: [Int64: String] = [:]
        var whole = Set<String>()
        for location in try locations() {
            let volume = location.volumeID ?? "location \(location.id)"
            inside[location.id] = location.pathOnVolume.isEmpty ? "" : location.pathOnVolume + "/"
            volumes[location.id] = volume
            if location.pathOnVolume.isEmpty { whole.insert(volume) }
        }
        // Where a file has two records, only the one looked at last counts.
        try script("CREATE TEMP TABLE IF NOT EXISTS superseded (id INTEGER PRIMARY KEY); DELETE FROM temp.superseded;")
        for pair in try overlaps() {
            try run("""
                INSERT OR IGNORE INTO temp.superseded
                SELECT CASE WHEN coalesce(o.looked, 0) > coalesce(i.looked, 0) THEN i.id ELSE o.id END
                FROM files i JOIN files o ON o.location = ? AND o.path = ? || i.path WHERE i.location = ?
                """, pair.outer.id, pair.folder, pair.inner.id)
        }
        // An edited file is a copy of what it holds now, not of what it held before.
        let files = """
            FROM \(Records.joined)
            WHERE (f.outcome IN \(Records.sound) OR f.outcome = 'unreliable' OR (f.outcome = 'edited' AND f.seen_hash IS NOT NULL AND f.failed_try IS NULL))
                AND f.doubted = 0 AND f.id NOT IN (SELECT id FROM temp.superseded)
            """
        // The rest: missing, damaged, not read this time, in doubt, or known only from a Copy Done list.
        try rows("""
            SELECT count(*) FROM files f WHERE f.id NOT IN (SELECT id FROM temp.superseded)
                AND '/' || f.path NOT LIKE '%/.%' AND coalesce(f.seen_size, f.size, 1) > 0
                AND (f.outcome IS NULL OR f.doubted = 1 OR f.outcome IN ('notChecked', 'unreadable', 'damaged', 'differs', 'missing')
                    OR (f.outcome = 'edited' AND (f.seen_hash IS NULL OR f.failed_try IS NOT NULL)))
            """) { result.notCompared = Int($0.int(0)!) }
        try rows("""
            SELECT id FROM locations WHERE unopened > 0
                OR (last_full_check IS NULL AND id IN (SELECT location FROM checks WHERE ended IS NULL))
            """) { if let volume = volumes[$0.int(0)!] { result.incomplete.insert(volume) } }
        var units = Set<String>()
        try rows("SELECT DISTINCT f.location, \(Records.unit) \(files)") {
            guard let volume = volumes[$0.int(0)!] else { return }
            result.volumesCompared.insert(volume)
            units.insert($0.text(1)!)
        }
        result.disksCompared = units.count
        result.foldersOnly = result.volumesCompared.subtracting(whole)

        var folders: [String: SingleFolder] = [:]
        // The name shown is one you can see, of a sound copy if there is one: those start with 0.
        try rows("""
            SELECT min(CASE WHEN '/' || f.path LIKE '%/.%' THEN NULL ELSE (f.outcome = 'unreliable') || f.path END) AS shown,
                f.location, CASE f.outcome WHEN 'edited' THEN f.seen_size ELSE f.size END AS bytes \(files)
            GROUP BY CASE f.outcome WHEN 'edited' THEN f.seen_hash ELSE f.hash END
            HAVING count(DISTINCT CASE f.outcome WHEN 'unreliable' THEN NULL ELSE \(Records.unit) END) <= 1
                AND shown IS NOT NULL AND bytes > 0
            ORDER BY bytes DESC
            """) { row in
            let path = String(row.text(0)!.dropFirst()), location = row.int(1)!, bytes = row.int(2)!
            guard let top = inside[location], let volume = volumes[location] else { return }
            let parts = (top + path).split(separator: "/")
            let name = parts.count > 1 ? String(parts[0]) : ""
            var folder = folders[volume + "/" + name] ?? SingleFolder(volume: volume, name: name)
            folder.count += 1
            folder.bytes += bytes
            if folder.files.count < SingleFolder.limit {
                folder.files.append(PlacedFile(location: location, path: path, size: bytes))
            }
            folders[volume + "/" + name] = folder
        }
        result.folders = folders.values.sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
        return result
    }

    // MARK: - SQLite

    struct Row {
        fileprivate let statement: OpaquePointer
        private func isNull(_ i: Int32) -> Bool { sqlite3_column_type(statement, i) == SQLITE_NULL }
        func int(_ i: Int32) -> Int64? { isNull(i) ? nil : sqlite3_column_int64(statement, i) }
        func double(_ i: Int32) -> Double? { isNull(i) ? nil : sqlite3_column_double(statement, i) }
        func date(_ i: Int32) -> Date? { double(i).map(Date.init(timeIntervalSince1970:)) }
        func text(_ i: Int32) -> String? { isNull(i) ? nil : sqlite3_column_text(statement, i).map { String(cString: $0) } }
    }

    /// `readOnly` sees everything as it was at the start, without making anyone else wait.
    func transaction(readOnly: Bool = false, _ work: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        // Already inside one, so this is part of it.
        if sqlite3_get_autocommit(database) == 0 { return try work() }
        try script(readOnly ? "BEGIN" : "BEGIN IMMEDIATE")
        do {
            try work()
            try script("COMMIT")
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }

    /// The self-test uses this too, to write records as an older version did.
    func script(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if sqlite3_exec(database, sql, nil, nil, nil) != SQLITE_OK { throw failure() }
    }

    private func run(_ sql: String, _ values: Any?...) throws { try rows(sql, list: values) { _ in } }

    /// Adds a row and returns its number. The lock is kept in between, or
    /// another thread's row could be the last one added by then.
    private func insertRow(_ sql: String, _ values: Any?...) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        try rows(sql, list: values) { _ in }
        afterInsert?()
        return sqlite3_last_insert_rowid(database)
    }

    /// Returns how many rows it changed.
    private func runCounting(_ sql: String, _ values: Any?...) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        try rows(sql, list: values) { _ in }
        return Int(sqlite3_changes(database))
    }

    private func rows(_ sql: String, _ values: Any?..., each: (Row) -> Void) throws {
        try rows(sql, list: values, each: each)
    }

    private func rows(_ sql: String, list values: [Any?], each: (Row) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        if prepared[sql] == nil {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
            prepared[sql] = statement
        }
        let statement = prepared[sql]!
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        let copyText = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let place = Int32(index + 1)
            let result: Int32
            switch value {
            case nil: result = sqlite3_bind_null(statement, place)
            case let number as Int64: result = sqlite3_bind_int64(statement, place, number)
            case let number as Double: result = sqlite3_bind_double(statement, place, number)
            case let date as Date: result = sqlite3_bind_double(statement, place, date.timeIntervalSince1970)
            case let text as String: result = sqlite3_bind_text(statement, place, text, -1, copyText)
            default: throw RecordsError(message: "External Check tried to save something it doesn't know how to.")
            }
            guard result == SQLITE_OK else { throw failure() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: each(Row(statement: statement))
            case SQLITE_DONE: return
            default: throw failure()
            }
        }
    }

    private func failure() -> RecordsError {
        let reason = database.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown problem"
        return RecordsError(message: "Could not use External Check's records: \(reason)")
    }
}
