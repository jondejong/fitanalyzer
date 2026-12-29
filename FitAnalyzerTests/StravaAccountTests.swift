import Foundation
import Testing
@testable import FitAnalyzer

private let now = Date(timeIntervalSince1970: 1_800_000_000)

@MainActor
private func account(
    store: MemorySecretStore = MemorySecretStore(),
    tokens: StravaTokens? = nil,
    transport: FakeTransport
) throws -> StravaAccount {
    try store.write(JSONEncoder().encode(StravaSecrets(credentials: testCredentials, tokens: tokens)))
    return StravaAccount(store: store, transport: transport, now: { now })
}

private func tokens(expiresIn seconds: TimeInterval) -> StravaTokens {
    StravaTokens(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: now.addingTimeInterval(seconds))
}

struct StravaSignInTests {
    private let api = StravaAPI(transport: FakeTransport { _ in .init() })

    @Test func authorizationURLAsksStravaForReadAccess() throws {
        let url = api.authorizationURL(clientID: "12345", state: "abc")
        #expect(url.host == "www.strava.com")
        #expect(url.path == "/oauth/authorize")
        let request = URLRequest(url: url)
        #expect(request.query("client_id") == "12345")
        #expect(request.query("response_type") == "code")
        #expect(request.query("redirect_uri") == "fitanalyzer://localhost/strava")
        #expect(request.query("scope") == "activity:read,activity:read_all")
        #expect(request.query("state") == "abc")
        // The secret is never part of the page address.
        #expect(!url.absoluteString.contains("secret"))
    }

    @Test func callbackGivesTheCode() throws {
        let url = URL(string: "fitanalyzer://localhost/strava?state=abc&code=xyz&scope=read,activity:read_all")!
        #expect(try StravaAPI.code(fromCallback: url, state: "abc") == "xyz")
    }

    @Test func callbackWithTheWrongStateIsRejected() {
        let url = URL(string: "fitanalyzer://localhost/strava?state=other&code=xyz&scope=activity:read")!
        #expect(throws: StravaError.signInFailed) { try StravaAPI.code(fromCallback: url, state: "abc") }
    }

    @Test func deniedSignInIsRejected() {
        let url = URL(string: "fitanalyzer://localhost/strava?state=abc&error=access_denied")!
        #expect(throws: StravaError.signInFailed) { try StravaAPI.code(fromCallback: url, state: "abc") }
    }

    @Test func callbackWithoutActivityPermissionIsRejected() {
        let url = URL(string: "fitanalyzer://localhost/strava?state=abc&code=xyz&scope=read")!
        #expect(throws: StravaError.missingPermission) { try StravaAPI.code(fromCallback: url, state: "abc") }
    }

    @Test func formEncodingEscapesReservedCharacters() {
        let body = String(decoding: StravaAPI.formEncoded(["b": "x y&z=1+2", "a": "plain"]), as: UTF8.self)
        #expect(body == "a=plain&b=x%20y%26z%3D1%2B2")
    }
}

@MainActor
struct StravaAccountTests {
    @Test func signInExchangesTheCodeAndSavesTokens() async throws {
        let store = MemorySecretStore()
        let transport = FakeTransport { _ in
            .init(body: tokenJSON(access: "new-access", refresh: "new-refresh", expiresAt: 1_800_020_000, athlete: true))
        }
        let account = try account(store: store, transport: transport)
        try await account.load()
        #expect(!account.isConnected)

        let page = try account.beginSignIn()
        let state = try #require(URLRequest(url: page).query("state"))
        try await account.finishSignIn(
            callback: URL(string: "fitanalyzer://localhost/strava?state=\(state)&code=the-code&scope=activity:read_all")!)

        #expect(account.isConnected)
        #expect(account.athleteName == "Test Runner")
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://www.strava.com/api/v3/oauth/token")
        #expect(request.form == [
            "client_id": "12345", "client_secret": "test-secret",
            "grant_type": "authorization_code", "code": "the-code",
        ])
        #expect(store.secrets?.tokens?.refreshToken == "new-refresh")
        #expect(store.secrets?.credentials == testCredentials)
    }

    @Test func signInWithAWrongSecretReportsBadCredentials() async throws {
        let account = try account(transport: FakeTransport { _ in .init(status: 401) })
        try await account.load()
        let page = try account.beginSignIn()
        let state = try #require(URLRequest(url: page).query("state"))
        let callback = URL(string: "fitanalyzer://localhost/strava?state=\(state)&code=c&scope=activity:read")!
        await #expect(throws: StravaError.badCredentials) { try await account.finishSignIn(callback: callback) }
        #expect(!account.isConnected)
    }

    @Test func aFreshTokenIsUsedWithoutAskingStrava() async throws {
        let transport = FakeTransport { _ in .init(status: 500) }
        let account = try account(tokens: tokens(expiresIn: 3600), transport: transport)
        #expect(try await account.accessToken() == "old-access")
        #expect(transport.requests.isEmpty)
    }

    @Test func anExpiredTokenIsRefreshedAndTheNewRefreshTokenSaved() async throws {
        let store = MemorySecretStore()
        let transport = FakeTransport { _ in
            .init(body: tokenJSON(access: "new-access", refresh: "rotated-refresh", expiresAt: 1_800_020_000))
        }
        let account = try account(store: store, tokens: tokens(expiresIn: -10), transport: transport)

        #expect(try await account.accessToken() == "new-access")
        let request = try #require(transport.requests.first)
        #expect(request.form["grant_type"] == "refresh_token")
        #expect(request.form["refresh_token"] == "old-refresh")
        #expect(store.secrets?.tokens?.refreshToken == "rotated-refresh")

        // The new token is good for hours, so there is no second refresh.
        #expect(try await account.accessToken() == "new-access")
        #expect(transport.requests.count == 1)
    }

    @Test func aRejectedRefreshSignsOutButKeepsTheKey() async throws {
        let store = MemorySecretStore()
        let account = try account(store: store, tokens: tokens(expiresIn: -10),
                                  transport: FakeTransport { _ in .init(status: 400) })
        await #expect(throws: StravaError.accessLost) { try await account.accessToken() }
        #expect(!account.isConnected)
        #expect(account.hasCredentials)
        #expect(store.secrets?.tokens == nil)
        #expect(store.secrets?.credentials == testCredentials)
    }

    @Test func readsSendTheTokenInAHeaderOnly() async throws {
        let transport = FakeTransport { _ in .init(body: "[]") }
        let account = try account(tokens: tokens(expiresIn: 3600), transport: transport)
        let list = try await account.activities(page: 2)
        #expect(list.isEmpty)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer old-access")
        #expect(request.url?.absoluteString.contains("old-access") == false)
        #expect(request.url?.path == "/api/v3/athlete/activities")
        #expect(request.query("page") == "2")
    }

    @Test func revokedAccessSignsOut() async throws {
        let account = try account(tokens: tokens(expiresIn: 3600), transport: FakeTransport { _ in .init(status: 401) })
        await #expect(throws: StravaError.accessLost) { _ = try await account.activities(page: 1) }
        #expect(!account.isConnected)
        #expect(account.hasCredentials)
    }

    @Test func rateLimitsAreReportedAsShortOrDaily() async throws {
        let short = try account(tokens: tokens(expiresIn: 3600), transport: FakeTransport { _ in
            .init(status: 429, headers: ["X-ReadRateLimit-Limit": "100,1000", "X-ReadRateLimit-Usage": "101,400"])
        })
        await #expect(throws: StravaError.rateLimited(daily: false)) { _ = try await short.activities(page: 1) }
        // Hitting a limit is not a reason to sign out.
        #expect(short.isConnected)

        let daily = try account(tokens: tokens(expiresIn: 3600), transport: FakeTransport { _ in
            .init(status: 429, headers: ["X-ReadRateLimit-Limit": "100,1000", "X-ReadRateLimit-Usage": "20,1000"])
        })
        await #expect(throws: StravaError.rateLimited(daily: true)) { _ = try await daily.activities(page: 1) }
    }

    @Test func disconnectRevokesAccessAndDeletesTokens() async throws {
        let store = MemorySecretStore()
        let transport = FakeTransport { _ in .init() }
        let account = try account(store: store, tokens: tokens(expiresIn: 3600), transport: transport)
        try await account.disconnect()

        #expect(!account.isConnected)
        #expect(account.hasCredentials)
        #expect(store.secrets?.tokens == nil)
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://www.strava.com/oauth/revoke")
        #expect(request.form["token"] == "old-refresh")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("12345:test-secret".utf8).base64EncodedString())
    }

    @Test func disconnectDeletesTokensEvenWhenStravaRefuses() async throws {
        let store = MemorySecretStore()
        let account = try account(store: store, tokens: tokens(expiresIn: 3600),
                                  transport: FakeTransport { _ in .init(status: 500) })
        try await account.disconnect()
        #expect(store.secrets?.tokens == nil)
    }

    @Test func removingTheKeyEmptiesTheStore() async throws {
        let store = MemorySecretStore()
        let account = try account(store: store, tokens: tokens(expiresIn: 3600), transport: FakeTransport { _ in .init() })
        try await account.removeCredentials()
        #expect(!account.hasCredentials)
        #expect(try store.read() == nil)
    }

    @Test func changingTheKeySignsOut() async throws {
        let store = MemorySecretStore()
        let account = try account(store: store, tokens: tokens(expiresIn: 3600), transport: FakeTransport { _ in .init() })
        try await account.setCredentials(clientID: " 999 ", clientSecret: "other-secret\n")
        #expect(account.clientID == "999")
        #expect(!account.isConnected)
        #expect(store.secrets?.credentials?.clientSecret == "other-secret")
    }

    @Test func importFetchesDetailStreamsAndLaps() async throws {
        let transport = FakeTransport { request in
            switch request.url!.path {
            case "/api/v3/activities/42":
                return .init(body: #"{"id": 42, "name": "Lunch Run", "sport_type": "Run", "start_date": "2026-12-01T18:00:00Z", "distance": 20, "moving_time": 10, "elapsed_time": 10}"#)
            case "/api/v3/activities/42/streams":
                return .init(body: #"{"time": {"data": [0, 5, 10]}, "distance": {"data": [0, 10, 20]}}"#)
            case "/api/v3/activities/42/laps":
                return .init(body: #"[{"distance": 20, "moving_time": 10}]"#)
            default:
                return .init(status: 404)
            }
        }
        let account = try account(tokens: tokens(expiresIn: 3600), transport: transport)
        let activity = try await account.importActivity(id: 42)
        #expect(activity.name == "Lunch Run")
        #expect(activity.samples.count == 3)
        #expect(activity.laps.count == 1)
        #expect(transport.requests.count == 3)
        let streams = try #require(transport.requests.first { $0.url!.path.hasSuffix("/streams") })
        #expect(streams.query("key_by_type") == "true")
        #expect(streams.query("keys")?.contains("velocity_smooth") == true)
    }

    @Test func anActivityWithoutRecordedDataIsReportedAsSuch() async throws {
        let transport = FakeTransport { request in
            request.url!.path.hasSuffix("/streams") ? .init(body: "{}") : .init(body: #"{"id": 42, "manual": true}"#)
        }
        let account = try account(tokens: tokens(expiresIn: 3600), transport: transport)
        await #expect(throws: StravaError.noData) { _ = try await account.importActivity(id: 42) }
    }
}
