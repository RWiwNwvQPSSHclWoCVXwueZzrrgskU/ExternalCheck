// One test for each problem found in the review of version 1.1. The numbers are the review's.
import Darwin
import Foundation

private func outcomes(_ records: Records, _ location: Location) -> [String] {
    ((try? records.files(in: location)) ?? []).map { "\($0.path) \($0.outcome?.rawValue ?? "none")" }
}

/// Runs a check on another thread, and pauses it once it is partway through a file.
private func pausedCheck(_ records: Records, _ location: Location, _ root: URL, in name: String,
                         whilePaused: () -> Void) -> CheckReport {
    let run = engine(records, location, root)
    let partway = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    var hasPaused = false
    run.afterReading = { path in
        guard path == name, !hasPaused else { return }
        hasPaused = true
        run.control.pause()
        partway.signal()
    }
    var report = CheckReport()
    Thread.detachNewThread {
        report = run.run()
        done.signal()
    }
    partway.wait()
    Thread.sleep(forTimeInterval: 0.3)      // until it has let go of the file
    whilePaused()
    run.control.resume()
    done.wait()
    return report
}

func regressions(scratch: URL, one: URL, two: URL) throws {
    var number = 0
    /// A new folder on a test drive, with its own records.
    func fresh(_ files: [String: String], on drive: URL) throws -> (URL, Records, Location, URL) {
        number += 1
        let root = drive.appendingPathComponent("Review \(number)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, text) in files { write(text, root.appendingPathComponent(name)) }
        let database = scratch.appendingPathComponent("review \(number)/records.sqlite")
        let records = try Records(file: database)
        return (root, records, try records.add(root, name: "Review"), database)
    }

    print("Review 1: a skipped file never shows as good")
    for (what, result) in [("being edited", ReadResult.changing), ("gone", .gone)] {
        let (root, records, location, database) = try fresh(["only.txt": "only"], on: one)
        _ = engine(records, location, root).run()
        _ = engine(records, location, root).run()
        let run = engine(records, location, root)
        run.pretend = { _, _ in result }
        _ = run.run()
        let mood = try Records(file: database).summary(of: location).verdict.mood      // as after a relaunch
        check(mood != .good, "a file that was \(what) is remembered as not checked", "\(mood)")
        _ = engine(records, location, root).run()
        check(try records.summary(of: location).verdict.mood == .good, "and is good again once it has been checked")
    }
    do {
        let (root, records, location, _) = try fresh(["a.txt": "a", "b.txt": "b"], on: one)
        _ = engine(records, location, root).run()
        damage(root.appendingPathComponent("a.txt"))
        _ = engine(records, location, root).run()
        for result in [ReadResult.changing, .denied("Not allowed")] {
            let run = engine(records, location, root)
            run.pretend = { path, _ in path == "a.txt" ? result : nil }
            _ = run.run()
        }
        check(outcomes(records, location).contains("a.txt damaged"), "a file known to be damaged stays so until it is read again",
              "\(outcomes(records, location))")
    }
    if getuid() != 0 && DriveFiles.format(of: one) == "apfs" {
        let (root, records, location, database) = try fresh(["a.txt": "a"], on: one)
        _ = engine(records, location, root).run()
        let closed = root.appendingPathComponent("New folder")
        try fm.createDirectory(at: closed, withIntermediateDirectories: true)
        chmod(closed.path, 0)
        _ = engine(records, location, root).run()
        check(try Records(file: database).summary(of: location).verdict.mood != .good, "a new folder that can't be opened is remembered")
        chmod(closed.path, 0o755)
        _ = engine(records, location, root).run()
        check(try records.summary(of: location).verdict.mood == .good, "and all is good once it can be")
    }

    print("Review 2: a file deleted while a check is stopped is missing, not forgotten")
    for startsOver in [false, true] {
        let texts = ["a1.txt": "same", "a2.txt": "same", "b.txt": "renamed later", "z.txt": "last"]
        let (root, records, location, _) = try fresh(texts, on: one)
        let run = engine(records, location, root)
        run.afterReading = { if $0 == "z.txt" { run.control.stop() } }
        _ = run.run()
        try fm.removeItem(at: root.appendingPathComponent("a1.txt"))
        try fm.removeItem(at: root.appendingPathComponent("a2.txt"))
        try fm.moveItem(at: root.appendingPathComponent("b.txt"), to: root.appendingPathComponent("c.txt"))
        if startsOver { try records.abandonCheck(of: location) }
        _ = engine(records, location, root).run()
        check(outcomes(records, location) == ["a1.txt missing", "a2.txt missing", "c.txt moved", "z.txt new"],
              startsOver ? "the same after starting over" : "two missing files stay missing, and a renamed one has moved",
              "\(outcomes(records, location))")
        check(try records.files(in: location, .missing).allSatisfy { $0.hash?.count == 64 }, "their checksums are kept")
    }

    print("Review 3: only a sound copy somewhere else is called a good copy")
    do {
        let texts = ["photo.jpg": "a photo", "other.txt": "other"]
        let (first, records, a, _) = try fresh(texts, on: one)
        let (second, _, _, _) = try fresh(texts, on: two)
        let b = try records.add(second, name: "B")
        _ = engine(records, a, first).run()
        _ = engine(records, b, second).run()
        let run = engine(records, b, second)
        run.pretend = { path, attempt in path == "photo.jpg" && attempt == 1 ? .hash(String(repeating: "0", count: 64)) : nil }
        _ = run.run()
        let single = try records.singles().folders.flatMap { $0.files }.map { $0.path }
        check(single == ["photo.jpg"], "a copy that was read wrongly once doesn't count as a backup", "\(single)")
        damage(first.appendingPathComponent("photo.jpg"))
        _ = engine(records, a, first).run()
        let hurt = try records.files(in: a, .damaged)
        check(try hurt.count == 1 && records.goodCopy(of: hurt[0]) == nil, "nor is it offered as a good copy")
        _ = engine(records, b, second).run()
        check(try records.goodCopy(of: hurt[0])?.location == b.id, "it is once it has been read cleanly")
    }
    do {
        let (root, records, whole, _) = try fresh(["readme.txt": "readme"], on: one)
        let inside = root.appendingPathComponent("Folder")
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        write("a photo", inside.appendingPathComponent("photo.jpg"))
        let folder = try records.add(inside, name: "Folder")
        _ = engine(records, folder, inside).run()
        _ = engine(records, whole, root).run()
        damage(inside.appendingPathComponent("photo.jpg"))
        _ = engine(records, whole, root).run()
        let hurt = try records.files(in: whole, .damaged)
        check(try hurt.count == 1 && records.goodCopy(of: hurt[0]) == nil, "a file is never offered as a copy of itself")
        let single = try records.singles().folders.flatMap { $0.files }.map { ($0.path as NSString).lastPathComponent }
        check(!single.contains("photo.jpg"), "and an out-of-date record of it isn't used", "\(single)")
    }

    print("Review 4: records are safe to use from two places at once")
    do {
        let (_, records, location, _) = try fresh([:], on: one)
        let started = try records.beginCheck(of: location, part: nil)
        let control = CheckControl()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var i = 0
            while !control.isStopped && i < 200_000 {
                i += 1
                try? records.insert(FoundFile(path: "f\(i)", size: 1, modified: 1, onlyInCloud: false), hash: "h", outcome: .new, in: location, check: started)
            }
            done.signal()
        }
        var wrong = 0
        for _ in 0..<1500 {
            let new = try records.beginCheck(of: location, part: nil)
            if try records.unfinishedCheck(of: location)?.id != new.id { wrong += 1 }
        }
        control.stop()
        done.wait()
        check(wrong == 0, "each new check gets its own number", "\(wrong) of 1500 were wrong")
    }

    print("Review 5: a paused file is never joined on to another")
    do {
        let (root, records, location, _) = try fresh([:], on: one)
        let file = root.appendingPathComponent("big.bin")
        let before = Data(repeating: 1, count: 12_000_000), after = Data(repeating: 2, count: 12_000_000)
        try before.write(to: file)
        setDate(file, 1_500_000_000)
        _ = engine(records, location, root).run()
        _ = pausedCheck(records, location, root, in: "big.bin") {
            try! fm.moveItem(at: file, to: scratch.appendingPathComponent("old big \(number)"))
            try! after.write(to: file)
            setDate(file, 1_500_000_000)
        }
        let whole = scratch.appendingPathComponent("whole \(number)")
        try fm.createDirectory(at: whole, withIntermediateDirectories: true)
        try after.write(to: whole.appendingPathComponent("big.bin"))
        let other = try Records(file: scratch.appendingPathComponent("whole \(number).sqlite"))
        let place = try other.add(whole, name: "Whole")
        _ = engine(other, place, whole).run()
        let right = try other.files(in: place).first?.hash
        let seen = try records.files(in: location).first
        check(seen?.outcome == .notChecked || (seen?.outcome == .damaged && seen?.seenHash == right),
              "a file replaced during a pause is read from the start", "\(String(describing: seen))")

        // The same, with a different drive in its place.
        try before.write(to: file)
        setDate(file, 1_500_000_000)
        _ = engine(records, location, root).run()
        let expected = outcomes(records, location)
        let report = pausedCheck(records, location, root, in: "big.bin") {
            drive("detach", one)
            drive("other", one)
            try! fm.createDirectory(at: root, withIntermediateDirectories: true)
            try! after.write(to: file)
            setDate(file, 1_500_000_000)
        }
        check((report.ending == .driveGone || report.ending == .wrongDrive) && outcomes(records, location) == expected,
              "a drive swapped during a pause stops the check, and nothing is saved", "\(report) \(outcomes(records, location))")
        drive("detach", one)
        drive("attach", one)
    }

    print("Review 6: hidden files don't hide others")
    do {
        let (first, records, a, _) = try fresh([".z": "twice here", "y": "twice here", "shared.txt": "shared"], on: one)
        let (second, _, _, _) = try fresh(["shared.txt": "shared"], on: two)
        let b = try records.add(second, name: "B")
        _ = engine(records, a, first).run()
        _ = engine(records, b, second).run()
        let single = try records.singles().folders.flatMap { $0.files }.map { $0.path }
        check(single == ["y"], "a file is listed once, under a name you can see", "\(single)")
    }

    print("Review, additional: part of a very small drive")
    do {
        let (root, records, location, _) = try fresh(["a": "1", "b": "", "c": "22", "d": ""], on: one)
        _ = engine(records, location, root).run()
        Thread.sleep(forTimeInterval: 0.05)
        let start = Date()
        for i in 1...10 {
            let report = engine(records, location, root).run(part: 0.1)
            if i == 1 { check(report.filesRead > 0, "something is always read", "\(report)") }
        }
        let oldest = try records.files(in: location).compactMap { $0.lastChecked }.min() ?? .distantPast
        check(oldest > start, "ten tenths cover everything")
    }

    // The follow-up review, of version 1.1.1. The letters are the review's.

    print("Follow-up A: the last look at a file counts, not the newest check")
    for isRemoved in [false, true] {
        let what = isRemoved ? "missing" : "damaged"
        let (first, records, a, _) = try fresh(["track.mp3": "a track"], on: one)
        let (second, _, _, _) = try fresh(["other.txt": "other"], on: two)
        let music = second.appendingPathComponent("Music"), track = music.appendingPathComponent("track.mp3")
        try fm.createDirectory(at: music, withIntermediateDirectories: true)
        write("a track", track)
        let whole = try records.add(second, name: "Whole"), folder = try records.add(music, name: "Music")
        for (location, root) in [(a, first), (whole, second), (folder, music)] { _ = engine(records, location, root).run() }
        let cutOff = engine(records, whole, second)
        cutOff.afterReading = { _ in cutOff.control.stop() }
        _ = cutOff.run()
        _ = engine(records, folder, music).run()
        if isRemoved { try fm.removeItem(at: track) } else { damage(track) }
        let report = engine(records, whole, second).run()
        let single = try records.singles().folders.flatMap { $0.files }.map { ($0.path as NSString).lastPathComponent }
        check(report.ending == .finished && single.contains("track.mp3"), "a file whose copy is now \(what) has only one copy", "\(single)")
        damage(first.appendingPathComponent("track.mp3"))
        _ = engine(records, a, first).run()
        let hurt = try records.files(in: a, .damaged)
        check(try hurt.count == 1 && records.goodCopy(of: hurt[0]) == nil, "and the \(what) copy isn't offered as a good one")
    }

    print("Follow-up B: an edit is only accepted if it was seen the last time")
    for way in ["denied", "changing", "folder"] {
        if way == "folder" && (getuid() == 0 || DriveFiles.format(of: one) != "apfs") { continue }
        // Only APFS has permissions, so the closed folder has to be on that drive.
        let (driveA, driveB) = way == "folder" ? (two, one) : (one, two)
        let (first, records, a, _) = try fresh(["song.txt": "the new words"], on: driveA)
        let (second, _, _, _) = try fresh([:], on: driveB)
        let inside = second.appendingPathComponent("Folder"), song = inside.appendingPathComponent("song.txt")
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        write("old", song)
        let b = try records.add(second, name: "B")
        _ = engine(records, a, first).run()
        _ = engine(records, b, second).run()
        let original = try records.files(in: b).first?.hash
        write("the new words", song)
        _ = engine(records, b, second).run()
        check(try records.singles().folders.isEmpty, "an edited file counts as a copy of what it holds now")
        let run = engine(records, b, second)
        if way == "folder" { chmod(inside.path, 0) } else {
            run.pretend = { _, _ in way == "denied" ? .denied("Not allowed") : .changing }
        }
        _ = run.run()
        chmod(inside.path, 0o755)
        let again = try Records(file: scratch.appendingPathComponent("review \(number - 1)/records.sqlite"))   // as after a relaunch
        check(try again.singles().folders.count == 1, "not when the last try at reading it failed (\(way))")
        let edited = try again.files(in: b, .edited)
        check(try edited.count == 1 && !again.accept(edited[0]) && again.files(in: b).first?.hash == original,
              "and it can't be accepted unseen (\(way))")
        _ = engine(records, b, second).run()
        let seen = try records.files(in: b, .edited)
        check(try seen.count == 1 && records.accept(seen[0]) && records.singles().folders.isEmpty, "once it has been read, it can be")
    }

    print("Follow-up C: files that couldn't be compared are mentioned")
    for result in [ReadResult.changing, .failed("Input/output error")] {
        let (first, records, a, _) = try fresh(["shared.txt": "shared", "mine.txt": "mine"], on: one)
        let (second, _, _, _) = try fresh(["shared.txt": "shared"], on: two)
        let b = try records.add(second, name: "B")
        let run = engine(records, a, first)
        run.pretend = { path, _ in path == "mine.txt" ? result : nil }
        _ = run.run()
        _ = engine(records, b, second).run()
        check(try !records.singles().everythingIsCopied, "it doesn't say that everything has a copy (\(result))")
        write("mine", second.appendingPathComponent("copy of mine.txt"))
        _ = engine(records, a, first).run()
        _ = engine(records, b, second).run()
        check(try records.singles().everythingIsCopied, "it does once everything has been compared")
    }

    print("Follow-up D: one of two identical files is deleted while a check is stopped")
    for startsOver in [false, true] {
        let (root, records, location, _) = try fresh(["a1.txt": "twins", "a2.txt": "twins", "z.txt": "last"], on: one)
        let run = engine(records, location, root)
        run.afterReading = { if $0 == "z.txt" { run.control.stop() } }
        _ = run.run()
        try fm.removeItem(at: root.appendingPathComponent("a1.txt"))
        if startsOver { try records.abandonCheck(of: location) }
        let report = engine(records, location, root).run()
        check(report.ending == .finished && outcomes(records, location) == ["a1.txt missing", startsOver ? "a2.txt good" : "a2.txt new", "z.txt new"],
              startsOver ? "the same after starting over" : "one is missing, and the other is still itself", "\(report.ending) \(outcomes(records, location))")
    }
    do {
        let (root, records, location, _) = try fresh(["a.txt": "renamed", "z.txt": "last"], on: one)
        for name in ["a.txt", "c.txt"] {
            if name == "c.txt" { try fm.moveItem(at: root.appendingPathComponent("a.txt"), to: root.appendingPathComponent(name)) }
            let run = engine(records, location, root)
            run.afterReading = { if $0 == "z.txt" { run.control.stop() } }
            _ = run.run()
        }
        try records.abandonCheck(of: location)
        let report = engine(records, location, root).run()
        check(report.ending == .finished && outcomes(records, location) == ["c.txt moved", "z.txt new"],
              "a file renamed between two cut-off checks has moved", "\(report.ending) \(outcomes(records, location))")
    }

    // The release review, of version 1.1.2, and cases like the ones it found.

    /// What Only One Copy lists, and whether it gives the all-clear.
    func compared(_ records: Records) throws -> (single: [String], allClear: Bool) {
        let found = try records.singles()
        return (found.folders.flatMap { $0.files }.map { ($0.path as NSString).lastPathComponent }.sorted(), found.everythingIsCopied)
    }
    /// Damages the track on the first drive, and says whether another copy is offered.
    func isOffered(_ records: Records, _ a: Location, _ first: URL) throws -> Bool {
        damage(first.appendingPathComponent("track.mp3"))
        _ = engine(records, a, first).run()
        let hurt = try records.files(in: a, .damaged)
        guard hurt.count == 1 else { return true }
        let offered = try records.goodCopy(of: hurt[0]) != nil
        damage(first.appendingPathComponent("track.mp3"))       // the same change again puts it back
        _ = engine(records, a, first).run()
        return offered
    }
    func reopened() throws -> Records { try Records(file: scratch.appendingPathComponent("review \(number - 1)/records.sqlite")) }

    print("Release 1: a file that has gone isn't relied on, even if the check is stopped")
    for what in ["deleted", "renamed", "changed", "deleted, and recorded twice"] {
        let (first, records, a, _) = try fresh(["track.mp3": "a track"], on: one)
        let (second, _, _, _) = try fresh([:], on: two)
        let music = second.appendingPathComponent("Music"), track = music.appendingPathComponent("track.mp3")
        try fm.createDirectory(at: music, withIntermediateDirectories: true)
        write("a track", track)
        let b = try records.add(second, name: "B")
        _ = engine(records, a, first).run()
        _ = engine(records, b, second).run()
        if what.contains("twice") { _ = engine(records, try records.add(music, name: "Music"), music).run() }
        check(try compared(records).allClear, "both copies are there (\(what))")
        switch what {
        case "renamed": try fm.moveItem(at: track, to: music.appendingPathComponent("z track.mp3"))
        case "changed": write("something else now", track)
        default: try fm.removeItem(at: track)
        }
        try Data(repeating: 7, count: 9_000_000).write(to: second.appendingPathComponent("a large file"))
        let cutOff = engine(records, b, second)
        cutOff.afterReading = { _ in cutOff.control.stop() }
        _ = cutOff.run()
        let again = try reopened()
        check(try !compared(again).allClear, "there is no all-clear once it has \(what == "changed" ? "changed" : "gone")")
        check(try !isOffered(again, a, first), "and it isn't offered as a good copy")
        _ = engine(again, b, second).run()
        if what.hasPrefix("renamed") {
            check(try !compared(again).single.contains("track.mp3") && isOffered(again, a, first), "finishing the check finds where it went")
        } else {
            check(try compared(again).single.contains("track.mp3") && !isOffered(again, a, first), "finishing the check shows there is only one copy")
        }
    }
    do {
        // It comes back, but nobody has read it since.
        let (first, records, a, _) = try fresh(["track.mp3": "a track"], on: one)
        let (second, _, _, _) = try fresh(["track.mp3": "a track"], on: two)
        let b = try records.add(second, name: "B")
        _ = engine(records, a, first).run()
        _ = engine(records, b, second).run()
        let track = second.appendingPathComponent("track.mp3"), away = scratch.appendingPathComponent("away \(number)")
        try fm.moveItem(at: track, to: away)
        try Data(repeating: 7, count: 9_000_000).write(to: second.appendingPathComponent("a large file"))
        for isBack in [false, true] {
            if isBack { try fm.moveItem(at: away, to: track) }
            let cutOff = engine(records, b, second)
            cutOff.afterReading = { _ in cutOff.control.stop() }
            _ = cutOff.run()
        }
        check(try !isOffered(records, a, first), "a file that comes back isn't relied on until it is read")
        _ = engine(records, b, second).run()
        check(try isOffered(records, a, first), "and then it is")
    }

    print("Release 2: forgetting a problem doesn't bring back an older result")
    for way in ["Forget", "Stop Checking", "damaged, then Stop Checking", "never recorded by the newer check"] {
        let (first, records, a, _) = try fresh(["track.mp3": "a track"], on: one)
        let (second, _, _, _) = try fresh(["other.txt": "other"], on: two)
        write("other", first.appendingPathComponent("other.txt"))
        let music = second.appendingPathComponent("Music"), track = music.appendingPathComponent("track.mp3")
        try fm.createDirectory(at: music, withIntermediateDirectories: true)
        write("a track", track)
        let folder = try records.add(music, name: "Music")
        _ = engine(records, a, first).run()
        _ = engine(records, folder, music).run()
        let whole = try records.add(second, name: "Whole")
        if !way.hasPrefix("never") { _ = engine(records, whole, second).run() }
        if way.hasPrefix("damaged") { damage(track) } else { try fm.removeItem(at: track) }
        _ = engine(records, whole, second).run()
        if way == "Forget" { for file in try records.files(in: whole, .missing) { try records.accept(file) } }
        if way.contains("Stop Checking") { try records.remove(whole) }
        let again = try reopened()
        check(try !compared(again).allClear && !isOffered(again, a, first), "the older result isn't used (\(way))")
        if way.hasPrefix("damaged") { damage(track) } else { write("a track", track) }
        _ = engine(again, folder, music).run()
        if !way.contains("Stop Checking") { _ = engine(again, whole, second).run() }
        check(try isOffered(again, a, first), "it is trusted again once it has been read")
    }

    print("Release 3: upgrading doesn't guess which of two results came last")
    for (version, name) in [(3, "1.1.1"), (4, "1.1.2")] {
        for outcome in ["damaged", "missing"] {
            number += 1
            let file = scratch.appendingPathComponent("review \(number)/records.sqlite")
            var old: Records? = try Records(file: file, version: version)
            // The folder was read in check 3, and after that the whole drive in check 2, carried on.
            try old!.script("""
                INSERT INTO locations (id, name, volume, path, path_on_volume) VALUES
                    (1, 'A', 'AAA', '/Volumes/A', ''), (2, 'B', 'BBB', '/Volumes/B', ''), (3, 'Music', 'BBB', '/Volumes/B/Music', 'Music');
                INSERT INTO checks (id, location, started, ended, finished) VALUES (1, 1, 1, 1, 1), (2, 2, 2, 5, 1), (3, 3, 3, 3, 1);
                INSERT INTO files (location, path, hash, size, modified, first_recorded, last_checked, last_check, outcome, seen_size, seen_modified) VALUES
                    (1, 'track.mp3', 'x', 9, 9, 1, 1, 1, 'good', 9, 9), (2, 'Music/track.mp3', 'x', 9, 9, 1, 4, 2, '\(outcome)', 9, 9),
                    (3, 'track.mp3', 'x', 9, 9, 1, 3, 3, 'good', 9, 9), (1, 'same.txt', 'y', 9, 9, 1, 1, 1, 'good', 9, 9),
                    (2, 'Music/same.txt', 'y', 9, 9, 1, 4, 2, 'good', 9, 9), (3, 'same.txt', 'y', 9, 9, 1, 3, 3, 'good', 9, 9);
                """)
            if version == 4 { try old!.script("UPDATE files SET looked = last_check") }
            old = nil
            let records = try Records(file: file)
            let mine = try records.files(in: try records.locations()[0])
            let result = try compared(records)
            check(try !result.allClear && result.single == ["track.mp3"] && records.goodCopy(of: mine[1]) == nil,
                  "a \(outcome) file from \(name) isn't trusted", "\(result)")
            check(try records.goodCopy(of: mine[0]) != nil, "one that both records agree on still is")
            let place = try records.locations()[2], third = try records.files(in: place)
            check(third.allSatisfy { $0.hash == "x" || $0.hash == "y" }, "the checksums are kept")
            let run = try records.beginCheck(of: place, part: nil)
            try records.confirm(third[1], as: FoundFile(path: "track.mp3", size: 9, modified: 9, onlyInCloud: false), .good, check: run)
            check(try records.goodCopy(of: mine[1]) != nil, "and it is trusted again after a new check")
        }
    }
}
