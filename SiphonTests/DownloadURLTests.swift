import Foundation
import Testing
@testable import Siphon

struct DownloadURLTests {
    private let base = URL(string: "https://siphon.vidur.xyz")!

    @Test func encodesSpaces() {
        let url = MeTubeClient.downloadURL(base: base, filename: "My Video.mp4")
        #expect(url?.absoluteString == "https://siphon.vidur.xyz/download/My%20Video.mp4")
    }

    @Test func encodesUnicodeAndReservedCharactersPerSegment() {
        let url = MeTubeClient.downloadURL(base: base, filename: "Music/Café ☕ #1? 100%.m4a")
        #expect(url?.absoluteString
            == "https://siphon.vidur.xyz/download/Music/Caf%C3%A9%20%E2%98%95%20%231%3F%20100%25.m4a")
    }

    @Test func keepsSubfolders() {
        let url = MeTubeClient.downloadURL(base: base, filename: "a b/c&d/e+f.webm")
        #expect(url?.absoluteString == "https://siphon.vidur.xyz/download/a%20b/c%26d/e%2Bf.webm")
    }

    @Test func respectsBasePathPrefixAndTrailingSlash() {
        let prefixed = URL(string: "https://example.com/metube/")!
        #expect(MeTubeClient.downloadURL(base: prefixed, filename: "x.mp4")?.absoluteString
            == "https://example.com/metube/download/x.mp4")
    }

    @Test func emptyFilenameHasNoURL() {
        #expect(MeTubeClient.downloadURL(base: base, filename: "") == nil)
        #expect(MeTubeClient.downloadURL(base: base, filename: "/") == nil)
    }

    @Test func clientUsesItemFilename() {
        let client = MeTubeClient(baseURL: base, auth: nil)
        let item = HistoryItem(url: "https://youtu.be/x", title: "x", status: "finished", filename: "x y.mp4")
        #expect(client.downloadURL(for: item)?.absoluteString == "https://siphon.vidur.xyz/download/x%20y.mp4")
        #expect(client.endpoint("history").absoluteString == "https://siphon.vidur.xyz/history")
    }
}
