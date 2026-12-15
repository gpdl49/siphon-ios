import AVFoundation
import AVKit
import SwiftUI

struct PlayerSource: Identifiable, Hashable {
    let url: URL
    /// Sent with every media request (bearer token for the server).
    let headers: [String: String]
    let title: String
    var id: URL { url }
}

/// Streams from MeTube (HTTP range requests) or plays a saved file.
struct PlayerView: View {
    let source: PlayerSource
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView()
                }
            }
            .background(.black)
            .navigationTitle(source.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            // No public constant exists for this key; it is the documented-
            // by-practice way to add headers to every AVURLAsset request.
            let options: [String: Any] = source.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": source.headers]
            let asset = AVURLAsset(url: source.url, options: options)
            let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            self.player = player
            player.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
