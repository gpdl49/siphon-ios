import Foundation

struct OIDCConfiguration: Equatable, Sendable {
    var issuer: URL
    var clientID: String
    var redirectURI: URL
    var postLogoutRedirectURI: URL
    var apiAudience: String? = nil

    var scopes: [String] {
        let base = ["openid", "profile", "email", "offline_access"]
        guard let apiAudience else { return base }
        return base + ["urn:zitadel:iam:org:project:id:\(apiAudience):aud", "urn:zitadel:iam:org:projects:roles"]
    }
}

struct OIDCDiscovery: Decodable, Equatable, Sendable {
    var authorizationEndpoint: URL
    var tokenEndpoint: URL
    var endSessionEndpoint: URL?

    enum CodingKeys: String, CodingKey {
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case endSessionEndpoint = "end_session_endpoint"
    }
}

enum OIDCError: Error, Equatable, Sendable {
    /// The refresh token was rejected (expired, revoked, or already rotated).
    case invalidGrant
    case server(String)
}

/// Network side of OIDC; abstracted so `AuthManager` can be tested.
protocol OIDCService: Sendable {
    func discover() async throws -> OIDCDiscovery
    func exchange(code: String, verifier: String, discovery: OIDCDiscovery) async throws -> TokenResponse
    func refresh(refreshToken: String, discovery: OIDCDiscovery) async throws -> TokenResponse
}

/// Minimal public-client OIDC: Authorization Code + PKCE, refresh, logout.
struct OIDCClient: OIDCService {
    let configuration: OIDCConfiguration
    var session: URLSession = .shared

    func discover() async throws -> OIDCDiscovery {
        let url = configuration.issuer.appending(path: ".well-known/openid-configuration")
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SiphonError.oidc("Could not load the sign-in configuration from \(configuration.issuer.host() ?? "the issuer").")
        }
        do {
            return try JSONDecoder().decode(OIDCDiscovery.self, from: data)
        } catch {
            throw SiphonError.oidc("Invalid sign-in configuration.")
        }
    }

    func exchange(code: String, verifier: String, discovery: OIDCDiscovery) async throws -> TokenResponse {
        try await tokenRequest(discovery.tokenEndpoint, form: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": configuration.redirectURI.absoluteString,
            "client_id": configuration.clientID,
            "code_verifier": verifier,
        ])
    }

    func refresh(refreshToken: String, discovery: OIDCDiscovery) async throws -> TokenResponse {
        try await tokenRequest(discovery.tokenEndpoint, form: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": configuration.clientID,
            "scope": configuration.scopes.joined(separator: " "),
        ])
    }

    private func tokenRequest(_ endpoint: URL, form: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formEncode(form).utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let error = try? JSONDecoder().decode(OAuthErrorBody.self, from: data)
            if error?.error == "invalid_grant" { throw OIDCError.invalidGrant }
            throw OIDCError.server(error?.errorDescription ?? error?.error ?? "HTTP \(status)")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    // MARK: Pure helpers (unit tested)

    static func authorizationURL(discovery: OIDCDiscovery, configuration: OIDCConfiguration, pkce: PKCE, state: String, nonce: String) -> URL? {
        guard var components = URLComponents(url: discovery.authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let existing = components.queryItems ?? []
        components.queryItems = existing + [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI.absoluteString),
            URLQueryItem(name: "scope", value: configuration.scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: pkce.method),
        ]
        return components.url
    }

    /// Extracts the authorization code from the redirect, checking `state`.
    static func authorizationCode(from callback: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw SiphonError.oidc(value("error_description") ?? error)
        }
        guard value("state") == expectedState else { throw SiphonError.oidc("State mismatch; please try again.") }
        guard let code = value("code"), !code.isEmpty else { throw SiphonError.oidc("No authorization code returned.") }
        return code
    }

    static func endSessionURL(discovery: OIDCDiscovery, configuration: OIDCConfiguration, idTokenHint: String?) -> URL? {
        guard let endpoint = discovery.endSessionEndpoint,
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        if let idTokenHint { items.append(URLQueryItem(name: "id_token_hint", value: idTokenHint)) }
        items.append(URLQueryItem(name: "post_logout_redirect_uri", value: configuration.postLogoutRedirectURI.absoluteString))
        items.append(URLQueryItem(name: "client_id", value: configuration.clientID))
        components.queryItems = items
        return components.url
    }

    static func formEncode(_ form: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return form.sorted { $0.key < $1.key }
            .map { key, value in
                "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
            }
            .joined(separator: "&")
    }
}

private struct OAuthErrorBody: Decodable {
    var error: String?
    var errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}
