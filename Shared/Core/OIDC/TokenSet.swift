import Foundation

/// Token endpoint response (RFC 6749 §5.1 plus `id_token`).
struct TokenResponse: Decodable, Sendable {
    var idToken: String?
    var accessToken: String?
    var refreshToken: String?
    var expiresIn: Double?
    var tokenType: String?

    enum CodingKeys: String, CodingKey {
        case idToken = "id_token"
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case tokenType = "token_type"
    }
}

/// ID token claims used for display, the sign-in nonce and proxy-token expiry.
struct IDTokenClaims: Decodable, Equatable, Sendable {
    var exp: Double?
    var iat: Double?
    var nonce: String?
    var name: String?
    var email: String?
    var preferredUsername: String?

    enum CodingKeys: String, CodingKey {
        case exp, iat, nonce, name, email
        case preferredUsername = "preferred_username"
    }

    static func decode(from jwt: String) -> IDTokenClaims? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let data = Data(base64URLEncoded: String(parts[1])) else { return nil }
        return try? JSONDecoder().decode(IDTokenClaims.self, from: data)
    }

    var displayName: String? { name ?? preferredUsername ?? email }
}

/// What Siphon keeps in the Keychain.
struct TokenSet: Codable, Equatable, Sendable {
    var idToken: String
    var refreshToken: String?
    var accessToken: String?
    var accessTokenExpiresAt: Date?
    /// The API audience requested when the user signed in. Older sets omit it.
    var apiAudience: String?
    /// When the ID token expires.
    var expiresAt: Date
    /// When this set was issued; used to pick the newer of two sets when the
    /// app and the extension refresh concurrently.
    var obtainedAt: Date

    /// Seconds before expiry at which we refresh proactively.
    static let refreshLeeway: TimeInterval = 120

    init(idToken: String, refreshToken: String?, accessToken: String? = nil, expiresAt: Date, obtainedAt: Date) {
        self.idToken = idToken
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.obtainedAt = obtainedAt
    }

    /// Builds a set from a token response. Expiry comes from the ID token's
    /// `exp` (that's what we send), falling back to `expires_in`. Refresh
    /// responses may omit `refresh_token`; then the previous one is kept.
    init(response: TokenResponse, previousRefreshToken: String? = nil, apiAudience: String? = nil, now: Date = Date()) throws {
        guard let idToken = response.idToken, !idToken.isEmpty else {
            throw SiphonError.oidc("The identity provider returned no ID token.")
        }
        let claims = IDTokenClaims.decode(from: idToken)
        let expiry = claims?.exp.map { Date(timeIntervalSince1970: $0) }
            ?? now.addingTimeInterval(response.expiresIn ?? 300)
        self.init(
            idToken: idToken,
            refreshToken: response.refreshToken ?? previousRefreshToken,
            accessToken: response.accessToken,
            expiresAt: expiry,
            obtainedAt: now
        )
        self.apiAudience = apiAudience
        if let lifetime = response.expiresIn, lifetime.isFinite, lifetime > 0 {
            accessTokenExpiresAt = now.addingTimeInterval(lifetime)
        }
        if apiAudience != nil, bearer(for: apiAudience) == nil {
            throw SiphonError.oidc("The identity provider returned no usable MeTube access token.")
        }
    }

    func bearer(for audience: String?) -> String? {
        guard apiAudience == audience else { return nil }
        guard audience != nil else { return idToken }
        guard accessTokenExpiresAt != nil, let accessToken, !accessToken.isEmpty else { return nil }
        return accessToken
    }

    func needsRefresh(at now: Date = Date()) -> Bool {
        let bearerExpiry = apiAudience == nil ? expiresAt : accessTokenExpiresAt ?? .distantPast
        return now.addingTimeInterval(Self.refreshLeeway) >= bearerExpiry
    }

    var claims: IDTokenClaims? { IDTokenClaims.decode(from: idToken) }
}
