import CoreTransferable
import Photos
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Owns the temporary output while the editor, share provider, or save operation uses it.
final class ClipExportFile: Identifiable, Sendable, Transferable {
    let url: URL
    let settings: ClipSettings

    init(url: URL, settings: ClipSettings) {
        self.url = url
        self.settings = settings
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Movie) { file in
            SentTransferredFile(file.url)
        }
        .exportingCondition { $0.settings.format == .video || $0.settings.format == .silent }
        FileRepresentation(exportedContentType: .gif) { file in
            SentTransferredFile(file.url)
        }
        .exportingCondition { $0.settings.format == .gif }
        FileRepresentation(exportedContentType: .mpeg4Audio) { file in
            SentTransferredFile(file.url)
        }
        .exportingCondition { $0.settings.format == .audio }
    }
}

struct ClipExportSheet: View {
    let file: ClipExportFile

    @Environment(\.dismiss) private var dismiss
    @State private var showsFiles = false
    @State private var savingPhoto = false
    @State private var status: String?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ShareLink(item: file, preview: SharePreview(file.url.lastPathComponent)) {
                        Label("Share…", systemImage: "square.and.arrow.up")
                    }
                    Button("Save to Files", systemImage: "folder") {
                        showsFiles = true
                    }
                    if file.settings.format != .audio {
                        Button("Save to Photos", systemImage: "photo.on.rectangle") {
                            savingPhoto = true
                            status = nil
                            Task { await saveToPhotos() }
                        }
                        .disabled(savingPhoto)
                    }
                } header: {
                    LabeledContent(
                        file.settings.format.rawValue,
                        value: "\((file.settings.end - file.settings.start).formatted(.number.precision(.fractionLength(2)))) s"
                    )
                    .textCase(nil)
                } footer: {
                    if savingPhoto {
                        ProgressView("Saving to Photos…")
                    } else if let status {
                        Label(status, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                            .foregroundStyle(failed ? Color.red : Color.secondary)
                    }
                }
            }
            .navigationTitle("Clip Ready")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .disabled(savingPhoto)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(savingPhoto)
        .sheet(isPresented: $showsFiles) {
            ClipFilesPicker(file: file) { saved in
                showsFiles = false
                if saved {
                    failed = false
                    status = "Saved to Files."
                }
            }
            .ignoresSafeArea()
        }
    }

    private func saveToPhotos() async {
        defer { savingPhoto = false }
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else {
            failed = true
            status = "Allow Siphon to add to Photos in Settings to save this clip."
            return
        }

        do {
            let type: PHAssetResourceType = file.settings.format == .gif ? .photo : .video
            let url = file.url
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: type, fileURL: url, options: nil)
            }
            failed = false
            status = "Saved to Photos."
        } catch {
            failed = true
            status = error.localizedDescription
        }
    }
}

private struct ClipFilesPicker: UIViewControllerRepresentable {
    let file: ClipExportFile
    let onFinish: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let picker: ClipFilesPicker

        init(_ picker: ClipFilesPicker) {
            self.picker = picker
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            picker.onFinish(!urls.isEmpty)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            picker.onFinish(false)
        }
    }
}
