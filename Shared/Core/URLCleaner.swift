import Foundation

/// Turns whatever another app shared into the URL we send to MeTube.
enum URLCleaner {
    /// Query parameters removed from YouTube links. `t` would become a clip
    /// start on the server; `si`/`feature` are share tracking.
    static let strippedYouTubeParameters: Set<String> = ["t", "si", "feature"]

    private static let youTubeHosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
        "youtu.be", "www.youtu.be", "youtube-nocookie.com", "www.youtube-nocookie.com",
    ]

    /// Returns the first http(s) URL found in free text (YouTube sometimes
    /// shares "Title https://youtu.be/..." as plain text).
    static func firstURL(in text: String) -> URL? {
        let pattern = /https?:\/\/[^\s<>"'`]+/.ignoresCase()
        for match in text.matches(of: pattern) {
            var candidate = String(match.output)
            // Trailing punctuation from prose is almost never part of the URL.
            while let last = candidate.last, ".,;:!?)]}".contains(last) {
                if last == ")", candidate.contains("(") { break }
                candidate.removeLast()
            }
            if let url = URL(string: candidate), isWebURL(url) { return url }
        }
        return nil
    }

    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !(url.host() ?? "").isEmpty
    }

    static func isYouTube(_ url: URL) -> Bool {
        youTubeHosts.contains((url.host() ?? "").lowercased())
    }

    /// Strips YouTube's `t`, `si` and `feature` parameters and any fragment,
    /// keeping everything else (notably `v` and `list`). Other sites pass
    /// through unchanged.
    static func clean(_ url: URL) -> URL {
        guard isYouTube(url), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        let kept = (components.queryItems ?? []).filter { !strippedYouTubeParameters.contains($0.name.lowercased()) }
        components.queryItems = kept.isEmpty ? nil : kept
        components.fragment = nil
        return components.url ?? url
    }

    /// Accepts a bare URL or text containing one; returns the cleaned URL.
    static func prepare(_ input: String) -> URL? {
        extract(input).map(clean)
    }

    /// Finds the original web URL so callers can read metadata before cleaning.
    static func extract(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), isWebURL(url) { return url }
        return firstURL(in: trimmed)
    }
}
