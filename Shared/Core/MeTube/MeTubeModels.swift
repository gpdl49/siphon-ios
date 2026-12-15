import Foundation

// MARK: - Requests

struct AddRequest: Encodable, Equatable, Sendable {
    var url: String
    var downloadType: DownloadType
    var codec = "auto"
    var format: String
    var quality: String
    var autoStart = true

    enum CodingKeys: String, CodingKey {
        case url, codec, format, quality
        case downloadType = "download_type"
        case autoStart = "auto_start"
    }
}

enum DeleteScope: String, Encodable, Sendable {
    /// Cancels queued/active downloads.
    case queue
    /// Clears finished items from the history.
    case done
}

struct DeleteRequest: Encodable, Equatable, Sendable {
    var ids: [String]
    var scope: DeleteScope
    var deleteFiles: Bool

    enum CodingKeys: String, CodingKey {
        case ids
        case scope = "where"
        case deleteFiles = "delete_files"
    }
}

// MARK: - Responses

struct StatusResponse: Decodable, Sendable {
    var status: String
    var msg: String?
}

enum AddOutcome: Equatable, Sendable {
    case added
    /// MeTube already had it; carries the server's message.
    case alreadyQueued(String)
}

struct VersionInfo: Decodable, Equatable, Sendable {
    var ytDlp: String?
    var version: String?

    enum CodingKeys: String, CodingKey {
        case ytDlp = "yt-dlp"
        case version
    }
}

enum ItemStatus: String, Sendable {
    case pending, queued, scheduled, preparing, downloading, postprocessing, finished, error, unknown

    var label: String {
        switch self {
        case .pending: "Pending"
        case .queued: "Queued"
        case .scheduled: "Scheduled"
        case .preparing: "Preparing"
        case .downloading: "Downloading"
        case .postprocessing: "Processing"
        case .finished: "Finished"
        case .error: "Failed"
        case .unknown: "Unknown"
        }
    }
}

/// One entry of `/history`. Only `url` is required; every other field is
/// decoded leniently (null, missing, or number-as-string all tolerated).
struct HistoryItem: Decodable, Identifiable, Hashable, Sendable {
    /// MeTube keys items by URL; it's what `/delete` takes as an id.
    var url: String
    var videoID: String
    var title: String
    var downloadType: String?
    var format: String?
    var quality: String?
    var statusRaw: String
    var msg: String?
    var percent: Double?
    var speed: Double?
    var eta: Double?
    var filename: String?
    var size: Int?
    /// Nanoseconds since the epoch.
    var timestamp: Int?
    var error: String?

    var id: String { url }
    var status: ItemStatus { ItemStatus(rawValue: statusRaw) ?? .unknown }
    var isVideo: Bool { downloadType != "audio" }
    var date: Date? { timestamp.map { Date(timeIntervalSince1970: Double($0) / 1_000_000_000) } }
    var isFinished: Bool { status == .finished && !(filename ?? "").isEmpty }

    /// Error text to show for failed items.
    var failureMessage: String? {
        guard status == .error else { return nil }
        return [error, msg].compactMap { $0 }.first { !$0.isEmpty } ?? "Download failed"
    }

    enum CodingKeys: String, CodingKey {
        case url, title, format, quality, status, msg, percent, speed, eta, filename, size, timestamp, error
        case videoID = "id"
        case downloadType = "download_type"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let url = c.flexibleString(.url), !url.isEmpty else {
            throw DecodingError.keyNotFound(CodingKeys.url, .init(codingPath: c.codingPath, debugDescription: "item without url"))
        }
        self.url = url
        videoID = c.flexibleString(.videoID) ?? ""
        title = c.flexibleString(.title).flatMap { $0.isEmpty ? nil : $0 } ?? url
        downloadType = c.flexibleString(.downloadType)
        format = c.flexibleString(.format)
        quality = c.flexibleString(.quality)
        statusRaw = c.flexibleString(.status) ?? "unknown"
        msg = c.flexibleString(.msg)
        percent = c.flexibleDouble(.percent)
        speed = c.flexibleDouble(.speed)
        eta = c.flexibleDouble(.eta)
        filename = c.flexibleString(.filename)
        size = c.flexibleInt(.size)
        timestamp = c.flexibleInt(.timestamp)
        error = c.flexibleString(.error)
    }

    init(url: String, title: String, status: String, filename: String? = nil, downloadType: String? = "video") {
        self.url = url
        videoID = ""
        self.title = title
        self.downloadType = downloadType
        statusRaw = status
        self.filename = filename
    }
}

struct History: Decodable, Equatable, Sendable {
    var queue: [HistoryItem] = []
    var done: [HistoryItem] = []
    var pending: [HistoryItem] = []

    enum CodingKeys: String, CodingKey { case queue, done, pending }

    init(queue: [HistoryItem] = [], done: [HistoryItem] = [], pending: [HistoryItem] = []) {
        self.queue = queue
        self.done = done
        self.pending = pending
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queue = c.lossyArray(.queue)
        done = c.lossyArray(.done)
        pending = c.lossyArray(.pending)
    }

    /// Queue plus pending, in server order.
    var active: [HistoryItem] { queue + pending }

    /// Newest first.
    var finished: [HistoryItem] { done.sorted { ($0.timestamp ?? 0) > ($1.timestamp ?? 0) } }
}

// MARK: - Lenient decoding helpers

private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

extension KeyedDecodingContainer {
    func flexibleString(_ key: Key) -> String? {
        if let value = try? decodeIfPresent(String.self, forKey: key) { return value }
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return String(value) }
        if let value = try? decodeIfPresent(Double.self, forKey: key) { return String(value) }
        if let value = try? decodeIfPresent(Bool.self, forKey: key) { return String(value) }
        return nil
    }

    func flexibleDouble(_ key: Key) -> Double? {
        if let value = try? decodeIfPresent(Double.self, forKey: key) { return value }
        if let value = try? decodeIfPresent(String.self, forKey: key) { return Double(value) }
        return nil
    }

    func flexibleInt(_ key: Key) -> Int? {
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return value }
        if let value = flexibleDouble(key), value.isFinite, abs(value) < 9.2e18 { return Int(value) }
        return nil
    }

    fileprivate func lossyArray<T: Decodable>(_ key: Key) -> [T] {
        ((try? decodeIfPresent([Lossy<T>].self, forKey: key)) ?? nil)?.compactMap(\.value) ?? []
    }
}
