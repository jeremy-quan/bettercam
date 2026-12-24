import AVFoundation
import Photos
import UIKit

/// Saves captures to Photos. If Photos refuses, the file is kept in the app's folder in Files.
enum PhotoLibrary {
    struct SaveError: LocalizedError {
        var errorDescription: String?
    }

    static func save(photo: CapturedPhoto) async throws {
        do {
            try await requireAccess()
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: photo.data, options: nil)
                if let movie = photo.livePhotoMovie {
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = true
                    request.addResource(with: .pairedVideo, fileURL: movie, options: options)
                }
            }
        } catch {
            let name = "Photo-\(stamp()).heic"
            try photo.data.write(to: documents.appendingPathComponent(name))
            throw kept(error)
        }
    }

    static func save(movie url: URL) async throws {
        do {
            try await requireAccess()
            // The file is copied, not moved, so nothing is lost if saving fails halfway.
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
            }
            try? FileManager.default.removeItem(at: url)
        } catch {
            let target = documents.appendingPathComponent("Video-\(stamp()).mov")
            try FileManager.default.moveItem(at: url, to: target)
            throw kept(error)
        }
    }

    private static func kept(_ error: Error) -> SaveError {
        Log.shared.write("Saving to Photos failed: \(error.localizedDescription)")
        return SaveError(errorDescription: "Photos did not accept this. It is in Files, under On My iPhone > BetterCam.")
    }

    private static func requireAccess() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw SaveError(errorDescription: "No access to Photos.")
        }
    }

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter.string(from: Date())
    }

    /// The newest photos and videos, newest first.
    static func recentAssets(limit: Int = 100) -> [PHAsset] {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = limit
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    static func image(for asset: PHAsset, size: CGSize) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFill,
                                                  options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    static func playerItem(for asset: PHAsset) async -> AVPlayerItem? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }

    static func delete(_ asset: PHAsset) async -> Bool {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets([asset] as NSArray)
            }
            return true
        } catch {
            return false
        }
    }

    static func thumbnail(ofMovie url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 300, height: 300)
        return (try? await generator.image(at: .zero)).map { UIImage(cgImage: $0.image) }
    }
}
