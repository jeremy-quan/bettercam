import AVKit
import Photos
import PhotosUI
import SwiftUI

/// Swipes through recent photos and videos.
struct MediaViewer: View {
    @Environment(\.dismiss) private var dismiss
    @State private var assets: [PHAsset] = []
    @State private var current: String?
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            Group {
                if assets.isEmpty {
                    if loaded {
                        ContentUnavailableView("No Photos or Videos", systemImage: "photo.on.rectangle",
                                               description: Text("Anything you capture appears here."))
                    }
                } else {
                    TabView(selection: $current) {
                        ForEach(assets, id: \.localIdentifier) { asset in
                            AssetPage(asset: asset, isCurrent: asset.localIdentifier == current)
                                .tag(Optional(asset.localIdentifier))
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .ignoresSafeArea()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close", systemImage: "xmark") { dismiss() }.accessibilityIdentifier("viewerClose")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("All Photos") {
                        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
                    }
                }
                if !assets.isEmpty {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Delete", systemImage: "trash", role: .destructive) { deleteCurrent() }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear(perform: load)
    }

    private func load() {
        assets = PhotoLibrary.recentAssets()
        current = assets.first?.localIdentifier
        loaded = true
    }

    /// iOS asks for confirmation before anything is deleted.
    private func deleteCurrent() {
        guard let index = assets.firstIndex(where: { $0.localIdentifier == current }) else { return }
        let asset = assets[index]
        Task {
            guard await PhotoLibrary.delete(asset) else { return }
            assets.remove(at: index)
            current = assets.isEmpty ? nil : assets[min(index, assets.count - 1)].localIdentifier
        }
    }
}

private struct AssetPage: View {
    let asset: PHAsset
    let isCurrent: Bool
    @State private var image: UIImage?
    @State private var livePhoto: PHLivePhoto?
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else if let livePhoto {
                LivePhotoView(livePhoto: livePhoto)
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        }
        .task {
            image = await PhotoLibrary.image(for: asset, size: CGSize(width: 1_600, height: 1_600))
            if asset.mediaSubtypes.contains(.photoLive) { loadLivePhoto() }
        }
        .task(id: isCurrent) {
            guard asset.mediaType == .video else { return }
            if isCurrent {
                if player == nil, let item = await PhotoLibrary.playerItem(for: asset) { player = AVPlayer(playerItem: item) }
            } else {
                player?.pause()
            }
        }
        .onDisappear { player?.pause() }
    }

    private func loadLivePhoto() {
        let options = PHLivePhotoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestLivePhoto(for: asset, targetSize: CGSize(width: 1_600, height: 1_600),
                                                  contentMode: .aspectFit, options: options) { result, _ in
            DispatchQueue.main.async { livePhoto = result }
        }
    }
}

private struct LivePhotoView: UIViewRepresentable {
    let livePhoto: PHLivePhoto

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) { view.livePhoto = livePhoto }
}
