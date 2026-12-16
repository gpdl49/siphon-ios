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
        let plist: [Any] = ["https://youtube.com/shorts/xyz", "", [String: Any]()]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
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
