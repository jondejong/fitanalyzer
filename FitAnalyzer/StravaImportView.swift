import SwiftUI

/// A sheet listing the athlete's Strava activities, to pick some to import.
struct StravaImportView: View {
    let units: UnitSystem

    @Environment(StravaAccount.self) private var account
    @Environment(ActivityStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings

    @State private var activities: [StravaActivity] = []
    @State private var selection = Set<StravaActivity.ID>()
    @State private var nextPage = 1
    @State private var hasMore = false
    @State private var isLoading = false
    /// "Importing 2 of 5…" while an import runs.
    @State private var progress: String?
    @State private var errorMessage: String?

    private static let pageSize = 30

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
                .padding(12)
        }
        .frame(width: 560, height: 520)
        .task { await start() }
        // Connecting in Settings while this sheet is open fills the list in.
        .onChange(of: account.isConnected) { _, connected in
            if connected, activities.isEmpty { Task { await loadMore() } }
        }
    }

    @ViewBuilder private var content: some View {
        if !account.isLoaded {
            if let errorMessage {
                ContentUnavailableView("Couldn't Read the Keychain", systemImage: "key.slash",
                                       description: Text(errorMessage))
            } else {
                ProgressView()
            }
        } else if !account.isConnected {
            ContentUnavailableView {
                Label("Connect Your Strava Account", systemImage: "person.crop.circle.badge.plus")
            } description: {
                Text(errorMessage ?? (account.hasCredentials
                     ? "Sign in to Strava in Settings to import your activities."
                     : "Add your Strava API key in Settings, then sign in."))
            } actions: {
                Button("Open Settings…") { openSettings() }
            }
        } else if activities.isEmpty {
            if isLoading {
                ProgressView("Loading activities…")
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("Couldn't Load Activities", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Try Again") { Task { await loadMore() } }
                }
            } else {
                ContentUnavailableView("No Activities", systemImage: "figure.run",
                                       description: Text("Your Strava account has no activities yet."))
            }
        } else {
            List(selection: $selection) {
                ForEach(activities) { activity in
                    StravaActivityRow(activity: activity, units: units)
                        .tag(activity.id)
                }
                if hasMore {
                    HStack {
                        Spacer()
                        if isLoading {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Load More") { Task { await loadMore() } }
                                .buttonStyle(.link)
                        }
                        Spacer()
                    }
                    .selectionDisabled()
                }
            }
            .disabled(progress != nil)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let progress {
                ProgressView().controlSize(.small)
                Text(progress)
            } else if let errorMessage, !activities.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .lineLimit(3)
            } else {
                Text("Powered by Strava")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(selection.count > 1 ? "Import \(selection.count) Activities" : "Import") {
                Task { await importSelection() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(selection.isEmpty || progress != nil)
        }
    }

    // MARK: Loading

    private func start() async {
        do {
            try await account.load()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if account.isConnected { await loadMore() }
    }

    private func loadMore() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await account.activities(page: nextPage, perPage: Self.pageSize)
            let known = Set(activities.map(\.id))
            activities += page.filter { !known.contains($0.id) }
            nextPage += 1
            hasMore = page.count == Self.pageSize
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Importing

    private func importSelection() async {
        // Oldest first, so the newest ends up selected in the sidebar.
        let chosen = activities.filter { selection.contains($0.id) }.reversed()
        errorMessage = nil
        var skipped: [String] = []
        for (index, summary) in chosen.enumerated() {
            progress = chosen.count > 1 ? "Importing \(index + 1) of \(chosen.count)…" : "Importing…"
            do {
                store.add(try await account.importActivity(id: summary.id))
                selection.remove(summary.id)
            } catch StravaError.noData {
                // Entered by hand: nothing to analyse, but the rest can still come in.
                skipped.append(summary.name ?? "Activity")
                selection.remove(summary.id)
            } catch {
                progress = nil
                errorMessage = error.localizedDescription
                return
            }
        }
        progress = nil
        if skipped.isEmpty {
            dismiss()
        } else {
            errorMessage = "No recorded data on Strava for: \(skipped.joined(separator: ", ")). They may have been entered by hand."
        }
    }
}

private struct StravaActivityRow: View {
    let activity: StravaActivity
    let units: UnitSystem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: activity.sport.symbol)
                .frame(width: 24)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(activity.name ?? "Activity")
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Link("View on Strava", destination: activity.webURL)
                .font(.caption.bold())
                .foregroundStyle(Color.strava)
                .help("Open this activity on strava.com, where its original file can be exported")
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let start = activity.startDate {
            parts.append(start.formatted(date: .abbreviated, time: .shortened))
        }
        parts.append(activity.sport.name)
        if let distance = activity.distance, distance > 0 {
            parts.append(units.distance(distance))
        }
        if activity.manual == true { parts.append("entered by hand") }
        return parts.joined(separator: " · ")
    }
}
