import AVFoundation

@MainActor
struct ClipSource: Identifiable {
    let id = UUID()
    let asset: AVURLAsset
    let initialTime: Double
    private let client: MeTubeClient?
    private let filename: String

    init(item: HistoryItem, localURL: URL?, client: MeTubeClient?) async throws {
        guard let filename = item.filename, !filename.isEmpty else { throw SiphonError.invalidServerURL }
        self.filename = filename
        self.client = client
        initialTime = ClipTimestamp.seconds(for: item.url)
        if let localURL {
            asset = AVURLAsset(url: localURL)
        } else if let client, let url = client.downloadURL(for: item) {
            let headers = try await client.authorizationHeaders()
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            throw SiphonError.invalidServerURL
        }
    }

    func export(_ settings: ClipSettings) async throws -> URL {
        let duration = settings.end - settings.start
        guard settings.start >= 0, duration > 0, duration <= (settings.format == .gif ? 30 : 300) else {
            throw SiphonError.server("Select up to 30 seconds for a GIF or five minutes for other formats.")
        }
        if asset.url.isFileURL {
            return try await ClipRenderer.render(url: asset.url, settings: settings)
        }

        guard let client else { throw SiphonError.invalidServerURL }
        let cut = try await client.clipFile(filename: filename, start: settings.start, end: settings.end)
        if settings.format == .video, settings.crop == .original, settings.captions.isEmpty {
            return cut
        }
        defer { try? FileManager.default.removeItem(at: cut) }
        return try await ClipRenderer.render(url: cut, settings: settings.relativeToSelection())
    }

    func subtitles() async throws -> [ClipCaption] {
        guard let client else { throw SiphonError.invalidServerURL }
        let text = try await client.clipSubtitles(filename: filename)
        return ClipSubtitles.parse(text)
    }

    func transcribe(start: Double, end: Double) async throws -> [ClipCaption] {
        let audio = try await export(ClipSettings(start: start, end: end, format: .audio))
        defer { try? FileManager.default.removeItem(at: audio) }
        return try await ClipSpeech.transcribe(url: audio).map { cue in
            ClipCaption(text: cue.text, start: cue.start + start, end: min(end, cue.end + start))
        }
    }
}
