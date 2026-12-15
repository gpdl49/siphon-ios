import Foundation
import Observation

/// Mirror of MeTube's `/history`. MeTube's queue is shared by every user;
/// Siphon shows it as-is.
@MainActor
@Observable
final class QueueStore {
    private(set) var active: [HistoryItem] = []
    private(set) var done: [HistoryItem] = []
    private(set) var hasLoaded = false
    private(set) var lastUpdated: Date?
    var errorMessage: String?

    static let activeInterval: Duration = .seconds(2)
    static let idleInterval: Duration = .seconds(10)

    var pollInterval: Duration { active.isEmpty ? Self.idleInterval : Self.activeInterval }

    func item(withKey key: String) -> HistoryItem? {
        active.first { $0.id == key } ?? done.first { $0.id == key }
    }

    func apply(_ history: History) {
        active = history.active
        done = history.finished
        hasLoaded = true
        lastUpdated = Date()
        errorMessage = nil
    }

    func reset() {
        active = []
        done = []
        hasLoaded = false
        lastUpdated = nil
        errorMessage = nil
    }

    func removeLocally(key: String) {
        active.removeAll { $0.id == key }
        done.removeAll { $0.id == key }
    }
}

/// Which finished items "Auto-save" should fetch.
enum AutoSavePolicy {
    static func candidates(
        done: [HistoryItem],
        enabledAt: Date?,
        isSaved: (HistoryItem) -> Bool,
        alreadyAttempted: Set<String>
    ) -> [HistoryItem] {
        guard let enabledAt else { return [] }
        return done.filter { item in
            guard item.isFinished, let date = item.date, date >= enabledAt else { return false }
            return !isSaved(item) && !alreadyAttempted.contains(item.id)
        }
    }
}
