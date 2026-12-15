import Foundation

/// How Siphon interprets a response from MeTube behind oauth2-proxy.
enum ResponseClass: Equatable, Sendable {
    case success
    /// 401, or a redirect to the identity provider / oauth2-proxy sign-in.
    case authRequired
    /// 403: oauth2-proxy rejected the token (wrong audience, missing role).
    case forbidden
    /// A redirect that has nothing to do with sign-in (e.g. a wrong base URL).
    case unexpectedRedirect(String?)
    case failure(Int)
}

enum ResponseClassifier {
    /// API calls never follow redirects, so a 3xx arrives here as-is.
    static func classify(status: Int, location: String?, issuerHost: String?) -> ResponseClass {
        switch status {
        case 200..<300:
            return .success
        case 401:
            return .authRequired
        case 403:
            return .forbidden
        case 300..<400:
            guard let location, let target = URL(string: location) else { return .unexpectedRedirect(location) }
            let host = target.host()?.lowercased()
            if let issuerHost, let host, host == issuerHost.lowercased() { return .authRequired }
            // oauth2-proxy's own endpoints (relative or absolute).
            if target.path.hasPrefix("/oauth2/") { return .authRequired }
            return .unexpectedRedirect(location)
        default:
            return .failure(status)
        }
    }
}
