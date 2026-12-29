import Foundation
import Observation

/// The user's Strava connection: their API key, the sign-in, and reading activities.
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
    /// The `state` of the sign-in in progress, checked when Strava redirects back.
    @ObservationIgnored private var pendingState: String?
    /// The refresh in flight, shared so two requests never spend the same refresh token.
    @ObservationIgnored private var refreshTask: Task<StravaTokens, Error>?

    init(
        store: SecretStore = KeychainStore(service: "com.jondejong.FitAnalyzer", account: "strava"),
        transport: HTTPTransport = URLSessionTransport(),
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.api = StravaAPI(transport: transport)
        self.now = now
    }

    var hasCredentials: Bool { secrets.credentials != nil }
    var isConnected: Bool { secrets.credentials != nil && secrets.tokens != nil }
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
    func beginSignIn() throws -> URL {
        guard let credentials = secrets.credentials else { throw StravaError.notConfigured }
        let state = UUID().uuidString
        pendingState = state
        return api.authorizationURL(clientID: credentials.clientID, state: state)
    }

    /// Completes a sign-in with the address Strava redirected the user back to.
    func finishSignIn(callback: URL) async throws {
        guard let credentials = secrets.credentials else { throw StravaError.notConfigured }
        guard let state = pendingState else { throw StravaError.signInFailed }
        pendingState = nil
        let code = try StravaAPI.code(fromCallback: callback, state: state)
        let result = try await api.exchange(code: code, credentials: credentials)
        try await save(StravaSecrets(credentials: credentials, tokens: result.tokens, athleteName: result.athleteName))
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
            try await save(StravaSecrets(credentials: credentials, tokens: fresh, athleteName: secrets.athleteName))
            return fresh.accessToken
        } catch StravaError.accessLost {
            await forgetTokens()
            throw StravaError.accessLost
        }
    }

    // MARK: Reading

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        let token = try await accessToken()
        do {
            return try await api.get(path, query: query, accessToken: token)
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
}
