import Foundation

enum DownloadType: String, Codable, CaseIterable, Identifiable, Sendable {
    case video, audio
    var id: String { rawValue }
    var label: String { self == .video ? "Video" : "Audio" }
}

struct OptionChoice: Hashable, Identifiable, Sendable {
    let value: String
    let label: String
    var id: String { value }
}

/// The options MeTube 2026.12.14 accepts for `POST /add`.
enum DownloadCatalog {
    static let videoFormats: [OptionChoice] = [
        .init(value: "ios", label: "iOS Compatible"),
        .init(value: "mp4", label: "MP4"),
        .init(value: "any", label: "Auto"),
    ]

    static let videoQualities: [OptionChoice] = [
        .init(value: "best", label: "Best"),
        .init(value: "2160", label: "2160p (4K)"),
        .init(value: "1440", label: "1440p"),
        .init(value: "1080", label: "1080p"),
        .init(value: "720", label: "720p"),
        .init(value: "480", label: "480p"),
        .init(value: "360", label: "360p"),
        .init(value: "240", label: "240p"),
        .init(value: "worst", label: "Worst"),
    ]

    static let audioFormats: [OptionChoice] = [
        .init(value: "m4a", label: "M4A"),
        .init(value: "mp3", label: "MP3"),
        .init(value: "opus", label: "Opus"),
        .init(value: "wav", label: "WAV"),
        .init(value: "flac", label: "FLAC"),
        .init(value: "auto", label: "Auto"),
    ]

    static func audioQualities(for format: String) -> [OptionChoice] {
        let best = OptionChoice(value: "best", label: "Best")
        func kbps(_ value: String) -> OptionChoice { .init(value: value, label: "\(value) kbps") }
        switch format {
        case "m4a": return [best, kbps("192"), kbps("128")]
        case "mp3": return [best, kbps("320"), kbps("192"), kbps("128")]
        default: return [best]
        }
    }

    static func formats(for type: DownloadType) -> [OptionChoice] {
        type == .video ? videoFormats : audioFormats
    }

    static func qualities(for type: DownloadType, format: String) -> [OptionChoice] {
        type == .video ? videoQualities : audioQualities(for: format)
    }
}

/// The user's chosen options, remembered per type so switching between
/// Video and Audio restores the last choice for each.
struct DownloadPreferences: Codable, Equatable, Sendable {
    var type: DownloadType = .video
    var videoFormat = "ios"
    var videoQuality = "best"
    var audioFormat = "m4a"
    var audioQuality = "best"

    var format: String {
        get { type == .video ? videoFormat : audioFormat }
        set { if type == .video { videoFormat = newValue } else { audioFormat = newValue } }
    }

    var quality: String {
        get { type == .video ? videoQuality : audioQuality }
        set { if type == .video { videoQuality = newValue } else { audioQuality = newValue } }
    }

    /// Replaces values MeTube would reject with defaults.
    func normalized() -> DownloadPreferences {
        var copy = self
        let defaults = DownloadPreferences()
        if !DownloadCatalog.videoFormats.contains(where: { $0.value == videoFormat }) { copy.videoFormat = defaults.videoFormat }
        if !DownloadCatalog.videoQualities.contains(where: { $0.value == videoQuality }) { copy.videoQuality = defaults.videoQuality }
        if !DownloadCatalog.audioFormats.contains(where: { $0.value == audioFormat }) { copy.audioFormat = defaults.audioFormat }
        if !DownloadCatalog.audioQualities(for: copy.audioFormat).contains(where: { $0.value == audioQuality }) {
            copy.audioQuality = "best"
        }
        return copy
    }

    func addRequest(url: URL) -> AddRequest {
        let options = normalized()
        return AddRequest(url: url.absoluteString, downloadType: options.type, format: options.format, quality: options.quality)
    }
}
