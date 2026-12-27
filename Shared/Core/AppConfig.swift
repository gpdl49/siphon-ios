import Foundation

/// Build-time configuration, read from the running bundle's Info.plist.
///
/// The app and the Share Extension each carry the same keys (set from build
/// settings in `Config.xcconfig` / `project.yml`), so either can run on its own.
enum AppConfig {
    static let fallbackServerURL = "https://siphon.vidur.xyz"
    static let fallbackIssuer = "https://z.vidur.xyz"
    static let fallbackURLScheme = "xyz.vidur.siphon"

    /// The MeTube base URL used when the user has not set one.
    static var defaultServerURLString: String {
        infoString("SiphonDefaultServerURL") ?? fallbackServerURL
    }

    /// Shared App Group for settings (`group.<prefix>.siphon`).
    static var appGroup: String? { infoString("SiphonAppGroup") }

    static var oidcIssuer: URL {
        URL(string: infoString("SiphonOIDCIssuer") ?? fallbackIssuer) ?? URL(string: fallbackIssuer)!
    }

    /// Empty unless set via `SIPHON_OIDC_CLIENT_ID`. Without it the app talks
    /// to the server unauthenticated (useful for a server without a proxy).
    static var oidcClientID: String? { infoString("SiphonOIDCClientID") }

    static var urlScheme: String { infoString("SiphonURLScheme") ?? fallbackURLScheme }

    static var oidcConfiguration: OIDCConfiguration? {
        guard let clientID = oidcClientID else { return nil }
        return OIDCConfiguration(
            issuer: oidcIssuer,
            clientID: clientID,
            redirectURI: URL(string: "\(urlScheme)://oauth/callback")!,
            postLogoutRedirectURI: URL(string: "\(urlScheme)://oauth/logout")!,
            apiAudience: infoString("SiphonOIDCAPIAudience")
        )
    }

    static var appVersion: String {
        let short = infoString("CFBundleShortVersionString") ?? "?"
        let build = infoString("CFBundleVersion") ?? "?"
        return "\(short) (\(build))"
    }

    private static func infoString(_ key: String) -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // An unexpanded "$(SETTING)" means the build setting was missing.
        if value.isEmpty || value.hasPrefix("$(") { return nil }
        return value
    }
}
