// Tests the checking code. Run it with test.sh, which passes a scratch folder,
// a script that unplugs and swaps the test drives, then the drives to use.
// It only touches those.
import Darwin
import Foundation

let fm = FileManager.default
var failures = 0

func check(_ ok: Bool, _ what: String, _ details: @autoclosure () -> String = "") {
    print(ok ? "  pass  \(what)" : "  FAIL  \(what) \(details())")
    if !ok { failures += 1 }
}

let args = CommandLine.arguments

func engine(_ records: Records, _ location: Location, _ root: URL,
            _ onProgress: @escaping (CheckProgress) -> Void = { _ in }) -> CheckEngine {
    let engine = CheckEngine(records: records, location: location, at: root, onProgress: onProgress)
    engine.patience = 0.2
    return engine
}

// The tests start this program again in this mode, to be killed partway.
if args.count == 4 && args[1] == "--crash" {
    let records = try Records(file: URL(fileURLWithPath: args[2]))
    let location = try records.locations()[0]
    let doomed = engine(records, location, URL(fileURLWithPath: args[3]))
    doomed.afterReading = { if $0 == "big.bin" { kill(getpid(), SIGKILL) } }
    _ = doomed.run()
    exit(0)
}
guard args.count >= 4 else { print("Use test.sh to run this."); exit(2) }
let scratch = URL(fileURLWithPath: args[1])

func tool(_ path: String, _ arguments: [String], in folder: URL? = nil) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    if let folder = folder { process.currentDirectoryURL = folder }
    process.standardOutput = FileHandle.nullDevice
    do { try process.run() } catch { return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}
func drive(_ action: String, _ folder: URL) {
    let status = tool("/bin/bash", [args[2], action, folder.path])
    if status != 0 { print("Could not \(action) the test drive."); exit(1) }
}

func write(_ text: String, _ url: URL) { try! Data(text.utf8).write(to: url) }

/// Changes a file's contents but leaves its size and date, as failing storage does.
func damage(_ url: URL) {
    var before = stat()
    guard lstat(url.path, &before) == 0 else { fatalError("no \(url.path)") }
    let file = open(url.path, O_RDWR)
    var byte: UInt8 = 0
    _ = pread(file, &byte, 1, 0)
    byte ^= 1
    _ = pwrite(file, &byte, 1, 0)
    close(file)
    var times = [before.st_atimespec, before.st_mtimespec]
    _ = utimensat(AT_FDCWD, url.path, &times, 0)
}

func setDate(_ url: URL, _ seconds: Int) {
    var times = [timespec(tv_sec: seconds, tv_nsec: 0), timespec(tv_sec: seconds, tv_nsec: 0)]
    _ = utimensat(AT_FDCWD, url.path, &times, 0)
}

/// Every file's name, date and contents, to prove that checking changes nothing.
func fingerprint(_ root: URL) -> [String] {
    let names = (fm.enumerator(atPath: root.path)?.allObjects as? [String] ?? [])
        .filter { !DriveFiles.isIgnored($0) }.sorted()
    return names.map { name in
        var details = stat()
        _ = lstat(root.path + "/" + name, &details)
        let data = details.st_mode & S_IFMT == S_IFREG ? fm.contents(atPath: root.path + "/" + name) ?? Data() : Data()
        var hasher = Hasher()       // Data's own hashValue looks only at the start
        data.withUnsafeBytes { hasher.combine(bytes: $0) }
        return "\(name) \(DriveFiles.modified(details)) \(details.st_size) \(hasher.finalize())"
    }
}

func paths(_ records: Records, _ location: Location, _ outcome: Outcome) -> [String] {
    ((try? records.files(in: location, outcome)) ?? []).map { $0.path }
}

print("The drive list")
do {
    let file = scratch.appendingPathComponent("list/records.sqlite")
    var records = try Records(file: file)
    let day = Date(timeIntervalSince1970: 1_700_000_000)
    let photos = ConnectedDrive(volumeID: "AAAA", name: "Photos", capacity: 4_000_000_000_000)
    let added = try records.noteConnected(photos, at: day)
    try records.setNote("Holidays 2009 to 2019\nand the wedding", for: added)
    records = try Records(file: file)       // as after quitting, with nothing plugged in
    var list = try records.drives()
    check(list.count == 1 && list[0].name == "Photos" && list[0].note.contains("wedding")
          && list[0].lastConnected == day, "a drive, its note and its date are kept", "\(list)")
    let renamed = ConnectedDrive(volumeID: "AAAA", name: "Old Photos", capacity: 4_000_000_000_000)
    try records.noteConnected(renamed, at: day.addingTimeInterval(60))
    list = try records.drives()
    check(list.count == 1 && list[0].name == "Old Photos" && list[0].note.contains("wedding")
          && list[0].lastConnected == day.addingTimeInterval(60), "a renamed drive keeps its note", "\(list)")
    try records.noteConnected(ConnectedDrive(volumeID: "BBBB", name: "Old Photos", capacity: nil), at: day)
    check(try records.drives().count == 2, "two drives with the same name are kept apart")
    try records.addDrive(named: "Shelf", note: "Tax papers")
    check(try records.drives().first { $0.name == "Shelf" }?.lastConnected == nil, "a drive can be typed in without plugging it in")
    try records.noteConnected(ConnectedDrive(volumeID: "CCCC", name: "shelf", capacity: nil), at: day)
    let shelf = try records.drives().filter { $0.name.lowercased() == "shelf" }
    check(shelf.count == 1 && shelf[0].note == "Tax papers" && shelf[0].volumeID == "CCCC",
          "plugging it in later fills in the rest", "\(shelf)")
    let items = [TopItem(name: "Tax", isFolder: true), TopItem(name: "readme.txt", isFolder: false)]
    try records.setTop(items, ofVolume: "CCCC")
    try records.setPlace("At Mum's", for: shelf[0])
    try records.noteConnected(ConnectedDrive(volumeID: "CCCC", name: "shelf", capacity: 100, free: 40), at: day)
    try records.noteConnected(ConnectedDrive(volumeID: "CCCC", name: "shelf", capacity: nil), at: day)
    try records.setPinned(true, for: shelf[0])
    check(try records.drives().first?.volumeID == "CCCC", "a pinned drive comes first")
    let full = try records.drives().first { $0.volumeID == "CCCC" }
    check(full?.top == items && full?.place == "At Mum's", "what's on it and where it's kept are remembered", "\(String(describing: full))")
    check(full?.free == 40 && full?.capacity == 100, "so is its free space, after it is unplugged")
    try records.remove(shelf[0])
    list = try records.drives()
    check(list.count == 2 && !list.contains { $0.volumeID == "CCCC" }, "a drive can be deleted", "\(list)")
}

for (version, name) in [(1, "1.0"), (2, "1.1"), (3, "1.1.1"), (4, "1.1.2")] {
    print("Upgrading from \(name)")
    let file = scratch.appendingPathComponent("old \(name)/records.sqlite")
    var old: Records? = try Records(file: file, version: version)
    try old!.addDrive(named: "Shelf", note: "Tax papers")
    let place = try old!.add(scratch, name: "Old")
    // Written as the older version did, with an edit that has been seen but not accepted.
    try old!.script("""
        INSERT INTO checks (id, location, started) VALUES (7, \(place.id), 1);
        INSERT INTO files (location, path, hash, size, modified, first_recorded, last_checked, last_check, outcome, seen_hash, seen_size, seen_modified, unsettled)
        VALUES (\(place.id), 'a.txt', 'abc', 1, 1, 1, 1, 7, 'new', 'abc', 1, 1, 1), (\(place.id), 'b.txt', 'old', 1, 1, 1, 1, 6, 'edited', 'new', 2, 2, 0);
        """)
    old = nil
    let records = try Records(file: file)
    let drive = try records.drives().first
    check(drive?.name == "Shelf" && drive?.note == "Tax papers" && drive?.place == "" && drive?.top == [],
          "drives and notes are kept", "\(String(describing: drive))")
    let kept = try records.files(in: place)
    check(kept.map { $0.hash } == ["abc", "old"] && kept.map { $0.outcome } == [.new, .edited], "checksums and results are kept")
    check(try records.unfinishedCheck(of: place)?.id == 7 && records.accept(kept[1]) && records.files(in: place)[1].hash == "new",
          "so are an unfinished check, and an edit waiting to be accepted")
}

print("Saving before quitting")
do {
    let queue = DispatchQueue(label: "slow")
    let edits = Edits(queue: queue)
    let records = try Records(file: scratch.appendingPathComponent("quit/records.sqlite"))
    try records.addDrive(named: "Shelf", note: "")
    let shelf = try records.drives()[0]
    queue.async { Thread.sleep(forTimeInterval: 0.3) }         // busy with something else
    edits.save("note 1") { try records.setNote("last words", for: shelf) }
    edits.save("place 1") { try records.setPlace("attic", for: shelf) }
    check(edits.needsFinishing, "it knows there is something left to save")
    let done = DispatchSemaphore(value: 0)
    var reasons: [String] = ["not called"]
    edits.finish { reasons = $0; done.signal() }
    done.wait()
    let saved = try Records(file: scratch.appendingPathComponent("quit/records.sqlite")).drives()[0]
    check(reasons.isEmpty && saved.note == "last words" && saved.place == "attic" && !edits.needsFinishing, "both are saved before it quits")
    edits.save("note 1") { throw RecordsError(message: "The disk is full.") }
    edits.finish { reasons = $0; done.signal() }
    done.wait()
    check(reasons == ["The disk is full."] && edits.needsFinishing, "a failure is reported, so you can choose not to quit")
    edits.save("note 1") { try records.setNote("tried again", for: shelf) }
    edits.finish { reasons = $0; done.signal() }
    done.wait()
    check(reasons.isEmpty && !edits.needsFinishing, "and forgotten once it has been saved")
}

print("Two drives on one disk")
do {
    let a = ConnectedDrive(volumeID: "A", name: "A", capacity: nil, disk: "disk4")
    let b = ConnectedDrive(volumeID: "B", name: "B", capacity: nil, disk: "disk4")
    let c = ConnectedDrive(volumeID: "C", name: "C", capacity: nil, disk: "disk5")
    let d = ConnectedDrive(volumeID: "D", name: "D", capacity: nil), e = ConnectedDrive(volumeID: "E", name: "E", capacity: nil)
    let all = [a, b, c, d, e]
    check(DiskUse.blockers(of: "A", in: all, busy: ["B", "C"]) == ["B"], "one can't be ejected while the other is busy")
    check(DiskUse.blockers(of: "C", in: all, busy: ["A", "B"]).isEmpty && DiskUse.blockers(of: "D", in: all, busy: ["E"]).isEmpty,
          "drives on other disks don't matter")

    // Two drives on one disk that both want to go, while one is still being checked.
    var ejects = EjectQueue(), uses = UseCount()
    check(ejects.request("A", in: all, busy: ["B"], automatically: true) == .wait
          && ejects.request("B", in: all, busy: ["B"], automatically: false) == .blocked(["B"]), "an automatic eject waits, and one by hand is refused")
    var asked = 0
    for volume in ["B"] + ejects.waiting.sorted() where ejects.request(volume, in: all, busy: [], automatically: true) == .start { asked += 1 }
    check(asked == 1 && ejects.waiting.isEmpty, "when both are ready, the disk is asked to go once", "\(asked)")
    check(ejects.isEjecting("A", in: all) && !ejects.isEjecting("C", in: all) && ejects.request("C", in: all, busy: [], automatically: false) == .start,
          "another disk can go at the same time")
    ejects.finished("B")
    check(ejects.request("A", in: all, busy: [], automatically: false) == .start, "after a failure it can be asked again")
    uses.begin("A"); uses.begin("A"); uses.end("A")
    check(uses.volumes == ["A"], "a drive is busy until everything using it has finished")
    uses.end("A")
    check(uses.volumes.isEmpty, "and then it isn't")

    let records = try Records(file: scratch.appendingPathComponent("disks/records.sqlite"))
    let folder = scratch.appendingPathComponent("disks/one")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let real = try records.add(folder, name: "Real")
    if let id = real.volumeID {
        try records.noteConnected(ConnectedDrive(volumeID: id, name: "Real", capacity: nil))
        try records.noteConnected(b)
        try records.noteDisks([[id, "B"], ["C"]])
        try records.noteDisks([[id, "B"]])
        try records.noteConnected(ConnectedDrive(volumeID: id, name: "Real", capacity: nil))
        write("x", folder.appendingPathComponent("x"))
        _ = engine(records, real, folder).run()
        let singles = try records.singles()
        check(singles.disksCompared == 1 && singles.volumesCompared.count == 1, "which disk a drive is on is remembered")
    }
}

print("Adding a row while another thread does")
do {
    let records = try Records(file: scratch.appendingPathComponent("ids/records.sqlite"))
    let folder = scratch.appendingPathComponent("ids/one")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let place = try records.add(folder, name: "One")
    let first = try records.beginCheck(of: place, part: nil)
    let other = DispatchSemaphore(value: 0)
    records.afterInsert = {
        records.afterInsert = nil
        Thread.detachNewThread {
            for i in 0..<5 {
                try? records.insert(FoundFile(path: "f\(i)", size: 1, modified: 1, onlyInCloud: false), hash: "h", outcome: .new, in: place, check: first)
            }
            other.signal()
        }
        _ = other.wait(timeout: .now() + 0.3)       // time enough for it to get in, if it can
    }
    let second = try records.beginCheck(of: place, part: nil)
    check(second.id == first.id + 1, "the number is still the right one", "\(second.id)")
    Thread.sleep(forTimeInterval: 0.2)
    check(try records.files(in: place).count == 5, "and the other rows are added")
}

print("What it says")
do {
    let read = Date(timeIntervalSince1970: 1_700_000_000), day = 86_400.0
    var summary = Summary(counts: [.good: 48_000, .moved: 210], files: 48_210, oldestCheck: read)
    check(summary.verdict.mood == .good && summary.verdict.title.hasPrefix("Yes. All"), "good files are called good", "\(summary.verdict)")
    check(!summary.isDue(every: 6, now: read.addingTimeInterval(170 * day)) && summary.isDue(every: 6, now: read.addingTimeInterval(190 * day))
          && !summary.isDue(every: 0, now: read.addingTimeInterval(9000 * day)), "a check is due after 6 months, or never if turned off")
    summary.counts[.edited] = 2
    summary.counts[.damaged] = 1
    check(summary.verdict.mood == .problem && summary.verdict.title.hasPrefix("1 file may be damaged")
          && summary.verdict.detail.contains("2 files were probably edited"), "the worst problem comes first", "\(summary.verdict)")
    for outcome in Outcome.problems.union([.notChecked]) {
        let one = Summary(counts: [.good: 9, outcome: 1], files: 10, oldestCheck: read)
        if one.verdict.mood == .good || one.verdict.mood == .none { check(false, "\(outcome) is never called good") }
    }
    check(Summary(counts: [.good: 9], files: 10, oldestCheck: read, unfinished: true).verdict.mood != .good
          && Summary(counts: [.good: 9], files: 10, notYetRead: 1, oldestCheck: read).verdict.mood != .good
          && Summary().verdict.mood == .none, "an unfinished check is never called good")
}

for (number, path) in args[3...].enumerated() {
    let root = URL(fileURLWithPath: path)
    print("Checking files on \(DriveFiles.format(of: root))")
    let files = root.appendingPathComponent("Archive")
    let sub = files.appendingPathComponent("Folder é")
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    for i in 1...20 { write("song \(i)", files.appendingPathComponent("song \(i).txt")) }
    write("inner", sub.appendingPathComponent("inner.txt"))
    write("", files.appendingPathComponent("empty"))
    write("hidden", files.appendingPathComponent(".hidden"))
    write("junk", files.appendingPathComponent(".DS_Store"))
    var big = Data(count: 20_000_001)
    for i in stride(from: 0, to: big.count, by: 1000) { big[i] = UInt8.random(in: 0...255) }
    try big.write(to: files.appendingPathComponent("big.bin"))
    let total = 24

    let database = scratch.appendingPathComponent("\(number)/records.sqlite")
    let records = try Records(file: database)
    let location = try records.add(files, name: "Archive")
    check(try records.add(files, name: "Archive").id == location.id, "adding a folder twice keeps one")
    check(location.volumeID != nil, "the drive can be told apart from others")
    check(!Volume.connectedDrives().contains { $0.volumeID == location.volumeID }, "disk images stay out of the drive list")
    let before = fingerprint(files)

    // Killed partway through the first recording, then carried on.
    let child = Process()
    child.executableURL = URL(fileURLWithPath: args[0])
    child.arguments = ["--crash", database.path, files.path]
    try child.run()
    child.waitUntilExit()
    check(child.terminationReason == .uncaughtSignal, "a check is killed partway through")
    let saved = try records.files(in: location).count
    var r = engine(records, location, files).run()
    check(saved > 0 && r.ending == .finished && r.filesRead == total - saved && r.counts == [.new: total],
          "it carries on without reading finished files again", "saved \(saved) \(r)")
    check(r.everythingIsGood, "every file is recorded", "\(r)")

    r = engine(records, location, files).run()
    check(r.everythingIsGood && r.counts == [.good: total], "a second check finds every file good", "\(r)")
    var summary = try records.summary(of: location)
    check(summary.verdict.mood == .good && summary.files == total && summary.checkedSince != nil, "and says so", "\(summary)")
    check(try records.locations()[0].lastFullCheck != nil, "the date of a full check is kept")
    check(fingerprint(files) == before, "checking changes nothing on the drive")

    // One of everything.
    let song = { (i: Int) in files.appendingPathComponent("song \(i).txt") }
    damage(song(1))
    write("a longer song 2", song(2))
    try fm.moveItem(at: song(3), to: sub.appendingPathComponent("renamed.txt"))
    try fm.removeItem(at: song(4))
    write("brand new", files.appendingPathComponent("new.txt"))
    setDate(song(5), 1_200_000_000)
    r = engine(records, location, files).run()
    check(paths(records, location, .damaged) == ["song 1.txt"], "a changed byte with the same date is possible damage", "\(r)")
    check(paths(records, location, .edited) == ["song 2.txt"], "an ordinary edit is probably edited", "\(r)")
    check(paths(records, location, .moved) == ["Folder é/renamed.txt"], "a renamed file has moved", "\(r)")
    check(paths(records, location, .missing) == ["song 4.txt"], "a deleted file is missing", "\(r)")
    check(paths(records, location, .new) == ["new.txt"], "a new file is new", "\(r)")
    check(paths(records, location, .good).contains("song 5.txt"), "a new date on the same contents is still good", "\(r)")
    summary = try records.summary(of: location)
    check(r.problems == 3 && !r.everythingIsGood && summary.verdict.mood == .problem, "it doesn't say that everything is good", "\(r)")

    r = engine(records, location, files).run()
    check(r.counts[.damaged] == 1 && r.counts[.edited] == 1 && r.counts[.missing] == 1 && r.counts[.moved] == nil,
          "problems are reported again until they are dealt with", "\(r)")
    for outcome in [Outcome.damaged, .edited, .missing] {
        for file in try records.files(in: location, outcome) {
            check(try records.accept(file), "\(outcome.rawValue) can be accepted")
        }
    }
    r = engine(records, location, files).run()
    check(r.everythingIsGood && r.counts == [.good: total], "once accepted, all is good", "\(r)")

    // Reads that go wrong.
    var run = engine(records, location, files)
    run.pretend = { path, attempt in path == "song 6.txt" && attempt == 1 ? .hash(String(repeating: "0", count: 64)) : nil }
    r = run.run()
    check(r.counts[.unreliable] == 1 && r.counts[.damaged] == nil, "one bad read is not called damage", "\(r)")
    run = engine(records, location, files)
    run.pretend = { path, _ in path == "song 6.txt" ? .failed("Input/output error") : nil }
    r = run.run()
    check(r.ending == .finished && paths(records, location, .unreadable) == ["song 6.txt"], "a read error is reported", "\(r)")
    run = engine(records, location, files)
    run.pretend = { _, _ in .failed("Input/output error") }
    r = run.run()
    check(r.ending == .tooManyErrors && r.counts[.unreadable] == 20, "it stops reading a drive that keeps failing", "\(r)")
    r = engine(records, location, files).run()
    check(r.ending == .finished && r.filesRead == total - 20, "and can carry on with the rest", "\(r)")
    r = engine(records, location, files).run()
    check(r.everythingIsGood, "a drive that works again is good again", "\(r)")

    // Part of the drive at a time.
    var seen = Set<String>()
    var parts = 0
    while seen.count < total && parts < 30 {
        parts += 1
        run = engine(records, location, files)
        run.afterReading = { seen.insert($0) }
        r = run.run(part: 0.0000005)      // 10 bytes or so
        if !r.part || r.everythingIsGood || r.ending != .finished { break }
        if parts == 1 { check(r.filesRead < total, "part of a drive is not all of it", "\(r)") }
        seen.insert("empty")              // it has nothing to read
    }
    check(seen.count == total, "checking in parts gets to every file", "\(seen.count) of \(total) in \(parts)")

    // Pause and stop.
    run = engine(records, location, files)
    var hasPaused = false
    let control = run.control
    run.afterReading = { path in
        guard path == "big.bin", !hasPaused else { return }
        hasPaused = true
        control.pause()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { control.resume() }
    }
    let started = Date()
    r = run.run()
    check(r.everythingIsGood && Date().timeIntervalSince(started) >= 0.45, "pausing inside a file and carrying on gives the right answer", "\(r)")
    run = engine(records, location, files)
    run.afterReading = { if $0 == "song 1.txt" { run.control.stop() } }
    r = run.run()
    check(r.ending == .stopped && !r.everythingIsGood, "a check can be stopped", "\(r)")
    try records.abandonCheck(of: location)
    check(try records.unfinishedCheck(of: location) == nil, "a stopped check can be given up")

    // A folder that can't be opened. (exFAT has no permissions, and nothing is closed to root.)
    if DriveFiles.format(of: root) == "apfs" && getuid() != 0 {
        chmod(sub.path, 0)
        chmod(song(7).path, 0)
        r = engine(records, location, files).run()
        check(r.counts[.missing] == nil && r.counts[.notChecked] == 3 && !r.everythingIsGood,
              "files it isn't allowed to read are not called missing", "\(r)")
        chmod(sub.path, 0o755)
        chmod(song(7).path, 0o644)
        r = engine(records, location, files).run()
        check(r.everythingIsGood, "they are checked once it is allowed", "\(r)")
    }

    // Checksums out to a file, then back in as if from Copy Done.
    let export = try ChecksumLists.save(records, for: location, at: files)
    check(export.saved == total, "the record is saved as a checksums file", "\(export)")
    check(tool("/usr/bin/shasum", ["-a", "256", "-c", export.file.lastPathComponent], in: files) == 0, "shasum agrees with it")
    let beside = root.appendingPathComponent("Archive checksums.sha256")
    let text = try String(contentsOf: export.file, encoding: .utf8)
    write(text.split(separator: "\n").map { $0.prefix(66) + "Archive/" + $0.dropFirst(66) }.joined(separator: "\n")
          + "\nnot a checksum\n" + String(repeating: "a", count: 64) + "  Elsewhere/x\n", beside)
    try fm.removeItem(at: export.file)
    damage(song(8))
    write("edited after copying", song(9))
    try fm.removeItem(at: song(10))
    let fresh = try Records(file: scratch.appendingPathComponent("\(number)/fresh.sqlite"))
    let again = try fresh.add(files, name: "Archive")
    check(ChecksumLists.find(for: files).map { $0.lastPathComponent } == [beside.lastPathComponent], "a list saved beside the folder is found")
    let loaded = try ChecksumLists.load(ChecksumLists.find(for: files), into: fresh, for: again, at: files)
    check(loaded.added == total && loaded.skippedLines == 1 && loaded.outside == 1, "a Copy Done list is loaded", "\(loaded)")
    r = engine(fresh, again, files).run()
    check(r.counts == [.good: total - 3, .differs: 2, .missing: 1], "files are checked against it", "\(r)")
    damage(song(11))
    r = engine(fresh, again, files).run()
    check(paths(fresh, again, .damaged) == ["song 11.txt"], "after that, damage can be told from edits", "\(r)")

    // Unplugged partway, then plugged back in, then swapped for another drive.
    let expected = try fresh.files(in: again).map { "\($0.path) \($0.outcome!)" }
    run = engine(fresh, again, files)
    var unplugged = false
    run.afterReading = { if $0 == "big.bin" && !unplugged { unplugged = true; drive("detach", root) } }
    r = run.run()
    check(unplugged && r.ending == .driveGone, "unplugging the drive is noticed", "\(r)")
    let after = try fresh.files(in: again).map { "\($0.path) \($0.outcome!)" }
    check(after == expected, "nothing is called missing or unreadable because of it", "\(r)")
    check(Volume.find(again) == nil, "it knows the drive isn't there")
    drive("other", root)
    try fm.createDirectory(at: files, withIntermediateDirectories: true)
    r = engine(fresh, again, files).run()
    check(r.ending == .wrongDrive && r.counts.isEmpty, "another drive in its place is refused", "\(r)")
    drive("detach", root)
    drive("attach", root)
    check(Volume.find(again)?.path == files.path, "it finds the drive again")
    r = engine(fresh, again, files).run()
    check(r.ending == .finished && r.counts[.missing] == 1 && r.counts[.differs] == 2 && r.counts[.damaged] == 1,
          "the check carries on when it is back", "\(r)")
}

if args.count >= 5 {
    print("Across drives")
    let records = try Records(file: scratch.appendingPathComponent("across/records.sqlite"))
    let one = URL(fileURLWithPath: args[3]), two = URL(fileURLWithPath: args[4])
    for (root, name) in [(one, "First"), (two, "Second")] {
        try fm.createDirectory(at: root.appendingPathComponent("\(name)/Holidays"), withIntermediateDirectories: true)
        write("on both", root.appendingPathComponent("\(name)/\(name) both.txt"))
        write("damaged on one", root.appendingPathComponent("\(name)/damaged.txt"))
        write("", root.appendingPathComponent("\(name)/empty \(name)"))
    }
    write("only on the first drive", one.appendingPathComponent("First/Holidays/Café_100%.txt"))
    write("only on the first drive", one.appendingPathComponent("First/Holidays/second copy.txt"))
    write("only on the second drive, and longer", two.appendingPathComponent("Second/video.txt"))
    let first = try records.add(one.appendingPathComponent("First"), name: "First")
    let second = try records.add(two.appendingPathComponent("Second"), name: "Second")
    _ = engine(records, first, one.appendingPathComponent("First")).run()
    _ = engine(records, second, two.appendingPathComponent("Second")).run()

    func names(_ singles: Singles) -> [String] {
        singles.folders.flatMap { $0.files }.map { ($0.path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping }.sorted()
    }
    var singles = try records.singles()
    check(names(singles) == ["Café_100%.txt", "video.txt"] && singles.volumesCompared.count == 2,
          "files on one drive only are found, whatever the copies are called", "\(names(singles))")
    check(singles.folders.reduce(0) { $0 + $1.count } == 2, "two copies on one drive count as one drive")
    damage(two.appendingPathComponent("Second/damaged.txt"))
    _ = engine(records, second, two.appendingPathComponent("Second")).run()
    singles = try records.singles()
    check(names(singles) == ["Café_100%.txt", "damaged.txt", "video.txt"], "a damaged file doesn't count as a copy", "\(names(singles))")
    let hurt = try records.files(in: second, .damaged)
    check(try hurt.count == 1 && records.goodCopy(of: hurt[0])?.location == first.id, "the good copy of a damaged file is found")

    let found = { (words: [String]) in ((try? records.search(words, limit: 50)) ?? []).map { ($0.path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping } }
    check(found(["holidays", "CAFé"]) == ["Café_100%.txt"], "a file is found by part of its folder and name", "\(found(["holidays", "CAFé"]))")
    check(found(["0%"]) == ["Café_100%.txt"] && found(["é_1"]) == ["Café_100%.txt"] && found(["x_1"]).isEmpty, "signs in names are taken literally")
    check(found(["both"]).count == 2 && found(["both", "nowhere"]).isEmpty, "it looks on every drive, for every word")

    let top = DriveFiles.topLevel(of: one.appendingPathComponent("First")) ?? []
    check(top.first == TopItem(name: "Holidays", isFolder: true) && top.count == 4, "the top level is listed, folders first", "\(top)")
    check(DriveFiles.topLevel(of: one.appendingPathComponent("nothing here")) == nil, "a drive that can't be opened isn't taken to be empty")
    #if os(macOS)
    let disks = [one, two].map { Volume.disk(of: $0) }
    check(disks[0] != nil && disks[1] != nil && disks[0] != disks[1], "two disks are told apart", "\(disks)")
    #endif
    try randomUse(rounds: 1..<61, scratch: scratch, one: one, two: two)
    try regressions(scratch: scratch, one: one, two: two)
}

print(failures == 0 ? "\nAll tests passed." : "\n\(failures) test(s) failed.")
exit(failures == 0 ? 0 : 1)
