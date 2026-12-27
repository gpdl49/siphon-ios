import Foundation

/// Owns the OIDC session: hands out API bearer tokens, refreshes them, and
/// runs the sign-in / sign-out flows (the UI part lives in the app).
///
/// The app and the Share Extension are separate processes sharing one
/// Keychain item. Each refresh re-reads the Keychain first and accepts a set
/// the other process saved, and an `invalid_grant` is forgiven if a newer set
/// appeared meanwhile (the other side won a refresh-token rotation race).
actor AuthManager {
    struct PendingSignIn: Sendable {
        let url: URL
        let pkce: PKCE
        let state: String
        let nonce: String
        let discovery: OIDCDiscovery
    }

    nonisolated let configuration: OIDCConfiguration
    nonisolated var issuerHost: String? { configuration.issuer.host() }

    private let service: any OIDCService
    private let store: any TokenStoring
    private var discovery: OIDCDiscovery?
    private var refreshTask: Task<TokenSet, any Error>?

    init(configuration: OIDCConfiguration, service: (any OIDCService)? = nil, store: any TokenStoring = KeychainTokenStore()) {
        self.configuration = configuration
        self.service = service ?? OIDCClient(configuration: configuration)
        self.store = store
    }

    /// The manager for this build, or nil when no client ID is configured.
    static func makeDefault() -> AuthManager? {
        AppConfig.oidcConfiguration.map { AuthManager(configuration: $0) }
    }

    // MARK: Tokens

    var tokens: TokenSet? {
        guard let stored = store.load(), bearer(from: stored) != nil else { return nil }
        return stored
    }
    var hasSession: Bool { tokens != nil }

    /// A token good for at least `TokenSet.refreshLeeway` seconds.
    func validBearerToken(now: Date = Date()) async throws -> String {
        guard let current = tokens, let token = bearer(from: current) else { throw SiphonError.notSignedIn }
        if !current.needsRefresh(at: now) { return token }
        return try await refresh(rejecting: token)
    }

    /// Refreshes because `token` is expiring or was rejected. Concurrent
    /// callers in this process share one refresh.
    func refresh(rejecting token: String? = nil) async throws -> String {
        if let refreshTask { return try await refreshedBearer(from: refreshTask) }
        let task = Task { try await self.performRefresh(rejecting: token) }
        refreshTask = task
        defer { refreshTask = nil }
        return try await refreshedBearer(from: task)
    }

    private func refreshedBearer(from task: Task<TokenSet, any Error>) async throws -> String {
        guard let token = bearer(from: try await task.value) else { throw SiphonError.notSignedIn }
        return token
    }

    private func bearer(from tokens: TokenSet) -> String? {
        tokens.bearer(for: configuration.apiAudience)
    }

    private func performRefresh(rejecting token: String?) async throws -> TokenSet {
        guard let current = tokens else { throw SiphonError.notSignedIn }
        // Another process (or an earlier call) already replaced the token.
        if let token, bearer(from: current) != token, !current.needsRefresh() { return current }
        guard let refreshToken = current.refreshToken else {
            store.delete()
            throw SiphonError.notSignedIn
        }
        do {
            let response = try await service.refresh(refreshToken: refreshToken, discovery: try await loadDiscovery())
            let fresh = try TokenSet(response: response, previousRefreshToken: refreshToken, apiAudience: configuration.apiAudience)
            store.save(fresh)
            return fresh
        } catch OIDCError.invalidGrant {
            if let latest = tokens, latest.obtainedAt > current.obtainedAt, !latest.needsRefresh() {
                return latest
            }
            store.delete()
            throw SiphonError.notSignedIn
        } catch OIDCError.server(let message) {
            throw SiphonError.oidc(message)
        }
        // Network errors propagate and keep the stored session.
    }

    func clearSession() {
        store.delete()
    }

    // MARK: Sign-in / sign-out

    func beginSignIn() async throws -> PendingSignIn {
        let discovery = try await loadDiscovery()
        let pkce = PKCE()
        let state = PKCE.randomURLSafeString(byteCount: 16)
        let nonce = PKCE.randomURLSafeString(byteCount: 16)
        guard let url = OIDCClient.authorizationURL(discovery: discovery, configuration: configuration, pkce: pkce, state: state, nonce: nonce) else {
            throw SiphonError.oidc("Could not build the sign-in URL.")
        }
        return PendingSignIn(url: url, pkce: pkce, state: state, nonce: nonce, discovery: discovery)
    }

    @discardableResult
    func completeSignIn(_ pending: PendingSignIn, callbackURL: URL) async throws -> TokenSet {
        let code = try OIDCClient.authorizationCode(from: callbackURL, expectedState: pending.state)
        let response: TokenResponse
        do {
            response = try await service.exchange(code: code, verifier: pending.pkce.verifier, discovery: pending.discovery)
        } catch let error as OIDCError {
            throw SiphonError.oidc(error == .invalidGrant ? "The sign-in code expired; please try again." : "\(error)")
        }
        let tokens = try TokenSet(response: response, apiAudience: configuration.apiAudience)
        if let nonce = tokens.claims?.nonce, nonce != pending.nonce {
            throw SiphonError.oidc("Nonce mismatch; please try again.")
        }
        store.save(tokens)
        return tokens
    }

    /// Forgets the local session and returns the IdP logout URL to open.
    func signOut() async -> URL? {
        let hint = store.load()?.idToken
        store.delete()
        guard let discovery = try? await loadDiscovery() else { return nil }
        return OIDCClient.endSessionURL(discovery: discovery, configuration: configuration, idTokenHint: hint)
    }

    private func loadDiscovery() async throws -> OIDCDiscovery {
        if let discovery { return discovery }
        let loaded = try await service.discover()
        discovery = loaded
        return loaded
    }
}
