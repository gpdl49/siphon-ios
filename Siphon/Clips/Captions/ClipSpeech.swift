import Foundation
import Speech

enum ClipSpeech {
    /// Returns timestamps relative to the beginning of the trimmed audio file.
    static func transcribe(url: URL) async throws -> [ClipCaption] {
        guard url.isFileURL else { throw Failure.localFileRequired }
        guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition else {
            throw Failure.unsupported
        }

        var authorization = SFSpeechRecognizer.authorizationStatus()
        if authorization == .notDetermined {
            try Task.checkCancellation()
            authorization = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
        }
        try Task.checkCancellation()
        guard authorization == .authorized else { throw Failure.permission }
        guard recognizer.isAvailable else { throw Failure.unavailable }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true

        let (results, continuation) = AsyncThrowingStream<[ClipCaption], Error>.makeStream()
        let recognition = recognizer.recognitionTask(with: request) { @Sendable result, error in
            if let result, result.isFinal {
                continuation.yield(captions(from: result.bestTranscription))
                continuation.finish()
            } else if let error {
                continuation.finish(throwing: error)
            }
        }
        defer { withExtendedLifetime(recognizer) { recognition.cancel() } }

        var iterator = results.makeAsyncIterator()
        let captions = try await iterator.next() ?? []
        try Task.checkCancellation()
        return captions
    }

    private static func captions(from transcription: SFTranscription) -> [ClipCaption] {
        let formatted = transcription.formattedString as NSString
        var captions: [ClipCaption] = []
        var groupStart: SFTranscriptionSegment?
        var previous: SFTranscriptionSegment?

        func appendCaption(from first: SFTranscriptionSegment, through last: SFTranscriptionSegment, textEnd: Int) {
            let firstIndex = first.substringRange.location
            guard firstIndex >= 0, firstIndex < textEnd, textEnd <= formatted.length else { return }
            let text = formatted.substring(with: NSRange(location: firstIndex, length: textEnd - firstIndex))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let end = last.timestamp + last.duration
            guard !text.isEmpty, first.timestamp.isFinite, first.timestamp >= 0,
                  end.isFinite, end > first.timestamp else { return }
            captions.append(ClipCaption(text: text, start: first.timestamp, end: end))
        }

        for segment in transcription.segments {
            guard let first = groupStart, let last = previous else {
                groupStart = segment
                previous = segment
                continue
            }
            let pause = segment.timestamp - (last.timestamp + last.duration)
            let duration = segment.timestamp + segment.duration - first.timestamp
            let length = NSMaxRange(segment.substringRange) - first.substringRange.location
            if pause >= 0.65 || duration > 3.5 || length > 64 {
                appendCaption(from: first, through: last, textEnd: segment.substringRange.location)
                groupStart = segment
            }
            previous = segment
        }
        if let groupStart, let previous {
            appendCaption(from: groupStart, through: previous, textEnd: formatted.length)
        }
        return captions
    }

    private enum Failure: LocalizedError {
        case localFileRequired
        case unsupported
        case permission
        case unavailable

        var errorDescription: String? {
            switch self {
            case .localFileRequired:
                "Speech recognition requires a local audio file."
            case .unsupported:
                "On-device speech recognition is unavailable for your device or language."
            case .permission:
                "Allow Siphon to use Speech Recognition in Settings to generate captions."
            case .unavailable:
                "Speech recognition is currently unavailable. Try again later."
            }
        }
    }
}
