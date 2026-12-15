import Foundation

enum Fixtures {
    /// Shaped like MeTube 2026.12.14's `GET /history`: nulls, integers sent
    /// as floats, numbers as strings, unknown keys, and one broken item.
    static let history = #"""
    {
      "queue": [
        {
          "id": "dQw4w9WgXcQ",
          "title": "Rick Astley - Never Gonna Give You Up (Official Video)",
          "url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
          "download_type": "video",
          "codec": "auto",
          "format": "ios",
          "quality": "1080",
          "folder": "",
          "custom_name_prefix": "",
          "playlist_item_limit": 0,
          "split_by_chapters": false,
          "chapter_template": null,
          "status": "downloading",
          "msg": null,
          "percent": 42.5,
          "speed": 1048576.0,
          "eta": 12,
          "filename": null,
          "size": null,
          "timestamp": 1765790000123456789,
          "error": null,
          "entry": {"nested": ["ignored", 1, null]}
        }
      ],
      "done": [
        {
          "id": "abc123",
          "title": "Café ☕ Lo-fi mix: 1 hour",
          "url": "https://youtu.be/abc123",
          "download_type": "audio",
          "format": "m4a",
          "quality": "best",
          "status": "finished",
          "msg": null,
          "percent": 100.0,
          "speed": null,
          "eta": null,
          "filename": "Music/Café ☕ Lo-fi mix: 1 hour.m4a",
          "size": 58720256.0,
          "timestamp": 1.7657e18,
          "error": null,
          "new_field_from_future_metube": true
        },
        {
          "id": "zzz",
          "title": null,
          "url": "https://www.youtube.com/watch?v=zzz",
          "status": "error",
          "msg": "ERROR: [youtube] zzz: Video unavailable",
          "percent": null,
          "filename": null,
          "size": "1234",
          "timestamp": 1765000000000000000,
          "error": "Video unavailable"
        },
        {
          "id": "no-url-item",
          "title": "Broken item without a url",
          "status": "finished"
        }
      ],
      "pending": [
        {
          "id": "p1",
          "title": "Waiting for auto_start",
          "url": "https://www.youtube.com/watch?v=p1",
          "status": "pending",
          "percent": null
        }
      ],
      "unexpected_top_level": {"ok": 1}
    }
    """#
}
