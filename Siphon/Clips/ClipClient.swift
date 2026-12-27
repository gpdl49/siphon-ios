import Foundation

extension MeTubeClient {
    private struct Cut: Encodable {
        let filename: String
        let start: Double
        let end: Double
    }

    func clipFile(filename: String, start: Double, end: Double) async throws -> URL {
        var request = URLRequest(url: endpoint("clips"))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(Cut(filename: filename, start: start, end: end))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        return try await clipDownload(request, mime: "video/mp4", ext: "mp4")
    }

    func clipSubtitles(filename: String) async throws -> String {
        var parts = URLComponents(url: endpoint("clips/subtitles"), resolvingAgainstBaseURL: false)
        parts?.queryItems = [URLQueryItem(name: "filename", value: filename)]
        // Form decoders interpret an unescaped plus sign as a space.
        let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = query
        guard let url = parts?.url else { throw SiphonError.invalidServerURL }
        let file = try await clipDownload(URLRequest(url: url), mime: "text/vtt", ext: "vtt")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let count = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, count <= 4_194_304 else {
            throw SiphonError.server("This subtitle file is too large.")
        }
        return try String(contentsOf: file, encoding: .utf8)
    }

    private func clipDownload(_ original: URLRequest, mime: String, ext: String) async throws -> URL {
        try await authenticated { token in
            var request = original
            if usesNativeAuth { request.httpShouldHandleCookies = false }
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue(mime, forHTTPHeaderField: "Accept")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (temp, response) = try await session.download(for: request, delegate: NoRedirectDelegate.shared)
            defer { try? FileManager.default.removeItem(at: temp) }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw SiphonError.http(0) }
            try Self.validateClipResponse(http, mime: mime, issuerHost: auth?.issuerHost)
            let file = FileManager.default.temporaryDirectory
                .appending(path: "Clip-\(UUID().uuidString)").appendingPathExtension(ext)
            try FileManager.default.moveItem(at: temp, to: file)
            return file
        }
    }

    static func validateClipResponse(_ http: HTTPURLResponse, mime: String, issuerHost: String?) throws {
        switch ResponseClassifier.classify(status: http.statusCode,
                                            location: http.value(forHTTPHeaderField: "Location"),
                                            issuerHost: issuerHost) {
        case .authRequired: throw SiphonError.notSignedIn
        case .forbidden: throw SiphonError.accessDenied
        case .unexpectedRedirect(let location): throw SiphonError.unexpectedRedirect(location)
        case .success where http.statusCode == 200 && http.mimeType == mime: return
        case .failure(429), .failure(503): throw SiphonError.server("The clip server is busy. Try again later.")
        default:
            if mime == "text/vtt" {
                throw SiphonError.server("No subtitles available. Try automatic or manual captions.")
            }
            throw SiphonError.server("The server couldn’t create this clip. Save the video to your phone and reopen Create Clip.")
        }
    }
}
