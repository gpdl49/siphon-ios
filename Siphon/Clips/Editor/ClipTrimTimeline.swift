import AVFoundation
import SwiftUI

struct ClipTrimTimeline: View {
    enum Control: Hashable { case start, end, playhead }

    let asset: AVURLAsset
    let window: ClosedRange<Double>
    let selection: ClosedRange<Double>
    let time: Double
    let hasVideo: Bool
    let movesSelection: Bool
    let onChange: (Control, Double, Bool) -> Void

    @State private var thumbnails: [Int: CGImage] = [:]
    @State private var dragAnchor: Double?
    @ScaledMetric(relativeTo: .body) private var stripHeight = 64.0

    private let handleWidth = 24.0
    private let accent = Color(red: 1, green: 0.81, blue: 0.32)

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geometry in
                let width = max(1, geometry.size.width - handleWidth * 2)
                let count = min(12, max(4, Int(width / 55)))
                let start = x(for: selection.lowerBound, width: width)
                let end = x(for: selection.upperBound, width: width)
                let playhead = x(for: time, width: width)
                ZStack(alignment: .topLeading) {
                    ZStack(alignment: .leading) {
                        thumbnailStrip(count: count, width: width)
                        HStack(spacing: 0) {
                            Color.black.opacity(0.62).frame(width: start)
                            Spacer(minLength: 0)
                            Color.black.opacity(0.62).frame(width: width - end)
                        }
                        Rectangle()
                            .strokeBorder(accent, lineWidth: 2)
                            .frame(width: max(2, end - start), height: stripHeight)
                            .offset(x: start)
                        Rectangle()
                            .fill(.white)
                            .frame(width: 2, height: stripHeight + 8)
                            .shadow(color: .black.opacity(0.7), radius: 2)
                            .offset(x: playhead - 1)
                    }
                    .frame(width: width, height: stripHeight)
                    .contentShape(Rectangle())
                    .gesture(scrubGesture(width: width))
                    .gesture(SpatialTapGesture().onEnded {
                        onChange(.playhead, seconds(at: $0.location.x, width: width), true)
                    })
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(movesSelection ? "Clip position" : "Preview position")
                    .accessibilityValue(time.formatted(.number.precision(.fractionLength(2))) + " seconds")
                    .accessibilityAdjustableAction { direction in
                        let step = movesSelection ? max(1, span / 30) : 0.25
                        switch direction {
                        case .increment: onChange(.playhead, time + step, true)
                        case .decrement: onChange(.playhead, time - step, true)
                        @unknown default: break
                        }
                    }
                    .offset(x: handleWidth)

                    handle(.start, seconds: selection.lowerBound, width: width)
                        .offset(x: start)
                    handle(.end, seconds: selection.upperBound, width: width)
                        .offset(x: handleWidth + end)
                }
                .task(id: ThumbnailRequest(window: window, count: count)) {
                    await loadThumbnails(count: count)
                }
            }
            .frame(height: stripHeight)

            HStack {
                Text(ClipEditorTime.clock(window.lowerBound))
                Spacer()
                Text(ClipEditorTime.clock(window.upperBound))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
            .padding(.horizontal, handleWidth)
        }
    }

    private func thumbnailStrip(count: Int, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                Color(uiColor: .tertiarySystemFill)
                    .overlay {
                        if let thumbnail = thumbnails[index] {
                            Image(decorative: thumbnail, scale: 1)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(systemName: hasVideo ? "film" : "waveform")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(width: width / CGFloat(count), height: stripHeight)
                    .clipped()
            }
        }
        .clipShape(.rect(cornerRadius: 5))
        .allowsHitTesting(false)
    }

    private func handle(_ control: Control, seconds: Double, width: CGFloat) -> some View {
        let isStart = control == .start
        return UnevenRoundedRectangle(
            topLeadingRadius: isStart ? 8 : 0,
            bottomLeadingRadius: isStart ? 8 : 0,
            bottomTrailingRadius: isStart ? 0 : 8,
            topTrailingRadius: isStart ? 0 : 8
        )
        .fill(accent)
        .overlay {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .bold))
                .rotationEffect(.degrees(90))
                .foregroundStyle(.black)
        }
        .frame(width: handleWidth, height: stripHeight)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragAnchor == nil { dragAnchor = seconds }
                let change = Double(value.translation.width / width) * span
                onChange(control, (dragAnchor ?? seconds) + change, false)
            }
            .onEnded { value in
                let change = Double(value.translation.width / width) * span
                let target = (dragAnchor ?? seconds) + change
                dragAnchor = nil
                onChange(control, target, true)
            })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isStart ? "Trim start" : "Trim end")
        .accessibilityValue(seconds.formatted(.number.precision(.fractionLength(2))) + " seconds")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(control, seconds + 0.25, true)
            case .decrement: onChange(control, seconds - 0.25, true)
            @unknown default: break
            }
        }
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { onChange(.playhead, seconds(at: $0.location.x, width: width), false) }
            .onEnded { onChange(.playhead, seconds(at: $0.location.x, width: width), true) }
    }

    private var span: Double { max(0.001, window.upperBound - window.lowerBound) }

    private func x(for seconds: Double, width: CGFloat) -> CGFloat {
        width * min(1, max(0, (seconds - window.lowerBound) / span))
    }

    private func seconds(at x: CGFloat, width: CGFloat) -> Double {
        window.lowerBound + Double(min(1, max(0, x / width))) * span
    }

    private func loadThumbnails(count: Int) async {
        thumbnails = [:]
        guard hasVideo else { return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 180, height: 120)
        let tolerance = CMTime(seconds: min(2, span / Double(count) / 2), preferredTimescale: 60_000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        defer { generator.cancelAllCGImageGeneration() }
        let times = (0..<count).map { index in
            CMTime(
                seconds: window.lowerBound + (Double(index) + 0.5) * span / Double(count),
                preferredTimescale: 60_000
            )
        }
        for await result in generator.images(for: times) {
            guard !Task.isCancelled else { return }
            if case let .success(requestedTime, image, _) = result,
               let index = times.firstIndex(of: requestedTime) {
                thumbnails[index] = image
            }
        }
    }

    private struct ThumbnailRequest: Hashable {
        let window: ClosedRange<Double>
        let count: Int
    }
}

enum ClipEditorTime {
    static func clock(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .hourMinuteSecond))
    }
}
