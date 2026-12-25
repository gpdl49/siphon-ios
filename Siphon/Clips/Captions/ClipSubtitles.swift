import Foundation

enum ClipSubtitles {
    static func parse(_ text: String) -> [ClipCaption] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let input = normalized.hasPrefix("\u{FEFF}") ? normalized.dropFirst() : normalized[...]
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false)

        return lines.split { $0.allSatisfy { $0 == " " || $0 == "\t" } }.compactMap { block in
            guard let first = block.first,
                  first != "WEBVTT", !first.hasPrefix("WEBVTT "), !first.hasPrefix("WEBVTT\t"),
                  first != "NOTE", !first.hasPrefix("NOTE "), !first.hasPrefix("NOTE\t") else {
                return nil
            }

            let timingIndex = first.contains("-->") ? block.startIndex : block.index(after: block.startIndex)
            guard timingIndex < block.endIndex else { return nil }
            let timing = block[timingIndex].components(separatedBy: "-->")
            guard timing.count == 2,
                  let start = timestamp(timing[0].trimmingCharacters(in: .whitespaces)),
                  let endToken = timing[1].split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
                  let end = timestamp(String(endToken)), end > start else {
                return nil
            }

            let payload = block[block.index(after: timingIndex)...].joined(separator: "\n")
            let caption = captionText(payload)
            guard !caption.isEmpty else { return nil }
            return ClipCaption(text: caption, start: start, end: end)
        }
    }

    private static func timestamp(_ text: String) -> Double? {
        guard let match = text.wholeMatch(of: /(?:([0-9]{2,}):)?([0-9]{2}):([0-9]{2})\.([0-9]{3})/),
              let minutes = Double(match.2), minutes < 60,
              let seconds = Double(match.3), seconds < 60,
              let milliseconds = Double(match.4) else {
            return nil
        }
        let hours = Double(match.1 ?? "0") ?? .infinity
        let time = hours * 3600 + minutes * 60 + seconds + milliseconds / 1000
        return time.isFinite ? time : nil
    }

    private static func captionText(_ payload: String) -> String {
        let plain = payload
            .replacing(/<rt>[^<]*<\/rt>/, with: "")
            .replacing(/<\/?(?:b|i|u|c|v|lang|ruby|rt)(?=[.\s>])[^>]*>|<[0-9:.]+>/, with: "")
        let escapes = ["amp": "&", "lt": "<", "gt": ">", "nbsp": "\u{00A0}", "lrm": "\u{200E}", "rlm": "\u{200F}"]
        return plain.replacing(/&(amp|lt|gt|nbsp|lrm|rlm);/) { match in
            escapes[String(match.1), default: String(match.0)]
        }
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
