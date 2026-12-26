import Foundation

struct CheckProgress {
    enum Phase { case listing, reading }
    var phase: Phase
    var currentName = ""
    var filesFound = 0             // while listing
    var filesRead = 0              // while reading, in this run
    var fraction = 0.0
    var bytesPerSecond: Double?
    var secondsLeft: Double?
}

struct CheckReport {
    enum Ending: Equatable {
        case finished
        case stopped               // the rest can be carried on later, like the next three
        case driveGone
        case tooManyErrors         // reading on could harm a failing drive
        case failed(String)
        case wrongDrive            // nothing was checked
        case notAvailable
    }
    var ending = Ending.finished
    var counts: [Outcome: Int] = [:]      // for the whole check, including earlier runs of it
    var filesOnDrive = 0
    var filesRead = 0                     // in this run
    var bytesRead: Int64 = 0
    var leftForNextTime = 0               // being edited, or gone since they were listed. Also recorded as not checked
    var foldersNotRead: [String: String] = [:]
    var part = false

    var problems: Int { Outcome.problems.reduce(0) { $0 + (counts[$1] ?? 0) } }
    var filesConfirmed: Int { [.good, .new, .moved].reduce(0) { $0 + (counts[$1] ?? 0) } }

    /// The only case in which it may say that everything is still good.
    var everythingIsGood: Bool {
        ending == .finished && problems == 0 && (counts[.notChecked] ?? 0) == 0
            && leftForNextTime == 0 && foldersNotRead.isEmpty
            && filesOnDrive > 0 && filesConfirmed == filesOnDrive
    }
}

/// Checks a location against its record. It never changes anything on the drive.
///
/// Files are read in this order: new ones, then any that look different or had
/// a problem last time, then the rest, starting with those checked longest ago.
/// If it is cut off, running it again carries on from where it was.
///
/// Use one engine per run. Only `control` may be used from another thread.
final class CheckEngine: @unchecked Sendable {
    let control = CheckControl()
    /// Called about ten times a second, on the thread that the check runs on.
    var onProgress: (CheckProgress) -> Void

    /// For the self-test: stands in for a read that a healthy drive can't show.
    var pretend: ((_ path: String, _ attempt: Int) -> ReadResult?)?
    /// For the self-test: called after each piece of a file is read.
    var afterReading: ((_ path: String) -> Void)?
    /// How long to give macOS to notice that a drive has gone.
    var patience = 2.0

    private static let itemOverhead: Int64 = 16_384     // stands for the time a tiny file takes
    private static let errorsInARow = 20

    private struct Job {
        let found: FoundFile
        let record: FileRecord?
        var routine = false
    }
    private struct Ended: Error { let ending: CheckReport.Ending }

    private let records: Records
    private var location: Location
    private let root: URL
    private let base: String
    private lazy var reader = DriveReader(control: control)

    private var check: SavedCheck!
    private var mark: DriveMark!
    private var datesAreCoarse = false
    private var report = CheckReport()
    private var lastConfirmed = 0.0
    private var runNumber: Int64 = 0
    private var driveErrors: [(job: Job, reason: String)] = []   // not yet known to be the files' fault

    private var workTotal: Int64 = 1
    private var workDone: Int64 = 0
    private var bytesMoved: Int64 = 0
    private var currentName = ""
    private var lastSent = 0.0
    private var samples: [(time: Double, bytes: Int64, work: Int64)] = []

    init(records: Records, location: Location, at root: URL, onProgress: @escaping (CheckProgress) -> Void = { _ in }) {
        self.records = records
        self.location = location
        self.root = root
        self.onProgress = onProgress
        base = DriveFiles.basePath(root)
    }

    /// Blocks until finished, so call it from a background queue. `part` is the
    /// share of the drive to read, such as 0.1, and is ignored when carrying on.
    func run(part: Double? = nil) -> CheckReport {
        do {
            try start(part: part)
            try checkEverything()
        } catch let ended as Ended {
            report.ending = ended.ending
        } catch {
            report.ending = .failed(error.localizedDescription)
        }
        if check != nil { report.counts = (try? records.counts(check, in: location)) ?? [:] }
        return report
    }

    private func start(part: Double?) throws {
        guard let mark = DriveMark(root) else { throw Ended(ending: .notAvailable) }
        guard Volume.id(of: root) == location.volumeID else { throw Ended(ending: .wrongDrive) }
        self.mark = mark
        lastConfirmed = now()
        datesAreCoarse = !["apfs", "hfs"].contains(DriveFiles.format(of: root))
        check = try records.unfinishedCheck(of: location) ?? records.beginCheck(of: location, part: part)
        report.part = check.part != nil
    }

    private func checkEverything() throws {
        // 1. A quick look at every file, without reading any of them.
        let listing = DriveFiles.list(root, shouldStop: { control.waitWhilePaused(); return control.isStopped },
                                      onFolder: { folder, count in
            let time = now()
            guard time - lastSent > 0.1 else { return }
            lastSent = time
            onProgress(CheckProgress(phase: .listing, currentName: (folder as NSString).lastPathComponent, filesFound: count))
        })
        guard let listing = listing else { throw Ended(ending: .stopped) }
        // An unplugged drive looks just like one with nothing on it.
        try confirmDrive()
        if let reason = listing.unread[""] { throw Ended(ending: .failed(reason)) }
        report.filesOnDrive = listing.files.count
        report.foldersNotRead = listing.unread
        try records.noteUnopened(listing.unread.count, example: listing.unread.keys.min(), in: location)

        // 2. Sort them into what to read first.
        var known: [String: FileRecord] = [:]
        for record in try records.files(in: location) { known[record.path] = record }
        do {
            var absent = known
            var returned: [FileRecord] = [], doubted: [FileRecord] = []
            for found in listing.files {
                guard let record = absent.removeValue(forKey: found.path) else { continue }
                if record.absentSince != nil { returned.append(record) }
                if record.size != nil && !looksTheSame(record, found) { doubted.append(record) }
            }
            // One known to be missing already isn't relied on.
            doubted += absent.values.filter { $0.outcome != .missing }

            // This look says as much about the same files recorded in another location.
            let sharing = try records.sharing(location)
            if !sharing.isEmpty {
                var here: [String: FoundFile] = [:]
                for found in listing.files { here[found.path] = found }
                for (other, path) in sharing {
                    for record in try records.files(in: other) where !record.isDoubted && record.outcome != .missing {
                        guard let path = path(record.path) else { continue }
                        if let found = here[path], record.size == nil || looksTheSame(record, found) { continue }
                        doubted.append(record)
                    }
                }
            }
            runNumber = try records.beginRun(of: location,
                absent: absent.values.filter { listing.couldNotLook(at: $0.path) == nil }, present: returned, doubted: doubted)
        }
        var new: [Job] = [], first: [Job] = [], routine: [Job] = []
        for found in listing.files {
            let record = known.removeValue(forKey: found.path)
            if let record = record, isDone(record, found) { continue }
            if found.onlyInCloud {
                try noteNotChecked(found, record, "It is only in the cloud, and reading it would download it.")
            } else if record?.hash == nil {
                new.append(Job(found: found, record: record))
            } else if let record = record, record.size == nil || record.isDoubted || !looksTheSame(record, found)
                        || record.outcome == .notChecked || record.outcome.map(Outcome.problems.contains) == true {
                first.append(Job(found: found, record: record))
            } else {
                routine.append(Job(found: found, record: record, routine: true))
            }
        }
        new.sort { $0.found.path < $1.found.path }
        first.sort { $0.found.path < $1.found.path }
        routine.sort {
            let a = $0.record?.lastChecked ?? .distantPast, b = $1.record?.lastChecked ?? .distantPast
            return a == b ? $0.found.path < $1.found.path : a < b
        }
        if let part = check.part {
            // An empty file counts as one byte, so that it has its turn too.
            let everything = listing.files.reduce(Int64(0)) { $0 + max(1, $1.size) }
            var left = max(1, Int64((Double(everything) * part).rounded(.up))) - check.routineBytes
            let count = routine.firstIndex { job in
                if left <= 0 { return true }
                left -= max(1, job.found.size)
                return false
            }
            routine = Array(routine[..<(count ?? routine.count)])
        }
        workTotal = max(1, [new, first, routine].reduce(Int64(0)) { total, jobs in
            jobs.reduce(total) { $0 + $1.found.size + CheckEngine.itemOverhead }
        })

        // 3. Read them. Moved files can be told from missing ones only once
        //    every new file has been read.
        for job in new { try autoreleasepool { try look(at: job) } }
        try settleDriveErrors(waiting: true)
        let merged = try settleMissing(Array(known.values), listing)
        for jobs in [first, routine] {
            for job in jobs {
                try autoreleasepool {
                    guard let id = job.record?.id, let kept = merged[id] else { return try look(at: job) }
                    // It turned out to be a file that had moved, so its record is now the older one.
                    try look(at: Job(found: job.found, record: try records.file(kept), routine: job.routine))
                }
            }
        }
        try settleDriveErrors(waiting: true)
        try confirmDrive()

        let counts = try records.counts(check, in: location)
        let confirmed = [Outcome.good, .new, .moved].reduce(0) { $0 + (counts[$1] ?? 0) }
        // A part can turn out to be everything, such as the first time.
        let full = (check.part == nil || confirmed == listing.files.count) && report.leftForNextTime == 0 && listing.unread.isEmpty
            && (counts[.notChecked] ?? 0) == 0
        try records.finish(check, of: location, full: full)
    }

    /// Dealt with earlier in this same check, and not touched since.
    private func isDone(_ record: FileRecord, _ found: FoundFile) -> Bool {
        record.lastCheck == check.id && record.outcome != .missing && !record.isDoubted
            && record.seenSize == found.size && record.seenModified == found.modified
    }

    private func looksTheSame(_ record: FileRecord, _ found: FoundFile) -> Bool {
        guard record.size == found.size, let before = record.modified else { return false }
        if before == found.modified { return true }
        guard datesAreCoarse else { return false }
        // FAT and exFAT keep dates to the nearest second or two, and can shift
        // them by whole hours when the clocks or the time zone change.
        let second: Int64 = 1_000_000_000, hour = 3600 * second
        let gap = abs(before - found.modified)
        return gap <= 14 * hour + 2 * second && min(gap % hour, hour - gap % hour) <= 2 * second
    }

    // MARK: - Reading

    /// Nothing may be recorded from a different drive, even one at the same path.
    /// Asking which drive it is takes a moment, and nobody can swap one in under
    /// a second, so between files that part is done once a second.
    private func confirmDrive(always: Bool = true) throws {
        guard mark.isStillThere else { throw Ended(ending: .driveGone) }
        guard always || now() - lastConfirmed > 1 else { return }
        guard Volume.id(of: root) == location.volumeID else {
            throw Ended(ending: mark.isStillThere ? .wrongDrive : .driveGone)
        }
        lastConfirmed = now()
    }

    private func look(at job: Job) throws {
        if control.isPaused {
            control.waitWhilePaused()
            if !control.isStopped { try confirmDrive() }
        }
        if control.isStopped { throw Ended(ending: .stopped) }
        currentName = (job.found.path as NSString).lastPathComponent
        let before = workDone
        defer { workDone = before + job.found.size + CheckEngine.itemOverhead }
        if job.found.size > 10_000_000 || now() - lastSent > 0.1 { send() }

        switch read(job, attempt: 1) {
        case .hash(let hash):
            try confirmDrive(always: false)
            // The drive is working, so any errors just before this were those files' own.
            try settleDriveErrors(waiting: false)
            try judge(job, hash)
            if job.routine { check.routineBytes += max(1, job.found.size) }
            try records.noteProgress(check, bytes: job.found.size)
            report.filesRead += 1
            report.bytesRead += job.found.size
        case .changing, .gone:
            try confirmDrive()
            try leaveForNextTime(job)
        case .denied(let reason):
            try confirmDrive()
            try noteNotChecked(job.found, job.record, reason)
        case .failed(let reason):
            try confirmDrive()
            driveErrors.append((job, reason))
            if driveErrors.count >= CheckEngine.errorsInARow {
                try settleDriveErrors(waiting: true)
                throw Ended(ending: .tooManyErrors)
            }
        case .stopped:
            throw Ended(ending: .stopped)
        }
    }

    private func read(_ job: Job, attempt: Int) -> ReadResult {
        if let result = pretend?(job.found.path, attempt) { return result }
        return reader.read(base + job.found.path, expecting: job.found, isSameDrive: {
            (try? confirmDrive()) != nil
        }) { count in
            bytesMoved += Int64(count)
            if attempt == 1 { workDone += Int64(count) }
            afterReading?(job.found.path)
            if now() - lastSent > 0.1 { send() }
        }
    }

    private func judge(_ job: Job, _ hash: String) throws {
        guard let record = job.record, let expected = record.hash else {
            try records.insert(job.found, hash: hash, outcome: .new, replacing: job.record, in: location, check: check, run: runNumber)
            return
        }
        if hash == expected {
            let hasMoved = record.outcome == .moved && record.lastCheck == check.id
            return try records.confirm(record, as: job.found, hasMoved ? .moved : .good, check: check)
        }
        if record.size != nil && !looksTheSame(record, job.found) {
            return try records.report(record, .edited, seen: job.found, hash: hash, check: check)
        }

        // Never raise an alarm on a single read.
        let second = read(job, attempt: 2)
        if case .hash = second { try confirmDrive(always: false) }
        switch second {
        case .hash(expected):
            try records.confirm(record, as: job.found, .unreliable, check: check)
        case .hash(hash):
            try records.report(record, record.size == nil ? .differs : .damaged, seen: job.found, hash: hash, check: check)
        case .hash:
            try records.report(record, .unreadable, seen: job.found,
                               detail: "The drive gave different contents each time it was read.", check: check)
        case .failed(let reason):
            try confirmDrive()
            driveErrors.append((job, reason))
        case .stopped:
            throw Ended(ending: .stopped)
        case .changing, .gone, .denied:
            try confirmDrive()
            try leaveForNextTime(job)
        }
    }

    /// Remembered as not checked, so that it can't be taken for good later on.
    private func leaveForNextTime(_ job: Job) throws {
        report.leftForNextTime += 1
        try noteNotChecked(job.found, job.record, "It was changed or removed while the check was running.", again: true)
    }

    /// `again` means trying it once more if this same check is carried on.
    private func noteNotChecked(_ found: FoundFile, _ record: FileRecord?, _ reason: String, again: Bool = false) throws {
        if let record = record, let outcome = record.outcome, outcome != .missing, Outcome.problems.contains(outcome) {
            try records.keep(record, because: reason, check: check)      // still a problem until it has been read again
        } else if let record = record {
            try records.report(record, .notChecked, seen: again ? nil : found, detail: reason, check: check)
        } else {
            try records.insert(found, hash: nil, outcome: .notChecked, detail: reason, in: location, check: check, run: runNumber)
        }
    }

    /// An unplugged drive gives errors a moment before macOS says it has gone,
    /// so errors are only put down to the files once it is clear that it hasn't.
    private func settleDriveErrors(waiting: Bool) throws {
        if driveErrors.isEmpty { return }
        if waiting { Thread.sleep(forTimeInterval: patience) }
        try confirmDrive()
        for (job, reason) in driveErrors {
            if let record = job.record {
                try records.report(record, .unreadable, seen: job.found, detail: reason, check: check)
            } else {
                try records.insert(job.found, hash: nil, outcome: .unreadable, detail: reason, in: location, check: check, run: runNumber)
            }
        }
        driveErrors = []
    }

    // MARK: - Moved and missing

    /// Returns the records that were merged into older ones, as [removed: kept].
    private func settleMissing(_ absent: [FileRecord], _ listing: DriveListing) throws -> [Int64: Int64] {
        var merged: [Int64: Int64] = [:]
        try confirmDrive()
        try records.transaction {
            // A file can only have moved to one that is there now, with the
            // contents that were read. One recorded before the check was cut off
            // may have been deleted or changed since.
            let recent = try records.unsettledFiles(in: location)
            var here: [String: FoundFile] = [:]
            if !recent.isEmpty && !absent.isEmpty {
                let paths = Set(recent.map { $0.path })
                for found in listing.files where paths.contains(found.path) { here[found.path] = found }
            }
            let gone = Set(absent.map { $0.id })
            var arrivals: [String: [FileRecord]] = [:]
            var unsure: [Int64] = []
            for file in recent where !absent.isEmpty && !gone.contains(file.id) {
                if let found = here[file.path], !found.onlyInCloud, file.outcome == .new || file.outcome == .good,
                   file.seenSize == found.size, file.seenModified == found.modified {
                    arrivals[file.hash!, default: []].append(file)
                } else {
                    unsure.append(file.id)
                }
            }

            for record in absent.sorted(by: { $0.path < $1.path }) {
                if let reason = listing.couldNotLook(at: record.path) {
                    if let outcome = record.outcome, Outcome.problems.contains(outcome) {
                        try records.keep(record, because: reason, check: check)
                        continue
                    }
                    try records.report(record, .notChecked, seen: nil, detail: reason, check: check)
                    continue
                }
                guard let hash = record.hash else {        // it was never read, so there is nothing to miss
                    try records.delete(record.id)
                    continue
                }
                let name = (record.path as NSString).lastPathComponent
                let matches = arrivals[hash] ?? []
                // A file that was already there while this one still was is another copy,
                // not where it went. This one's absence was noted at the start of the run.
                let since = record.absentSince ?? runNumber
                let possible = matches.indices.filter { (matches[$0].arrived ?? 0) >= since }
                // Empty files all look alike, so for those the name has to match too.
                let match = possible.first { (matches[$0].path as NSString).lastPathComponent == name }
                    ?? (matches.first?.size == 0 ? nil : possible.first)
                if let match = match {
                    let arrival = arrivals[hash]!.remove(at: match)
                    try records.delete(arrival.id)
                    let found = FoundFile(path: arrival.path, size: arrival.size!, modified: arrival.modified!, onlyInCloud: false)
                    try records.confirm(record, as: found, .moved, check: check)
                    merged[arrival.id] = record.id
                } else {
                    try records.report(record, .missing, seen: nil, check: check)
                }
            }
            try records.settle(location, except: unsure)
        }
        return merged
    }

    // MARK: - Progress

    private func now() -> Double { ProcessInfo.processInfo.systemUptime }

    private func send() {
        let time = now()
        // After a pause or a long gap, start timing afresh.
        if time - lastSent > 5 { samples = [] }
        lastSent = time
        samples.append((time, bytesMoved, workDone))
        samples.removeAll { time - $0.time > 60 }
        var progress = CheckProgress(phase: .reading, currentName: currentName, filesRead: report.filesRead,
                                     fraction: min(1, Double(workDone) / Double(workTotal)))
        if let recent = samples.first(where: { time - $0.time <= 10 }), time - recent.time >= 1, bytesMoved > recent.bytes {
            progress.bytesPerSecond = Double(bytesMoved - recent.bytes) / (time - recent.time)
        }
        if let start = samples.first, time - start.time >= 3, workDone > start.work {
            progress.secondsLeft = Double(max(0, workTotal - workDone)) / (Double(workDone - start.work) / (time - start.time))
        }
        onProgress(progress)
    }
}
