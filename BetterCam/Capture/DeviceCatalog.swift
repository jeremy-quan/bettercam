import AVFoundation

/// Finds the cameras on this iPhone and picks formats for them.
enum DeviceCatalog {
    private static let backTypes: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera
    ]
    private static let frontTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera, .builtInTrueDepthCamera
    ]

    static func cameras(_ position: CameraPosition) -> [AVCaptureDevice] {
        (position == .back ? backTypes : frontTypes).compactMap {
            AVCaptureDevice.default($0, for: .video, position: position.avPosition)
        }
    }

    static func camera(_ position: CameraPosition, depth: Bool = false) -> AVCaptureDevice? {
        let all = cameras(position)
        if depth, position == .front, let trueDepth = all.first(where: { $0.deviceType == .builtInTrueDepthCamera }) {
            return trueDepth
        }
        return all.first
    }

    /// Back and front cameras that this iPhone can run together, best first.
    static func multiCamPairs() -> [(back: AVCaptureDevice, front: AVCaptureDevice)] {
        guard AVCaptureMultiCamSession.isMultiCamSupported else { return [] }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: backTypes + [.builtInTrueDepthCamera], mediaType: .video, position: .unspecified)
        let sets = discovery.supportedMultiCamDeviceSets
        var pairs: [(back: AVCaptureDevice, front: AVCaptureDevice)] = []
        for back in cameras(.back) {
            for front in cameras(.front) where sets.contains(where: { $0.contains(back) && $0.contains(front) }) {
                pairs.append((back, front))
            }
        }
        return pairs
    }

    /// The least demanding 8-bit format with the given size and frame rate.
    static func format(for device: AVCaptureDevice, dimensions: CMVideoDimensions, frameRate: Int,
                       multiCam: Bool) -> AVCaptureDevice.Format? {
        let matching = device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return size.width == dimensions.width && size.height == dimensions.height
                && (!multiCam || format.isMultiCamSupported)
                && maxFrameRate(format) >= Double(frameRate)
                && isEightBit(format)
        }
        return matching.min { first, second in
            // Capturing both cameras is easier on the phone with binned formats.
            if multiCam, first.isVideoBinned != second.isVideoBinned { return first.isVideoBinned }
            if maxFrameRate(first) != maxFrameRate(second) { return maxFrameRate(first) < maxFrameRate(second) }
            return isVideoRange(first) && !isVideoRange(second)
        }
    }

    /// The fastest 1080p slow-motion format, up to 240 frames per second.
    static func sloMoFormat(for device: AVCaptureDevice) -> (format: AVCaptureDevice.Format, frameRate: Int)? {
        let size = VideoQuality.hd30.dimensions
        for rate in [240, 120] {
            if let format = format(for: device, dimensions: size, frameRate: rate, multiCam: false) {
                return (format, rate)
            }
        }
        return nil
    }

    static func maxFrameRate(_ format: AVCaptureDevice.Format) -> Double {
        format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
    }

    private static func isVideoRange(_ format: AVCaptureDevice.Format) -> Bool {
        CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    private static func isEightBit(_ format: AVCaptureDevice.Format) -> Bool {
        isVideoRange(format) || CMFormatDescriptionGetMediaSubType(format.formatDescription)
            == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }
}

extension AVCaptureDevice {
    func configure(_ changes: (AVCaptureDevice) -> Void) {
        do {
            try lockForConfiguration()
            changes(self)
            unlockForConfiguration()
        } catch {
            Log.shared.write("Could not change \(localizedName): \(error.localizedDescription)")
        }
    }

    /// Runs at a fixed frame rate, limited to what the current format supports.
    /// The device must already be locked for configuration.
    func setFrameRate(_ rate: Int) {
        let ranges = activeFormat.videoSupportedFrameRateRanges
        guard ranges.contains(where: { $0.minFrameRate <= Double(rate) && Double(rate) <= $0.maxFrameRate })
        else { return }
        let duration = CMTime(value: 1, timescale: CMTimeScale(rate))
        activeVideoMinFrameDuration = duration
        activeVideoMaxFrameDuration = duration
    }

    var displayZoom: CGFloat { videoZoomFactor * displayVideoZoomFactorMultiplier }
}
