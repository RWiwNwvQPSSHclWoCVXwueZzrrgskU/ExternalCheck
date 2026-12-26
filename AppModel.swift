import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

/// A check that is running.
@MainActor
final class CheckJob: ObservableObject {
    let location: Location
    let control: CheckControl
    @Published var progress = CheckProgress(phase: .listing)
    @Published var isPaused = false
    @Published var isStopping = false
    @Published var ejectsWhenDone = false
    private var activity: NSObjectProtocol?

    init(location: Location, control: CheckControl) {
        self.location = location
        self.control = control
        keepAwake(true)
    }

    func togglePause() {
        isPaused.toggle()
        isPaused ? control.pause() : control.resume()
        keepAwake(!isPaused)
    }

    func stop() {
        isStopping = true
        control.stop()
    }

    func finished() { keepAwake(false) }

    /// Stops the Mac going to sleep by itself in the middle of a check.
    private func keepAwake(_ on: Bool) {
        if let old = activity { ProcessInfo.processInfo.endActivity(old) }
        activity = on ? ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                              reason: "Checking files") : nil
    }
}

/// What the main part of the window shows.
enum Page: Hashable {
    case drive(Int64)
    case singles
    case search
}

struct SearchResults {
    static let limit = 300
    var words = ""
    var files: [PlacedFile] = []
    var problem: String?           // why it couldn't look, which isn't the same as finding nothing
}

/// The files with one kind of problem. Only the first few hundred are shown.
struct ProblemList {
    static let limit = 300
    let count: Int
    let files: [FileRecord]
    let goodCopies: [Int64: PlacedFile]     // by file
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var drives: [Drive] = []
    @Published private(set) var connected: [ConnectedDrive] = []
    @Published private(set) var locations: [Location] = []
    @Published private(set) var summaries: [Int64: Summary] = [:]              // by location
    @Published private(set) var problems: [Int64: [Outcome: ProblemList]] = [:]
    @Published private(set) var reports: [Int64: CheckReport] = [:]            // this session's
    @Published private(set) var jobs: [Int64: CheckJob] = [:]
    @Published private(set) var preparing: Set<Int64> = []                     // drives being set up
    @Published private(set) var startProblem: String?
    @Published private(set) var results = SearchResults()
    @Published private(set) var singles: Singles?                              // nil until worked out
    @Published private(set) var singlesProblem: String?
    @Published private(set) var ejects = EjectQueue()
    @Published var page: Page? {
        didSet {
            if page != .search { lastPage = page }
            if page == .singles && oldValue != .singles { findSingles() }
        }
    }
    @Published var search = "" {
        didSet {
            guard search != oldValue else { return }
            if !words.isEmpty { page = .search } else if page == .search { page = pageToGoBackTo }
            findFiles()
        }
    }
    @Published private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled
    @Published var addsDrives = UserDefaults.standard.object(forKey: "addsDrives") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(addsDrives, forKey: "addsDrives")
            lookForDrives()
        }
    }

    private let records: Records?
    /// The records are used from here, except by checks, so the window never waits for them.
    private let work = DispatchQueue(label: "records", qos: .userInitiated)
    /// Everything you change goes through here, so that quitting can wait for it.
    private lazy var edits = Edits(queue: work)
    private var isQuitting = false
    private var exporting = UseCount()               // drives having a checksums file saved to them
    /// Drives deleted from the list while plugged in. They stay off it until they are plugged in again.
    private var dismissed: Set<String> = []
    private var timer: Timer?
    private var lastPage: Page?
    /// Looks through the records without making checks or the list wait.
    private let browsing = DispatchQueue(label: "browsing", qos: .userInitiated)
    private let browser: Records?
    /// Opening a drive can wait on a sleeping disk, or on macOS asking for permission.
    private let looking = DispatchQueue(label: "looking", qos: .utility)

    private init() {
        var opened: (Records, Records)?
        var problem: String?
        do {
            opened = (try Records(file: Records.standardFile), try Records(file: Records.standardFile))
        } catch {
            problem = error.localizedDescription
        }
        records = opened?.0
        browser = opened?.1
        startProblem = problem
    }

    func start() {
        guard timer == nil, records != nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in AppModel.shared.lookForDrives() }
            }
        }
        // Just before a drive goes, see what is on it and how full it is.
        _ = center.addObserver(forName: NSWorkspace.willUnmountNotification, object: nil, queue: nil) { note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL, let id = Volume.id(of: url),
                  let drive = Volume.connectedDrives().first(where: { $0.volumeID == id }) else { return }
            let top = DriveFiles.topLevel(of: url)
            Task { @MainActor in AppModel.shared.save(drive, top) }
        }
        // Now and then, so "last plugged in" is right even after a crash.
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.lookForDrives() }
        }
        lookForDrives()
    }

    // MARK: - The drive list

    var shownDrives: [Drive] {
        let words = self.words
        return drives.filter { drive in
            let texts = [drive.name, drive.note, drive.place] + drive.top.map { $0.name }
            return words.allSatisfy { word in texts.contains { $0.localizedCaseInsensitiveContains(word) } }
        }
    }

    private var words: [String] { search.split(separator: " ").map(String.init) }

    /// Where you were before searching, unless that drive has since been deleted.
    private var pageToGoBackTo: Page? {
        if case .drive(let id) = lastPage, !drives.contains(where: { $0.id == id }) { return drives.first.map { .drive($0.id) } }
        return lastPage ?? drives.first.map { .drive($0.id) }
    }

    var selectedDrive: Drive? {
        guard case .drive(let id) = page else { return nil }
        return drives.first { $0.id == id }
    }

    func drive(of volume: String) -> Drive? { drives.first { $0.volumeID == volume } }

    func drive(of file: PlacedFile) -> Drive? {
        locations.first { $0.id == file.location }?.volumeID.flatMap { drive(of: $0) }
    }

    /// Such as "Photos, in Holidays/2019".
    func whereabouts(of file: PlacedFile) -> String {
        guard let location = locations.first(where: { $0.id == file.location }) else { return "" }
        let path = location.pathOnVolume.isEmpty ? file.path : location.pathOnVolume + "/" + file.path
        let folder = (path as NSString).deletingLastPathComponent
        let drive = self.drive(of: file)?.name ?? location.name
        return folder.isEmpty ? drive : "\(drive), in \(folder)"
    }

    /// Plugged in, but not on the list.
    var unlisted: [ConnectedDrive] {
        connected.filter { drive in !drives.contains { $0.volumeID == drive.volumeID } }
    }

    func connection(of drive: Drive) -> ConnectedDrive? {
        guard let id = drive.volumeID else { return nil }
        return connected.first { $0.volumeID == id }
    }

    func locations(on drive: Drive) -> [Location] {
        guard let id = drive.volumeID else { return [] }
        return locations.filter { $0.volumeID == id }
    }

    /// Drives being checked, set up or written to.
    private var busy: Set<String> {
        var volumes = exporting.volumes
        for job in jobs.values { if let id = job.location.volumeID { volumes.insert(id) } }
        for drive in drives where preparing.contains(drive.id) { if let id = drive.volumeID { volumes.insert(id) } }
        return volumes
    }

    /// True, after saying so, if this drive or another on its disk is being ejected.
    private func isBeingEjected(_ volume: String?) -> Bool {
        guard let volume = volume, ejects.isEjecting(volume, in: connected) else { return false }
        tell("This drive is being ejected", "Plug it in again when that has finished.")
        return true
    }

    func isChecking(_ drive: Drive) -> Bool { locations(on: drive).contains { jobs[$0.id] != nil } }

    func isDue(_ location: Location) -> Bool { summaries[location.id]?.isDue(every: location.reminderMonths) ?? false }

    /// Sees what is plugged in, and notes the time for each drive on the list.
    func lookForDrives() {
        guard let records = records else { return }
        // Their free space was noted as they left, so don't go back to an older figure.
        let before = connected.map { drive -> ConnectedDrive in
            var drive = drive
            drive.free = nil
            return drive
        }
        let adds = addsDrives, dismissed = self.dismissed
        work.async {
            let now = Volume.connectedDrives()
            var problem: String?
            do {
                let known = try records.drives()
                func isKnown(_ drive: ConnectedDrive) -> Bool {
                    known.contains { $0.volumeID == drive.volumeID
                        || ($0.volumeID == nil && $0.name.lowercased() == drive.name.lowercased()) }
                }
                let left = before.filter { old in !now.contains { $0.volumeID == old.volumeID } }
                for drive in left where known.contains(where: { $0.volumeID == drive.volumeID }) {
                    try records.noteConnected(drive)
                }
                for drive in now where isKnown(drive) || (adds && !dismissed.contains(drive.volumeID)) {
                    try records.noteConnected(drive)
                }
                let onDisks = Dictionary(grouping: now.filter { $0.disk != nil }) { $0.disk! }
                try records.noteDisks(onDisks.values.map { $0.map { $0.volumeID } })
            } catch {
                problem = error.localizedDescription
            }
            let reason = problem
            DispatchQueue.main.async {
                let arrived = now.filter { new in !self.connected.contains { $0.volumeID == new.volumeID } }
                self.connected = now
                self.dismissed.formIntersection(now.map { $0.volumeID })
                self.ejects.forget(allBut: now)
                if let reason = reason { self.tell("The drive list couldn't be updated", reason) }
                self.refresh {
                    self.remind()
                    arrived.forEach { self.lookInside($0) }
                }
            }
        }
    }

    /// Lists what is at the top level of a drive. Not done every few minutes,
    /// because that would keep waking the drive up.
    func lookInside(_ drive: ConnectedDrive) {
        guard let url = drive.url, self.drive(of: drive.volumeID) != nil else { return }
        looking.async {
            guard let top = DriveFiles.topLevel(of: url), Volume.id(of: url) == drive.volumeID else { return }
            DispatchQueue.main.async { self.save(nil, top, of: drive.volumeID) }
        }
    }

    fileprivate func save(_ drive: ConnectedDrive?, _ top: [TopItem]?, of volume: String? = nil) {
        guard let volume = drive?.volumeID ?? volume, self.drive(of: volume) != nil else { return }
        change { records in
            guard try records.drives().contains(where: { $0.volumeID == volume }) else { return }   // just deleted
            if let drive = drive { try records.noteConnected(drive) }
            if let top = top { try records.setTop(top, ofVolume: volume) }
        }
    }

    /// Ejects a drive, and with it any others on the same disk. If one of them
    /// is busy, an automatic eject waits for it, and otherwise it says why not.
    func eject(_ drive: Drive, automatically: Bool = false) {
        guard let connected = connection(of: drive), let url = connected.url else { return }
        switch ejects.request(connected.volumeID, in: self.connected, busy: busy, automatically: automatically) {
        case .start:
            break
        case .wait, .alreadyEjecting:
            return
        case .blocked(let blockers):
            let names = blockers.map { "“\($0)”" }.joined(separator: " and ")
            return tell("“\(drive.name)” can't be ejected yet",
                        blockers == [drive.name] ? "External Check is still using it."
                        : "External Check is still using \(names), and everything on the same disk is ejected together.")
        }
        FileManager.default.unmountVolume(at: url, options: [.allPartitionsAndEjectDisk, .withoutUI]) { error in
            let reason = error?.localizedDescription
            DispatchQueue.main.async {
                self.ejects.finished(connected.volumeID)
                if let reason = reason {
                    self.tell("“\(drive.name)” couldn't be ejected", "\(reason) Close anything that is using the drive, then try again.")
                }
                self.lookForDrives()
            }
        }
    }

    func add(_ drive: ConnectedDrive) {
        dismissed.remove(drive.volumeID)
        change({ _ = try $0.noteConnected(drive) }) { self.lookInside(drive) }
    }

    func setPinned(_ isPinned: Bool, for drive: Drive) { change { try $0.setPinned(isPinned, for: drive) } }

    func addDrive(named name: String, note: String) { change { try $0.addDrive(named: name, note: note) } }

    func setNote(_ note: String, for drive: Drive) {
        if let index = drives.firstIndex(where: { $0.id == drive.id }) { drives[index].note = note }
        saveText("note \(drive.id)") { try $0.setNote(note, for: drive) }
    }

    func setPlace(_ place: String, for drive: Drive) {
        if let index = drives.firstIndex(where: { $0.id == drive.id }) { drives[index].place = place }
        saveText("place \(drive.id)") { try $0.setPlace(place, for: drive) }
    }

    private func saveText(_ key: String, _ what: @escaping (Records) throws -> Void) {
        guard let records = records else { return }
        edits.save(key, { try what(records) }) { problem in
            guard let reason = problem else { return }
            DispatchQueue.main.async { if !self.isQuitting { self.tell("That couldn't be saved", reason) } }
        }
    }

    /// Finishes saving before the app quits. A check needs no waiting for: it carries on next time.
    func quit() -> NSApplication.TerminateReply {
        guard !isQuitting else { return .terminateLater }
        guard edits.needsFinishing else { return .terminateNow }
        isQuitting = true
        edits.finish { reasons in
            DispatchQueue.main.async {
                let quits = reasons.isEmpty || !self.ask("Your last changes couldn't be saved",
                    reasons.joined(separator: " ") + " If you quit now, they will be lost.", yes: "Don't Quit", no: "Quit Anyway")
                if !quits { self.isQuitting = false }
                NSApp.reply(toApplicationShouldTerminate: quits)
            }
        }
        return .terminateLater
    }

    func delete(_ drive: Drive) {
        guard !isChecking(drive) else { return }
        let recorded = locations(on: drive).reduce(0) { $0 + (summaries[$1.id]?.files ?? 0) }
        var text = "Its note will be deleted"
        text += recorded > 0 ? ", along with the checksums of \(Summary.files(recorded))." : "."
        text += " Nothing on the drive itself changes. This can't be undone."
        guard ask("Delete “\(drive.name)” from the list?", text, yes: "Delete", destructive: true) else { return }
        if let id = drive.volumeID, connection(of: drive) != nil { dismissed.insert(id) }
        if page == .drive(drive.id) { page = nil }
        change { try $0.remove(drive) }
    }

    // MARK: - Checking

    /// Starts keeping checksums for a whole drive, or for one folder on it.
    func record(_ drive: Drive, folder: URL? = nil) {
        guard let records = records, let root = folder ?? connection(of: drive)?.url, !preparing.contains(drive.id) else { return }
        if folder != nil && Volume.id(of: root) != drive.volumeID {
            return tell("That folder isn't on “\(drive.name)”", "Choose a folder on this drive, or select the other drive first.")
        }
        if isBeingEjected(drive.volumeID) { return }
        preparing.insert(drive.id)
        work.async {
            do {
                let location = try records.add(root, name: folder == nil ? drive.name : root.lastPathComponent)
                let isNew = try records.summary(of: location).files == 0
                let lists = isNew ? ChecksumLists.find(for: root) : []
                DispatchQueue.main.async {
                    if !lists.isEmpty, self.ask("Use the checksums saved by Copy Done?",
                        "Found \(lists.map { $0.lastPathComponent }.joined(separator: ", ")). With \(lists.count == 1 ? "it" : "them"), the first check can tell you whether the files have changed since they were copied.",
                        yes: "Use Them", no: "Don't Use") {
                        self.load(lists, for: location, at: root, on: drive)
                    } else {
                        self.preparing.remove(drive.id)
                        self.refresh { self.check(location) }
                    }
                }
            } catch {
                let reason = error.localizedDescription
                DispatchQueue.main.async {
                    self.preparing.remove(drive.id)
                    self.tell("“\(drive.name)” couldn't be recorded", reason)
                }
            }
        }
    }

    private func load(_ lists: [URL], for location: Location, at root: URL, on drive: Drive) {
        guard let records = records else { return }
        work.async {
            var remarks: [String] = []
            do {
                let result = try ChecksumLists.load(lists, into: records, for: location, at: root)
                if result.disagreed > 0 { remarks.append("The lists disagreed about \(Summary.files(result.disagreed)), so the newest list was used.") }
                if result.skippedLines > 0 { remarks.append("\(result.skippedLines.formatted()) line(s) couldn't be read, so the files they were for count as new.") }
                if !result.unreadableLists.isEmpty { remarks.append("These lists couldn't be read: \(result.unreadableLists.joined(separator: ", ")).") }
            } catch {
                remarks = [error.localizedDescription]
            }
            let text = remarks.joined(separator: " ")
            DispatchQueue.main.async {
                self.preparing.remove(drive.id)
                if !text.isEmpty { self.tell("About the checksums from Copy Done", text) }
                self.refresh { self.check(location) }
            }
        }
    }

    func chooseFolder(on drive: Drive) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = connection(of: drive)?.url
        panel.message = "Choose a folder on “\(drive.name)” to check"
        panel.prompt = "Record"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Choosing the drive itself means all of it.
        record(drive, folder: url.path == connection(of: drive)?.url?.path ? nil : url)
    }

    /// Starts a check, or carries on with one that wasn't finished.
    func check(_ location: Location, part: Double? = nil) {
        guard let records = records, jobs[location.id] == nil else { return }
        // Two checks at once would only slow a drive down.
        guard !jobs.values.contains(where: { $0.location.volumeID == location.volumeID }) else {
            return tell("This drive is already being checked", "Start this one when the other check has finished.")
        }
        if isBeingEjected(location.volumeID) { return }
        guard let root = Volume.find(location) else {
            return tell("It isn't connected", "Plug in the drive, then try again. If it is plugged in, the folder may have been moved or renamed.")
        }
        askToNotify()
        let engine = CheckEngine(records: records, location: location, at: root)
        let job = CheckJob(location: location, control: engine.control)
        engine.onProgress = { [weak job] progress in
            DispatchQueue.main.async { job?.progress = progress }
        }
        jobs[location.id] = job
        reports[location.id] = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let report = engine.run(part: part)
            DispatchQueue.main.async { self.ended(job, report) }
        }
    }

    private func ended(_ job: CheckJob, _ report: CheckReport) {
        job.finished()
        jobs[job.location.id] = nil
        reports[job.location.id] = report
        refresh {
            if job.ejectsWhenDone, report.ending == .finished,
               let drive = self.drives.first(where: { $0.volumeID == job.location.volumeID }) { self.eject(drive, automatically: true) }
            self.ejectWaiting()
            if self.page == .singles { self.findSingles() }
            guard report.ending != .stopped else { return }
            NSSound(named: "Glass")?.play()
            if !NSApp.isActive {
                let verdict = self.summaries[job.location.id]?.verdict.title ?? ""
                let text = report.ending == .finished ? verdict : report.remark ?? verdict
                self.notify(self.title(of: job.location), text)
            }
        }
    }

    /// Tries again to eject drives that were waiting for something to finish.
    private func ejectWaiting() {
        for volume in ejects.waiting {
            if let drive = drive(of: volume) { eject(drive, automatically: true) }
        }
    }

    /// Gives up on an unfinished check and starts a new one.
    func startOver(_ location: Location) {
        change({ try $0.abandonCheck(of: location) }) { self.check(location) }
    }

    func setReminder(_ months: Int, for location: Location) { change { try $0.setReminder(months, for: location) } }

    func stopChecking(_ location: Location) {
        guard jobs[location.id] == nil else { return }
        let files = summaries[location.id]?.files ?? 0
        guard ask("Stop checking “\(title(of: location))”?",
                  "The checksums of \(Summary.files(files)) will be deleted from this Mac. The files themselves aren't touched. This can't be undone.",
                  yes: "Delete Checksums", destructive: true) else { return }
        change { try $0.remove(location) }
    }

    func saveChecksums(_ location: Location) {
        guard let records = records else { return }
        if isBeingEjected(location.volumeID) { return }
        guard let root = Volume.find(location) else { return tell("It isn't connected", "Plug in the drive, then try again.") }
        let volume = location.volumeID ?? ""
        exporting.begin(volume)
        work.async {
            defer {
                DispatchQueue.main.async {
                    self.exporting.end(volume)
                    self.ejectWaiting()
                }
            }
            do {
                let saved = try ChecksumLists.save(records, for: location, at: root)
                var text = "Checksums for \(Summary.files(saved.saved)) are in “\(saved.file.lastPathComponent)”, beside the files. Copy Done can check them too."
                if saved.awkwardNames > 0 { text += " \(Summary.files(saved.awkwardNames)) with a backslash or line break in the name had to be left out." }
                let message = text
                DispatchQueue.main.async { self.tell("Checksums saved", message) }
            } catch {
                let reason = error.localizedDescription
                DispatchQueue.main.async { self.tell("The checksums couldn't be saved", reason) }
            }
        }
    }

    // MARK: - Problems

    func accept(_ file: FileRecord, in location: Location) {
        guard jobs[location.id] == nil else { return }
        if file.outcome == .damaged || file.outcome == .differs {
            guard ask("Is this file really all right?",
                      "Open “\((file.path as NSString).lastPathComponent)” and look at it first. If you accept it, External Check will treat it as good as it is now.",
                      yes: "Accept") else { return }
        }
        change { try $0.accept(file) }
    }

    func acceptAll(_ outcome: Outcome, in location: Location) {
        guard jobs[location.id] == nil else { return }
        let count = summaries[location.id]?.counts[outcome] ?? 0
        let isMissing = outcome == .missing
        guard ask(isMissing ? "Forget \(Summary.files(count))?" : "Accept \(Summary.files(count))?",
                  isMissing ? "External Check will no longer expect to find them." : "They will be treated as good as they are now.",
                  yes: isMissing ? "Forget" : "Accept") else { return }
        guard let records = records else { return }
        var left = 0
        edits.save(nil, {
            try records.transaction {
                for file in try records.files(in: location, outcome) where try !records.accept(file) { left += 1 }
            }
        }) { reason in
            let left = left
            DispatchQueue.main.async {
                if let reason = reason, !self.isQuitting { self.tell("That couldn't be saved", reason) }
                self.refresh {
                    if reason == nil && left > 0 {
                        self.tell("\(Summary.files(left)) \(left == 1 ? "was" : "were") left as \(left == 1 ? "it was" : "they were")",
                                  "There is no telling how \(left == 1 ? "it is" : "they are") now, because the last try at reading failed or something has changed since. Check again first.")
                    }
                }
            }
        }
    }

    func showInFinder(_ file: FileRecord, in location: Location) {
        guard let root = Volume.find(location) else { return tell("It isn't connected", "Plug in the drive, then try again.") }
        NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(file.path)])
    }

    func showInFinder(_ file: PlacedFile) {
        guard let location = locations.first(where: { $0.id == file.location }) else { return }
        guard let root = Volume.find(location) else { return tell("It isn't connected", "Plug in the drive, then try again.") }
        NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(file.path)])
    }

    // MARK: - Across drives

    /// Top-level items with the words being searched for, on drives whose files aren't recorded.
    var foundAtTop: [(drive: Drive, item: TopItem)] {
        let words = self.words
        return drives.filter { locations(on: $0).isEmpty }.flatMap { drive in
            drive.top.filter { item in words.allSatisfy { item.name.localizedCaseInsensitiveContains($0) } }.map { (drive, $0) }
        }
    }

    private func findFiles() {
        let text = search, words = self.words
        guard let browser = browser, !words.isEmpty else { results = SearchResults(); return }
        // Wait for a pause in the typing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard self.search == text else { return }
            self.browsing.async {
                var found = SearchResults(words: text)
                do {
                    found.files = try browser.search(words, limit: SearchResults.limit)
                } catch {
                    found.problem = error.localizedDescription
                }
                let results = found
                DispatchQueue.main.async {
                    if self.search == text { self.results = results }
                }
            }
        }
    }

    func findSingles() {
        guard let browser = browser else { return }
        singles = nil
        singlesProblem = nil
        browsing.async {
            do {
                let found = try browser.singles()
                DispatchQueue.main.async { self.singles = found }
            } catch {
                let reason = error.localizedDescription
                DispatchQueue.main.async {
                    self.singles = Singles()
                    self.singlesProblem = reason
                }
            }
        }
    }

    // MARK: - Helpers

    /// "Photos", or "Photos, Holidays/2019" for a folder on it.
    func title(of location: Location) -> String {
        let drive = drives.first { $0.volumeID == location.volumeID }?.name ?? location.name
        return location.pathOnVolume.isEmpty ? drive : "\(drive), \(location.pathOnVolume)"
    }

    private func change(_ what: @escaping (Records) throws -> Void, then: (() -> Void)? = nil) {
        guard let records = records else { return }
        edits.save(nil, { try what(records) }) { reason in
            DispatchQueue.main.async {
                if let reason = reason, !self.isQuitting { self.tell("That couldn't be saved", reason) }
                self.refresh(then: reason == nil ? then : nil)
            }
        }
    }

    private func refresh(then: (() -> Void)? = nil) {
        guard let records = records else { return }
        work.async {
            do {
                let drives = try records.drives(), locations = try records.locations()
                var summaries: [Int64: Summary] = [:]
                var problems: [Int64: [Outcome: ProblemList]] = [:]
                for location in locations {
                    let summary = try records.summary(of: location)
                    summaries[location.id] = summary
                    for outcome in Summary.order + [.notChecked] where (summary.counts[outcome] ?? 0) > 0 {
                        let files = try records.files(in: location, outcome, limit: ProblemList.limit)
                        var copies: [Int64: PlacedFile] = [:]
                        if [.damaged, .missing, .unreadable, .differs].contains(outcome) {
                            for file in files { copies[file.id] = try records.goodCopy(of: file) }
                        }
                        problems[location.id, default: [:]][outcome] =
                            ProblemList(count: summary.counts[outcome]!, files: files, goodCopies: copies)
                    }
                }
                let found = (summaries, problems)
                DispatchQueue.main.async {
                    self.drives = drives
                    self.locations = locations
                    self.summaries = found.0
                    self.problems = found.1
                    if self.page == nil, let first = drives.first { self.page = .drive(first.id) }
                    then?()
                }
            } catch {
                let reason = error.localizedDescription
                DispatchQueue.main.async { self.tell("The records couldn't be read", reason) }
            }
        }
    }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            tell("That couldn't be changed", "\(error.localizedDescription) Make sure External Check is in your Applications folder. You can also add it in System Settings, General, Login Items.")
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    private func askToNotify() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(_ title: String, _ text: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Mentions each location that is due, at most once a week.
    private func remind() {
        var reminded = UserDefaults.standard.dictionary(forKey: "reminded") as? [String: Date] ?? [:]
        let weekAgo = Date().addingTimeInterval(-7 * 24 * 3600)
        for location in locations where isDue(location) && jobs[location.id] == nil {
            if let last = reminded["\(location.id)"], last > weekAgo { continue }
            let here = connected.contains { $0.volumeID == location.volumeID }
            notify("\(title(of: location)) is due for a check",
                   here ? "It's plugged in now, so this is a good time." : "Plug it in when you can.")
            reminded["\(location.id)"] = Date()
        }
        UserDefaults.standard.set(reminded, forKey: "reminded")
    }

    private func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    private func ask(_ title: String, _ text: String, yes: String, no: String = "Cancel", destructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        let button = alert.addButton(withTitle: yes)
        alert.addButton(withTitle: no)
        if destructive {
            button.hasDestructiveAction = true
            button.keyEquivalent = ""       // so Return doesn't delete anything
        }
        return alert.runModal() == .alertFirstButtonReturn
    }
}
