import SwiftUI
import AuthenticationServices

extension Color {
    /// Strava's brand orange (#FC5200), used for links back to Strava.
    static let strava = Color(red: 252 / 255, green: 82 / 255, blue: 0)
}

extension StravaAccount {
    /// Shows Strava's sign-in page and completes the sign-in. Does nothing if the user closes it.
    func signIn(with session: WebAuthenticationSession, forUpload: Bool = false) async throws {
        let page = try beginSignIn(forUpload: forUpload)
        let callback: URL
        do {
            callback = try await session.authenticate(
                using: page, callback: .customScheme(StravaAPI.callbackScheme), additionalHeaderFields: [:])
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            return
        }
        try await finishSignIn(callback: callback)
    }
}

/// Settings › Strava: where the API key is entered and the account connected.
struct StravaSettingsView: View {
    @Environment(StravaAccount.self) private var account
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var isWorking = false
    @State private var errorMessage: String?

    private static let apiSettingsURL = URL(string: "https://www.strava.com/settings/api")!

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Strava asks every app for its own key. You create one once, on Strava's website:")
                    Text("1. Open Strava's API settings. If you already have an application there, use it. Otherwise create one; any name and website will do, as long as the name doesn't include \u{201C}Strava\u{201D}.")
                    Text("2. For a new application, set **Authorization Callback Domain** to `localhost`. An existing one can keep its setting.")
                    Text("3. Copy the **Client ID** and **Client Secret** into the fields below.")
                    Link("Open Strava's API Settings", destination: Self.apiSettingsURL)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                TextField("Client ID", text: $clientID)
                    .autocorrectionDisabled()
                SecureField("Client Secret", text: $clientSecret,
                            prompt: Text(account.hasCredentials ? "Saved in your Keychain" : ""))

                HStack {
                    Button("Save Key") { run { try await saveKey() } }
                        .disabled(!canSave)
                    if account.hasCredentials {
                        Button("Remove Key", role: .destructive) {
                            run {
                                try await account.removeCredentials()
                                clientID = ""
                                clientSecret = ""
                            }
                        }
                    }
                }
            } header: {
                Text("API Key")
            } footer: {
                Text("The key and your sign-in are stored only in this Mac's Keychain.")
                    .foregroundStyle(.secondary)
            }

            Section("Account") {
                if account.isConnected {
                    LabeledContent("Connected as", value: account.athleteName ?? "your Strava account")
                    Button("Disconnect") { run { try await account.disconnect() } }
                } else {
                    Text(account.hasCredentials
                         ? "Not connected. You'll sign in on Strava's own page; FitAnalyzer never sees your password and only asks to read your activities. Permission to upload is asked for separately, the first time you use it."
                         : "Save your key first, then connect your account.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Connect with Strava") { run { try await connect() } }
                        .buttonStyle(.borderedProminent)
                        .tint(.strava)
                        .disabled(!account.hasCredentials)
                }
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(isWorking)
        .frame(width: 520, height: 540)
        .task {
            run {
                try await account.load()
                clientID = account.clientID
            }
        }
    }

    private var canSave: Bool {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        return !id.isEmpty && !clientSecret.isEmpty
    }

    private func saveKey() async throws {
        try await account.setCredentials(clientID: clientID, clientSecret: clientSecret)
        clientID = account.clientID
        // Don't keep the secret on screen once it is in the Keychain.
        clientSecret = ""
    }

    private func connect() async throws {
        try await account.signIn(with: webAuthenticationSession)
    }

    private func run(_ work: @escaping () async throws -> Void) {
        errorMessage = nil
        isWorking = true
        Task {
            do {
                try await work()
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }
}
