import Foundation
import Testing
@testable import Siphon

struct HistoryDecodingTests {
    private func decode() throws -> History {
        try JSONDecoder().decode(History.self, from: Data(Fixtures.history.utf8))
    }

    @Test func decodesAllSectionsAndSkipsBrokenItems() throws {
        let history = try decode()
        #expect(history.queue.count == 1)
        #expect(history.pending.count == 1)
        // The item without a url is dropped instead of failing everything.
        #expect(history.done.count == 2)
        #expect(history.active.map(\.videoID) == ["dQw4w9WgXcQ", "p1"])
    }

    @Test func decodesActiveItem() throws {
        let item = try #require(try decode().queue.first)
        #expect(item.id == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        #expect(item.status == .downloading)
        #expect(item.percent == 42.5)
        #expect(item.speed == 1_048_576)
        #expect(item.eta == 12)
        #expect(item.filename == nil)
        #expect(item.size == nil)
        #expect(item.timestamp == 1_765_790_000_123_456_789)
        #expect(item.isVideo)
    }

    @Test func decodesFinishedItemWithFloatNumbers() throws {
        let item = try #require(try decode().done.first { $0.videoID == "abc123" })
        #expect(item.status == .finished)
        #expect(item.isFinished)
        #expect(!item.isVideo)
        #expect(item.size == 58_720_256)
        #expect(item.timestamp == 1_765_700_000_000_000_000)
        #expect(item.filename == "Music/Café ☕ Lo-fi mix: 1 hour.m4a")
        let date = try #require(item.date)
        #expect(abs(date.timeIntervalSince1970 - 1_765_700_000) < 1)
    }

    @Test func decodesFailedItem() throws {
        let item = try #require(try decode().done.first { $0.videoID == "zzz" })
        #expect(item.status == .error)
        #expect(item.title == item.url) // null title falls back to the URL
        #expect(item.size == 1234) // number sent as a string
        #expect(item.failureMessage == "Video unavailable")
        #expect(!item.isFinished)
    }

    @Test func finishedIsNewestFirst() throws {
        #expect(try decode().finished.map(\.videoID) == ["abc123", "zzz"])
    }

    @Test func unknownStatusDoesNotFail() throws {
        let json = #"{"queue":[{"url":"https://x.test/a","status":"teleporting"}]}"#
        let history = try JSONDecoder().decode(History.self, from: Data(json.utf8))
        #expect(history.queue.first?.status == .unknown)
        #expect(history.done.isEmpty)
    }

    @Test func decodesStatusAndVersionResponses() throws {
        let ok = try JSONDecoder().decode(StatusResponse.self, from: Data(#"{"status":"ok","msg":"Already in queue: x"}"#.utf8))
        #expect(ok.msg == "Already in queue: x")
        let version = try JSONDecoder().decode(VersionInfo.self, from: Data(#"{"yt-dlp":"2026.12.01","version":"2026.12.14"}"#.utf8))
        #expect(version == VersionInfo(ytDlp: "2026.12.01", version: "2026.12.14"))
    }
}
