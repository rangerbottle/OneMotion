import SwiftUI
import AVKit

struct ReelPlayer: View {
    let workout: Workout
    let source: URL
    let reel: Reel
    var run: Range<Int>?
    var points: Int?
    @State private var movie: ShotFile?
    @State private var player: AVPlayer?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let error {
                    ContentUnavailableView("Export unavailable", systemImage: "film", description: Text(appText(error)))
                } else if let movie, let player {
                    VideoPlayer(player: player).clipShape(RoundedRectangle(cornerRadius: 18))
                    ShareLink(item: movie.url) { ActionLabel(title: "Save or share movie", symbol: "square.and.arrow.up") }
                } else {
                    Spacer()
                    ProgressView("Preparing a silent highlight reel…")
                    Text("Keep the app open. Longer reels take more time.").foregroundStyle(.secondary)
                    Spacer()
                }
            }.padding().navigationTitle(appText(reel.rawValue))
                .toolbar { Button(movie == nil && error == nil ? "Cancel" : "Done") { dismiss() } }
                .task {
                    do {
                        let clip = try ShotFile(url: PracticeFiles.temporaryURL(ext: "mp4"))
                        try await WorkoutClip.montage(from: source, workout: workout, reel: reel, run: run, points: points, to: clip.url)
                        try Task.checkCancellation()
                        movie = clip
                        player = AVPlayer(url: clip.url)
                        player?.play()
                    } catch {
                        if !Task.isCancelled { self.error = error.localizedDescription }
                    }
                }
                .onDisappear { player?.pause() }
        }
    }
}
