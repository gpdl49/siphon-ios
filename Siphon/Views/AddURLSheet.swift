import SwiftUI
import UIKit

/// The "+" sheet: same form as the Share Extension, with an editable URL
/// prefilled from the clipboard when it holds a link.
struct AddURLSheet: View {
    var onAdded: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var prefilled = false

    var body: some View {
        NavigationStack {
            AddDownloadView(
                urlText: $urlText,
                urlEditable: true,
                settings: model.settings,
                auth: model.auth,
                onFinish: { added in
                    if added { onAdded() }
                    dismiss()
                },
                onAuthError: { error in
                    dismiss()
                    model.handleAuthError(error)
                }
            )
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    PasteButton(payloadType: String.self) { strings in
                        if let url = strings.lazy.compactMap(URLCleaner.prepare).first {
                            urlText = url.absoluteString
                        }
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .onAppear {
            guard !prefilled else { return }
            prefilled = true
            if UIPasteboard.general.hasURLs, let url = UIPasteboard.general.url, URLCleaner.isWebURL(url) {
                urlText = URLCleaner.clean(url).absoluteString
            } else if UIPasteboard.general.hasStrings, let text = UIPasteboard.general.string,
                      let url = URLCleaner.prepare(text) {
                urlText = url.absoluteString
            }
        }
    }
}
