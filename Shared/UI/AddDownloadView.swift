import SwiftUI

/// The "send this link to MeTube" form, shared by the Share Extension and the
/// app's "+" sheet.
struct AddDownloadView: View {
    @Binding var urlText: String
    var urlEditable: Bool
    let settings: SettingsStore
    let auth: AuthManager?
    /// Called with `true` after a successful add (after a short pause so the
    /// confirmation is visible), or `false` on cancel.
    let onFinish: (Bool) -> Void
    /// Lets the app react to auth failures (switch to the sign-in screen).
    var onAuthError: ((SiphonError) -> Void)?

    @State private var preferences = DownloadPreferences()
    @State private var phase = Phase.idle
    @State private var loadedPreferences = false

    enum Phase: Equatable {
        case idle, submitting
        case success(String)
        case failure(String)
    }

    private var preparedURL: URL? { URLCleaner.prepare(urlText) }

    var body: some View {
        Form {
            Section("Link") {
                if urlEditable {
                    TextField("https://www.youtube.com/watch?v=…", text: $urlText, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...4)
                    // In the form rather than the toolbar: iOS 26 draws a
                    // glass circle around toolbar items, which clashes with
                    // PasteButton's own filled background.
                    PasteButton(payloadType: String.self) { strings in
                        if let url = strings.lazy.compactMap(URLCleaner.extract).first {
                            urlText = url.absoluteString
                        }
                    }
                    .buttonBorderShape(.capsule)
                } else {
                    Text(preparedURL?.absoluteString ?? urlText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }

            DownloadOptionsSection(preferences: $preferences)

            Section {
                Button(action: { Task { await submit() } }) {
                    HStack {
                        Spacer()
                        switch phase {
                        case .submitting: ProgressView()
                        case .success: Label("Added", systemImage: "checkmark.circle.fill")
                        default: Label("Download", systemImage: "arrow.down.circle.fill")
                        }
                        Spacer()
                    }
                    .font(.headline)
                }
                .disabled(preparedURL == nil || phase == .submitting || isSuccess)
            } footer: {
                statusFooter
            }
        }
        .navigationTitle("Siphon")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { onFinish(false) }
            }
        }
        .onAppear {
            guard !loadedPreferences else { return }
            preferences = settings.preferences
            loadedPreferences = true
        }
    }

    private var isSuccess: Bool {
        if case .success = phase { return true }
        return false
    }

    @ViewBuilder private var statusFooter: some View {
        switch phase {
        case .success(let message):
            Label(message, systemImage: "checkmark.circle").foregroundStyle(.green)
        case .failure(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        default:
            if preparedURL == nil, !urlText.isEmpty {
                Text("That doesn't look like a web link.")
            } else if let host = settings.serverURL?.host() {
                Text("Sends to \(host)")
            }
        }
    }

    private func submit() async {
        guard let originalURL = URLCleaner.extract(urlText) else { return }
        let url = URLCleaner.clean(originalURL)
        guard let server = settings.serverURL else {
            phase = .failure(SiphonError.invalidServerURL.localizedDescription)
            return
        }
        phase = .submitting
        let client = MeTubeClient(baseURL: server, auth: auth)
        do {
            let outcome = try await client.add(preferences.addRequest(url: url))
            ClipTimestamp.remember(from: originalURL)
            settings.preferences = preferences
            switch outcome {
            case .added: phase = .success("Added to the queue.")
            case .alreadyQueued(let message): phase = .success(message)
            }
            try? await Task.sleep(for: .seconds(1.2))
            onFinish(true)
        } catch let error as SiphonError {
            phase = .failure(message(for: error))
            if error == .notSignedIn || error == .accessDenied { onAuthError?(error) }
        } catch {
            phase = .failure(error.localizedDescription)
        }
    }

    private func message(for error: SiphonError) -> String {
        switch error {
        case .notSignedIn where onAuthError == nil: "Open Siphon to sign in."
        default: error.localizedDescription
        }
    }
}
