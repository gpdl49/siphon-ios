import Foundation
import Observation
import Photos

/// "Save to phone": downloads finished files from MeTube into Documents with
/// a background `URLSession`, so transfers continue when the app is
/// suspended. Each task's `taskDescription` holds the local file name, which
/// is all the delegate needs to finish the job after a relaunch.
@MainActor
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    /// Local file name → fraction (0...1), or -1 while the size is unknown.
    private(set) var progress: [String: Double] = [:]
    private(set) var failures: [String: String] = [:]
    private(set) var savedNames: Set<String> = LocalFiles.savedNames()
    /// Status line for the last "Save to Photos".
    var photoMessage: String?

    /// Files to add to Photos as soon as their download finishes.
    @ObservationIgnored private var photoQueue: Set<String> = []
    @ObservationIgnored private var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored let sessionIdentifier: String

    private init() {
        sessionIdentifier = (Bundle.main.bundleIdentifier ?? "xyz.vidur.siphon") + ".downloads"
        let configuration = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        session = URLSession(configuration: configuration, delegate: BackgroundDownloadDelegate(), delegateQueue: nil)
        Task { await restoreInFlightTasks() }
    }

    // MARK: Queries

    func isSaved(_ item: HistoryItem) -> Bool {
        LocalFiles.name(for: item).map(savedNames.contains) ?? false
    }

    func localURL(for item: HistoryItem) -> URL? {
        guard let name = LocalFiles.name(for: item), savedNames.contains(name) else { return nil }
        return LocalFiles.url(forName: name)
    }

    func progress(for item: HistoryItem) -> Double? {
        LocalFiles.name(for: item).flatMap { progress[$0] }
    }

    func failure(for item: HistoryItem) -> String? {
        LocalFiles.name(for: item).flatMap { failures[$0] }
    }

    // MARK: Actions

    func save(_ item: HistoryItem, using client: MeTubeClient, thenAddToPhotos: Bool = false) async throws {
        guard let name = LocalFiles.name(for: item), let remote = client.downloadURL(for: item) else {
            throw SiphonError.server("This item has no file on the server yet.")
        }
        if thenAddToPhotos { photoQueue.insert(name) }
        guard progress[name] == nil else { return }
        failures[name] = nil
        progress[name] = -1
        do {
            var request = URLRequest(url: remote)
            if client.usesNativeAuth { request.httpShouldHandleCookies = false }
            for (field, value) in try await client.authorizationHeaders() {
                request.setValue(value, forHTTPHeaderField: field)
            }
            let task = session.downloadTask(with: request)
            task.taskDescription = name
            task.resume()
        } catch {
            progress[name] = nil
            photoQueue.remove(name)
            throw error
        }
    }

    func cancel(_ item: HistoryItem) async {
        guard let name = LocalFiles.name(for: item) else { return }
        for task in await session.allTasks where task.taskDescription == name { task.cancel() }
        progress[name] = nil
        photoQueue.remove(name)
    }

    func deleteLocal(_ item: HistoryItem) {
        guard let name = LocalFiles.name(for: item) else { return }
        try? LocalFiles.remove(name: name)
        refreshSaved()
    }

    func refreshSaved() {
        savedNames = LocalFiles.savedNames()
    }

    func clearAllLocal() throws {
        try LocalFiles.removeAll()
        refreshSaved()
    }

    /// Adds a saved video to the photo library (add-only permission).
    func addToPhotos(fileURL: URL) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            photoMessage = "Allow Siphon to add to Photos in Settings › Privacy › Photos."
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                _ = PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }
            photoMessage = "Saved to Photos."
        } catch {
            photoMessage = "Photos couldn't import this file: \(error.localizedDescription)"
        }
    }

    // MARK: Background session plumbing

    func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == sessionIdentifier else {
            completionHandler()
            return
        }
        backgroundCompletion = completionHandler
    }

    fileprivate func didFinishBackgroundEvents() {
        backgroundCompletion?()
        backgroundCompletion = nil
    }

    fileprivate func didWrite(name: String, fraction: Double) {
        if progress[name] != nil || fraction >= 0 { progress[name] = fraction }
    }

    fileprivate func didComplete(name: String, result: Result<URL, DownloadFailure>) {
        progress[name] = nil
        switch result {
        case .success(let url):
            failures[name] = nil
            refreshSaved()
            if photoQueue.remove(name) != nil {
                Task { await addToPhotos(fileURL: url) }
            }
        case .failure(let failure):
            photoQueue.remove(name)
            failures[name] = failure.message
        }
    }

    private func restoreInFlightTasks() async {
        for task in await session.allTasks where task.state == .running || task.state == .suspended {
            if let name = task.taskDescription, progress[name] == nil { progress[name] = -1 }
        }
    }
}

struct DownloadFailure: Error, Sendable {
    let message: String
}

/// Runs on the session's delegate queue. It keeps no state; everything it
/// learns is forwarded to the main-actor `DownloadManager`.
final class BackgroundDownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let name = downloadTask.taskDescription else { return }
        let result: Result<URL, DownloadFailure>
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            // The file must be moved before this method returns.
            do {
                result = .success(try LocalFiles.install(location, as: name))
            } catch {
                result = .failure(DownloadFailure(message: "Couldn't save the file: \(error.localizedDescription)"))
            }
        case 300..<400, 401:
            result = .failure(DownloadFailure(message: "Sign-in expired. Pull to refresh, then try again."))
        case 403:
            result = .failure(DownloadFailure(message: SiphonError.accessDenied.localizedDescription))
        case 404:
            result = .failure(DownloadFailure(message: "The file is no longer on the server."))
        default:
            result = .failure(DownloadFailure(message: "Download failed (HTTP \(status))."))
        }
        Task { @MainActor in DownloadManager.shared.didComplete(name: name, result: result) }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let name = downloadTask.taskDescription else { return }
        let fraction = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : -1
        Task { @MainActor in DownloadManager.shared.didWrite(name: name, fraction: fraction) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error, let name = task.taskDescription else { return }
        let message = (error as? URLError)?.code == .cancelled ? "Cancelled." : error.localizedDescription
        Task { @MainActor in DownloadManager.shared.didComplete(name: name, result: .failure(DownloadFailure(message: message))) }
    }

    /// Don't follow oauth2-proxy's redirect to the sign-in page; the 302
    /// then completes the task and is reported as "sign-in expired".
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in DownloadManager.shared.didFinishBackgroundEvents() }
    }
}
