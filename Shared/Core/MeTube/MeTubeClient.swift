import Foundation

/// Async client for the MeTube HTTP API.
///
/// Authenticated requests use the bearer selected by the build's OIDC configuration.
struct MeTubeClient: Sendable {
    let baseURL: URL
    let auth: AuthManager?
    let session: URLSession
    var usesNativeAuth: Bool { auth?.configuration.apiAudience != nil }

    init(baseURL: URL, auth: AuthManager?, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.auth = auth
        self.session = session
    }

    // MARK: Endpoints

    func add(_ request: AddRequest) async throws -> AddOutcome {
        let data = try await send(post("add", body: request))
        let response: StatusResponse
        do {
            response = try JSONDecoder().decode(StatusResponse.self, from: data)
        } catch {
            throw SiphonError.decoding("add: \(error.localizedDescription)")
        }
        guard response.status == "ok" else { throw SiphonError.server(response.msg ?? "MeTube rejected the download.") }
        if let msg = response.msg, !msg.isEmpty { return .alreadyQueued(msg) }
        return .added
    }

    func history() async throws -> History {
        let data = try await send(URLRequest(url: endpoint("history")))
        do {
            return try JSONDecoder().decode(History.self, from: data)
        } catch {
            throw SiphonError.decoding("history: \(error.localizedDescription)")
        }
    }

    func delete(ids: [String], scope: DeleteScope, deleteFiles: Bool) async throws {
        let data = try await send(post("delete", body: DeleteRequest(ids: ids, scope: scope, deleteFiles: deleteFiles)))
        if let response = try? JSONDecoder().decode(StatusResponse.self, from: data), response.status != "ok" {
            throw SiphonError.server(response.msg ?? "MeTube could not delete the item.")
        }
    }

    func version() async throws -> VersionInfo {
        let data = try await send(URLRequest(url: endpoint("version")))
        do {
            return try JSONDecoder().decode(VersionInfo.self, from: data)
        } catch {
            throw SiphonError.decoding("version: \(error.localizedDescription)")
        }
    }

    // MARK: Files

    func downloadURL(for item: HistoryItem) -> URL? {
        guard let filename = item.filename, !filename.isEmpty else { return nil }
        return Self.downloadURL(base: baseURL, filename: filename)
    }

    /// `<base>/download/<filename>` with every path segment percent-encoded
    /// (only RFC 3986 unreserved characters are left as-is) and `/` kept.
    static func downloadURL(base: URL, filename: String) -> URL? {
        let segments = filename.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !segments.isEmpty else { return nil }
        let encoded = segments.map { $0.addingPercentEncoding(withAllowedCharacters: unreserved) ?? $0 }
        var root = base.absoluteString
        while root.hasSuffix("/") { root.removeLast() }
        return URL(string: root + "/download/" + encoded.joined(separator: "/"))
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Headers for requests made outside this client (background downloads,
    /// AVPlayer). Refreshes the token first if it is close to expiry.
    func authorizationHeaders() async throws -> [String: String] {
        guard let auth else { return [:] }
        try checkNativeServer()
        return ["Authorization": "Bearer \(try await auth.validBearerToken())"]
    }

    // MARK: Transport

    func endpoint(_ path: String) -> URL {
        baseURL.appending(path: path)
    }

    private func post(_ path: String, body: some Encodable) throws -> URLRequest {
        var request = URLRequest(url: endpoint(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        try await authenticated { token in try await perform(request, token: token) }
    }

    /// Shared by JSON requests and file-backed clip transfers.
    func authenticated<Value: Sendable>(
        _ operation: @Sendable (String?) async throws -> Value
    ) async throws -> Value {
        guard let auth else { return try await operation(nil) }
        try checkNativeServer()
        let token = try await auth.validBearerToken()
        do {
            return try await operation(token)
        } catch let error as SiphonError where error == .notSignedIn || (error == .accessDenied && !usesNativeAuth) {
            // The token was rejected. Refresh (or pick up another process's
            // refresh) and retry exactly once.
            let fresh = try await auth.refresh(rejecting: token)
            do {
                return try await operation(fresh)
            } catch SiphonError.notSignedIn {
                await auth.clearSession()
                throw SiphonError.notSignedIn
            }
        }
    }

    private func checkNativeServer() throws {
        guard usesNativeAuth else { return }
        guard baseURL.scheme?.lowercased() == "https", baseURL.user == nil, baseURL.password == nil,
              baseURL == ServerURL.normalize(AppConfig.defaultServerURLString) else {
            throw SiphonError.server("Native sign-in requires the HTTPS MeTube server configured for this build. Use the default server in Settings.")
        }
    }

    /// Performs one request without following redirects. 401/redirect-to-IdP
    /// map to `.notSignedIn`, 403 to `.accessDenied`.
    private func perform(_ request: URLRequest, token: String?) async throws -> Data {
        var request = request
        if usesNativeAuth { request.httpShouldHandleCookies = false }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let (data, response) = try await session.data(for: request, delegate: NoRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else { throw SiphonError.http(0) }
        let issuerHost = auth?.issuerHost
        switch ResponseClassifier.classify(status: http.statusCode, location: http.value(forHTTPHeaderField: "Location"), issuerHost: issuerHost) {
        case .success:
            return data
        case .authRequired:
            throw SiphonError.notSignedIn
        case .forbidden:
            throw SiphonError.accessDenied
        case .unexpectedRedirect(let location):
            throw SiphonError.unexpectedRedirect(location)
        case .failure(let status):
            // MeTube returns validation errors as plain text with a 400.
            let text = String(data: data.prefix(500), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if (400..<500).contains(status), !text.isEmpty, !text.hasPrefix("<") { throw SiphonError.server(text) }
            throw SiphonError.http(status)
        }
    }
}

/// Refuses every redirect so the 3xx response reaches the classifier.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
