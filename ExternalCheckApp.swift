import AppKit
import CoreServices
import SwiftUI

@main
struct ExternalCheckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("External Check", id: "main") {
            ContentView(model: model)
        }
        .defaultSize(width: 960, height: 660)

        MenuBarExtra("External Check", systemImage: "externaldrive.badge.checkmark") {
            MenuContent(model: model)
        }

        Settings {
            SettingsView(model: model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.start()
        // Opened by macOS at login, so stay out of the way in the menu bar.
        let event = NSAppleEventManager.shared().currentAppleEvent
        if event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem) {
            DispatchQueue.main.async {
                for window in NSApp.windows where window.canBecomeMain { window.close() }
            }
        }
    }

    /// It stays in the menu bar, to notice when drives are plugged in.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { AppModel.shared.quit() }
}

struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open External Check") { open(nil) }
        Divider()
        ForEach(model.locations, id: \.id) { location in
            if let job = model.jobs[location.id] { MenuJob(job: job, title: model.title(of: location)) }
        }
        ForEach(due, id: \.id) { location in
            Button("\(model.title(of: location)) is due for a check") { open(location) }
        }
        if model.jobs.isEmpty && due.isEmpty { Text("Nothing is due") }
        Divider()
        Button("Quit External Check") { NSApp.terminate(nil) }
    }

    private var due: [Location] { model.locations.filter { model.isDue($0) && model.jobs[$0.id] == nil } }

    private func open(_ location: Location?) {
        if let location = location, let drive = model.drives.first(where: { $0.volumeID == location.volumeID }) {
            model.page = .drive(drive.id)
        }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct MenuJob: View {
    @ObservedObject var job: CheckJob
    let title: String

    var body: some View {
        Text(job.isPaused ? "\(title): paused" : "Checking \(title)")
        Button(job.isPaused ? "Resume" : "Pause") { job.togglePause() }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            LoginToggle(model: model)
            Toggle(isOn: $model.addsDrives) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Add new drives to the list")
                    Text("When off, a new drive is only offered at the bottom of the list")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .toggleStyle(.switch)
        .padding(24)
        .frame(width: 440)
    }
}

struct LoginToggle: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Toggle(isOn: Binding(get: { model.opensAtLogin }, set: { model.setOpensAtLogin($0) })) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Open at login")
                Text("So it notices whenever a drive is plugged in")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
