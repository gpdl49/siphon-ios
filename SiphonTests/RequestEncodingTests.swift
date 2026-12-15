import Foundation
import Testing
@testable import Siphon

struct RequestEncodingTests {
    private func json(_ value: some Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func encodesVideoAddRequest() throws {
        let request = DownloadPreferences().addRequest(url: URL(string: "https://youtu.be/abc")!)
        let body = try json(request)
        #expect(body["url"] as? String == "https://youtu.be/abc")
        #expect(body["download_type"] as? String == "video")
        #expect(body["codec"] as? String == "auto")
        #expect(body["format"] as? String == "ios")
        #expect(body["quality"] as? String == "best")
        #expect(body["auto_start"] as? Bool == true)
        #expect(body.count == 6)
    }

    @Test func encodesAudioAddRequest() throws {
        var prefs = DownloadPreferences()
        prefs.type = .audio
        prefs.format = "mp3"
        prefs.quality = "320"
        let body = try json(prefs.addRequest(url: URL(string: "https://youtu.be/abc")!))
        #expect(body["download_type"] as? String == "audio")
        #expect(body["format"] as? String == "mp3")
        #expect(body["quality"] as? String == "320")
    }

    @Test func normalizesInvalidCombinations() {
        var prefs = DownloadPreferences(type: .audio, audioFormat: "m4a", audioQuality: "320")
        #expect(prefs.normalized().audioQuality == "best") // 320 is MP3-only
        prefs.videoFormat = "webm"
        #expect(prefs.normalized().videoFormat == "ios")
        // Switching type restores that type's last choice.
        prefs = DownloadPreferences(type: .video, videoFormat: "mp4", videoQuality: "720", audioFormat: "flac")
        prefs.type = .audio
        #expect(prefs.format == "flac")
        prefs.type = .video
        #expect(prefs.quality == "720")
    }

    @Test func encodesDeleteRequest() throws {
        let body = try json(DeleteRequest(ids: ["https://youtu.be/a"], scope: .done, deleteFiles: true))
        #expect(body["ids"] as? [String] == ["https://youtu.be/a"])
        #expect(body["where"] as? String == "done")
        #expect(body["delete_files"] as? Bool == true)
    }
}
