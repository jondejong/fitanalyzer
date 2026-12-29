import SwiftUI
import AuthenticationServices

/// A sheet that posts the edited activity to Strava as a new activity.
///
/// Strava doesn't let apps change an activity's recorded data or delete it, so
/// replacing one means the user deletes the original there first.
struct StravaUploadView: View {
    let activity: Activity
    let splits: [Double]

    @Environment(StravaAccount.self) private var account
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    @State private var details = StravaUploadDetails()
    @State private var isWorking = false
    @State private var isUploading = false
    @State private var errorMessage: String?
    /// The activity Strava says this one duplicates.
    @State private var duplicateURL: URL?
    @State private var uploadedURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            if let uploadedURL {
                ContentUnavailableView {
                    Label("Uploaded to Strava", systemImage: "checkmark.circle")
                } actions: {
                    Link("View on Strava", destination: uploadedURL)
                        .bold()
                        .foregroundStyle(Color.strava)
                }
                .frame(maxHeight: .infinity)
            } else {
                form
            }
            Divider()
            footer.padding(12)
        }
        .frame(width: 520, height: 560)
        .interactiveDismissDisabled(isWorking)
        .task {
            details.name = activity.name
            details.description = activity.stravaDetails?.description ?? ""
            details.visibility = activity.stravaDetails?.visibility.flatMap(StravaUploadDetails.Visibility.init) ?? .standard
            details.sportType = activity.stravaDetails?.sportType
            details.isTrainer = activity.stravaDetails?.trainer ?? false
            run { try await account.load() }
        }
    }

    private var form: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Strava can't update an activity you already have, so this creates a new one. If the original is on Strava, delete it there first or the upload will be refused as a duplicate.")
                    Text("Deleting it also removes its kudos, comments and photos, and can't be undone. **Export this activity as a FIT file first** so you have a copy.")
                    if let url = activity.stravaURL {
                        Link("Open the Original on Strava", destination: url)
                    }
                    if activity.fitData == nil {
                        Text("This activity was imported from Strava, which leaves out details such as your device and temperature. To keep those, export the original file from Strava, open it here and upload that instead.")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                TextField("Name", text: $details.name)
                TextField("Description", text: $details.description, axis: .vertical)
                    .lineLimit(2...5)
                Picker("Who can view", selection: $details.visibility) {
                    Text("Your Strava Default").tag(StravaUploadDetails.Visibility.standard)
                    Text("Followers").tag(StravaUploadDetails.Visibility.followers)
                    Text("Only You").tag(StravaUploadDetails.Visibility.onlyMe)
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    if let duplicateURL {
                        Link("Open It on Strava", destination: duplicateURL)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(isWorking)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if isUploading {
                ProgressView().controlSize(.small)
                Text("Uploading…")
            }
            Spacer()
            if uploadedURL != nil {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isWorking)
                if account.isLoaded, !account.isConnected {
                    Button("Connect in Settings…") { openSettings() }
                } else if account.isLoaded, !account.canUpload {
                    Button("Allow Uploads…") {
                        run { try await account.signIn(with: webAuthenticationSession, forUpload: true) }
                    }
                    .help("Strava will ask you to let FitAnalyzer upload activities")
                    .disabled(isWorking)
                } else {
                    Button("Upload") { upload() }
                        .disabled(isWorking || !account.canUpload)
                }
            }
        }
    }

    private func upload() {
        isUploading = true
        run {
            defer { isUploading = false }
            let file = try FitEncoder.encode(activity, splits: splits)
            uploadedURL = Activity.stravaURL(id: try await account.upload(file, details: details))
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        errorMessage = nil
        duplicateURL = nil
        isWorking = true
        Task {
            do {
                try await work()
            } catch {
                errorMessage = error.localizedDescription
                if case StravaError.duplicate(let id?) = error { duplicateURL = Activity.stravaURL(id: id) }
            }
            isWorking = false
        }
    }
}
