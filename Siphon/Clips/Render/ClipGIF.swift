import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ClipGIF {
    static let frameDuration = CMTime(value: 10, timescale: 100)

    static func write(
        _ asset: AVAsset, videoComposition: AVVideoComposition, duration: CMTime, to url: URL
    ) async throws {
        let generator = FrameGenerator(asset: asset, videoComposition: videoComposition)

        try await withTaskCancellationHandler {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw ClipRenderError.gifEncodingFailed
            }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }

            let timescale = frameDuration.timescale
            let ticksPerFrame = frameDuration.value
            let centiseconds = max(1, CMTimeConvertScale(duration, timescale: timescale, method: .roundAwayFromZero).value)
            for start in stride(from: 0, to: centiseconds, by: Int(ticksPerFrame)) {
                try Task.checkCancellation()
                let image = try await generator.image(at: CMTime(value: start, timescale: timescale))
                try Task.checkCancellation()
                try autoreleasepool {
                    let frame = try encodeFrame(image)
                    if start == 0 {
                        try file.write(contentsOf: frame.header)
                        // NETSCAPE2.0 loop extension, repeat indefinitely.
                        try file.write(contentsOf: Data([0x21, 0xff, 11] + Array("NETSCAPE2.0".utf8) + [3, 1, 0, 0, 0]))
                    }
                    let delay = UInt8(min(ticksPerFrame, centiseconds - start))
                    try file.write(contentsOf: Data([0x21, 0xf9, 4, 4, delay, 0, 0, 0]))
                    try file.write(contentsOf: frame.image)
                }
            }
            try file.write(contentsOf: Data([0x3b]))
        } onCancel: {
            generator.cancel()
        }
    }

    // The generator is configured once. The only concurrent call is cancellation of its pending request.
    private final class FrameGenerator: @unchecked Sendable {
        private let generator: AVAssetImageGenerator

        init(asset: AVAsset, videoComposition: AVVideoComposition) {
            generator = AVAssetImageGenerator(asset: asset)
            generator.videoComposition = videoComposition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }

        func image(at time: CMTime) async throws -> CGImage {
            try await generator.image(at: time).image
        }

        func cancel() {
            generator.cancelAllCGImageGeneration()
        }
    }

    private static func encodeFrame(_ image: CGImage) throws -> (header: Data, image: Data) {
        // ImageIO quantizes and compresses one frame at a time. Use local color tables so
        // each frame can be written immediately and no previous frames need to be retained.
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.gif.identifier as CFString, 1, nil) else {
            throw ClipRenderError.gifEncodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ClipRenderError.gifEncodingFailed }

        let bytes = encoded as Data
        guard bytes.count >= 13, bytes.prefix(3).elementsEqual("GIF".utf8) else {
            throw ClipRenderError.gifEncodingFailed
        }
        let globalFlags = bytes[10]
        let paletteSize = globalFlags & 0x80 == 0 ? 0 : 3 * (2 << Int(globalFlags & 7))
        let paletteEnd = 13 + paletteSize
        guard paletteEnd < bytes.count else { throw ClipRenderError.gifEncodingFailed }

        var offset = paletteEnd
        while offset + 2 < bytes.count, bytes[offset] == 0x21 {
            // Skip extension label and its length-prefixed sub-blocks.
            offset += 2
            repeat {
                guard offset < bytes.count else { throw ClipRenderError.gifEncodingFailed }
                let length = Int(bytes[offset])
                offset += length + 1
                if length == 0 { break }
            } while true
        }
        guard offset + 10 < bytes.count, bytes[offset] == 0x2c, bytes.last == 0x3b else {
            throw ClipRenderError.gifEncodingFailed
        }

        var header = Data("GIF89a".utf8)
        header.append(contentsOf: bytes[6..<13])
        header[10] &= 0x78
        let flags = bytes[offset + 9]
        if flags & 0x80 != 0 {
            return (header, bytes.subdata(in: offset..<(bytes.count - 1)))
        }

        guard paletteSize > 0 else { throw ClipRenderError.gifEncodingFailed }
        var frame = bytes.subdata(in: offset..<(offset + 10))
        frame[9] = (flags & 0x40) | 0x80 | (globalFlags & 7)
        frame.append(contentsOf: bytes[13..<paletteEnd])
        frame.append(contentsOf: bytes[(offset + 10)..<(bytes.count - 1)])
        return (header, frame)
    }
}
