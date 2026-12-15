import Foundation
import Observation

enum ServerURL {
    /// Normalises user input: trims, adds `https://` when no scheme is given,
    /// and drops trailing slashes. Returns nil for anything that isn't http(s).
    static func normalize(_ input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host(), !host.isEmpty,
              url.query == nil, url.fragment == nil
        else { return nil }
        return url
    }
}

/// Settings shared between the app and the Share Extension through the App
/// Group's UserDefaults. When the suite is unavailable (for example a team
/// without App Groups) each target uses its own defaults; the extension then
/// still works with the server URL baked into its Info.plist.
@MainActor
@Observable
final class SettingsStore {
    private enum Key {
        static let serverURL = "serverURL"
        static let preferences = "downloadPreferences"
        static let autoSave = "autoSaveFinished"
        static let autoSaveEnabledAt = "autoSaveEnabledAt"
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// Raw server URL as typed. Empty means "use the built-in default".
    var serverURLString: String {
        didSet { defaults.set(serverURLString, forKey: Key.serverURL) }
    }

    var preferences: DownloadPreferences {
        didSet {
            if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Key.preferences) }
        }
    }

    var autoSave: Bool {
        didSet {
            defaults.set(autoSave, forKey: Key.autoSave)
            autoSaveEnabledAt = autoSave ? Date() : nil
        }
    }

    /// Only items finished after auto-save was switched on are fetched, so
    /// enabling it doesn't pull down the whole history.
    private(set) var autoSaveEnabledAt: Date? {
        didSet { defaults.set(autoSaveEnabledAt, forKey: Key.autoSaveEnabledAt) }
    }

    init(defaults: UserDefaults = SettingsStore.sharedDefaults()) {
        self.defaults = defaults
        serverURLString = defaults.string(forKey: Key.serverURL) ?? ""
        preferences = (defaults.data(forKey: Key.preferences))
            .flatMap { try? JSONDecoder().decode(DownloadPreferences.self, from: $0) }?
            .normalized() ?? DownloadPreferences()
        autoSave = defaults.bool(forKey: Key.autoSave)
        autoSaveEnabledAt = defaults.object(forKey: Key.autoSaveEnabledAt) as? Date
    }

    nonisolated static func sharedDefaults() -> UserDefaults {
        if let group = AppConfig.appGroup, let suite = UserDefaults(suiteName: group) { return suite }
        return .standard
    }

    var defaultServerURLString: String { AppConfig.defaultServerURLString }

    /// The URL requests go to: the user's override, else the built-in default.
    var serverURL: URL? {
        let custom = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        return ServerURL.normalize(custom.isEmpty ? defaultServerURLString : custom)
    }
}
