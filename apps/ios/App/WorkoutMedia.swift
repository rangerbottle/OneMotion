import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import Synchronization

enum PhotoExporter {
    static func save(_ url: URL) async throws -> String? {
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else {
            throw PracticeError.unavailable("Allow adding to Photos in Settings. The movie is safe in History.")
        }
        let identifier = Mutex<String?>(nil)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
            identifier.withLock { $0 = request.placeholderForCreatedAsset?.localIdentifier }
        }
        return identifier.withLock { $0 }
    }
}

final class WorkoutImport: Transferable, Sendable {
    let url: URL
    init(url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            let ext = file.file.pathExtension.lowercased()
            guard ["mp4", "mov"].contains(ext) else { throw PracticeError.unavailable("Use a MOV or MP4 movie.") }
            let result = try WorkoutImport(url: PracticeFiles.temporaryURL(ext: ext))
            try FileManager.default.copyItem(at: file.file, to: result.url)
            return result
        }
    }
}

enum CourtImport {
    static func analyze(url: URL,
                        progress: @escaping @MainActor @Sendable (CourtObservation) -> Void) async throws -> [Attempt] {
        var tracker = CourtVision()
        var shots = [Attempt](), time = 0.0
        var next = 0.0
        try await CourtReader.read(url) { sample, transform, seconds in
            guard case let .pixelBuffer(pixel) = sample.content,
                  let frame = pixel.withUnsafeBuffer({ CourtFrame(buffer: $0, transform: transform) }) else { return }
            let update = tracker.inspect(frame, at: seconds)
            time = seconds
            if let event = update.event { shots.append(event) }
            if seconds >= next || update.event != nil {
                next = seconds + 0.35
                Task { @MainActor in progress(update) }
            }
        }
        if let event = tracker.end(at: time) { shots.append(event) }
        return shots
    }
}
