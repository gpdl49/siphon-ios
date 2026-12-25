import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Siphon

@Suite(.serialized)
struct ClipRenderTests {
    @Test func rendersTrimmedMP4sAndM4A() async throws {
        let fixture = try await Fixture.make(withAudio: true)
        defer { fixture.remove() }

        let videoURL = try await ClipRenderer.render(url: fixture.url, settings: ClipSettings(start: 0.35, end: 1.6))
        defer { try? FileManager.default.removeItem(at: videoURL) }
        let silentURL = try await ClipRenderer.render(
            url: fixture.url, settings: ClipSettings(start: 0.35, end: 1.6, format: .silent)
        )
        defer { try? FileManager.default.removeItem(at: silentURL) }
        let audioURL = try await ClipRenderer.render(
            url: fixture.url, settings: ClipSettings(start: 0.35, end: 1.6, format: .audio)
        )
        defer { try? FileManager.default.removeItem(at: audioURL) }

        #expect(Set([fixture.url, videoURL, silentURL, audioURL]).count == 4)
        #expect(videoURL.pathExtension == "mp4")
        #expect(silentURL.pathExtension == "mp4")
        #expect(audioURL.pathExtension == "m4a")
        for (url, hasVideo, hasAudio) in [(videoURL, true, true), (silentURL, true, false), (audioURL, false, true)] {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let (duration, tracks) = try await asset.load(.duration, .tracks)
            #expect(abs(duration.seconds - 1.25) < 0.08)
            #expect(tracks.contains { $0.mediaType == .video } == hasVideo)
            #expect(tracks.contains { $0.mediaType == .audio } == hasAudio)
        }
    }

    @Test func rotatesAndCenterCropsVideoWithWhiteCaptions() async throws {
        let fixture = try await Fixture.make(rotated: true)
        defer { fixture.remove() }

        let settings = ClipSettings(
            start: 0.2, end: 1.2, format: .silent, crop: .square,
            captions: [ClipCaption(text: "Hello", start: 0.6, end: 0.9)], position: .top, size: 0.16
        )
        let url = try await ClipRenderer.render(url: fixture.url, settings: settings)
        defer { try? FileManager.default.removeItem(at: url) }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (plain, _) = try await generator.image(at: CMTime(value: 1, timescale: 10))
        let (captioned, _) = try await generator.image(at: CMTime(value: 5, timescale: 10))
        let plainPixels = try Pixels(plain)
        let captionPixels = try Pixels(captioned)

        #expect(plain.width == 192 && plain.height == 192)
        // The outer portions of both bands are cropped equally after the clockwise rotation.
        #expect(plainPixels.color(x: 20, y: 7).red > 150)
        #expect(plainPixels.color(x: 20, y: 35).green > 130)
        #expect(plainPixels.color(x: 20, y: 157).green > 130)
        #expect(plainPixels.color(x: 20, y: 184).blue > 150)
        #expect(captionPixels.count(in: 0..<72) { $0.red > 200 && $0.green > 200 && $0.blue > 200 } > 20)
        #expect(captionPixels.count(in: 0..<72) { $0.red < 25 && $0.green < 25 && $0.blue < 25 } > 100)
        #expect(captionPixels.count(in: 72..<192) { $0.red > 200 && $0.green > 200 && $0.blue > 200 } == 0)
    }

    @Test func writesAnimatedGIFWithAbsoluteCaptionTiming() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let settings = ClipSettings(
            start: 0.5, end: 1, format: .gif, crop: .portrait,
            captions: [ClipCaption(text: "Hi", start: 0.65, end: 0.76)], position: .bottom, size: 0.2, yellow: true
        )
        let url = try await ClipRenderer.render(url: fixture.url, settings: settings)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(url.pathExtension == "gif")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == "com.compuserve.gif")
        #expect(CGImageSourceGetCount(source) == 5)
        for index in 0..<5 {
            let frame = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
            let frameProperties = try #require(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any])
            let gif = try #require(frameProperties[kCGImagePropertyGIFDictionary as String] as? [String: Any])
            let delay = try #require(gif[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double)
            #expect(abs(delay - 0.1) < 0.001)
            #expect(frame.width == 108 && frame.height == 192)
            let pixels = try Pixels(frame)
            #expect(pixels.color(x: 2, y: 30).green > 130)
            #expect(pixels.color(x: 105, y: 30).green > 130)
            let yellow = pixels.count(in: 125..<192) { $0.red > 175 && $0.green > 175 && $0.blue < 80 }
            #expect((yellow > 10) == (index == 2))
        }
    }

    @Test func honorsCancellationAndRejectsInvalidSelection() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        await #expect(throws: ClipRenderError.self) {
            _ = try await ClipRenderer.render(url: fixture.url, settings: ClipSettings(start: 3, end: 4))
        }
        await #expect(throws: CancellationError.self) {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                let output = try await ClipRenderer.render(url: fixture.url, settings: ClipSettings(format: .gif))
                try? FileManager.default.removeItem(at: output)
            }.value
        }
    }
}

private struct Pixels {
    let width: Int
    let bytes: [UInt8]

    init(_ image: CGImage) throws {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { storage in
            let context = try #require(CGContext(
                data: storage.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        self.width = width
        self.bytes = bytes
    }

    func color(x: Int, y: Int) -> (red: UInt8, green: UInt8, blue: UInt8) {
        let index = (y * width + x) * 4
        return (bytes[index], bytes[index + 1], bytes[index + 2])
    }

    func count(in rows: Range<Int>, where matches: ((red: UInt8, green: UInt8, blue: UInt8)) -> Bool) -> Int {
        var total = 0
        for y in rows {
            for x in 0..<width where matches(color(x: x, y: y)) {
                total += 1
            }
        }
        return total
    }
}

private struct Fixture {
    let url: URL
    let directory: URL

    static func make(rotated: Bool = false, withAudio: Bool = false) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let video = directory.appendingPathComponent("video.mov")
            try await writeVideo(to: video, rotated: rotated)
            if !withAudio { return Fixture(url: video, directory: directory) }

            let audio = directory.appendingPathComponent("tone.caf")
            try writeAudio(to: audio)
            let combined = directory.appendingPathComponent("combined.mov")
            let composition = AVMutableComposition()
            for (source, type) in [(video, AVMediaType.video), (audio, AVMediaType.audio)] {
                let asset = AVURLAsset(url: source)
                let track = try #require(try await asset.loadTracks(withMediaType: type).first)
                let target = try #require(composition.addMutableTrack(withMediaType: type, preferredTrackID: 0))
                try target.insertTimeRange(try await track.load(.timeRange), of: track, at: .zero)
            }
            let exporter = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
            try await exporter.export(to: combined, as: .mov)
            return Fixture(url: combined, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func writeVideo(to url: URL, rotated: Bool) async throws {
        let width = 320
        let height = 192
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        if rotated {
            input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0)
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool)
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess)
        let pixels = try #require(buffer)
        try fill(pixels, width: width, height: height)

        for frame in 0..<40 {
            // A cold hosted simulator may spend tens of seconds starting its
            // encoder. Bound stalls between frames rather than total encode time.
            let deadline = ContinuousClock.now + .seconds(60)
            while !input.isReadyForMoreMediaData {
                if let error = writer.error { throw error }
                try #require(ContinuousClock.now < deadline, "Fixture encoder stalled at frame \(frame)")
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 20)))
        }
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        try #require(writer.status == .completed)
    }

    private static func fill(_ buffer: CVPixelBuffer, width: Int, height: Int) throws {
        try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytes = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * stride + x * 4
                bytes[offset] = x >= 240 ? 232 : 45
                bytes[offset + 1] = (80..<240).contains(x) ? 176 : 48
                bytes[offset + 2] = x < 80 ? 224 : 40
                bytes[offset + 3] = 255
            }
        }
    }

    private static func writeAudio(to url: URL) throws {
        let rate = 44_100.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88_200))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) {
            samples[index] = 0.2 * Float(sin(2 * .pi * 440 * Double(index) / rate))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}
