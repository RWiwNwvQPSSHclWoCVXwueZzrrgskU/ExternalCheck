import Foundation

/// Where a location stands, whichever checks it took to find out.
struct Summary: Equatable {
    var counts: [Outcome: Int] = [:]
    var files = 0
    var notYetRead = 0             // known only from a Copy Done list so far
    var oldestCheck: Date?         // every readable file has been checked since then
    var unfinished = false
    var unopened = 0               // folders or items that couldn't be opened the last time it looked
    var unopenedExample = ""
    var doubted = 0                // good before, but they have to be read again to be sure

    enum Mood { case none, good, notice, problem }
    struct Verdict: Equatable {
        let mood: Mood
        let title: String
        let detail: String
    }

    /// Everything has been read at least once since then, all at once or part by part.
    var checkedSince: Date? { notYetRead == 0 ? oldestCheck : nil }

    /// `months` is how often to check, or 0 for no reminders.
    func isDue(every months: Int, now: Date = Date()) -> Bool {
        guard months > 0, files > 0, let since = checkedSince,
              let due = Calendar.current.date(byAdding: .month, value: months, to: since) else { return false }
        return due <= now
    }

    /// The most serious problem comes first.
    static let order: [Outcome] = [.unreadable, .damaged, .missing, .differs, .unreliable, .edited]

    var verdict: Verdict {
        let found = Summary.order.filter { (counts[$0] ?? 0) > 0 }
        if let worst = found.first {
            let others = found.dropFirst().map { Summary.title(for: $0, count: counts[$0]!) + "." }
            let mild = worst == .edited || worst == .unreliable
            return Verdict(mood: mild ? .notice : .problem, title: Summary.title(for: worst, count: counts[worst]!),
                           detail: ([Summary.advice(for: worst)] + others).joined(separator: " "))
        }
        if unfinished {
            return Verdict(mood: .notice, title: "This check isn't finished", detail: "It carries on from where it was.")
        }
        if files == 0 { return Verdict(mood: .none, title: "Nothing recorded yet", detail: "The first check records every file.") }
        if notYetRead > 0 {
            return Verdict(mood: .none, title: "Not checked yet",
                           detail: "\(Summary.files(notYetRead)) known from Copy Done, waiting to be read.")
        }
        if doubted > 0 {
            return Verdict(mood: .notice, title: doubted == 1 ? "1 file needs checking again" : "\(doubted.formatted()) files need checking again",
                           detail: "Something has changed since they were last read. The next check reads them first.")
        }
        let blocked = counts[.notChecked] ?? 0
        if blocked > 0 {
            return Verdict(mood: .notice, title: "\(Summary.files(blocked)) couldn't be checked",
                           detail: "Every other recorded file is good.")
        }
        if unopened > 0 {
            return Verdict(mood: .notice, title: unopened == 1 ? "1 folder or item couldn't be opened"
                           : "\(unopened.formatted()) folders or items couldn't be opened",
                           detail: "Anything inside hasn't been checked, including in “\(unopenedExample)”. Every recorded file is good.")
        }
        if counts[.new] == files {
            return Verdict(mood: .good, title: files == 1 ? "1 file is recorded" : "All \(files.formatted()) files are recorded",
                           detail: "The next check will tell you if they are still good.")
        }
        return Verdict(mood: .good, title: files == 1 ? "Yes. The file is still good." : "Yes. All \(files.formatted()) files are still good.",
                       detail: checkedSince.map { "Every one has been read since \($0.formatted(date: .long, time: .omitted))." } ?? "")
    }

    static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }

    static func title(for outcome: Outcome, count: Int) -> String {
        let one = count == 1
        switch outcome {
        case .unreadable: return "\(files(count)) couldn't be read"
        case .damaged: return "\(files(count)) may be damaged"
        case .missing: return "\(files(count)) \(one ? "is" : "are") missing"
        case .differs: return "\(files(count)) \(one ? "doesn't" : "don't") match Copy Done's record"
        case .unreliable: return "\(files(count)) \(one ? "was" : "were") read wrongly once"
        case .edited: return "\(files(count)) \(one ? "was" : "were") probably edited"
        case .notChecked: return "\(files(count)) couldn't be checked"
        case .good: return "\(files(count)) still good"
        case .new: return "\(files(count)) recorded"
        case .moved: return "\(files(count)) moved"
        }
    }

    static func advice(for outcome: Outcome) -> String {
        switch outcome {
        case .unreadable: return "The drive had trouble reading them. Copy anything important off it now."
        case .damaged: return "The contents changed, but the date and size didn't. Compare with another copy if you have one."
        case .missing: return "They were here before, and the same contents aren't anywhere else in what is checked."
        case .differs: return "The contents changed some time after Copy Done saved its checksums. There is no telling whether that was an edit or damage."
        case .unreliable: return "They were right the second time. Check the cable, and keep an eye on this drive."
        case .edited: return "Both the contents and the date or size changed, as they do when you save a file. Accept the ones you meant to change."
        case .notChecked: return "They were changing during the check, macOS wouldn't let External Check read them, or they are only in the cloud. They will be tried first next time."
        case .good, .new, .moved: return ""
        }
    }
}

extension CheckReport {
    /// What to say if a check ended early, or left something out.
    var remark: String? {
        switch ending {
        case .finished:
            var parts: [String] = []
            if part && filesConfirmed < filesOnDrive {
                parts.append("The last check read \(filesRead.formatted()) of \(filesOnDrive.formatted()) files.")
            }
            if let moved = counts[.moved] { parts.append(moved == 1 ? "1 file had moved." : "\(moved.formatted()) files had moved.") }
            if leftForNextTime > 0 { parts.append("\(Summary.files(leftForNextTime)) changed during the check, so \(leftForNextTime == 1 ? "it was" : "they were") left for next time.") }
            if !foldersNotRead.isEmpty {
                let first = foldersNotRead.keys.sorted()[0]
                parts.append("\(foldersNotRead.count == 1 ? "1 folder or item" : "\(foldersNotRead.count.formatted()) folders or items") couldn't be opened, including \(first).")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        case .stopped: return nil
        case .driveGone: return "The drive was unplugged. Plug it back in, then click Continue."
        case .tooManyErrors: return "It stopped because the drive kept failing. Copy off anything important before you continue."
        case .failed(let reason): return "It stopped because of a problem: \(reason)"
        case .wrongDrive: return "A different drive is connected in its place, so the check stopped."
        case .notAvailable: return "The drive or folder isn't available."
        }
    }
}
