import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Principal class of the Share Extension: hosts `ShareRootView`.
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        model.finish = { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }

        let host = UIHostingController(rootView: ShareRootView(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        Task { await model.load(from: providers) }
    }
}

@MainActor
@Observable
final class ShareModel {
    enum State {
        case loading
        case noLink
        case signedOut
        case ready
    }

    var state = State.loading
    var urlText = ""
    let settings = SettingsStore()
    let auth = AuthManager.makeDefault()
    @ObservationIgnored var finish: () -> Void = {}

    func load(from providers: [NSItemProvider]) async {
        if let auth, !(await auth.hasSession) {
            state = .signedOut
            return
        }
        guard let url = await Self.firstURL(in: providers) else {
            state = .noLink
            return
        }
        urlText = url.absoluteString
        state = .ready
    }

    /// Prefers a shared web URL; otherwise finds a link inside shared text.
    private static func firstURL(in providers: [NSItemProvider]) async -> URL? {
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await loadURL(provider), URLCleaner.isWebURL(url) { return URLCleaner.clean(url) }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = await loadText(provider), let url = URLCleaner.prepare(text) { return url }
        }
        return nil
    }

    private static func loadURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }

    private static func loadText(_ provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { text, _ in continuation.resume(returning: text) }
        }
    }
}

struct ShareRootView: View {
    @Bindable var model: ShareModel

    var body: some View {
        NavigationStack {
            switch model.state {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .noLink:
                message("No link found", systemImage: "link.badge.plus",
                        detail: "Share a web page or a video link to send it to Siphon.")
            case .signedOut:
                message("Open Siphon to sign in", systemImage: "person.crop.circle.badge.exclamationmark",
                        detail: "Sign in once in the Siphon app, then share again.")
            case .ready:
                AddDownloadView(
                    urlText: $model.urlText,
                    urlEditable: false,
                    settings: model.settings,
                    auth: model.auth,
                    onFinish: { _ in model.finish() }
                )
            }
        }
    }

    private func message(_ title: String, systemImage: String, detail: String) -> some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(detail))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { model.finish() }
                }
            }
            .navigationTitle("Siphon")
            .navigationBarTitleDisplayMode(.inline)
    }
}
