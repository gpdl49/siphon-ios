import AuthenticationServices
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            switch model.session {
            case .checking:
                ProgressView()
            case .signedOut:
                SignInView()
            case .accessDenied:
                AccessDeniedView()
            case .signedIn:
                QueueView()
            }
        }
        .animation(.default, value: model.session)
        .task { await model.bootstrap() }
    }
}

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuth

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "arrow.down.circle.dotted")
                .font(.system(size: 72, weight: .light))
                .foregroundStyle(.tint)
            VStack(spacing: 8) {
                Text("Siphon").font(.largeTitle.bold())
                Text("Send videos to MeTube from the share sheet and save them to your phone.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let error = model.signInError {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Button {
                Task { await model.signIn(using: webAuth) }
            } label: {
                HStack {
                    if model.isSigningIn { ProgressView() }
                    Text("Sign in with Centerpoint")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.isSigningIn)
            Text("You need a Centerpoint account with Siphon access.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(32)
    }
}

struct AccessDeniedView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuth

    var body: some View {
        ContentUnavailableView {
            Label("No Siphon access", systemImage: "lock.circle")
        } description: {
            VStack(spacing: 8) {
                Text("You're signed in\(model.userName.map { " as \($0)" } ?? ""), but your account doesn't have Siphon access yet. Ask Vidur for access, then try again.")
                if let error = model.signInError {
                    Text(error).foregroundStyle(.red)
                }
            }
        } actions: {
            Button("Try Again") { Task { await model.retryAccess() } }
                .buttonStyle(.borderedProminent)
            Button("Sign Out", role: .destructive) { Task { await model.signOut(using: webAuth) } }
        }
    }
}
