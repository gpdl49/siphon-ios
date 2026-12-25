import AVFoundation
import CoreImage
import CoreText
import Foundation

struct ClipFrameGeometry: Sendable {
    let sourceSize: CGSize
    let size: CGSize
    let transform: CGAffineTransform

    init(sourceSize: CGSize, preferredTransform: CGAffineTransform, crop: ClipCrop, maxDimension: CGFloat) throws {
        let oriented = CGRect(origin: .zero, size: sourceSize).applying(preferredTransform)
        guard oriented.minX.isFinite, oriented.minY.isFinite,
              oriented.width.isFinite, oriented.height.isFinite, oriented.width > 0, oriented.height > 0 else {
            throw ClipRenderError.invalidVideoSize
        }
        let aspect: CGFloat
        switch crop {
        case .original: aspect = oriented.width / oriented.height
        case .square: aspect = 1
        case .portrait: aspect = 9.0 / 16.0
        case .landscape: aspect = 16.0 / 9.0
        }
        let width = crop == .original ? oriented.width : min(oriented.width, oriented.height * aspect)
        let height = crop == .original ? oriented.height : min(oriented.height, oriented.width / aspect)
        let scale = min(1, maxDimension / max(width, height))
        let renderSize = CGSize(
            width: max(2, (width * scale / 2).nextUp.rounded(.down) * 2),
            height: max(2, (height * scale / 2).nextUp.rounded(.down) * 2)
        )
        let cropX = oriented.midX - width / 2
        let cropY = oriented.midY - height / 2
        // Track transforms use top-left coordinates. Core Image uses bottom-left coordinates.
        transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: sourceSize.height)
            .concatenating(preferredTransform)
            .concatenating(CGAffineTransform(translationX: -cropX, y: -cropY))
            .concatenating(CGAffineTransform(scaleX: renderSize.width / width, y: renderSize.height / height))
            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: renderSize.height))
        self.sourceSize = sourceSize
        size = renderSize
    }
}

final class ClipVideoInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let trackID: CMPersistentTrackID
    let timeRange: CMTimeRange
    let sourceStart: CMTime
    let geometry: ClipFrameGeometry
    let settings: ClipSettings

    let enablePostProcessing = false
    var containsTweening: Bool { !settings.captions.isEmpty }
    var requiredSourceTrackIDs: [NSValue]? { [NSNumber(value: trackID)] }
    let passthroughTrackID = kCMPersistentTrackID_Invalid

    init(trackID: CMPersistentTrackID, sourceRange: CMTimeRange, geometry: ClipFrameGeometry, settings: ClipSettings) {
        self.trackID = trackID
        self.timeRange = CMTimeRange(start: .zero, duration: sourceRange.duration)
        self.sourceStart = sourceRange.start
        self.geometry = geometry
        self.settings = settings
    }
}

final class ClipVideoCompositor: NSObject, AVVideoCompositing {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        autoreleasepool {
            guard let instruction = request.videoCompositionInstruction as? ClipVideoInstruction,
                  let source = request.sourceFrame(byTrackID: instruction.trackID),
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: ClipRenderError.frameUnavailable)
                return
            }

            let geometry = instruction.geometry
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let image = CIImage(cvPixelBuffer: source)
            let frame = image.transformed(by: CGAffineTransform(
                scaleX: geometry.sourceSize.width / image.extent.width,
                y: geometry.sourceSize.height / image.extent.height
            )).transformed(by: geometry.transform)
            let opaqueFrame = frame.composited(over: CIImage(color: .black).cropped(to: bounds))
            context.render(opaqueFrame, to: output, bounds: bounds, colorSpace: colorSpace)

            let sourceTime = (instruction.sourceStart + request.compositionTime).seconds
            let caption = instruction.settings.captions.lazy
                .filter { $0.start <= sourceTime && sourceTime < $0.end }
                .map(\.text)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            do {
                if !caption.isEmpty {
                    try drawCaption(caption, in: output, settings: instruction.settings)
                }
                request.finish(withComposedVideoFrame: output)
            } catch {
                request.finish(with: error)
            }
        }
    }

    private func drawCaption(_ caption: String, in buffer: CVPixelBuffer, settings: ClipSettings) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw ClipRenderError.frameUnavailable
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let canvas = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: colorSpace, bitmapInfo: bitmapInfo
        ) else { throw ClipRenderError.frameUnavailable }

        let shortSide = CGFloat(min(width, height))
        let fraction = settings.size.isFinite && settings.size > 0 ? min(settings.size, 1) : 0.06
        let fontSize = max(1, shortSide * fraction)
        let margin = shortSide * 0.05
        let padding = min(fontSize * 0.28, shortSide * 0.1)
        let availableWidth = CGFloat(width) - 2 * (margin + padding)
        let availableHeight = CGFloat(height) - 2 * (margin + padding)
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let color = settings.yellow
            ? CGColor(red: 1, green: 1, blue: 0, alpha: 1)
            : CGColor(gray: 1, alpha: 1)
        var alignment = CTTextAlignment.center
        let paragraph = withUnsafePointer(to: &alignment) { alignment in
            var setting = CTParagraphStyleSetting(
                spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignment
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
        let string = NSAttributedString(string: caption, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(string)
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(), nil, CGSize(width: availableWidth, height: availableHeight), nil
        )
        // Keep a little room for line metrics and rounding when Core Text lays out the frame.
        let textWidth = min(availableWidth, ceil(measured.width) + 2)
        let textHeight = min(availableHeight, ceil(measured.height) + 2)
        let boxWidth = textWidth + 2 * padding
        let boxHeight = textHeight + 2 * padding
        let y: CGFloat
        switch settings.position {
        case .top: y = CGFloat(height) - margin - boxHeight
        case .center: y = (CGFloat(height) - boxHeight) / 2
        case .bottom: y = margin
        }
        let box = CGRect(x: (CGFloat(width) - boxWidth) / 2, y: y, width: boxWidth, height: boxHeight)
        canvas.setFillColor(CGColor(gray: 0, alpha: 1))
        canvas.fill(box)
        canvas.textMatrix = .identity
        let path = CGPath(rect: box.insetBy(dx: padding, dy: padding), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(), path, nil), canvas)
    }
}
