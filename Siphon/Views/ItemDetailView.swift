import SwiftUI

/// Actions for one finished (or failed) item.
struct ItemDetailView: View {
    let itemKey: String

    @Environment(AppModel.self) private var model
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.dismiss) private var dismiss

    @State private var clipSource: ClipSource?
    @State private var openingClip = false
    @State private var playerSource: PlayerSource?
    @State private var confirmingRemove = false
    @State private var errorMessage: String?
    @State private var lastItem: HistoryItem?

    /// Live item from the queue; keeps the last copy if it disappears.
    private var item: HistoryItem? { model.queue.item(withKey: itemKey) ?? lastItem }

    var body: some View {
        Group {
            if let item {
                content(for: item)
            } else {
                ContentUnavailableView("Item not found", systemImage: "questionmark.circle")
            }
        }
        .navigationTitle("Details")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { lastItem = model.queue.item(withKey: itemKey) }
        .fullScreenCover(item: $clipSource) { source in
            ClipEditorView(source: source)
        }
        .fullScreenCover(item: $playerSource) { source in
            PlayerView(source: source)
        }
    }

    @ViewBuilder
    private func content(for item: HistoryItem) -> some View {
        let localURL = downloads.localURL(for: item)
        let saveProgress = downloads.progress(for: item)
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.title).font(.headline)
                    HStack {
                        StatusBadge(status: item.status)
                        Text(Formatting.detail(for: item)).font(.caption).foregroundStyle(.secondary)
                    }
                    if let failure = item.failureMessage {
                        Text(failure).font(.callout).foregroundStyle(.red)
                    }
                }
                if let source = URL(string: item.url) {
                    Link(destination: source) {
                        Label(item.url, systemImage: "link").lineLimit(1)
                    }
                    .font(.footnote)
                }
            }

            if item.isFinished {
                Section {
                    Button("Play", systemImage: "play.fill") { Task { await play(item, localURL: localURL) } }

                    if item.isVideo {
                        Button("Create Clip", systemImage: "scissors") {
                            openingClip = true
                            Task {
                                defer { openingClip = false }
                                do {
                                    clipSource = try await ClipSource(item: item, localURL: localURL, client: model.client)
                                } catch {
                                    errorMessage = model.handle(error)
                                }
                            }
                        }
                        .disabled(openingClip)
                    }

                    if let localURL {
                        Label("Saved on this phone", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        ShareLink(item: localURL) {
                            Label("Share…", systemImage: "square.and.arrow.up")
                        }
                    } else if let saveProgress {
                        HStack {
                            Label("Saving to phone…", systemImage: "arrow.down.circle")
                            Spacer()
                            if saveProgress >= 0 {
                                ProgressView(value: saveProgress).frame(width: 100)
                            } else {
                                ProgressView()
                            }
                        }
                        Button("Cancel save", systemImage: "xmark.circle", role: .destructive) {
                            Task { await downloads.cancel(item) }
                        }
                    } else {
                        Button("Save to phone", systemImage: "arrow.down.to.line") {
                            Task { await save(item, toPhotos: false) }
                        }
                    }

                    if item.isVideo, Self.photosCompatible(item) {
                        Button("Save to Photos", systemImage: "photo.on.rectangle") {
                            Task {
                                if let localURL {
                                    await downloads.addToPhotos(fileURL: localURL)
                                } else {
                                    await save(item, toPhotos: true)
                                }
                            }
                        }
                        .disabled(saveProgress != nil)
                    }

                    if let failure = downloads.failure(for: item) {
                        Text(failure).font(.footnote).foregroundStyle(.red)
                    }
                    if let message = downloads.photoMessage {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    if localURL != nil {
                        Text("Also in the Files app under On My iPhone › Siphon.")
                    }
                }
            }

            Section {
                if localURL != nil {
                    Button("Delete from phone", systemImage: "iphone.slash", role: .destructive) {
                        downloads.deleteLocal(item)
                    }
                }
                Button("Remove from server…", systemImage: "trash", role: .destructive) {
                    confirmingRemove = true
                }
            }

            if let errorMessage {
                Section { Text(errorMessage).foregroundStyle(.red) }
            }
        }
        .confirmationDialog("Remove from MeTube?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove from list") { Task { await remove(item, deleteFile: false) } }
            if item.filename != nil {
                Button("Delete file too", role: .destructive) { Task { await remove(item, deleteFile: true) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The queue is shared with everyone using this server. Files saved on this phone are kept.")
        }
        .onChange(of: item) { _, newValue in lastItem = newValue }
    }

    /// Photos accepts QuickTime-compatible containers.
    static func photosCompatible(_ item: HistoryItem) -> Bool {
        let ext = (item.filename as NSString?)?.pathExtension.lowercased() ?? ""
        return ["mp4", "m4v", "mov"].contains(ext)
    }

    private func play(_ item: HistoryItem, localURL: URL?) async {
        if let localURL {
            playerSource = PlayerSource(url: localURL, headers: [:], title: item.title)
            return
        }
        guard let client = model.client, let remote = client.downloadURL(for: item) else { return }
        do {
            playerSource = PlayerSource(url: remote, headers: try await client.authorizationHeaders(), title: item.title)
        } catch {
            errorMessage = model.handle(error)
        }
    }

    private func save(_ item: HistoryItem, toPhotos: Bool) async {
        guard let client = model.client else { return }
        do {
            try await downloads.save(item, using: client, thenAddToPhotos: toPhotos)
        } catch {
            errorMessage = model.handle(error)
        }
    }

    private func remove(_ item: HistoryItem, deleteFile: Bool) async {
        guard let client = model.client else { return }
        do {
            try await client.delete(ids: [item.url], scope: .done, deleteFiles: deleteFile)
            model.queue.removeLocally(key: item.id)
            dismiss()
        } catch {
            errorMessage = model.handle(error)
        }
    }
}
