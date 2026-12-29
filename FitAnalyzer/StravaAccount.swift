import Foundation
import Observation

/// The user's Strava connection: their API key, the sign-in, and reading and uploading activities.
///
/// The client ID, client secret and tokens are kept only in the Keychain. Nothing
/// is read from it until `load()` is first called, so launching the app never
/// triggers a Keychain prompt on its own.
@MainActor
@Observable
final class StravaAccount {
    static let shared = StravaAccount()

    private(set) var isLoaded = false
    private(set) var secrets = StravaSecrets()

    @ObservationIgnored private let store: SecretStore
    @ObservationIgnored private let api: StravaAPI
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let wait: (Duration) async throws -> Void
    /// The `state` of the sign-in in progress, checked when Strava redirects back.
    @ObservationIgnored private var pendingState: String?
    @ObservationIgnored private var pendingSignInIsForUpload = false
    /// The refresh in flight, shared so two requests never spend the same refresh token.
    @ObservationIgnored private var refreshTask: Task<StravaTokens, Error>?

    init(
        store: SecretStore = KeychainStore(service: "com.jondejong.FitAnalyzer", account: "strava"),
        transport: HTTPTransport = URLSessionTransport(),
        now: @escaping () -> Date = Date.init,
        wait: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.api = StravaAPI(transport: transport)
        self.now = now
        self.wait = wait
    }

    var hasCredentials: Bool { secrets.credentials != nil }
    var isConnected: Bool { secrets.credentials != nil && secrets.tokens != nil }
    var canUpload: Bool { isConnected && secrets.canUpload == true }
    var clientID: String { secrets.credentials?.clientID ?? "" }
    var athleteName: String? { secrets.athleteName }

    // MARK: Keychain

    /// Reads what is saved in the Keychain. Does nothing after the first successful call.
    func load() async throws {
        guard !isLoaded else { return }
        let store = store
        let data = try await Task.detached { try store.read() }.value
        if let data, let saved = try? JSONDecoder().decode(StravaSecrets.self, from: data) {
            secrets = saved
        }
        isLoaded = true
    }

    private func save(_ new: StravaSecrets) async throws {
        let store = store
        let data: Data? = new == StravaSecrets() ? nil : try JSONEncoder().encode(new)
        try await Task.detached { try store.write(data) }.value
        secrets = new
    }

    // MARK: API key

    /// Saves the client ID and secret. Changing them signs the account out, since
    /// tokens only work with the key they were issued to.
    func setCredentials(clientID: String, clientSecret: String) async throws {
        try await load()
        let new = StravaCredentials(
            clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines),
            clientSecret: clientSecret.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !new.clientID.isEmpty, !new.clientSecret.isEmpty else { throw StravaError.notConfigured }
        guard new != secrets.credentials else { return }
        try await save(StravaSecrets(credentials: new))
    }

    /// Signs out and deletes the client ID and secret from the Keychain.
    func removeCredentials() async throws {
        try await load()
        await revoke()
        try await save(StravaSecrets())
    }

    // MARK: Sign-in

    /// Starts a sign-in and returns the page on strava.com to show the user.
    /// Permission to upload is asked for only when it is needed.
    func beginSignIn(forUpload: Bool = false) throws -> URL {
        guard let credentials = secrets.credentials else { throw StravaError.notConfigured }
        let state = UUID().uuidString
        pendingState = state
        pendingSignInIsForUpload = forUpload
        return api.authorizationURL(clientID: credentials.clientID, state: state, forUpload: forUpload)
    }

    /// Completes a sign-in with the address Strava redirected the user back to.
    func finishSignIn(callback: URL) async throws {
        guard let credentials = secrets.credentials else { throw StravaError.notConfigured }
        guard let state = pendingState else { throw StravaError.signInFailed }
        pendingState = nil
        let code = try StravaAPI.code(fromCallback: callback, state: state)
        let canUpload = StravaAPI.scopes(fromCallback: callback).contains("activity:write")
        // Stop here if it was refused, which leaves any existing sign-in working.
        if pendingSignInIsForUpload, !canUpload { throw StravaError.missingUploadPermission }
        let result = try await api.exchange(code: code, credentials: credentials)
        try await save(StravaSecrets(credentials: credentials, tokens: result.tokens,
                                     athleteName: result.athleteName, canUpload: canUpload))
    }

    /// Withdraws the app's access on Strava and deletes the tokens. The tokens are
    /// deleted even when Strava can't be reached.
    func disconnect() async throws {
        try await load()
        await revoke()
        try await save(StravaSecrets(credentials: secrets.credentials))
    }

    private func revoke() async {
        guard let credentials = secrets.credentials, let tokens = secrets.tokens else { return }
        try? await api.revoke(tokens, credentials: credentials)
    }

    /// Forgets tokens Strava has stopped accepting, keeping the API key.
    private func forgetTokens() async {
        try? await save(StravaSecrets(credentials: secrets.credentials))
    }

    // MARK: Tokens

    /// An access token good for at least the next minute, refreshed when needed.
    func accessToken() async throws -> String {
        try await load()
        guard let credentials = secrets.credentials else { throw StravaError.notConfigured }
        guard let tokens = secrets.tokens else { throw StravaError.notConnected }
        if tokens.expiresAt.timeIntervalSince(now()) > 60 { return tokens.accessToken }

        if let refreshTask { return try await refreshTask.value.accessToken }
        let api = api
        let task = Task { try await api.refresh(tokens, credentials: credentials) }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            let fresh = try await task.value
            // Saved straight away: the old refresh token may no longer work.
            try await save(StravaSecrets(credentials: credentials, tokens: fresh,
                                         athleteName: secrets.athleteName, canUpload: secrets.canUpload))
            return fresh.accessToken
        } catch StravaError.accessLost {
            await forgetTokens()
            throw StravaError.accessLost
        }
    }

    // MARK: Reading

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try await authorized { try await $0.get(path, query: query, accessToken: $1) }
    }

    /// Runs a request with a current access token, signing out if Strava no longer accepts it.
    private func authorized<T>(_ request: (StravaAPI, String) async throws -> T) async throws -> T {
        let token = try await accessToken()
        do {
            return try await request(api, token)
        } catch StravaError.accessLost {
            await forgetTokens()
            throw StravaError.accessLost
        }
    }

    /// The athlete's activities, newest first. Pages start at 1.
    func activities(page: Int, perPage: Int = 30) async throws -> [StravaActivity] {
        try await get("athlete/activities", query: [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "per_page", value: String(perPage)),
        ])
    }

    /// Downloads one activity's details, laps and recorded track.
    func importActivity(id: Int64) async throws -> Activity {
        let detail: StravaActivity = try await get("activities/\(id)")
        let streams: StravaStreams
        do {
            streams = try await get("activities/\(id)/streams", query: [
                URLQueryItem(name: "keys", value: StravaStreams.keys),
                URLQueryItem(name: "key_by_type", value: "true"),
            ])
        } catch StravaError.notFound {
            throw StravaError.noData
        }
        guard streams.time != nil else { throw StravaError.noData }
        var laps: [StravaLap] = []
        do {
            laps = try await get("activities/\(id)/laps")
        } catch StravaError.notFound {
            // Laps are optional; the activity is still worth showing without them.
        }
        return try Activity(strava: detail, laps: laps, streams: streams)
    }

    // MARK: Uploading

    /// Posts a FIT file as a new activity and waits for Strava to process it.
    /// Returns the new activity's ID.
    func upload(_ file: Data, details: StravaUploadDetails) async throws -> Int64 {
        try await load()
        guard isConnected else { throw StravaError.notConnected }
        guard canUpload else { throw StravaError.missingUploadPermission }
        var upload = try await authorized { try await $0.upload(file, fields: details.fields, accessToken: $1) }
        for _ in 0..<30 {
            if let failure = upload.failure { throw failure }
            if let id = upload.activityId { return id }
            try await wait(.seconds(2))
            do {
                upload = try await get("uploads/\(upload.id)")
            } catch StravaError.offline, StravaError.server {
                continue // the file has arrived, so keep asking
            } catch StravaError.rateLimited {
                throw StravaError.stillProcessing
            }
        }
        throw StravaError.stillProcessing
    }
}

/// What to post along with an uploaded file.
struct StravaUploadDetails: Sendable {
    enum Visibility: String, CaseIterable, Identifiable, Sendable {
        case standard = "", followers = "followers_only", onlyMe = "only_me"
        var id: String { rawValue }
    }

    var name = ""
    var description = ""
    var visibility = Visibility.standard
    var sportType: String?
    var isTrainer = false

    var fields: [String: String] {
        var fields = ["data_type": "fit", "external_id": "fitanalyzer-\(UUID().uuidString).fit"]
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { fields["name"] = name }
        if !description.isEmpty { fields["description"] = description }
        if visibility != .standard { fields["visibility"] = visibility.rawValue }
        if let sportType { fields["sport_type"] = sportType }
        if isTrainer { fields["trainer"] = "1" }
        return fields
    }
}
