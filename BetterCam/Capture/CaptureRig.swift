import AVFoundation

struct RigError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Objects that receive frames and sound from a rig.
struct CaptureSink {
    let delegate: AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate
    let queue: DispatchQueue
}

/// A configured capture session. Used only on the engine's session queue.
protocol CaptureRig: AnyObject {
    var session: AVCaptureSession { get }
    var position: CameraPosition { get }
    var activeDevice: AVCaptureDevice { get }
    /// All cameras that are running, for monitoring.
    var devices: [AVCaptureDevice] { get }
    var previewLayers: [CameraPosition: AVCaptureVideoPreviewLayer] { get }
    var isMultiCam: Bool { get }
    var qualities: [VideoQuality] { get }
    var quality: VideoQuality { get }

    func position(of output: AVCaptureOutput) -> CameraPosition?
    func switchTo(_ position: CameraPosition) throws
    /// Applies the current device orientation to captured frames.
    func applyCaptureRotation()
    /// Rotation, in degrees, that makes the active camera's output upright.
    var captureAngle: CGFloat { get }
    func observeRotation(_ handler: @escaping @Sendable () -> Void)
    /// Eases the load on the phone when it is getting hot.
    func setThrottled(_ throttled: Bool)
    var zoomRanges: [ClosedRange<CGFloat>]? { get }
}

extension CaptureRig {
    /// Clockwise turn that keeps icons upright for the current device orientation.
    var interfaceRotation: Double {
        // The front sensor is mounted the other way round, so its landscape angles are swapped.
        let angle = Int(captureAngle.rounded()) % 360
        switch (position, angle) {
        case (.back, 0), (.front, 180): return 90
        case (.back, 180), (.front, 0): return -90
        case (_, 270): return 180
        default: return 0
        }
    }

    func capabilities(mode: CaptureMode, livePhoto: Bool, sloMoFrameRate: Int) -> CameraCapabilities {
        let device = activeDevice
        let multiplier = device.displayVideoZoomFactorMultiplier
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let crops = position == .back ? device.activeFormat.secondaryNativeResolutionZoomFactors : []
        let longestLens = (switchOvers.last ?? 1) * multiplier

        var minZoom = device.minAvailableVideoZoomFactor * multiplier
        var maxZoom = min(device.maxAvailableVideoZoomFactor * multiplier,
                          position == .back ? max(10, longestLens * 5) : 4)
        var lenses = ZoomMath.lenses(multiplier: multiplier, switchOvers: switchOvers,
                                     nativeCrops: crops, maxZoom: maxZoom)
        if let ranges = zoomRanges, !ranges.isEmpty {
            let display = ranges.map { ($0.lowerBound * multiplier)...($0.upperBound * multiplier) }
            minZoom = display.map(\.lowerBound).min() ?? minZoom
            maxZoom = min(maxZoom, display.map(\.upperBound).max() ?? maxZoom)
            lenses = lenses.filter { lens in
                display.contains { $0.lowerBound - 0.05 <= lens.zoom && lens.zoom <= $0.upperBound + 0.05 }
            }
            if lenses.isEmpty { lenses = [LensOption(zoom: minZoom)] }
        }
        return CameraCapabilities(
            position: position, lenses: lenses, minZoom: minZoom, maxZoom: max(minZoom, maxZoom),
            zoom: device.displayZoom, hasFlash: device.hasFlash, hasTorch: device.hasTorch,
            supportsLivePhoto: livePhoto,
            minExposureBias: max(-2, device.minExposureTargetBias),
            maxExposureBias: min(2, device.maxExposureTargetBias),
            instantFlip: isMultiCam, videoQualities: qualities, sloMoFrameRate: sloMoFrameRate)
    }

    /// Moves to a zoom shown on screen, limited to what the camera allows right now.
    func setZoom(_ zoom: CGFloat, animated: Bool) {
        let device = activeDevice
        let multiplier = device.displayVideoZoomFactorMultiplier
        var factor = zoom / multiplier
        factor = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        if let ranges = zoomRanges, !ranges.isEmpty, !ranges.contains(where: { $0.contains(factor) }) {
            let candidates = ranges.flatMap { [$0.lowerBound, $0.upperBound] }
            factor = candidates.min { abs($0 - factor) < abs($1 - factor) } ?? factor
        }
        device.configure {
            if animated, zoomRanges == nil {
                $0.ramp(toVideoZoomFactor: factor, withRate: 8)
            } else {
                if $0.isRampingVideoZoom { $0.cancelVideoZoomRamp() }
                $0.videoZoomFactor = factor
            }
        }
    }
}

func makeMicrophoneInput() -> AVCaptureDeviceInput? {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
          let microphone = AVCaptureDevice.default(for: .audio) else { return nil }
    return try? AVCaptureDeviceInput(device: microphone)
}

/// Layers belong to the main thread, and sessions are built on a background queue.
func onMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

extension AVCaptureConnection {
    func rotate(to angle: CGFloat) {
        if videoRotationAngle != angle, isVideoRotationAngleSupported(angle) { videoRotationAngle = angle }
    }

    func mirror(_ mirrored: Bool) {
        guard isVideoMirroringSupported else { return }
        automaticallyAdjustsVideoMirroring = false
        isVideoMirrored = mirrored
    }

    func stabilize() {
        if isVideoStabilizationSupported { preferredVideoStabilizationMode = .standard }
    }
}
