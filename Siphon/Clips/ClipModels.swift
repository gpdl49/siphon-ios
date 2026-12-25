import Foundation

enum ClipFormat: String, CaseIterable, Sendable {
    case video = "Video"
    case silent = "Silent MP4"
    case gif = "GIF"
    case audio = "Audio"
}

enum ClipCrop: String, CaseIterable, Sendable {
    case original = "Original"
    case square = "1:1"
    case portrait = "9:16"
    case landscape = "16:9"
}

enum ClipPosition: String, CaseIterable, Sendable {
    case top = "Top"
    case center = "Center"
    case bottom = "Bottom"
}

struct ClipCaption: Identifiable, Sendable, Equatable {
    let id = UUID()
    var text: String
    var start: Double
    var end: Double
}

struct ClipSettings: Sendable, Equatable {
    var start: Double = 0
    var end: Double = 10
    var format: ClipFormat = .video
    var crop: ClipCrop = .original
    var captions: [ClipCaption] = []
    var position: ClipPosition = .bottom
    var size: Double = 0.06
    var yellow: Bool = false

    /// Server cuts begin at zero. Keep editor cues on the original timeline.
    func relativeToSelection() -> Self {
        var copy = self
        copy.start = 0
        copy.end = end - start
        copy.captions = captions.compactMap { cue in
            var result = cue
            result.start = max(cue.start, start) - start
            result.end = min(cue.end, end) - start
            return result.start < result.end ? result : nil
        }
        return copy
    }
}
