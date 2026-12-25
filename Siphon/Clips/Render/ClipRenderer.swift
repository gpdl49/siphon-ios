import AVFoundation
import Foundation

enum ClipRenderer {
    static func render(url: URL, settings: ClipSettings) async throws -> URL {
        try Task.checkCancellation()
        guard url.isFileURL else { throw ClipRenderError.localFileRequired }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let selection = try await selection(in: asset, settings: settings)
        let composition = AVMutableComposition()
        let videoComposition: AVVideoComposition?

        switch settings.format {
        case .audio:
            try insert(selection.track, range: selection.range, into: composition, at: .zero)
            videoComposition = nil
        case .video, .silent, .gif:
            let videoTrack = try insert(selection.track, range: selection.range, into: composition, at: .zero)
            videoComposition = try await makeVideoComposition(
                source: selection.track, trackID: videoTrack.trackID, range: selection.range, settings: settings
            )
            if settings.format == .video,
               let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
                let audioRange = try await audioTrack.load(.timeRange).intersection(selection.range)
                if audioRange.duration > .zero {
                    try insert(
                        audioTrack, range: audioRange, into: composition,
                        at: audioRange.start - selection.range.start
                    )
                }
            }
        }

        let fileExtension: String
        switch settings.format {
        case .video, .silent: fileExtension = "mp4"
        case .gif: fileExtension = "gif"
        case .audio: fileExtension = "m4a"
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("siphon-clip-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)

        do {
            try Task.checkCancellation()
            if settings.format == .gif, let videoComposition {
                try await ClipGIF.write(
                    composition, videoComposition: videoComposition, duration: selection.range.duration, to: output
                )
            } else {
                let audioOnly = settings.format == .audio
                let preset = audioOnly ? AVAssetExportPresetAppleM4A : AVAssetExportPresetHighestQuality
                guard let exporter = AVAssetExportSession(asset: composition, presetName: preset) else {
                    throw ClipRenderError.exportUnavailable
                }
                exporter.videoComposition = videoComposition
                exporter.timeRange = CMTimeRange(start: .zero, duration: selection.range.duration)
                try await exporter.export(to: output, as: audioOnly ? .m4a : .mp4)
            }
            try Task.checkCancellation()
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            try Task.checkCancellation()
            throw error
        }
    }

    private static func selection(
        in asset: AVURLAsset, settings: ClipSettings
    ) async throws -> (track: AVAssetTrack, range: CMTimeRange) {
        guard settings.start.isFinite, settings.end.isFinite, settings.end > settings.start else {
            throw ClipRenderError.invalidRange
        }
        let audioOnly = settings.format == .audio
        let duration = try await asset.load(.duration)
        guard duration.isNumeric, duration > .zero else { throw ClipRenderError.invalidRange }
        guard let track = try await asset.loadTracks(withMediaType: audioOnly ? .audio : .video).first else {
            throw audioOnly ? ClipRenderError.noAudio : ClipRenderError.noVideo
        }

        let start = CMTime(seconds: min(max(0, settings.start), duration.seconds), preferredTimescale: 60_000)
        let end = CMTime(seconds: min(max(0, settings.end), duration.seconds), preferredTimescale: 60_000)
        let trackRange = try await track.load(.timeRange)
        let range = CMTimeRange(start: start, end: end).intersection(trackRange)
        guard range.duration.isNumeric, range.duration > .zero else { throw ClipRenderError.invalidRange }
        return (track, range)
    }

    @discardableResult
    private static func insert(
        _ source: AVAssetTrack, range: CMTimeRange, into composition: AVMutableComposition, at time: CMTime
    ) throws -> AVMutableCompositionTrack {
        guard let track = composition.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: 0) else {
            throw ClipRenderError.exportUnavailable
        }
        try track.insertTimeRange(range, of: source, at: time)
        return track
    }

    private static func makeVideoComposition(
        source: AVAssetTrack, trackID: CMPersistentTrackID, range: CMTimeRange, settings: ClipSettings
    ) async throws -> AVVideoComposition {
        let (size, transform, frameDuration) = try await source.load(.naturalSize, .preferredTransform, .minFrameDuration)
        let geometry = try ClipFrameGeometry(
            sourceSize: size, preferredTransform: transform, crop: settings.crop,
            maxDimension: settings.format == .gif ? 480 : 3840
        )
        let instruction = ClipVideoInstruction(trackID: trackID, sourceRange: range, geometry: geometry, settings: settings)
        let fallbackFrameDuration = CMTime(value: 1, timescale: 30)
        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = ClipVideoCompositor.self
        videoComposition.instructions = [instruction]
        videoComposition.renderSize = geometry.size
        videoComposition.frameDuration = settings.format == .gif
            ? ClipGIF.frameDuration
            : (frameDuration.isNumeric && frameDuration > .zero
                ? max(frameDuration, CMTime(value: 1, timescale: 60)) : fallbackFrameDuration)
        return videoComposition
    }
}

enum ClipRenderError: LocalizedError {
    case localFileRequired
    case invalidRange
    case noAudio
    case noVideo
    case invalidVideoSize
    case exportUnavailable
    case frameUnavailable
    case gifEncodingFailed

    var errorDescription: String? {
        switch self {
        case .localFileRequired: "Clips can only be rendered from a local file."
        case .invalidRange: "Choose a time range that contains media."
        case .noAudio: "This file has no audio track."
        case .noVideo: "This file has no video track."
        case .invalidVideoSize: "The video has an invalid frame size."
        case .exportUnavailable: "The clip could not be prepared for export."
        case .frameUnavailable: "A video frame could not be rendered."
        case .gifEncodingFailed: "A GIF frame could not be encoded."
        }
    }
}
