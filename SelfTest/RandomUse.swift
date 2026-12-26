// Uses the records the way people do, in a random order, and compares what they
// say with what is really on the drives. Each round is repeatable from its number.
import CryptoKit
import Foundation

private struct Dice {
    var state: UInt64
    mutating func roll(_ sides: Int) -> Int {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Int(state % UInt64(sides))
    }
}

/// Returns what went wrong, or nil.
private func randomRound(_ seed: Int, scratch: URL, one: URL, two: URL) throws -> String? {
    var dice = Dice(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1)
    let a = one.appendingPathComponent("Random \(seed)"), b = two.appendingPathComponent("Random \(seed)")
    defer { try? fm.removeItem(at: a); try? fm.removeItem(at: b) }
    try fm.createDirectory(at: a, withIntermediateDirectories: true)
    try fm.createDirectory(at: b.appendingPathComponent("Music"), withIntermediateDirectories: true)
    let database = scratch.appendingPathComponent("random \(seed).sqlite")
    var records = try Records(file: database)

    let texts = (0..<4).map { "text \($0) " + String(repeating: "x", count: $0) }
    for (i, text) in texts.enumerated() { write(text, a.appendingPathComponent("\(i).txt")) }
    for i in 0..<4 where dice.roll(4) > 0 { write(texts[i], b.appendingPathComponent(dice.roll(3) == 0 ? "\(i).txt" : "Music/\(i).txt")) }

    func onB() -> [String] {
        ((fm.enumerator(atPath: b.path)?.allObjects as? [String]) ?? []).filter { $0.hasSuffix(".txt") }.sorted()
    }
    func hash(_ url: URL) -> String? { fm.contents(atPath: url.path).map { SHA256.hash(data: $0).hex } }
    /// Paths on B that have changed since the app could last have seen it. It can't be blamed for these.
    var unseen = Set<String>(), damaged = Set<String>()
    var story: [String] = []

    let own = try records.add(a, name: "A")
    _ = engine(records, own, a).run()
    var places: [String: Location] = [:]        // by folder on B
    func check(_ folder: String, stopAfter: Int?) throws -> Bool {
        let root = folder.isEmpty ? b : b.appendingPathComponent(folder)
        if places[folder] == nil { places[folder] = try records.add(root, name: "B \(folder)") }
        let run = engine(records, places[folder]!, root)
        let top = folder.isEmpty ? "" : folder + "/"
        var read: [String] = []
        run.afterReading = { path in
            read.append(top + path)
            if let limit = stopAfter, read.count > limit { run.control.stop() }
        }
        let report = run.run(part: dice.roll(5) == 0 ? 0.3 : nil)
        // Listing shows what has gone, come or been edited. Only reading shows damage.
        unseen = unseen.filter { !$0.hasPrefix(top) }
        // The file it was stopped in wasn't finished, and one that looks damaged is read twice.
        damaged.subtract(report.ending == .stopped ? read.filter { $0 != read.last } : read)
        return report.ending == .finished || report.ending == .stopped
    }

    /// Nil if what the app says is justified by what it could have seen.
    func complaint() throws -> String? {
        let covered = onB().filter { path in places.keys.contains { $0.isEmpty || path.hasPrefix($0 + "/") } }
        let actual = Set(covered.compactMap { hash(b.appendingPathComponent($0)) })
        let excused = !unseen.isEmpty || !damaged.isEmpty
        for file in try records.files(in: own) {
            guard let copy = try records.goodCopy(of: file), let place = places.values.first(where: { $0.id == copy.location }) else { continue }
            let folder = places.first { $0.value.id == place.id }!.key
            let path = folder.isEmpty ? copy.path : folder + "/" + copy.path
            if unseen.contains(path) || damaged.contains(path) { continue }
            if hash(b.appendingPathComponent(path)) != file.hash { return "\(path) was offered as a good copy of \(file.path)" }
        }
        let singles = try records.singles()
        guard singles.disksCompared == 2 else { return nil }
        let listed = Set(singles.folders.flatMap { $0.files }.filter { $0.location == own.id }.map { $0.path })
        if !excused {
            for file in try records.files(in: own) where !actual.contains(file.hash!) && !listed.contains(file.path) {
                return "\(file.path) has no copy, but isn't listed"
            }
        }
        return nil
    }

    for _ in 0..<14 {
        let files = onB()
        let file = files.isEmpty ? nil : files[dice.roll(files.count)]
        switch dice.roll(13) {
        case 0:
            guard let file = file else { continue }
            story.append("delete \(file)")
            try fm.removeItem(at: b.appendingPathComponent(file)); unseen.insert(file); damaged.remove(file)
        case 1:
            guard let file = file else { continue }
            let new = (dice.roll(2) == 0 ? "" : "Music/") + "moved \(dice.roll(1000)).txt"
            if files.contains(new) { continue }
            story.append("rename \(file) to \(new)")
            try fm.moveItem(at: b.appendingPathComponent(file), to: b.appendingPathComponent(new))
            unseen.formUnion([file, new])
            if damaged.remove(file) != nil { damaged.insert(new) }
        case 2:
            guard let file = file else { continue }
            story.append("damage \(file)")
            damage(b.appendingPathComponent(file)); damaged.insert(file)
        case 3:
            guard let file = file else { continue }
            story.append("edit \(file)")
            write("edited \(dice.roll(100_000)) " + String(repeating: "y", count: 20 + dice.roll(50)), b.appendingPathComponent(file)); unseen.insert(file)
        case 4:
            let i = dice.roll(4), new = (dice.roll(2) == 0 ? "" : "Music/") + "\(i).txt"
            story.append("restore \(new)")
            write(texts[i], b.appendingPathComponent(new)); unseen.insert(new); damaged.remove(new)
        case 5, 6, 7, 8:
            let folder = dice.roll(2) == 0 ? "" : "Music", limit = dice.roll(2) == 0 ? dice.roll(4) : nil
            story.append("check \(folder.isEmpty ? "all" : folder)\(limit.map { ", stopping after \($0)" } ?? "")")
            if try !check(folder, stopAfter: limit) { return "a check failed: \(story)" }
        case 9:
            guard let place = places.values.sorted(by: { $0.id < $1.id }).first(where: { _ in dice.roll(2) == 0 }) else { continue }
            story.append("start over \(place.name)")
            try records.abandonCheck(of: place)
        case 10:
            story.append("accept and forget")
            for place in places.values.sorted(by: { $0.id < $1.id }) {
                for file in try records.files(in: place) where dice.roll(2) == 0 && (file.outcome == .missing || file.outcome == .edited) { try records.accept(file) }
            }
        case 11:
            guard let folder = places.keys.sorted().first(where: { _ in dice.roll(2) == 0 }) else { continue }
            story.append("stop checking \(folder.isEmpty ? "all" : folder)")
            try records.remove(places[folder]!); places[folder] = nil
        default:
            story.append("reopen")
            records = try Records(file: database)
        }
        if let problem = try complaint() { return "\(problem) after: \(story.joined(separator: "; "))" }
    }

    // Once everything has been checked, it has to be exactly right.
    for folder in ["", "Music"] {
        if let place = places[folder] { try records.abandonCheck(of: place) }
        let root = folder.isEmpty ? b : b.appendingPathComponent(folder)
        let place = try places[folder] ?? records.add(root, name: "B \(folder)")
        let report = engine(records, place, root).run()
        if report.ending != .finished { return "the last check didn't finish (\(report.ending)) after: \(story.joined(separator: "; "))" }
    }
    let actual = Set(onB().compactMap { hash(b.appendingPathComponent($0)) })
    let hurt = Set(try records.locations().filter { $0.id != own.id }.flatMap { try records.files(in: $0) }
        .filter { $0.outcome == .damaged }.compactMap { $0.seenHash })
    let listed = Set(try records.singles().folders.flatMap { $0.files }.filter { $0.location == own.id }.map { $0.path })
    for file in try records.files(in: own) {
        let hasCopy = actual.contains(file.hash!)
        // A file that counts as damaged isn't a copy of anything until it is accepted.
        if !hasCopy && !listed.contains(file.path) || hasCopy && listed.contains(file.path) && !hurt.contains(file.hash!) {
            return "\(file.path) \(hasCopy ? "has a copy, but is listed as having one only" : "has no copy, but isn't listed") at the end, after: \(story.joined(separator: "; "))"
        }
    }
    return nil
}

func randomUse(rounds: Range<Int>, scratch: URL, one: URL, two: URL) throws {
    print("Random use, compared with what is really there")
    var problems: [String] = []
    for seed in rounds {
        if let problem = try randomRound(seed, scratch: scratch, one: one, two: two) { problems.append("round \(seed): \(problem)") }
    }
    check(problems.isEmpty, "\(rounds.count) rounds, and it never says more than it knows", problems.prefix(3).joined(separator: "\n        ") + "\n        \(problems.count) in all")
}
