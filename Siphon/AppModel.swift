import AuthenticationServices
import Foundation
import Observation
import SwiftUI

/// App-wide state: settings, the auth session, and the API client.
@MainActor
@Observable
final class AppModel {
    enum Session: Equatable {
        case checking
        case signedOut
        case signedIn
        /// Signed in, but the server refuses the account (no `siphon` role).
        case accessDenied
    }

    let settings = SettingsStore()
    let auth = AuthManager.makeDefault()
    let queue = QueueStore()

    var session = Session.checking
    var userName: String?
    var signInError: String?
    var isSigningIn = false

    var isAuthEnabled: Bool { auth != nil }

    /// nil when the configured server URL is invalid.
    var client: MeTubeClient? {
        settings.serverURL.map { MeTubeClient(baseURL: $0, auth: auth) }
    }

    func bootstrap() async {
        guard session == .checking else { return }
        guard let auth else {
            session = .signedIn
            return
        }
        let tokens = await auth.tokens
        userName = tokens?.claims?.displayName
        session = tokens == nil ? .signedOut : .signedIn
    }

    /// Central handling for errors from API calls. Returns a message to show,
    /// or nil when the error changed the session state instead.
    @discardableResult
    func handle(_ error: any Error) -> String? {
        switch error {
        case SiphonError.notSignedIn where isAuthEnabled:
            session = .signedOut
            return nil
        case SiphonError.accessDenied where isAuthEnabled:
            session = .accessDenied
            return nil
        case is CancellationError:
            return nil
        case let error as URLError where error.code == .cancelled:
            return nil
        default:
            return error.localizedDescription
        }
    }

    func handleAuthError(_ error: SiphonError) {
        handle(error)
    }

    func signIn(using webAuth: WebAuthenticationSession) async {
        guard let auth else { return }
        isSigningIn = true
        signInError = nil
        defer { isSigningIn = false }
        do {
            let pending = try await auth.beginSignIn()
            let callback = try await webAuth.authenticate(
                using: pending.url,
                callback: .customScheme(AppConfig.urlScheme),
                preferredBrowserSession: .shared,
                additionalHeaderFields: [:]
            )
            let tokens = try await auth.completeSignIn(pending, callbackURL: callback)
            userName = tokens.claims?.displayName
            session = .signedIn
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // User closed the sheet.
        } catch {
            signInError = error.localizedDescription
        }
    }

    func signOut(using webAuth: WebAuthenticationSession) async {
        guard let auth else { return }
        let logoutURL = await auth.signOut()
        session = .signedOut
        userName = nil
        queue.reset()
        guard let logoutURL else { return }
        // Ends the Zitadel browser session too, so the next sign-in can pick
        // a different account. Failure here is harmless: tokens are gone.
        _ = try? await webAuth.authenticate(
            using: logoutURL,
            callback: .customScheme(AppConfig.urlScheme),
            preferredBrowserSession: .shared,
            additionalHeaderFields: [:]
        )
    }

    /// From the access-denied screen: try again (e.g. after the role was
    /// granted, a refreshed token carries it).
    func retryAccess() async {
        guard let auth, let client else { return }
        do {
            _ = try await auth.refresh(rejecting: await auth.tokens?.idToken)
            _ = try await client.history()
            session = .signedIn
        } catch {
            if let message = handle(error) { signInError = message }
        }
    }
}
