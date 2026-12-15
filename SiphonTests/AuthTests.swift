import Foundation
import Testing
@testable import Siphon

/// Builds an unsigned JWT with the given payload claims.
func makeJWT(_ claims: [String: Any]) -> String {
    let header = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8).base64URLEncodedString()
    let payload = (try? JSONSerialization.data(withJSONObject: claims)) ?? Data()
    return "\(header).\(payload.base64URLEncodedString()).signature"
}

struct PKCETests {
    @Test func matchesRFC7636Vector() {
        // RFC 7636 Appendix B.
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(pkce.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(pkce.method == "S256")
    }

    @Test func generatesValidRandomVerifiers() {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let a = PKCE(), b = PKCE()
        #expect(a.verifier != b.verifier)
        #expect((43...128).contains(a.verifier.count))
        #expect(a.verifier.unicodeScalars.allSatisfy(allowed.contains))
        #expect(a.challenge == PKCE.challenge(for: a.verifier))
        #expect(!a.challenge.contains("="))
    }

    @Test func base64URLRoundTrips() {
        let data = Data([0xFB, 0xFF, 0xBF, 0x00, 0x01])
        let encoded = data.base64URLEncodedString()
        #expect(!encoded.contains("+") && !encoded.contains("/") && !encoded.contains("="))
        #expect(Data(base64URLEncoded: encoded) == data)
    }
}

struct OIDCRequestTests {
    let config = OIDCConfiguration(
        issuer: URL(string: "https://z.vidur.xyz")!,
        clientID: "client-123",
        redirectURI: URL(string: "xyz.vidur.siphon://oauth/callback")!,
        postLogoutRedirectURI: URL(string: "xyz.vidur.siphon://oauth/logout")!
    )
    let discovery = OIDCDiscovery(
        authorizationEndpoint: URL(string: "https://z.vidur.xyz/oauth/v2/authorize")!,
        tokenEndpoint: URL(string: "https://z.vidur.xyz/oauth/v2/token")!,
        endSessionEndpoint: URL(string: "https://z.vidur.xyz/oidc/v1/end_session")!
    )

    private func query(_ url: URL?) -> [String: String] {
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test func buildsAuthorizationURL() {
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        let url = OIDCClient.authorizationURL(discovery: discovery, configuration: config, pkce: pkce, state: "s1", nonce: "n1")
        let q = query(url)
        #expect(url?.host() == "z.vidur.xyz")
        #expect(q["response_type"] == "code")
        #expect(q["client_id"] == "client-123")
        #expect(q["redirect_uri"] == "xyz.vidur.siphon://oauth/callback")
        #expect(q["scope"] == "openid profile email offline_access")
        #expect(q["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(q["code_challenge_method"] == "S256")
        #expect(q["state"] == "s1")
        #expect(q["nonce"] == "n1")
    }

    @Test func parsesCallback() throws {
        let ok = URL(string: "xyz.vidur.siphon://oauth/callback?code=abc&state=s1")!
        #expect(try OIDCClient.authorizationCode(from: ok, expectedState: "s1") == "abc")
        #expect(throws: SiphonError.self) {
            try OIDCClient.authorizationCode(from: ok, expectedState: "other")
        }
        let denied = URL(string: "xyz.vidur.siphon://oauth/callback?error=access_denied&error_description=Nope&state=s1")!
        #expect(throws: SiphonError.oidc("Nope")) {
            try OIDCClient.authorizationCode(from: denied, expectedState: "s1")
        }
    }

    @Test func buildsEndSessionURL() {
        let q = query(OIDCClient.endSessionURL(discovery: discovery, configuration: config, idTokenHint: "tok"))
        #expect(q["id_token_hint"] == "tok")
        #expect(q["post_logout_redirect_uri"] == "xyz.vidur.siphon://oauth/logout")
        #expect(q["client_id"] == "client-123")
    }

    @Test func formEncodesReservedCharacters() {
        #expect(OIDCClient.formEncode(["b": "a b&c=d", "a": "x+y/z"]) == "a=x%2By%2Fz&b=a%20b%26c%3Dd")
    }
}

struct TokenExpiryTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func expiryComesFromIDTokenExp() throws {
        let jwt = makeJWT(["exp": 1_800_003_600, "name": "Vidur", "nonce": "n"])
        let tokens = try TokenSet(response: TokenResponse(idToken: jwt, refreshToken: "r1", expiresIn: 60), now: now)
        #expect(tokens.expiresAt == Date(timeIntervalSince1970: 1_800_003_600))
        #expect(tokens.obtainedAt == now)
        #expect(tokens.claims?.displayName == "Vidur")
    }

    @Test func fallsBackToExpiresIn() throws {
        let tokens = try TokenSet(response: TokenResponse(idToken: makeJWT(["sub": "1"]), expiresIn: 900), now: now)
        #expect(tokens.expiresAt == now.addingTimeInterval(900))
    }

    @Test func keepsPreviousRefreshTokenWhenNotRotated() throws {
        let tokens = try TokenSet(response: TokenResponse(idToken: makeJWT(["exp": 1_800_003_600])), previousRefreshToken: "old", now: now)
        #expect(tokens.refreshToken == "old")
        let rotated = try TokenSet(response: TokenResponse(idToken: makeJWT(["exp": 1]), refreshToken: "new"), previousRefreshToken: "old", now: now)
        #expect(rotated.refreshToken == "new")
    }

    @Test func rejectsResponseWithoutIDToken() {
        #expect(throws: SiphonError.self) {
            try TokenSet(response: TokenResponse(accessToken: "a"), now: now)
        }
    }

    @Test func needsRefreshWithinLeeway() {
        let tokens = TokenSet(idToken: "x", refreshToken: "r", expiresAt: now.addingTimeInterval(3600), obtainedAt: now)
        #expect(!tokens.needsRefresh(at: now))
        #expect(!tokens.needsRefresh(at: now.addingTimeInterval(3600 - TokenSet.refreshLeeway - 1)))
        #expect(tokens.needsRefresh(at: now.addingTimeInterval(3600 - TokenSet.refreshLeeway)))
        #expect(tokens.needsRefresh(at: now.addingTimeInterval(4000)))
    }

    @Test func malformedJWTHasNoClaims() {
        #expect(IDTokenClaims.decode(from: "not-a-jwt") == nil)
        #expect(IDTokenClaims.decode(from: "a.%%%.c") == nil)
    }
}

struct ResponseClassifierTests {
    let issuer = "z.vidur.xyz"

    @Test func success() {
        #expect(ResponseClassifier.classify(status: 200, location: nil, issuerHost: issuer) == .success)
        #expect(ResponseClassifier.classify(status: 204, location: nil, issuerHost: issuer) == .success)
    }

    @Test func unauthorizedAndForbidden() {
        #expect(ResponseClassifier.classify(status: 401, location: nil, issuerHost: issuer) == .authRequired)
        #expect(ResponseClassifier.classify(status: 403, location: nil, issuerHost: issuer) == .forbidden)
    }

    @Test func redirectToIssuerMeansSignIn() {
        let location = "https://z.vidur.xyz/oauth/v2/authorize?client_id=proxy&redirect_uri=https%3A%2F%2Fsiphon.vidur.xyz%2Foauth2%2Fcallback"
        #expect(ResponseClassifier.classify(status: 302, location: location, issuerHost: issuer) == .authRequired)
        #expect(ResponseClassifier.classify(status: 302, location: "https://Z.VIDUR.XYZ/x", issuerHost: issuer) == .authRequired)
    }

    @Test func redirectToProxySignInMeansSignIn() {
        #expect(ResponseClassifier.classify(status: 302, location: "/oauth2/sign_in?rd=%2Fhistory", issuerHost: issuer) == .authRequired)
        #expect(ResponseClassifier.classify(status: 307, location: "https://siphon.vidur.xyz/oauth2/start", issuerHost: issuer) == .authRequired)
    }

    @Test func otherRedirectsAreUnexpected() {
        #expect(ResponseClassifier.classify(status: 301, location: "https://other.example/history", issuerHost: issuer)
            == .unexpectedRedirect("https://other.example/history"))
        #expect(ResponseClassifier.classify(status: 302, location: nil, issuerHost: issuer) == .unexpectedRedirect(nil))
    }

    @Test func otherFailures() {
        #expect(ResponseClassifier.classify(status: 400, location: nil, issuerHost: issuer) == .failure(400))
        #expect(ResponseClassifier.classify(status: 502, location: nil, issuerHost: issuer) == .failure(502))
    }
}
