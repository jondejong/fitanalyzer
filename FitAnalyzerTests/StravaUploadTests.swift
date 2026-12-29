import Foundation
import Testing
@testable import FitAnalyzer

private let now = Date(timeIntervalSince1970: 1_800_000_000)

@MainActor
private func account(canUpload: Bool? = true, transport: FakeTransport) throws -> StravaAccount {
    let store = MemorySecretStore()
    let tokens = StravaTokens(accessToken: "access", refreshToken: "refresh", expiresAt: now.addingTimeInterval(3600))
    try store.write(JSONEncoder().encode(StravaSecrets(credentials: testCredentials, tokens: tokens, canUpload: canUpload)))
    return StravaAccount(store: store, transport: transport, now: { now }, wait: { _ in })
}

@MainActor
struct StravaUploadTests {
    private let file = Data([0x0E, 0x20, 0xFF, 0x00])

    @Test func sendsTheFileAndWaitsForTheActivity() async throws {
        let transport = FakeTransport { request in
            request.httpMethod == "POST"
                ? .init(status: 201, body: #"{"id": 9, "error": null, "status": "Your activity is still being processed.", "activity_id": null}"#)
                : .init(body: #"{"id": 9, "error": null, "status": "Your activity is ready.", "activity_id": 77}"#)
        }
        let account = try account(transport: transport)
        let details = StravaUploadDetails(name: " Lunch Run ", visibility: .onlyMe, sportType: "TrailRun")
        #expect(try await account.upload(file, details: details) == 77)

        #expect(transport.requests.map { $0.url!.path } == ["/api/v3/uploads", "/api/v3/uploads/9"])
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access")
        let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try #require(type.components(separatedBy: "boundary=").last)
        let body = try #require(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("name=\"data_type\"\r\n\r\nfit\r\n"))
        #expect(text.contains("name=\"name\"\r\n\r\nLunch Run\r\n"))
        #expect(text.contains("name=\"visibility\"\r\n\r\nonly_me\r\n"))
        #expect(text.contains("name=\"sport_type\"\r\n\r\nTrailRun\r\n"))
        #expect(!text.contains("name=\"description\""))
        #expect(body.range(of: file) != nil)
        #expect(text.hasSuffix("\r\n--\(boundary)--\r\n"))
    }

    @Test(arguments: [
        "run.fit duplicate of activity 123",
        "run.fit duplicate of <a href='/activities/123' target='_blank'>Lunch Run</a>",
    ])
    func duplicatesPointToTheOriginal(error: String) async throws {
        let account = try account(transport: FakeTransport { request in
            request.httpMethod == "POST" ? .init(status: 201, body: #"{"id": 9}"#)
                : .init(body: #"{"id": 9, "error": "\#(error)", "activity_id": null}"#)
        })
        await #expect(throws: StravaError.duplicate(123)) { _ = try await account.upload(file, details: .init()) }
    }

    @Test func otherRefusalsGiveStravasReason() async throws {
        let account = try account(transport: FakeTransport { _ in .init(status: 400, body: #"{"id": 9, "error": "<b>Empty</b> file"}"#) })
        await #expect(throws: StravaError.uploadRejected("Empty file")) { _ = try await account.upload(file, details: .init()) }
        #expect(account.isConnected)
    }

    @Test func aSlowOrUnreachableStravaIsNeverSentTheFileTwice() async throws {
        let transport = FakeTransport { $0.httpMethod == "POST" ? .init(status: 201, body: #"{"id": 9}"#) : .init(status: 503) }
        let account = try account(transport: transport)
        await #expect(throws: StravaError.stillProcessing) { _ = try await account.upload(file, details: .init()) }
        #expect(transport.requests.filter { $0.httpMethod == "POST" }.count == 1)
    }

    @Test(arguments: [nil, false])
    func nothingIsSentWithoutPermission(canUpload: Bool?) async throws {
        let transport = FakeTransport { _ in .init() }
        let account = try account(canUpload: canUpload, transport: transport)
        await #expect(throws: StravaError.missingUploadPermission) { _ = try await account.upload(file, details: .init()) }
        #expect(transport.requests.isEmpty)
        #expect(account.isConnected)
    }

    @Test func permissionToUploadIsAskedForSeparately() async throws {
        let transport = FakeTransport { _ in .init(body: tokenJSON(access: "new", refresh: "new", expiresAt: 1_800_020_000)) }
        let account = try account(canUpload: nil, transport: transport)
        try await account.load()
        #expect(URLRequest(url: try account.beginSignIn()).query("scope")?.contains("activity:write") == false)

        // Refusing leaves the existing sign-in as it was.
        var request = URLRequest(url: try account.beginSignIn(forUpload: true))
        #expect(request.query("scope") == "activity:read,activity:read_all,activity:write")
        let refused = "fitanalyzer://localhost/strava?state=\(try #require(request.query("state")))&code=c&scope=read,activity:read_all"
        await #expect(throws: StravaError.missingUploadPermission) { try await account.finishSignIn(callback: URL(string: refused)!) }
        #expect(account.isConnected)
        #expect(transport.requests.isEmpty)

        request = URLRequest(url: try account.beginSignIn(forUpload: true))
        let granted = "fitanalyzer://localhost/strava?state=\(try #require(request.query("state")))&code=c&scope=read,activity:write,activity:read_all"
        try await account.finishSignIn(callback: URL(string: granted)!)
        #expect(account.canUpload)
    }

    @Test func signInsSavedByOlderVersionsStillLoad() throws {
        let old = #"{"credentials": {"clientID": "1", "clientSecret": "s"}, "athleteName": "Test"}"#
        let secrets = try JSONDecoder().decode(StravaSecrets.self, from: Data(old.utf8))
        #expect(secrets.canUpload == nil)
    }
}
