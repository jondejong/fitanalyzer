import Foundation

/// The client ID and secret of the user's own Strava API application.
struct StravaCredentials: Codable, Equatable, Sendable {
    var clientID: String
    var clientSecret: String
}

struct StravaTokens: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
}

/// Everything the app keeps in the Keychain for Strava.
struct StravaSecrets: Codable, Equatable, Sendable {
    var credentials: StravaCredentials?
    var tokens: StravaTokens?
    var athleteName: String?
    /// Whether the sign-in included permission to upload. Missing from sign-ins saved by older versions.
    var canUpload: Bool?
}

enum StravaError: LocalizedError, Equatable {
    case notConfigured
    case notConnected
    case accessLost
    case badCredentials
    case missingPermission
    case missingUploadPermission
    /// Strava already has this activity; its ID there, when Strava says.
    case duplicate(Int64?)
    case uploadRejected(String)
    case stillProcessing
    case signInFailed
    case rateLimited(daily: Bool)
    case offline
    case noData
    case notFound
    case server(Int)
    case unreadable

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Add your Strava client ID and client secret in Settings first."
        case .notConnected:
            return "Connect your Strava account in Settings first."
        case .accessLost:
            return "Strava no longer accepts this app's access. Connect again in Settings."
        case .badCredentials:
            return "Strava rejected the client ID or client secret. Check them against Strava's API settings page."
        case .missingPermission:
            return "FitAnalyzer needs permission to view your activities. Connect again and leave that box ticked."
        case .missingUploadPermission:
            return "FitAnalyzer needs permission to upload activities. Try again and leave that box ticked."
        case .duplicate:
            return "Strava already has this activity. Delete it on Strava, then upload again."
        case .uploadRejected(let reason):
            return "Strava couldn't use the file: \(reason)"
        case .stillProcessing:
            return "The activity was sent, but Strava hasn't confirmed it yet. Check your Strava activities before uploading again."
        case .signInFailed:
            return "Strava's sign-in didn't complete. Try connecting again."
        case .rateLimited(let daily):
            return daily
                ? "Strava's daily request limit was reached. It resets at midnight UTC."
                : "Strava's request limit was reached. Try again in about 15 minutes."
        case .offline:
            return "Strava couldn't be reached. Check your internet connection."
        case .noData:
            return "Strava has no recorded data for this activity. It may have been entered by hand."
        case .notFound:
            return "Strava couldn't find this activity."
        case .server(let code):
            return "Strava returned an unexpected error (\(code))."
        case .unreadable:
            return "Strava sent a reply FitAnalyzer couldn't read."
        }
    }
}

/// Sends a request and returns the body with its HTTP response. Tests replace this.
protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw StravaError.offline }
            return (data, http)
        } catch is URLError {
            throw StravaError.offline
        }
    }
}

/// Strava's answer about an upload, both when it is sent and while it is processed.
struct StravaUpload: Decodable, Sendable {
    let id: Int64
    var error: String?
    var activityId: Int64?

    /// Why Strava refused the file, or nil if it hasn't.
    var failure: StravaError? {
        guard let error, !error.isEmpty else { return nil }
        if error.localizedCaseInsensitiveContains("duplicate") {
            // "run.fit duplicate of activity 123", or the same with a link to /activities/123.
            let id = error.firstMatch(of: #/activit(?:y|ies)[ /](\d+)/#).flatMap { Int64($0.1) }
            return .duplicate(id)
        }
        return .uploadRejected(error.replacing(#/<[^>]*>/#, with: ""))
    }
}

/// Strava's web API: the sign-in exchange, authenticated reads and uploads.
///
/// All of Strava's addresses live here. Strava is moving the API to a new host
/// during 2027, so only `apiBase` should need changing.
struct StravaAPI: Sendable {
    static let callbackScheme = "fitanalyzer"
    /// Strava checks the host of the redirect against the application's
    /// "Authorization Callback Domain"; `localhost` is always allowed.
    static let redirectURI = "fitanalyzer://localhost/strava"
    static let scope = "activity:read,activity:read_all"
    /// Asked for only when the user first uploads an activity.
    static let uploadScope = scope + ",activity:write"

    var authorizeURL = URL(string: "https://www.strava.com/oauth/authorize")!
    var revokeURL = URL(string: "https://www.strava.com/oauth/revoke")!
    var apiBase = URL(string: "https://www.strava.com/api/v3")!
    let transport: HTTPTransport

    // MARK: Sign-in

    /// The page on strava.com where the user approves access.
    func authorizationURL(clientID: String, state: String, forUpload: Bool = false) -> URL {
        var components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "approval_prompt", value: "auto"),
            URLQueryItem(name: "scope", value: forUpload ? Self.uploadScope : Self.scope),
            URLQueryItem(name: "state", value: state),
        ]
        return components.url!
    }

    /// Reads the one-time code out of the address Strava sent the user back to.
    static func code(fromCallback url: URL, state: String) throws -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        // The state proves the redirect answers the request this app made.
        guard value("state") == state else { throw StravaError.signInFailed }
        guard value("error") == nil, let code = value("code"), !code.isEmpty else { throw StravaError.signInFailed }
        // The user can untick permissions on Strava's page.
        let granted = scopes(fromCallback: url)
        guard granted.contains("activity:read") || granted.contains("activity:read_all") else {
            throw StravaError.missingPermission
        }
        return code
    }

    /// The permissions the user agreed to on Strava's page.
    static func scopes(fromCallback url: URL) -> [String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let scope = items.first { $0.name == "scope" }?.value ?? ""
        return scope.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
    }

    private struct TokenResponse: Decodable {
        struct Athlete: Decodable {
            let firstname: String?
            let lastname: String?
        }
        let accessToken: String
        let refreshToken: String
        let expiresAt: Double
        let athlete: Athlete?

        var tokens: StravaTokens {
            StravaTokens(accessToken: accessToken, refreshToken: refreshToken,
                         expiresAt: Date(timeIntervalSince1970: expiresAt))
        }
    }

    private func token(_ fields: [String: String], credentials: StravaCredentials) async throws -> TokenResponse {
        var request = URLRequest(url: apiBase.appendingPathComponent("oauth/token"))
        request.httpMethod = "POST"
        var form = fields
        form["client_id"] = credentials.clientID
        form["client_secret"] = credentials.clientSecret
        request.httpBody = Self.formEncoded(form)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await transport.send(request)
        try Self.check(response)
        return try Self.decode(data)
    }

    /// Trades the one-time code for tokens. Returns the athlete's name for display.
    func exchange(code: String, credentials: StravaCredentials) async throws -> (tokens: StravaTokens, athleteName: String?) {
        do {
            let response = try await token(["grant_type": "authorization_code", "code": code], credentials: credentials)
            let name = [response.athlete?.firstname, response.athlete?.lastname]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            return (response.tokens, name.isEmpty ? nil : name)
        } catch StravaError.accessLost, StravaError.server(400) {
            throw StravaError.badCredentials
        }
    }

    /// Gets a new access token. Strava may replace the refresh token at the same
    /// time, which makes the old one useless, so the result must be saved.
    func refresh(_ tokens: StravaTokens, credentials: StravaCredentials) async throws -> StravaTokens {
        do {
            return try await token(["grant_type": "refresh_token", "refresh_token": tokens.refreshToken],
                                   credentials: credentials).tokens
        } catch StravaError.server(400) {
            throw StravaError.accessLost
        }
    }

    /// Withdraws the app's access to the athlete's account.
    func revoke(_ tokens: StravaTokens, credentials: StravaCredentials) async throws {
        var request = URLRequest(url: revokeURL)
        request.httpMethod = "POST"
        let login = Data("\(credentials.clientID):\(credentials.clientSecret)".utf8).base64EncodedString()
        request.setValue("Basic \(login)", forHTTPHeaderField: "Authorization")
        request.httpBody = Self.formEncoded(["token": tokens.refreshToken, "token_type_hint": "refresh_token"])
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await transport.send(request)
        try Self.check(response)
    }

    // MARK: Reading

    /// An authenticated GET. The token travels in a header, never in the address.
    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [], accessToken: String) async throws -> T {
        var components = URLComponents(url: apiBase.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport.send(request)
        try Self.check(response)
        return try Self.decode(data)
    }

    // MARK: Uploading

    /// Sends a FIT file to become a new activity. Strava processes it afterwards.
    func upload(_ file: Data, fields: [String: String], accessToken: String) async throws -> StravaUpload {
        let boundary = "FitAnalyzer-\(UUID().uuidString)"
        var body = Data()
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"activity.fit\"\r\n".utf8))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(file)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: apiBase.appendingPathComponent("uploads"))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport.send(request)
        // A refused file can come back as an error status with the reason inside.
        if response.statusCode == 400, let refusal: StravaUpload = try? Self.decode(data), let failure = refusal.failure {
            throw failure
        }
        try Self.check(response)
        return try Self.decode(data)
    }

    // MARK: Helpers

    private static func check(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw StravaError.accessLost
        case 404:
            throw StravaError.notFound
        case 429:
            // "used in this 15 minutes, used today" against "limit per 15 minutes, limit per day".
            func daily(_ header: String) -> Int? {
                let parts = response.value(forHTTPHeaderField: header)?.split(separator: ",") ?? []
                return parts.count == 2 ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
            }
            var overDaily = false
            for kind in ["X-ReadRateLimit", "X-RateLimit"] {
                if let used = daily("\(kind)-Usage"), let limit = daily("\(kind)-Limit"), used >= limit { overDaily = true }
            }
            throw StravaError.rateLimited(daily: overDaily)
        default:
            throw StravaError.server(response.statusCode)
        }
    }

    private static func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw StravaError.unreadable
        }
    }

    static func formEncoded(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        let pairs = fields.sorted { $0.key < $1.key }.map { "\(escape($0.key))=\(escape($0.value))" }
        return Data(pairs.joined(separator: "&").utf8)
    }
}
