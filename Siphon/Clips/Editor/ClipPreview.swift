import AVFoundation
import SwiftUI
import UIKit

@MainActor
@Observable
final class ClipPreview {
    let player = AVPlayer()
    private(set) var time = 0.0
    private(set) var isPlaying = false
    private(set) var isReady = false
    private(set) var error: String?

    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failureObserver: NSObjectProtocol?
    @ObservationIgnored private var seekTask: Task<Void, Never>?
    @ObservationIgnored private var range = 0.0...0.0

    func attach(asset: AVURLAsset, range: ClosedRange<Double>) {
        tearDown()
        error = nil
        let item = AVPlayerItem(asset: asset)
        // A short forward buffer keeps a remote preview from reading far past the trim.
        item.preferredForwardBufferDuration = 3
        player.replaceCurrentItem(with: item)
        setRange(range)
        time = range.lowerBound
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, let item = self.player.currentItem else { return }
                switch item.status {
                case .readyToPlay:
                    self.isReady = true
                    self.seek(self.time)
                case .failed:
                    self.previewFailed(item.error)
                default:
                    break
                }
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTime() }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.loop() }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] notification in
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?
                .localizedDescription
            MainActor.assumeIsolated { self?.previewFailed(message: message) }
        }
    }

    func setRange(_ range: ClosedRange<Double>) {
        self.range = range
        player.currentItem?.forwardPlaybackEndTime = mediaTime(range.upperBound)
    }

    func pause() {
        isPlaying = false
        player.pause()
    }

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard isReady, error == nil else { return }
        isPlaying = true
        if seekTask != nil { return }
        if time < range.lowerBound || time >= range.upperBound - 0.02 {
            seek(range.lowerBound)
        } else {
            player.play()
        }
    }

    func seek(_ seconds: Double, scrubbing: Bool = false) {
        time = min(max(seconds, range.lowerBound), range.upperBound)
        guard isReady, let item = player.currentItem else { return }
        let target = mediaTime(min(time, max(range.lowerBound, range.upperBound - 0.001)))
        seekTask?.cancel()
        item.cancelPendingSeeks()
        player.pause()
        seekTask = Task { [weak self] in
            if scrubbing {
                // Coalesce touch moves before seeking a new remote frame.
                try? await Task.sleep(for: .milliseconds(55))
            }
            guard let self, !Task.isCancelled else { return }
            let tolerance = scrubbing ? self.mediaTime(0.15) : .zero
            await self.player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
            guard !Task.isCancelled else { return }
            self.seekTask = nil
            if self.isPlaying { self.player.play() }
        }
    }

    func tearDown() {
        pause()
        seekTask?.cancel()
        seekTask = nil
        player.currentItem?.cancelPendingSeeks()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        timeObserver = nil
        endObserver = nil
        failureObserver = nil
        statusObservation = nil
        player.replaceCurrentItem(with: nil)
        isReady = false
    }

    private func mediaTime(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 60_000)
    }

    private func updateTime() {
        guard isReady, seekTask == nil, isPlaying else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        if seconds >= range.upperBound {
            loop()
        } else {
            time = max(seconds, range.lowerBound)
        }
    }

    private func loop() {
        guard isPlaying, seekTask == nil else { return }
        seek(range.lowerBound)
    }

    private func previewFailed(_ failure: Error?) {
        previewFailed(message: failure?.localizedDescription)
    }

    private func previewFailed(message: String?) {
        pause()
        isReady = false
        error = message ?? "The media couldn’t be played."
    }
}

struct ClipPreviewSurface: View {
    let player: AVPlayer
    let settings: ClipSettings
    let time: Double
    let sourceAspect: CGFloat
    let hasVideo: Bool

    private var aspect: CGFloat {
        guard hasVideo, settings.format != .audio else { return 16 / 9 }
        switch settings.crop {
        case .original: return sourceAspect
        case .square: return 1
        case .portrait: return 9 / 16
        case .landscape: return 16 / 9
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, geometry.size.height * aspect)
            let height = width / aspect
            ZStack {
                Color.black
                if hasVideo && settings.format != .audio {
                    ClipPlayerLayer(player: player)
                    captions(width: width, height: height)
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 42, weight: .light))
                        .foregroundStyle(.white.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: width, height: height)
            .clipShape(.rect(cornerRadius: 8))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.black, in: .rect(cornerRadius: 14))
    }

    @ViewBuilder
    private func captions(width: CGFloat, height: CGFloat) -> some View {
        let active = settings.captions
            .filter { $0.start <= time && time < $0.end }
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !active.isEmpty {
            let shortSide = min(width, height)
            let fraction = settings.size.isFinite && settings.size > 0 ? min(settings.size, 1) : 0.06
            let fontSize = max(1, shortSide * fraction)
            let padding = min(fontSize * 0.28, shortSide * 0.1)
            let alignment: Alignment = switch settings.position {
            case .top: .top
            case .center: .center
            case .bottom: .bottom
            }
            Text(active.joined(separator: "\n"))
                .font(.custom("HelveticaNeue-Bold", fixedSize: fontSize))
                .multilineTextAlignment(.center)
                .foregroundStyle(settings.yellow ? Color.yellow : Color.white)
                .padding(padding)
                .background(.black)
                .padding(shortSide * 0.05)
                .frame(width: width, height: height, alignment: alignment)
        }
    }
}

private struct ClipPlayerLayer: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        uiView.playerLayer.player = player
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
