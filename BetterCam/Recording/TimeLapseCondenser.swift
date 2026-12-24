import AVFoundation
import Foundation

/// Shortens long time-lapses so they play back in roughly 20 to 40 seconds, like Apple's Camera.
enum TimeLapseCondenser {
    static let longest: Double = 40

    /// How many times faster a movie of this length needs to play.
    static func speedUp(for duration: Double) -> Int {
        var factor = 1
        while duration / Double(factor) > longest { factor *= 2 }
        return factor
    }

    /// Returns the condensed movie, or the original if it is short enough or cannot be converted.
    static func condense(_ url: URL, duration: Double) async -> (url: URL, duration: Double) {
        let factor = speedUp(for: duration)
        guard factor > 1 else { return (url, duration) }
        do {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return (url, duration) }
            let range = try await track.load(.timeRange)
            let size = try await track.load(.naturalSize)

            let composition = AVMutableComposition()
            guard let target = composition.addMutableTrack(withMediaType: .video,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid) else {
                return (url, duration)
            }
            try target.insertTimeRange(range, of: track, at: .zero)
            let shortened = CMTimeMultiplyByRatio(range.duration, multiplier: 1, divisor: Int32(factor))
            composition.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: shortened)

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: shortened)
            instruction.layerInstructions = [AVMutableVideoCompositionLayerInstruction(assetTrack: target)]
            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = size
            videoComposition.frameDuration = CMTime(value: 1, timescale: RecordingPipeline.timeLapsePlaybackRate)
            videoComposition.instructions = [instruction]

            guard let export = AVAssetExportSession(asset: composition,
                                                    presetName: AVAssetExportPresetHighestQuality) else {
                return (url, duration)
            }
            export.videoComposition = videoComposition
            let output = url.deletingPathExtension().appendingPathExtension("short.mov")
            try? FileManager.default.removeItem(at: output)
            try await export.export(to: output, as: .mov)
            try? FileManager.default.removeItem(at: url)
            return (output, shortened.seconds)
        } catch {
            Log.shared.write("Time-lapse shortening failed, keeping the full version: \(error)")
            return (url, duration)
        }
    }
}
