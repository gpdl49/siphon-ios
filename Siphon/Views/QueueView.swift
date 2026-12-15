import SwiftUI
import UIKit

struct QueueView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsStore.self) private var settings
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.scenePhase) private var scenePhase

    @State private var showingAdd = false
    @State private var showingSettings = false
    @State private var actionError: String?
    @State private var autoSaveAttempted: Set<String> = []

    private var queue: QueueStore { model.queue }

    var body: some View {
        NavigationStack {
            List {
                if let message = queue.errorMessage {
                    Section {
                        Label(message, systemImage: "wifi.exclamationmark")
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }
                if !queue.active.isEmpty {
                    Section("Active") {
                        ForEach(queue.active) { item in
                            ItemRow(item: item)
                                .swipeActions {
                                    Button("Cancel", systemImage: "xmark.circle", role: .destructive) {
                                        Task { await cancel(item) }
                                    }
                                }
                        }
                    }
                }
                if !queue.done.isEmpty {
                    Section("Done") {
                        ForEach(queue.done) { item in
                            NavigationLink(value: item.id) {
                                ItemRow(item: item)
                            }
                            .swipeActions {
                                Button("Remove", systemImage: "trash", role: .destructive) {
                                    Task { await remove(item, deleteFile: false) }
                                }
                            }
                        }
                    }
                }
            }
            .overlay {
                if queue.hasLoaded, queue.active.isEmpty, queue.done.isEmpty, queue.errorMessage == nil {
                    ContentUnavailableView(
                        "Nothing here yet",
                        systemImage: "square.and.arrow.down",
                        description: Text("Share a video to Siphon from YouTube or Safari, or tap + to paste a link.")
                    )
                } else if !queue.hasLoaded, queue.errorMessage == nil {
                    ProgressView()
                }
            }
            .navigationTitle("Siphon")
            .navigationDestination(for: String.self) { key in
                ItemDetailView(itemKey: key)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add", systemImage: "plus") { showingAdd = true }
                }
            }
            .refreshable { await refresh() }
            .sheet(isPresented: $showingAdd) {
                AddURLSheet { Task { await refresh() } }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
            .alert("Something went wrong", isPresented: Binding(
                get: { actionError != nil }, set: { if !$0 { actionError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(actionError ?? "")
            }
            .task(id: scenePhase) {
                // Poll while in the foreground: fast while something is
                // downloading on the server, slow otherwise.
                guard scenePhase == .active else { return }
                downloads.refreshSaved()
                while !Task.isCancelled {
                    await refresh()
                    try? await Task.sleep(for: queue.pollInterval)
                }
            }
        }
    }

    private func refresh() async {
        guard let client = model.client else {
            queue.errorMessage = SiphonError.invalidServerURL.localizedDescription
            return
        }
        do {
            queue.apply(try await client.history())
            await autoSaveIfNeeded(client: client)
        } catch {
            if let message = model.handle(error) { queue.errorMessage = message }
        }
    }

    private func autoSaveIfNeeded(client: MeTubeClient) async {
        guard settings.autoSave else { return }
        let candidates = AutoSavePolicy.candidates(
            done: queue.done,
            enabledAt: settings.autoSaveEnabledAt,
            isSaved: downloads.isSaved,
            alreadyAttempted: autoSaveAttempted
        )
        for item in candidates {
            autoSaveAttempted.insert(item.id)
            try? await downloads.save(item, using: client)
        }
    }

    private func cancel(_ item: HistoryItem) async {
        guard let client = model.client else { return }
        do {
            try await client.delete(ids: [item.url], scope: .queue, deleteFiles: false)
            queue.removeLocally(key: item.id)
        } catch {
            actionError = model.handle(error)
        }
    }

    private func remove(_ item: HistoryItem, deleteFile: Bool) async {
        guard let client = model.client else { return }
        do {
            try await client.delete(ids: [item.url], scope: .done, deleteFiles: deleteFile)
            queue.removeLocally(key: item.id)
        } catch {
            actionError = model.handle(error)
        }
    }
}

struct ItemRow: View {
    let item: HistoryItem
    @Environment(DownloadManager.self) private var downloads

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: item.isVideo ? "film" : "music.note")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                Text(item.title)
                    .font(.body)
                    .lineLimit(2)
            }
            if item.status == .downloading || item.status == .postprocessing || item.status == .preparing {
                ProgressView(value: min(max((item.percent ?? 0) / 100, 0), 1))
            }
            HStack(spacing: 8) {
                StatusBadge(status: item.status)
                Text(Formatting.detail(for: item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let fraction = downloads.progress(for: item) {
                    if fraction >= 0 {
                        ProgressView(value: fraction).frame(width: 44)
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                } else if downloads.isSaved(item) {
                    Image(systemName: "iphone")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .accessibilityLabel("Saved on this phone")
                }
            }
            if let failure = item.failureMessage {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }
}

struct StatusBadge: View {
    let status: ItemStatus

    var body: some View {
        Text(status.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch status {
        case .finished: .green
        case .error: .red
        case .downloading, .postprocessing, .preparing: .blue
        default: .secondary
        }
    }
}

enum Formatting {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func detail(for item: HistoryItem) -> String {
        var parts: [String] = []
        switch item.status {
        case .downloading:
            if let percent = item.percent { parts.append(String(format: "%.0f%%", percent)) }
            if let speed = item.speed, speed > 0 { parts.append(bytes(Int64(speed)) + "/s") }
            if let eta = item.eta, eta > 0 { parts.append(duration(eta)) }
        case .finished:
            if let size = item.size { parts.append(bytes(Int64(size))) }
            if let date = item.date { parts.append(date.formatted(.relative(presentation: .named))) }
        default:
            if let msg = item.msg, item.status != .error, !msg.isEmpty { parts.append(msg) }
        }
        if let format = item.format { parts.append(format.uppercased()) }
        return parts.joined(separator: " · ")
    }

    static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return (formatter.string(from: seconds) ?? "") + " left"
    }
}
