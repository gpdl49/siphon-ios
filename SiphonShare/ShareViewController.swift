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

        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        Task { await model.load(from: items) }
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
    /// What the sharing app sent, shown when no link was found.
    var receivedTypes: [String] = []
    let settings = SettingsStore()
    let auth = AuthManager.makeDefault()
    @ObservationIgnored var finish: () -> Void = {}

    func load(from items: [NSExtensionItem]) async {
        if let auth, !(await auth.hasSession) {
            state = .signedOut
            return
        }
        guard let url = await Self.firstURL(in: items) else {
            receivedTypes = Array(Set(items.flatMap { $0.attachments ?? [] }
                .flatMap(\.registeredTypeIdentifiers))).sorted()
            state = .noLink
            return
        }
        urlText = url.absoluteString
        state = .ready
    }

    /// Tries every link- or text-like representation of every attachment,
    /// then the item's own text (some apps put the link only there).
    private static func firstURL(in items: [NSExtensionItem]) async -> URL? {
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            for type in SharedLinkExtractor.candidateTypes(provider.registeredTypeIdentifiers) {
                if let url = await loadURL(provider, type: type) { return url }
            }
        }
        for item in items {
            for text in [item.attributedContentText, item.attributedTitle].compactMap({ $0?.string }) {
                if let url = URLCleaner.extract(text) { return url }
            }
        }
        return nil
    }

    private static func loadURL(_ provider: NSItemProvider, type: String) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                continuation.resume(returning: SharedLinkExtractor.originalURL(from: item))
            }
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
                        detail: "Share a web page or a video link to send it to Siphon."
                            + (model.receivedTypes.isEmpty ? "" :
                                "\n\nReceived: " + model.receivedTypes.joined(separator: ", ")))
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
