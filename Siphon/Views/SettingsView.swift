import AuthenticationServices
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuth

    @State private var testResult: TestResult?
    @State private var testing = false
    @State private var localSize: Int64 = 0
    @State private var confirmingClear = false
    @State private var confirmingSignOut = false

    enum TestResult {
        case success(String)
        case failure(String)
    }

    var body: some View {
        @Bindable var settings = model.settings
        NavigationStack {
            Form {
                if model.isAuthEnabled {
                    Section("Account") {
                        LabeledContent("Signed in as", value: model.userName ?? "Unknown")
                        Button("Sign Out", role: .destructive) { confirmingSignOut = true }
                    }
                }

                DownloadOptionsSection(preferences: $settings.preferences, header: "Default options")

                Section {
                    Toggle("Auto-save finished downloads", isOn: $settings.autoSave)
                } footer: {
                    Text("While Siphon is open, downloads that finish on the server after you turn this on are saved to the phone automatically.")
                }

                Section {
                    LabeledContent("Used", value: Formatting.bytes(localSize))
                    Button("Clear local files", role: .destructive) { confirmingClear = true }
                        .disabled(localSize == 0)
                } header: {
                    Text("On this phone")
                } footer: {
                    Text("Saved files appear in the Files app under On My iPhone › Siphon.")
                }

                Section {
                    TextField(settings.defaultServerURLString, text: $settings.serverURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            Text("Test connection")
                            Spacer()
                            if testing { ProgressView() }
                        }
                    }
                    .disabled(testing)
                    switch testResult {
                    case .success(let text): Label(text, systemImage: "checkmark.circle").foregroundStyle(.green)
                    case .failure(let text): Label(text, systemImage: "xmark.octagon").foregroundStyle(.red)
                    case nil: EmptyView()
                    }
                } header: {
                    Text("Server (advanced)")
                } footer: {
                    Text("Leave empty to use \(settings.defaultServerURLString).")
                }

                Section("About") {
                    LabeledContent("Version", value: AppConfig.appVersion)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { localSize = LocalFiles.totalSize() }
            .confirmationDialog("Delete all files saved on this phone?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Delete \(Formatting.bytes(localSize))", role: .destructive) {
                    try? downloads.clearAllLocal()
                    localSize = LocalFiles.totalSize()
                }
            }
            .confirmationDialog("Sign out of Siphon?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) {
                    Task {
                        await model.signOut(using: webAuth)
                        dismiss()
                    }
                }
            }
        }
    }

    private func testConnection() async {
        testing = true
        defer { testing = false }
        guard let client = model.client else {
            testResult = .failure(SiphonError.invalidServerURL.localizedDescription)
            return
        }
        do {
            let version = try await client.version()
            testResult = .success("MeTube \(version.version ?? "?") · yt-dlp \(version.ytDlp ?? "?")")
        } catch {
            testResult = .failure(error.localizedDescription)
        }
    }
}
