import Foundation

enum SiphonError: LocalizedError, Equatable, Sendable {
    /// No usable session: the user has to sign in (again).
    case notSignedIn
    /// Signed in with a fresh token, but the server still refuses (403):
    /// the account lacks the `siphon` role.
    case accessDenied
    case invalidServerURL
    /// MeTube answered `{"status":"error","msg":...}` or a 4xx with a reason.
    case server(String)
    case http(Int)
    case unexpectedRedirect(String?)
    case decoding(String)
    case oidc(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notSignedIn: "Sign in to Siphon to continue."
        case .accessDenied: "Your account doesn't have Siphon access. Ask Vidur for access."
        case .invalidServerURL: "The server URL is not valid. Check it in Settings."
        case .server(let message): message
        case .http(let code): "The server answered HTTP \(code)."
        case .unexpectedRedirect(let location):
            "The server redirected unexpectedly\(location.map { " to \($0)" } ?? ""). Check the server URL."
        case .decoding(let detail): "Unexpected response from the server: \(detail)"
        case .oidc(let detail): "Sign-in failed: \(detail)"
        case .cancelled: "Cancelled."
        }
    }
}
