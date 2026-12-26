import AppKit
import SwiftUI

/// Something a view remembers while it is on screen. This does the job of @State,
/// which newer versions of SwiftUI can't build without the full Xcode.
@MainActor
final class Remembered<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @StateObject private var isAdding = Remembered(false)

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 380)
        } detail: {
            if model.page == .search {
                SearchView(model: model)
            } else if model.page == .singles {
                SinglesView(model: model)
            } else if let drive = model.selectedDrive {
                DriveView(model: model, drive: drive)
                    .id(drive.id)          // so the note shown is always this drive's
            } else {
                emptyState
            }
        }
        .frame(minWidth: 880, minHeight: 520)
        .sheet(isPresented: $isAdding.value) { AddDriveView(model: model).withoutWritingTools() }
        .withoutWritingTools()
    }

    private var sidebar: some View {
        List(selection: $model.page) {
            if !pinned.isEmpty {
                Section("Pinned") { rows(pinned) }
            }
            Section(pinned.isEmpty ? "Drives" : "Other drives") {
                rows(model.shownDrives.filter { !$0.isPinned })
                if model.shownDrives.isEmpty && !model.search.isEmpty {
                    Text("No drive has those words").foregroundColor(.secondary)
                }
            }
            Section("Across all drives") {
                Label("Only One Copy", systemImage: "doc").tag(Page.singles)
                if model.page == .search { Label("Search Results", systemImage: "magnifyingglass").tag(Page.search) }
            }
            if !model.unlisted.isEmpty {
                Section("Plugged in, not on the list") {
                    ForEach(model.unlisted, id: \.volumeID) { drive in
                        HStack {
                            Text(drive.name).lineLimit(1)
                            Spacer()
                            Button("Add") { model.add(drive) }
                        }
                    }
                }
            }
        }
        .searchable(text: $model.search, placement: .sidebar, prompt: "Search drives and files")
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                if !model.opensAtLogin {
                    LoginToggle(model: model)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .padding(.horizontal, 14)
                }
                Button {
                    isAdding.value = true
                } label: {
                    Label("Add a Drive by Name…", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                .help("For a drive you can't plug in now")
            }
            .background(.bar)
        }
    }

    private var pinned: [Drive] { model.shownDrives.filter { $0.isPinned } }

    private func rows(_ drives: [Drive]) -> some View {
        ForEach(drives, id: \.id) { drive in
            DriveRow(model: model, drive: drive)
                .tag(Page.drive(drive.id))
                .contextMenu {
                    Button(drive.isPinned ? "Unpin" : "Pin to Top") { model.setPinned(!drive.isPinned, for: drive) }
                    if model.connection(of: drive) != nil {
                        Button("Eject") { model.eject(drive) }.disabled(model.isChecking(drive))
                    }
                }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: model.startProblem == nil ? "externaldrive" : "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text(model.startProblem != nil ? "External Check can't open its records"
                 : model.drives.isEmpty ? "No drives yet" : "Choose a drive")
                .font(.title3.weight(.semibold))
            Text(model.startProblem ?? (model.drives.isEmpty
                 ? "Plug in an external drive and it will appear in the list.\nIt stays there after you unplug it."
                 : "They are listed on the left."))
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

struct DriveRow: View {
    @ObservedObject var model: AppModel
    let drive: Drive

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isConnected ? "externaldrive.fill" : "externaldrive")
                .foregroundColor(isSelected ? .primary : isConnected ? .accentColor : .secondary)   // blue can't be seen on blue
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(drive.name).lineLimit(1)
                Text(firstLine.isEmpty ? drive.whenConnected(isConnected) : firstLine)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            badge
        }
        .padding(.vertical, 3)
    }

    private var isConnected: Bool { model.connection(of: drive) != nil }
    private var isSelected: Bool { model.page == .drive(drive.id) }

    private var firstLine: String {
        drive.note.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
    }

    @ViewBuilder private var badge: some View {
        let places = model.locations(on: drive)
        if model.isChecking(drive) {
            ProgressView().controlSize(.small)
        } else if places.contains(where: { model.summaries[$0.id]?.verdict.mood == .problem }) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange).help("Has problems")
        } else if places.contains(where: { model.isDue($0) }) {
            Image(systemName: "clock.badge.exclamationmark").foregroundColor(.orange).help("Due for a check")
        } else if !places.isEmpty && places.allSatisfy({ model.summaries[$0.id]?.verdict.mood == .good }) {
            Image(systemName: "checkmark.circle.fill").foregroundColor(.green).help("Good when last checked")
        }
    }
}

extension Drive {
    func whenConnected(_ isConnected: Bool) -> String {
        if isConnected { return "Plugged in now" }
        guard let date = lastConnected else { return "Not plugged in since it was added" }
        return "Last plugged in \(date.formatted(date: .abbreviated, time: .omitted))"
    }
}

/// For a drive that can't be plugged in now.
struct AddDriveView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var name = Remembered("")
    @StateObject private var note = Remembered("")

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a drive by name").font(.title3.weight(.semibold))
            Text("Drives you plug in are added by themselves. If you use this drive's exact name, the two become one when you plug it in.")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Name", text: $name.value)
            TextField("What's on it, or where you keep it", text: $note.value)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    model.addDrive(named: tidyName, note: note.value)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(tidyName.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 420)
    }

    private var tidyName: String { name.value.trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct DriveView: View {
    @ObservedObject var model: AppModel
    let drive: Drive
    @StateObject private var note: Remembered<String>
    @StateObject private var place: Remembered<String>
    @StateObject private var showsAll = Remembered(false)

    init(model: AppModel, drive: Drive) {
        self.model = model
        self.drive = drive
        _note = StateObject(wrappedValue: Remembered(drive.note))
        _place = StateObject(wrappedValue: Remembered(drive.place))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                noteCard
                if !drive.top.isEmpty || isConnected { topCard }
                if places.isEmpty {
                    startCard
                } else {
                    ForEach(places, id: \.id) { LocationCard(model: model, location: $0, isConnected: isConnected) }
                    Button {
                        model.chooseFolder(on: drive)
                    } label: {
                        Label("Check a Folder Separately…", systemImage: "folder.badge.plus")
                    }
                    .disabled(!isConnected || isPreparing)
                }
            }
            .padding(20)
        }
        .background(Color(NSColor.underPageBackgroundColor))
    }

    private var isConnected: Bool { model.connection(of: drive) != nil }
    private var isPreparing: Bool { model.preparing.contains(drive.id) }
    private var places: [Location] { model.locations(on: drive) }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: isConnected ? "externaldrive.fill" : "externaldrive")
                .font(.system(size: 24))
                .foregroundColor(isConnected ? .accentColor : .secondary)
                .frame(width: 48, height: 48)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(isConnected ? 0.15 : 0.06)))
            VStack(alignment: .leading, spacing: 3) {
                Text(drive.name).font(.title2.weight(.semibold)).lineLimit(1).textSelection(.enabled)
                Text(facts).font(.callout).foregroundColor(.secondary)
                if let size = drive.capacity, let free = drive.free, size > 0 {
                    ProgressView(value: min(1, max(0, Double(size - free) / Double(size))))
                        .frame(maxWidth: 260)
                        .help(isConnected ? "How full it is" : "How full it was when last plugged in")
                }
            }
            Spacer()
            Button {
                model.setPinned(!drive.isPinned, for: drive)
            } label: {
                Label(drive.isPinned ? "Unpin" : "Pin", systemImage: drive.isPinned ? "pin.slash" : "pin")
            }
            .help(drive.isPinned ? "Puts it back with the other drives" : "Keeps it at the top of the list")
            if isConnected {
                Button {
                    model.eject(drive)
                } label: {
                    Label("Eject", systemImage: "eject")
                }
                .disabled(model.isChecking(drive) || isPreparing || isEjecting)
            }
            Button(role: .destructive) {
                model.delete(drive)
            } label: {
                Label("Delete…", systemImage: "trash")
            }
            .disabled(model.isChecking(drive) || isPreparing)
            .help("Takes this drive off the list, if you no longer use it")
        }
    }

    private var facts: String {
        var parts = [drive.whenConnected(isConnected)]
        if let size = drive.capacity {
            let total = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            if let free = drive.free {
                parts.append("\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free of \(total)")
            } else {
                parts.append(total)
            }
        }
        return parts.joined(separator: " · ")
    }

    private var isEjecting: Bool { drive.volumeID.map { model.ejects.isEjecting($0, in: model.connected) } ?? false }

    /// What you would see on opening the drive.
    private var topCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Main files and folders").font(.headline)
            if drive.top.isEmpty {
                Text("Nothing to show. The drive may be empty, or macOS may not have let External Check open it. You can allow that in System Settings, Privacy & Security, Files & Folders.")
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12, alignment: .leading)],
                          alignment: .leading, spacing: 7) {
                    ForEach(showsAll.value ? drive.top : Array(drive.top.prefix(24)), id: \.name) { item in
                        Label {
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                        } icon: {
                            Image(systemName: item.isFolder ? "folder.fill" : "doc")
                                .foregroundColor(item.isFolder ? .accentColor : .secondary)
                        }
                        .help(item.name)
                    }
                }
                if drive.top.count > 24 {
                    Button(showsAll.value ? "Show Fewer" : "Show All \(drive.top.count)") { showsAll.value.toggle() }
                        .controlSize(.small)
                }
                Text(isConnected ? "Updated when the drive is plugged in and ejected." : "As it was when last plugged in.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card(cornerRadius: 12)
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What's on it").font(.headline)
            TextEditor(text: $note.value)
                .font(.body)
                .scrollContentBackground(.hidden)
                .withoutWritingTools()
                .frame(height: 96)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                .onChange(of: note.value) { text in model.setNote(text, for: drive) }
            HStack(spacing: 10) {
                Text("Where it's kept").font(.headline)
                TextField("Such as desk drawer", text: $place.value)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: place.value) { text in model.setPlace(text, for: drive) }
            }
            .padding(.top, 6)
            Text("Saved as you type. You can read this when the drive isn't plugged in.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(16)
        .card(cornerRadius: 12)
    }

    private var startCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Its files aren't being checked").font(.headline)
            Text("Record the files once, and from then on External Check can tell you if any are damaged or missing. It reads everything on the drive, so a large one can take hours. You can pause it or unplug the drive, and carry on later.")
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Record the Whole Drive") { model.record(drive) }
                    .buttonStyle(.borderedProminent)
                Button("Record One Folder…") { model.chooseFolder(on: drive) }
                if isPreparing { ProgressView().controlSize(.small) }
                if !isConnected { Text("Plug it in first").font(.callout).foregroundColor(.secondary) }
            }
            .controlSize(.large)
            .disabled(!isConnected || isPreparing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card(cornerRadius: 12)
    }
}

/// One thing that is checked: a whole drive, or a folder on it.
struct LocationCard: View {
    @ObservedObject var model: AppModel
    let location: Location
    let isConnected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(location.pathOnVolume.isEmpty ? "The whole drive" : location.pathOnVolume)
                    .font(.headline)
                    .lineLimit(1).truncationMode(.middle)
                if model.isDue(location) && job == nil {
                    Text("Due for a check")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.orange.opacity(0.2)))
                }
                Spacer()
                options
            }
            if let job = job {
                ProgressSection(job: job)
            } else {
                result
                buttons
                ForEach(shownProblems, id: \.self) { outcome in
                    if let list = model.problems[location.id]?[outcome] {
                        ProblemGroup(model: model, location: location, outcome: outcome, list: list, isConnected: isConnected)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card(cornerRadius: 12)
    }

    private var job: CheckJob? { model.jobs[location.id] }
    private var summary: Summary { model.summaries[location.id] ?? Summary() }

    private var shownProblems: [Outcome] {
        let lists = model.problems[location.id] ?? [:]
        return (Summary.order + [.notChecked]).filter { lists[$0] != nil }
    }

    private var result: some View {
        let verdict = summary.verdict
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: verdict.mood.symbol)
                .font(.system(size: 26))
                .foregroundColor(verdict.mood.color)
            VStack(alignment: .leading, spacing: 3) {
                Text(verdict.title).font(.title3.weight(.semibold))
                Text(verdict.detail).font(.callout).foregroundColor(.secondary)
                if let remark = model.reports[location.id]?.remark {
                    Text(remark).font(.callout).padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            if summary.unfinished {
                Button("Continue") { model.check(location) }.buttonStyle(.borderedProminent)
                Button("Start Over") { model.startOver(location) }
            } else {
                Button("Check Now") { model.check(location) }.buttonStyle(.borderedProminent)
                Button("Check a Tenth") { model.check(location, part: 0.1) }
                    .help("Reads about a tenth of the data, starting with the files that have waited longest. Ten of these cover everything, if the files stay the same.")
            }
            if !isConnected { Text("Plug it in to check it").font(.callout).foregroundColor(.secondary) }
        }
        .disabled(!isConnected)
    }

    private var options: some View {
        Menu {
            Picker("Remind Me", selection: Binding(get: { location.reminderMonths },
                                                   set: { model.setReminder($0, for: location) })) {
                Text("Every 3 months").tag(3)
                Text("Every 6 months").tag(6)
                Text("Every 12 months").tag(12)
                Text("Never").tag(0)
            }
            Button("Save Checksums to the Drive") { model.saveChecksums(location) }
                .disabled(!isConnected)
            Divider()
            Button("Stop Checking This…") { model.stopChecking(location) }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(job != nil)
    }
}

extension Summary.Mood {
    var symbol: String {
        switch self {
        case .none: return "circle.dashed"
        case .good: return "checkmark.seal.fill"
        case .notice: return "info.circle.fill"
        case .problem: return "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .none: return .secondary
        case .good: return .green
        case .notice: return .blue
        case .problem: return .orange
        }
    }
}

struct ProgressSection: View {
    @ObservedObject var job: CheckJob

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.title3.weight(.semibold))
            if job.progress.phase == .listing {
                ProgressView().progressViewStyle(.linear)
            } else {
                ProgressView(value: job.progress.fraction)
            }
            Text(detail)
                .font(.callout.monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1).truncationMode(.middle)
            HStack {
                Button(job.isPaused ? "Resume" : "Pause") { job.togglePause() }
                Button("Stop") { job.stop() }
                    .help("You can continue from here later")
                if job.isPaused {
                    Text("You can eject the drive in Finder while this is paused")
                        .font(.callout)
                        .foregroundColor(.secondary)
                } else {
                    Toggle("Eject when finished", isOn: $job.ejectsWhenDone)
                }
            }
            .disabled(job.isStopping)
            .padding(.top, 4)
        }
    }

    private var title: String {
        if job.isStopping { return "Stopping…" }
        if job.isPaused { return "Paused" }
        return job.progress.phase == .listing ? "Looking at what's there" : "Reading every file"
    }

    private var detail: String {
        let progress = job.progress
        if progress.phase == .listing { return "\(Summary.files(progress.filesFound)) found so far" }
        var parts = ["\(Int(progress.fraction * 100))%", "\(Summary.files(progress.filesRead)) read"]
        if !job.isPaused {
            if let speed = progress.bytesPerSecond {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + " a second")
            }
            if let seconds = progress.secondsLeft { parts.append(timeLeft(seconds)) }
        }
        parts.append(progress.currentName)
        return parts.joined(separator: " · ")
    }

    private func timeLeft(_ seconds: Double) -> String {
        if seconds < 60 { return "less than a minute left" }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = seconds >= 3600 ? [.day, .hour, .minute] : [.minute]
        formatter.maximumUnitCount = 2
        return "about \(formatter.string(from: seconds) ?? "") left"
    }
}

/// The files with one kind of problem, and what can be done about them.
struct ProblemGroup: View {
    @ObservedObject var model: AppModel
    let location: Location
    let outcome: Outcome
    let list: ProblemList
    let isConnected: Bool
    @StateObject private var isOpen = Remembered(false)

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen.value) {
            VStack(alignment: .leading, spacing: 10) {
                Text(Summary.advice(for: outcome))
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(list.files, id: \.id) { row($0) }
                    }
                    .padding(10)
                }
                .frame(height: min(260, CGFloat(list.files.count) * 48 + 24))
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                HStack {
                    if list.count > list.files.count {
                        Text("Showing the first \(list.files.count.formatted()) of \(list.count.formatted())")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if outcome == .edited || outcome == .missing {
                        Button(outcome == .missing ? "Forget All…" : "Accept All…") { model.acceptAll(outcome, in: location) }
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            Text(Summary.title(for: outcome, count: list.count)).font(.body.weight(.medium))
        }
    }

    private func describe(_ copy: PlacedFile) -> String {
        let name = (copy.path as NSString).lastPathComponent
        let date = copy.checked.map { ", checked \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
        return (copy.isOnSameDisk ? "Another copy, but on the same disk: " : "Good copy on ") + "\(model.whereabouts(of: copy)): \(name)\(date)"
    }

    private func row(_ file: FileRecord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(file.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(file.path)
                if let detail = file.failedTry.map({ "Couldn't be read the last time: \($0)" })
                    ?? (file.isDoubted ? "Something has changed since. Check again first." : file.detail) {
                    Text(detail).font(.caption).foregroundColor(.secondary).lineLimit(1).help(detail)
                }
                if let copy = list.goodCopies[file.id] {
                    let text = describe(copy)
                    Text(text).font(.caption).foregroundColor(copy.isOnSameDisk ? .secondary : .green)
                        .lineLimit(1).truncationMode(.middle).help(text)
                }
            }
            Spacer(minLength: 8)
            if outcome != .missing {
                Button("Show in Finder") { model.showInFinder(file, in: location) }.disabled(!isConnected)
            }
            switch file.failedTry == nil && !file.isDoubted ? outcome : .notChecked {        // nothing to accept until it's been read again
            case .missing: Button("Forget") { model.accept(file, in: location) }
            case .edited: Button("Accept") { model.accept(file, in: location) }
            case .damaged, .differs: Button("Accept…") { model.accept(file, in: location) }
            default: EmptyView()
            }
        }
        .controlSize(.small)
    }
}

/// Files found by the search box, on any drive that has been recorded.
struct SearchView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let top = model.foundAtTop, files = model.results.files
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text("Files with “\(model.search)”").font(.title2.weight(.semibold))
                Text(summary(files.count, top.count))
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(top.indices, id: \.self) { index in
                    FoundRow(model: model, name: top[index].item.name, isFolder: top[index].item.isFolder,
                             place: "\(top[index].drive.name), at the top level", drive: top[index].drive, file: nil)
                }
                ForEach(files.indices, id: \.self) { index in
                    FoundRow(model: model, name: (files[index].path as NSString).lastPathComponent, isFolder: false,
                             place: model.whereabouts(of: files[index]), drive: model.drive(of: files[index]), file: files[index])
                }
            }
            .padding(20)
        }
        .background(Color(NSColor.underPageBackgroundColor))
    }

    private func summary(_ files: Int, _ top: Int) -> String {
        if model.results.words != model.search { return "Looking…" }
        if let problem = model.results.problem { return "The files couldn't be searched. \(problem)" }
        var text = files + top == 0 ? "Nothing found." : files >= SearchResults.limit ? "Showing the first \(SearchResults.limit). Add a word to narrow it down." : "\(files + top) found."
        if model.drives.contains(where: { model.locations(on: $0).isEmpty }) {
            text += " For drives that haven't been recorded, only the main files and folders are searched."
        }
        return text
    }
}

struct FoundRow: View {
    @ObservedObject var model: AppModel
    let name: String
    let isFolder: Bool
    let place: String
    let drive: Drive?
    let file: PlacedFile?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isFolder ? "folder.fill" : "doc")
                .foregroundColor(isFolder ? .accentColor : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(name)
                Text(details).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle).help(details)
            }
            Spacer(minLength: 8)
            if let file = file, let drive = drive, model.connection(of: drive) != nil {
                Button("Show in Finder") { model.showInFinder(file) }
            }
            if let drive = drive {
                Button("Show Drive") { model.page = .drive(drive.id) }
            }
        }
        .controlSize(.small)
    }

    private var details: String {
        var parts = [place]
        if let size = file?.size { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        if let drive = drive, !drive.place.isEmpty, model.connection(of: drive) == nil { parts.append("kept: \(drive.place)") }
        return parts.joined(separator: " · ")
    }
}

/// What would be lost if one drive failed.
struct SinglesView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Files with only one copy").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Compare Again") { model.findSingles() }.disabled(model.singles == nil)
                }
                Text("These are on one of your disks and no other, whatever they are called. If that disk failed, they could be lost. External Check only knows about drives it has recorded, so copies on your Mac or in the cloud aren't counted. Empty and hidden files are left out.")
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let problem = model.singlesProblem {
                    Label("The drives couldn't be compared. \(problem)", systemImage: "exclamationmark.triangle.fill")
                        .fixedSize(horizontal: false, vertical: true)
                } else if let singles = model.singles {
                    if !partly(singles).isEmpty {
                        Label("Only some folders are recorded on: \(partly(singles).joined(separator: ", ")). Anything else on \(partly(singles).count == 1 ? "it" : "them") isn't compared.", systemImage: "info.circle.fill")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if singles.notCompared > 0 {
                        Label("\(Summary.files(singles.notCompared)) couldn't be compared, because they are missing or damaged, or have to be read again to be sure. They may have no other copy.", systemImage: "exclamationmark.triangle.fill")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !incomplete(singles).isEmpty {
                        Label("Not everything is recorded yet on: \(incomplete(singles).joined(separator: ", "))", systemImage: "info.circle.fill")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !notRecorded.isEmpty {
                        Label("Not compared, because they haven't been recorded: \(notRecorded.joined(separator: ", "))", systemImage: "info.circle.fill")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if singles.disksCompared < 2 {
                        Text(singles.volumesCompared.count < 2
                             ? "Record at least two drives, and this will show you what is only on one of them."
                             : "These drives are all on the same disk, so they would be lost together. Record a drive on another disk to compare.")
                            .font(.headline)
                    } else if singles.everythingIsCopied {
                        Label("Every recorded file has a copy on another drive", systemImage: "checkmark.seal.fill").font(.headline)
                    } else if singles.folders.isEmpty {
                        Label("Every file that could be compared has a copy on another drive", systemImage: "info.circle.fill").font(.headline)
                    } else {
                        ForEach(volumes(singles), id: \.self) { volume in
                            SinglesCard(model: model, volume: volume, folders: singles.folders.filter { $0.volume == volume })
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Comparing your drives…").foregroundColor(.secondary)
                    }
                }
            }
            .padding(20)
        }
        .background(Color(NSColor.underPageBackgroundColor))
    }

    private func partly(_ singles: Singles) -> [String] {
        singles.foldersOnly.compactMap { model.drive(of: $0)?.name }.sorted()
    }

    private func incomplete(_ singles: Singles) -> [String] {
        singles.incomplete.compactMap { model.drive(of: $0)?.name }.sorted()
    }

    private var notRecorded: [String] {
        guard let compared = model.singles?.volumesCompared else { return [] }
        return model.drives.filter { drive in !compared.contains { $0 == drive.volumeID } }.map { $0.name }
    }

    private func volumes(_ singles: Singles) -> [String] {
        var seen: [String] = []
        for folder in singles.folders where !seen.contains(folder.volume) { seen.append(folder.volume) }
        return seen
    }
}

struct SinglesCard: View {
    @ObservedObject var model: AppModel
    let volume: String
    let folders: [SingleFolder]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.drive(of: volume)?.name ?? "A drive no longer on the list").font(.headline)
            Text(SinglesCard.amount(folders.reduce(0) { $0 + $1.count }, folders.reduce(0) { $0 + $1.bytes }))
                .font(.callout)
                .foregroundColor(.secondary)
            ForEach(folders, id: \.name) { SinglesFolder(model: model, folder: $0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card(cornerRadius: 12)
    }

    static func amount(_ files: Int, _ bytes: Int64) -> String {
        "\(Summary.files(files)), \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }
}

struct SinglesFolder: View {
    @ObservedObject var model: AppModel
    let folder: SingleFolder
    @StateObject private var isOpen = Remembered(false)

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen.value) {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(folder.files.indices, id: \.self) { index in
                    FoundRow(model: model, name: (folder.files[index].path as NSString).lastPathComponent, isFolder: false,
                             place: model.whereabouts(of: folder.files[index]), drive: nil, file: folder.files[index])
                }
                if folder.count > folder.files.count {
                    Text("These are the largest \(folder.files.count) of \(folder.count.formatted())")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(10)
        } label: {
            HStack {
                Label(folder.name.isEmpty ? "Not in a folder" : folder.name, systemImage: folder.name.isEmpty ? "doc" : "folder.fill")
                    .lineLimit(1)
                Spacer()
                Text(SinglesCard.amount(folder.count, folder.bytes)).font(.callout).foregroundColor(.secondary)
            }
        }
    }
}

extension View {
    /// Keeps the floating "Write with Siri" button away from short notes.
    @ViewBuilder func withoutWritingTools() -> some View {
        if #available(macOS 15.0, *) {
            writingToolsBehavior(.disabled)
        } else {
            self
        }
    }

    /// A raised panel that looks right in light and dark mode.
    func card(cornerRadius: CGFloat) -> some View {
        background(RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Color(NSColor.controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius)
                        .stroke(Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
    }
}
