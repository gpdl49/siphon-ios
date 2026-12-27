import Foundation
import Testing
@testable import Siphon

/// Scripted OIDC endpoint that counts refreshes.
final class FakeOIDCService: OIDCService, @unchecked Sendable {
    private let lock = NSLock()
    private var _refreshCount = 0
    var refreshCount: Int { lock.withLock { _refreshCount } }
    let refreshResult: @Sendable (String) throws -> TokenResponse
    let delay: Duration

    init(delay: Duration = .zero, refreshResult: @escaping @Sendable (String) throws -> TokenResponse) {
        self.delay = delay
        self.refreshResult = refreshResult
    }

    func discover() async throws -> OIDCDiscovery {
        OIDCDiscovery(
            authorizationEndpoint: URL(string: "https://idp.test/authorize")!,
            tokenEndpoint: URL(string: "https://idp.test/token")!,
            endSessionEndpoint: nil
        )
    }

    func exchange(code: String, verifier: String, discovery: OIDCDiscovery) async throws -> TokenResponse {
        TokenResponse(idToken: makeJWT(["exp": Date().timeIntervalSince1970 + 3600]))
    }

    func refresh(refreshToken: String, discovery: OIDCDiscovery) async throws -> TokenResponse {
        lock.withLock { _refreshCount += 1 }
        if delay > .zero { try await Task.sleep(for: delay) }
        return try refreshResult(refreshToken)
    }
}

struct AuthManagerTests {
    let config = OIDCConfiguration(
        issuer: URL(string: "https://idp.test")!,
        clientID: "c",
        redirectURI: URL(string: "x://cb")!,
        postLogoutRedirectURI: URL(string: "x://out")!
    )

    func tokens(id: String, expiresIn: TimeInterval, obtainedAgo: TimeInterval = 0, refresh: String? = "r1") -> TokenSet {
        TokenSet(idToken: id, refreshToken: refresh, expiresAt: Date().addingTimeInterval(expiresIn), obtainedAt: Date().addingTimeInterval(-obtainedAgo))
    }

    static func freshResponse(_ refresh: String) -> TokenResponse {
        TokenResponse(idToken: makeJWT(["exp": Date().timeIntervalSince1970 + 3600, "rt": refresh]), refreshToken: "rotated")
    }

    @Test func returnsValidTokenWithoutRefreshing() async throws {
        let service = FakeOIDCService { Self.freshResponse($0) }
        let auth = AuthManager(configuration: config, service: service, store: InMemoryTokenStore(tokens(id: "valid", expiresIn: 3600)))
        #expect(try await auth.validBearerToken() == "valid")
        #expect(service.refreshCount == 0)
    }

    @Test func refreshesNearExpiryAndStores() async throws {
        let store = InMemoryTokenStore(tokens(id: "old", expiresIn: 30))
        let service = FakeOIDCService { Self.freshResponse($0) }
        let auth = AuthManager(configuration: config, service: service, store: store)
        let token = try await auth.validBearerToken()
        #expect(token != "old")
        #expect(service.refreshCount == 1)
        #expect(store.load()?.idToken == token)
        #expect(store.load()?.refreshToken == "rotated")
    }

    @Test func acceptsTokenRefreshedByAnotherProcess() async throws {
        // The extension already replaced the rejected token in the keychain.
        let store = InMemoryTokenStore(tokens(id: "from-extension", expiresIn: 3600))
        let service = FakeOIDCService { Self.freshResponse($0) }
        let auth = AuthManager(configuration: config, service: service, store: store)
        #expect(try await auth.refresh(rejecting: "rejected-old") == "from-extension")
        #expect(service.refreshCount == 0)
    }

    @Test func refreshesWhenStoredTokenIsTheRejectedOne() async throws {
        let store = InMemoryTokenStore(tokens(id: "rejected", expiresIn: 3600))
        let service = FakeOIDCService { Self.freshResponse($0) }
        let auth = AuthManager(configuration: config, service: service, store: store)
        #expect(try await auth.refresh(rejecting: "rejected") != "rejected")
        #expect(service.refreshCount == 1)
    }

    @Test func concurrentRefreshesShareOneRequest() async throws {
        let store = InMemoryTokenStore(tokens(id: "old", expiresIn: 10))
        let service = FakeOIDCService(delay: .milliseconds(100)) { Self.freshResponse($0) }
        let auth = AuthManager(configuration: config, service: service, store: store)
        async let a = auth.validBearerToken()
        async let b = auth.validBearerToken()
        async let c = auth.refresh(rejecting: "old")
        let results = try await [a, b, c]
        #expect(Set(results).count == 1)
        #expect(service.refreshCount == 1)
    }

    @Test func invalidGrantSignsOut() async throws {
        let store = InMemoryTokenStore(tokens(id: "old", expiresIn: 10))
        let service = FakeOIDCService { _ in throw OIDCError.invalidGrant }
        let auth = AuthManager(configuration: config, service: service, store: store)
        await #expect(throws: SiphonError.notSignedIn) { try await auth.validBearerToken() }
        #expect(store.load() == nil)
    }

    @Test func invalidGrantAcceptsNewerTokenFromOtherProcess() async throws {
        let store = InMemoryTokenStore(tokens(id: "old", expiresIn: 10, obtainedAgo: 3000))
        let newer = tokens(id: "extension-won", expiresIn: 3600)
        // While our refresh is in flight, the other process rotates first.
        let service = FakeOIDCService { _ in
            store.save(newer)
            throw OIDCError.invalidGrant
        }
        let auth = AuthManager(configuration: config, service: service, store: store)
        #expect(try await auth.validBearerToken() == "extension-won")
        #expect(store.load() == newer)
    }

    @Test func noSessionMeansNotSignedIn() async {
        let auth = AuthManager(configuration: config, service: FakeOIDCService { Self.freshResponse($0) }, store: InMemoryTokenStore())
        await #expect(throws: SiphonError.notSignedIn) { try await auth.validBearerToken() }
    }

    @Test func nativeSessionUsesOpaqueAccessTokenAndRefreshesRejectedBearer() async throws {
        var native = config
        native.apiAudience = "12345"
        let response = TokenResponse(idToken: "id", accessToken: "opaque-old", refreshToken: "r1", expiresIn: 3600)
        let store = InMemoryTokenStore(try TokenSet(response: response, apiAudience: native.apiAudience))
        let service = FakeOIDCService { _ in
            TokenResponse(idToken: "id", accessToken: "opaque-new", expiresIn: 3600)
        }
        let auth = AuthManager(configuration: native, service: service, store: store)
        let client = MeTubeClient(baseURL: URL(string: AppConfig.defaultServerURLString)!, auth: auth)
        #expect(try await client.authorizationHeaders() == ["Authorization": "Bearer opaque-old"])
        let fresh = try await client.authenticated { token in
            if token == "opaque-old" { throw SiphonError.notSignedIn }
            return token
        }
        #expect(fresh == "opaque-new")
        #expect(service.refreshCount == 1)
        await #expect(throws: SiphonError.accessDenied) {
            try await client.authenticated { _ -> Void in throw SiphonError.accessDenied }
        }
        #expect(service.refreshCount == 1)
    }

    @Test func nativeConfigurationRequiresFreshSignInForProxySession() async throws {
        var native = config
        native.apiAudience = "12345"
        let legacy = try TokenSet(response: TokenResponse(idToken: "id", accessToken: "old", expiresIn: 3600))
        let service = FakeOIDCService { Self.freshResponse($0) }
        let auth = AuthManager(configuration: native, service: service, store: InMemoryTokenStore(legacy))
        #expect(!(await auth.hasSession))
        await #expect(throws: SiphonError.notSignedIn) { try await auth.validBearerToken() }
        #expect(service.refreshCount == 0)
        let signIn = try await auth.beginSignIn()
        let scope = URLComponents(url: signIn.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "scope" }?.value
        #expect(scope == "openid profile email offline_access urn:zitadel:iam:org:project:id:12345:aud urn:zitadel:iam:org:projects:roles")
    }

    @Test func nativeExpiryUsesAccessTokenLifetime() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let response = TokenResponse(idToken: makeJWT(["exp": 1_800_003_600]), accessToken: "opaque", expiresIn: 130)
        let tokens = try TokenSet(response: response, apiAudience: "12345", now: now)
        #expect(!tokens.needsRefresh(at: now))
        #expect(tokens.needsRefresh(at: now.addingTimeInterval(10)))
        #expect(tokens.bearer(for: nil) == nil)
        #expect(throws: SiphonError.self) {
            try TokenSet(response: TokenResponse(idToken: "id", expiresIn: 3600), apiAudience: "12345", now: now)
        }
    }
}

struct AutoSavePolicyTests {
    @Test func onlyNewUnsavedFinishedItems() {
        let enabled = Date(timeIntervalSince1970: 1_765_000_000)
        func item(_ key: String, _ status: String, at seconds: Int, file: String? = "f.mp4") -> HistoryItem {
            var item = HistoryItem(url: key, title: key, status: status, filename: file)
            item.timestamp = seconds * 1_000_000_000
            return item
        }
        let done = [
            item("old", "finished", at: 1_764_000_000),
            item("new", "finished", at: 1_766_000_000),
            item("saved", "finished", at: 1_766_000_000),
            item("failed", "error", at: 1_766_000_000, file: nil),
            item("tried", "finished", at: 1_766_000_000),
        ]
        let picked = AutoSavePolicy.candidates(done: done, enabledAt: enabled, isSaved: { $0.id == "saved" }, alreadyAttempted: ["tried"])
        #expect(picked.map(\.id) == ["new"])
        #expect(AutoSavePolicy.candidates(done: done, enabledAt: nil, isSaved: { _ in false }, alreadyAttempted: []).isEmpty)
    }
}
