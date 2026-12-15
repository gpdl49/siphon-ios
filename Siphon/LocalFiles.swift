import Foundation

/// Files saved to the phone live directly in Documents, which the Files app
/// shows as On My iPhone › Siphon (`UIFileSharingEnabled`).
enum LocalFiles {
    static var directory: URL {
        URL.documentsDirectory
    }

    /// Local file name for a server item: the last path component of its
    /// MeTube filename (subfolders are flattened).
    static func name(for item: HistoryItem) -> String? {
        guard let filename = item.filename else { return nil }
        let last = filename.split(separator: "/").last.map(String.init) ?? filename
        let cleaned = last.replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? nil : cleaned
    }

    static func url(forName name: String) -> URL {
        directory.appending(path: name, directoryHint: .notDirectory)
    }

    static func url(for item: HistoryItem) -> URL? {
        name(for: item).map(url(forName:))
    }

    /// Names of regular files currently saved.
    static func savedNames() -> Set<String> {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        )) ?? []
        return Set(contents.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map(\.lastPathComponent))
    }

    static func totalSize() -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileSizeKey]
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )) ?? []
        return contents.reduce(0) { total, url in
            let values = try? url.resourceValues(forKeys: keys)
            return total + Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
    }

    static func removeAll() throws {
        let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for url in contents { try FileManager.default.removeItem(at: url) }
    }

    static func remove(name: String) throws {
        try FileManager.default.removeItem(at: url(forName: name))
    }

    /// Moves a finished download into place, replacing an older copy.
    static func install(_ temporary: URL, as name: String) throws -> URL {
        let destination = url(forName: name)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: temporary, to: destination)
        return destination
    }
}
