import Foundation
import Testing
@testable import Siphon

struct ClipSourceTests {
    @Test func shiftsIntersectingCuesOnly() {
        let settings = ClipSettings(start: 100, end: 115, captions: [
            ClipCaption(text: "before", start: 99, end: 100),
            ClipCaption(text: "start", start: 99, end: 102),
            ClipCaption(text: "middle", start: 102, end: 110),
            ClipCaption(text: "end", start: 110, end: 116),
            ClipCaption(text: "after", start: 115, end: 116)
        ])
        let cut = settings.relativeToSelection()
        #expect(cut.start == 0 && cut.end == 15)
        #expect(cut.captions.map(\.text) == ["start", "middle", "end"])
        #expect(cut.captions.map(\.start) == [0, 2, 10])
        #expect(cut.captions.map(\.end) == [2, 10, 15])
        #expect(settings.captions[1].start == 99)
    }

    @Test func rejectsFallbackHTMLAndPreservesAuthenticationErrors() throws {
        func validate(_ status: Int, mime: String = "video/mp4", location: String = "") throws {
            let response = HTTPURLResponse(url: URL(string: "https://example.org/clips")!, statusCode: status,
                                           httpVersion: nil, headerFields: ["Content-Type": mime, "Location": location])!
            try MeTubeClient.validateClipResponse(response, mime: "video/mp4", issuerHost: "idp.example.org")
        }
        try validate(200)
        #expect(throws: SiphonError.self) { try validate(200, mime: "text/html") }
        #expect(throws: SiphonError.self) { try validate(206) }
        #expect(throws: SiphonError.notSignedIn) { try validate(401) }
        #expect(throws: SiphonError.accessDenied) { try validate(403) }
        #expect(throws: SiphonError.notSignedIn) { try validate(302, location: "/oauth2/start") }
    }

    @MainActor @Test func localFileWorksWithoutServerAndEnforcesBounds() async throws {
        let item = HistoryItem(url: "https://example.org/video", title: "Test", status: "finished", filename: "test.mp4")
        let source = try await ClipSource(item: item, localURL: URL(filePath: "/tmp/test.mp4"), client: nil)
        for settings in [ClipSettings(start: -1), ClipSettings(start: 10, end: 10),
                         ClipSettings(end: 301), ClipSettings(end: 30.1, format: .gif)] {
            await #expect(throws: SiphonError.self) { try await source.export(settings) }
        }
    }
}
