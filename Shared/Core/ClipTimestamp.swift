import Darwin
import Foundation

/// Local start-time hints for videos submitted to MeTube.
enum ClipTimestamp {
    static func seconds(for url: String) -> Double {
        sharedStore?.seconds(for: url) ?? 0
    }

    static func remember(from url: URL) {
        sharedStore?.remember(from: url)
    }

    private static var sharedStore: Store? {
        guard let group = AppConfig.appGroup,
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return Store(directory: directory)
    }

    private static func videoID(in url: URL, components: URLComponents) -> String? {
        guard URLCleaner.isWebURL(url), URLCleaner.isYouTube(url) else { return nil }
        let path = components.path.split(separator: "/")
        let id: String?
        switch ((components.host ?? "").lowercased(), path.first, path.count) {
        case ("youtu.be", _, _), ("www.youtu.be", _, _):
            id = path.count == 1 ? path.first.map(String.init) : nil
        case (_, "watch", 1):
            id = components.queryItems?.first { $0.name == "v" }?.value
        case (_, "shorts", 2), (_, "live", 2), (_, "embed", 2), (_, "v", 2):
            id = String(path[1])
        default:
            id = nil
        }
        guard let id, id.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil else { return nil }
        return id
    }

    private static func sharedSeconds(in components: URLComponents) -> Double? {
        let fragmentItems = components.percentEncodedFragment.flatMap {
            URLComponents(string: "?" + $0)?.queryItems
        }
        let items = (components.queryItems ?? []) + (fragmentItems ?? [])
        return items.lazy.filter { $0.name.lowercased() == "t" }
            .compactMap { $0.value.flatMap(parseSeconds) }
            .first
    }

    private static func parseSeconds(_ value: String) -> Double? {
        let seconds: Double
        if value.wholeMatch(of: /[0-9]+(?:\.[0-9]+)?/) != nil {
            seconds = Double(value) ?? 0
        } else if let match = value.wholeMatch(of: /(?:([0-9]+)h)?(?:([0-9]+)m)?(?:([0-9]+(?:\.[0-9]+)?)s)?/.ignoresCase()) {
            let (_, hours, minutes, remainder) = match.output
            seconds = (hours.flatMap { Double($0) } ?? 0) * 3600
                + (minutes.flatMap { Double($0) } ?? 0) * 60
                + (remainder.flatMap { Double($0) } ?? 0)
        } else {
            return nil
        }
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    struct Store {
        private struct Entry: Codable {
            let videoID: String
            let seconds: Double
        }

        static let capacity = 128
        let directory: URL

        private var file: URL { directory.appending(path: "clip-timestamps.json") }

        func seconds(for url: String) -> Double {
            guard let url = URL(string: url),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let id = videoID(in: url, components: components)
            else { return 0 }
            return entries().first { $0.videoID == id }?.seconds ?? 0
        }

        func remember(from url: URL) {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let id = videoID(in: url, components: components),
                  let seconds = sharedSeconds(in: components)
            else { return }

            // Lock a separate file so replacing the data file doesn't replace
            // the lock held by the app or the extension.
            let lock = directory.appending(path: "clip-timestamps.lock")
            let descriptor = open(lock.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { return }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else { return }

            var updated = entries().filter { $0.videoID != id }
            updated.insert(Entry(videoID: id, seconds: seconds), at: 0)
            if let data = try? JSONEncoder().encode(Array(updated.prefix(Self.capacity))) {
                try? data.write(to: file, options: .atomic)
            }
        }

        private func entries() -> [Entry] {
            guard let data = try? Data(contentsOf: file),
                  let entries = try? JSONDecoder().decode([Entry].self, from: data)
            else { return [] }
            return entries
        }
    }
}
