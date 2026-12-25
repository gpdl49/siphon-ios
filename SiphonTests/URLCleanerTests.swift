import Foundation
import Testing
@testable import Siphon

struct URLCleanerTests {
    @Test func stripsYouTubeTrackingAndTimestamp() {
        let url = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s&si=AbCdEf&feature=shared&list=PL123")!
        #expect(URLCleaner.clean(url).absoluteString == "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL123")
    }

    @Test func shortLinksLoseAllStrippedParameters() {
        let url = URL(string: "https://youtu.be/dQw4w9WgXcQ?si=XYZ&t=10")!
        #expect(URLCleaner.clean(url).absoluteString == "https://youtu.be/dQw4w9WgXcQ")
    }

    @Test func dropsYouTubeFragment() {
        let url = URL(string: "https://m.youtube.com/watch?v=abc#t=30")!
        #expect(URLCleaner.clean(url).absoluteString == "https://m.youtube.com/watch?v=abc")
    }

    @Test func otherSitesAreUntouched() {
        let url = URL(string: "https://vimeo.com/123?t=5&si=1")!
        #expect(URLCleaner.clean(url) == url)
    }

    @Test func extractsURLFromSharedText() {
        let text = "Check this out: Never Gonna Give You Up https://youtu.be/dQw4w9WgXcQ?si=abc, it's great."
        #expect(URLCleaner.firstURL(in: text)?.absoluteString == "https://youtu.be/dQw4w9WgXcQ?si=abc")
        #expect(URLCleaner.prepare(text)?.absoluteString == "https://youtu.be/dQw4w9WgXcQ")
    }

    @Test func extractionKeepsBalancedParentheses() {
        let text = "see https://en.wikipedia.org/wiki/Siphon_(disambiguation)."
        #expect(URLCleaner.firstURL(in: text)?.absoluteString == "https://en.wikipedia.org/wiki/Siphon_(disambiguation)")
    }

    @Test func ignoresNonWebSchemesAndPlainText() {
        #expect(URLCleaner.firstURL(in: "no links here") == nil)
        #expect(URLCleaner.firstURL(in: "ftp://example.com/file") == nil)
        #expect(URLCleaner.prepare("file:///tmp/x.mp4") == nil)
    }

    @Test func prepareAcceptsBareURLWithWhitespace() {
        #expect(URLCleaner.prepare("  https://www.youtube.com/shorts/abc?feature=share \n")?.absoluteString
            == "https://www.youtube.com/shorts/abc")
    }

    @Test func picksFirstOfSeveralURLs() {
        let text = "a http://example.com/one b https://example.com/two"
        #expect(URLCleaner.firstURL(in: text)?.absoluteString == "http://example.com/one")
    }
}

struct ServerURLTests {
    @Test func normalizesInput() {
        #expect(ServerURL.normalize("siphon.vidur.xyz")?.absoluteString == "https://siphon.vidur.xyz")
        #expect(ServerURL.normalize(" https://metube.example.ts.net/// ")?.absoluteString == "https://metube.example.ts.net")
        #expect(ServerURL.normalize("http://10.0.0.5:8081/metube/")?.absoluteString == "http://10.0.0.5:8081/metube")
        #expect(ServerURL.normalize("") == nil)
        #expect(ServerURL.normalize("ftp://example.com") == nil)
    }
}

struct SharedLinkExtractorTests {
    @Test func acceptsURLObjects() {
        let url = URL(string: "https://youtube.com/shorts/5Cl8ToQhEB0?si=abc")!
        #expect(SharedLinkExtractor.url(from: url)?.absoluteString == "https://youtube.com/shorts/5Cl8ToQhEB0")
    }

    @Test func acceptsStringsUnderPublicURL() {
        #expect(SharedLinkExtractor.url(from: "https://youtu.be/dQw4w9WgXcQ?si=x")?.absoluteString
            == "https://youtu.be/dQw4w9WgXcQ")
    }

    @Test func findsLinkInsideSharedText() {
        let text = NSAttributedString(string: "Watch this! https://www.youtube.com/watch?v=abc&t=3s")
        #expect(SharedLinkExtractor.url(from: text)?.absoluteString == "https://www.youtube.com/watch?v=abc")
    }

    @Test func decodesUTF8Data() {
        let data = Data("https://vimeo.com/123".utf8)
        #expect(SharedLinkExtractor.url(from: data)?.absoluteString == "https://vimeo.com/123")
    }

    @Test func decodesNSURLPropertyListData() throws {
        // NSURL's item-provider representation: a bplist array of
        // [relative string, base string, {}].
        let original = "https://youtube.com/shorts/xyz?t=45"
        let plist: [Any] = [original, "", [String: Any]()]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        #expect(SharedLinkExtractor.originalURL(from: data)?.absoluteString == original)
        #expect(SharedLinkExtractor.url(from: data)?.absoluteString == "https://youtube.com/shorts/xyz")
    }

    @Test func ignoresFileURLsAndJunk() {
        #expect(SharedLinkExtractor.url(from: URL(fileURLWithPath: "/tmp/video.mp4")) == nil)
        #expect(SharedLinkExtractor.url(from: "no link here") == nil)
        #expect(SharedLinkExtractor.url(from: 42) == nil)
        #expect(SharedLinkExtractor.url(from: nil) == nil)
    }

    @Test func ordersCandidateTypesLinkFirst() {
        let types = SharedLinkExtractor.candidateTypes(["public.jpeg", "public.plain-text", "public.url"])
        #expect(types == ["public.url", "public.plain-text"])
    }
}

struct ClipTimestampTests {
    @Test(arguments: [
        ("?t=95", 95.0),
        ("?t=95s", 95.0),
        ("?t=1h2m3.5s", 3723.5),
        ("?t=2m", 120.0),
        ("#t=3m4s", 184.0),
        ("?t=25#t=10", 25.0),
    ])
    func matchesCleanedAndCanonicalHistoryURLs(suffix: String, seconds: Double) throws {
        try withStore { store in
            let url = try #require(URLCleaner.extract("Watch this https://youtu.be/dQw4w9WgXcQ\(suffix)."))
            let cleaned = URLCleaner.clean(url).absoluteString
            #expect(cleaned == "https://youtu.be/dQw4w9WgXcQ")
            #expect(store.seconds(for: url.absoluteString) == 0)

            store.remember(from: url)
            #expect(store.seconds(for: cleaned) == seconds)
            #expect(store.seconds(for: "https://www.youtube.com/watch?v=dQw4w9WgXcQ") == seconds)
            #expect(store.seconds(for: "https://www.youtube.com/shorts/dQw4w9WgXcQ") == seconds)
            #expect(store.seconds(for: "https://youtube.com/live/dQw4w9WgXcQ") == seconds)
            #expect(store.seconds(for: "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ") == seconds)
            #expect(store.seconds(for: "https://youtu.be/DQw4w9WgXcQ") == 0)
        }
    }

    @Test func rejectsInvalidHintsAndKeepsAnExistingHintOnUntimedAdds() throws {
        try withStore { store in
            let historyURL = "https://www.youtube.com/watch?v=abc"
            for input in [
                historyURL, historyURL + "&t=0", historyURL + "&t=-12",
                historyURL + "&t=3m5", historyURL + "&t=inf",
                "https://youtube.com.example.com/watch?v=abc&t=12",
                "https://youtube.com/playlist?list=abc&t=12",
                "https://youtube.com/watch?t=12",
            ] {
                store.remember(from: try #require(URL(string: input)))
            }
            #expect(store.seconds(for: historyURL) == 0)
            #expect(ClipTimestamp.seconds(for: "invalid history URL") == 0)

            store.remember(from: try #require(URL(string: historyURL + "&t=12")))
            store.remember(from: try #require(URL(string: historyURL)))
            #expect(store.seconds(for: historyURL) == 12)
            #expect(store.seconds(for: "https://youtube.com.example.com/watch?v=abc") == 0)
        }
    }

    @Test func boundsSharedStorageAndRefreshesUpdatedIDs() throws {
        try withStore { store in
            for index in 0..<ClipTimestamp.Store.capacity {
                store.remember(from: try #require(URL(string: "https://youtu.be/video\(index)?t=1")))
            }
            store.remember(from: try #require(URL(string: "https://youtube.com/watch?v=video0&t=2")))
            store.remember(from: try #require(URL(string: "https://youtu.be/new?t=3")))

            let reader = ClipTimestamp.Store(directory: store.directory)
            #expect(reader.seconds(for: "https://youtu.be/video0") == 2)
            #expect(reader.seconds(for: "https://youtu.be/video1") == 0)
            #expect(reader.seconds(for: "https://youtu.be/video2") == 1)
            #expect(reader.seconds(for: "https://youtu.be/new") == 3)
        }
    }

    private func withStore(_ test: (ClipTimestamp.Store) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try test(ClipTimestamp.Store(directory: directory))
    }
}
