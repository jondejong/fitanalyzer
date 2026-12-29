import Foundation
@testable import FitAnalyzer

/// Keeps secrets in memory, so tests never touch the real Keychain.
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private(set) var writes = 0

    func read() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    func write(_ data: Data?) throws {
        lock.lock(); defer { lock.unlock() }
        self.data = data
        writes += 1
    }

    var secrets: StravaSecrets? {
        lock.lock(); defer { lock.unlock() }
        return data.flatMap { try? JSONDecoder().decode(StravaSecrets.self, from: $0) }
    }
}

/// Answers requests from a closure and remembers what was asked.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = "{}"
    }

    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let handler: @Sendable (URLRequest) -> Reply

    init(_ handler: @escaping @Sendable (URLRequest) -> Reply) {
        self.handler = handler
    }

    var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    private func record(_ request: URLRequest) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(request)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        record(request)
        let reply = handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: reply.headers)!
        return (Data(reply.body.utf8), response)
    }
}

extension URLRequest {
    /// The fields of a form-encoded body.
    var form: [String: String] {
        let body = String(decoding: httpBody ?? Data(), as: UTF8.self)
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        return fields
    }

    func query(_ name: String) -> String? {
        URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }
}

// Made-up values: nothing here is a real key.
let testCredentials = StravaCredentials(clientID: "12345", clientSecret: "test-secret")

func tokenJSON(access: String, refresh: String, expiresAt: Double, athlete: Bool = false) -> String {
    let athleteJSON = athlete ? #", "athlete": {"id": 7, "firstname": "Test", "lastname": "Runner"}"# : ""
    return #"{"token_type": "Bearer", "access_token": "\#(access)", "refresh_token": "\#(refresh)", "expires_at": \#(expiresAt), "expires_in": 21600\#(athleteJSON)}"#
}

func decodeStrava<T: Decodable>(_ json: String) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(T.self, from: Data(json.utf8))
}
