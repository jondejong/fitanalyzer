import SwiftUI

@main
struct FitAnalyzerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = ActivityStore.shared
    @State private var strava = StravaAccount.shared

    var body: some Scene {
        Window("FitAnalyzer", id: "main") {
            ContentView()
                .environment(store)
                .environment(strava)
        }
        .defaultSize(width: 1100, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { store.isImporting = true }
                    .keyboardShortcut("o")
                Button("Import from Strava…") { store.isImportingFromStrava = true }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("Export as FIT…") { store.isExporting = true }
                    .keyboardShortcut("e")
                    .disabled(!store.canExport)
                Button("Upload to Strava…") { store.isUploadingToStrava = true }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                    .disabled(!store.canExport)
            }
        }

        Settings {
            StravaSettingsView()
                .environment(strava)
        }
    }
}

/// Receives files opened from Finder, the Dock icon or `open -a`.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        ActivityStore.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
@Observable
final class ActivityStore {
    static let shared = ActivityStore()

    var activities: [Activity] = []
    var selection: Activity.ID?
    var isImporting = false
    var isImportingFromStrava = false
    var isExporting = false
    var isUploadingToStrava = false
    /// User-defined laps. These outlive `activities`: removing one keeps its laps for next time.
    var savedLaps = SavedLaps()
    private var savedTrims = SavedTrims()
    /// Each open activity's trimming. `activities` always holds the originals.
    private var edits: [Activity.ID: ActivityEdit] = [:]
    var errorMessage: String?

    var selectedActivity: Activity? {
        activities.first { $0.id == selection }
    }

    /// The selected activity as edited: what is shown, exported and uploaded.
    var editedActivity: Activity? { selectedActivity.map(edited) }
    var canExport: Bool { selectedActivity?.samples.isEmpty == false }

    func edited(_ activity: Activity) -> Activity { edits[activity.id]?.activity ?? activity }

    func edit(of id: Activity.ID) -> ActivityEdit? { edits[id] }

    func setTrim(_ mode: TrimMode, for id: Activity.ID) {
        guard let original = activities.first(where: { $0.id == id }) else { return }
        savedTrims[original.fileID] = mode
        edits[id] = ActivityEdit(original, mode: mode)
    }

    private func didAdd(_ activity: Activity) {
        edits[activity.id] = ActivityEdit(activity, mode: savedTrims[activity.fileID])
        selection = activity.id
    }

    func open(_ urls: [URL]) {
        Task {
            for url in urls {
                do {
                    let activity = try await Task.detached(priority: .userInitiated) {
                        try Activity.load(from: url)
                    }.value
                    activities.append(activity)
                    didAdd(activity)
                } catch {
                    errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }
    }

    /// Adds an activity that didn't come from a file. One already open with the same
    /// identity is replaced rather than listed twice.
    func add(_ activity: Activity) {
        if let index = activities.firstIndex(where: { $0.fileID == activity.fileID }) {
            edits[activities[index].id] = nil
            activities[index] = activity
        } else {
            activities.append(activity)
        }
        didAdd(activity)
    }

    func remove(_ activity: Activity) {
        activities.removeAll { $0.id == activity.id }
        edits[activity.id] = nil
        if selection == activity.id { selection = activities.last?.id }
    }
}
