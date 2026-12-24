import AVFoundation

/// Runs the front and back cameras together so that a flip has nothing to start up.
final class MultiCamVideoSession: CaptureRig {
    private struct Camera {
        let device: AVCaptureDevice
        let input: AVCaptureDeviceInput
        let output: AVCaptureVideoDataOutput
        let connection: AVCaptureConnection
        let layer: AVCaptureVideoPreviewLayer
        let coordinator: AVCaptureDevice.RotationCoordinator
    }

    private let multiCam = AVCaptureMultiCamSession()
    private var cameras: [CameraPosition: Camera] = [:]
    private var observers: [NSKeyValueObservation] = []
    private var throttled = false
    private let maxPressure: Float

    private(set) var position: CameraPosition
    private(set) var quality: VideoQuality = .hd30
    private(set) var qualities: [VideoQuality] = [.hd30]

    var session: AVCaptureSession { multiCam }
    var isMultiCam: Bool { true }
    var zoomRanges: [ClosedRange<CGFloat>]? { nil }
    var activeDevice: AVCaptureDevice { cameras[position]!.device }
    var devices: [AVCaptureDevice] { cameras.values.map(\.device) }
    var previewLayers: [CameraPosition: AVCaptureVideoPreviewLayer] { cameras.mapValues(\.layer) }

    /// Tries each pair of cameras, best first, until one fits this iPhone's limits.
    static func make(position: CameraPosition, quality: VideoQuality, mirrorFront: Bool, audio: Bool,
                     sink: CaptureSink) -> MultiCamVideoSession? {
        let pairs = DeviceCatalog.multiCamPairs()
        // Prefer cameras the phone can run indefinitely. Failing that, accept ones that may need a
        // rest when hot, because losing the instant flip altogether would be worse.
        for sustained in [true, false] {
            for pair in pairs {
                do {
                    return try MultiCamVideoSession(back: pair.back, front: pair.front, position: position,
                                                    quality: quality, mirrorFront: mirrorFront,
                                                    audio: audio, sustained: sustained, sink: sink)
                } catch {
                    Log.shared.write("\(pair.back.localizedName) with \(pair.front.localizedName) is not usable "
                                     + "(sustained: \(sustained)): \(error.localizedDescription)")
                }
            }
        }
        return nil
    }

    private init(back: AVCaptureDevice, front: AVCaptureDevice, position: CameraPosition, quality: VideoQuality,
                 mirrorFront: Bool, audio: Bool, sustained: Bool, sink: CaptureSink) throws {
        self.position = position
        maxPressure = sustained ? 1 : .greatestFiniteMagnitude
        multiCam.beginConfiguration()
        do {
            cameras[.back] = try addCamera(back, position: .back, mirrored: false, sink: sink)
            cameras[.front] = try addCamera(front, position: .front, mirrored: mirrorFront, sink: sink)
            try setFormats(.hd30)
            if audio { addMicrophone(sink: sink) }
        } catch {
            multiCam.commitConfiguration()
            throw error
        }
        multiCam.commitConfiguration()
        guard fits else {
            throw RigError("cost \(multiCam.hardwareCost), pressure \(multiCam.systemPressureCost)")
        }

        // Offer only the qualities that both cameras can sustain together.
        for candidate in VideoQuality.allCases where candidate != .hd30 {
            if apply(candidate), fits, multiCam.systemPressureCost <= 1 { qualities.append(candidate) }
            Log.shared.write("Both cameras at \(candidate.title): cost \(multiCam.hardwareCost), "
                             + "pressure \(multiCam.systemPressureCost)")
        }
        let chosen = qualities.contains(quality) ? quality : .hd30
        guard apply(chosen), fits else { throw RigError("could not return to \(chosen.title)") }
        self.quality = chosen

        for camera in cameras.values {
            camera.device.configure { $0.videoZoomFactor = 1 / $0.displayVideoZoomFactorMultiplier }
        }
        applyCaptureRotation()
        addZoomControl(sink: sink)
        Log.shared.write("Both cameras ready: \(back.localizedName) and \(front.localizedName), \(chosen.title)")
    }

    private var fits: Bool { multiCam.hardwareCost <= 1 && multiCam.systemPressureCost <= maxPressure }

    // MARK: Building

    private func addCamera(_ device: AVCaptureDevice, position: CameraPosition, mirrored: Bool,
                           sink: CaptureSink) throws -> Camera {
        // Photo mode can leave a camera in a format that cannot be used alongside another camera,
        // so choose a suitable one before the session sees it.
        guard let format = DeviceCatalog.format(for: device, dimensions: VideoQuality.hd30.dimensions,
                                                frameRate: VideoQuality.hd30.frameRate, multiCam: true) else {
            throw RigError("no HD format for two cameras")
        }
        device.configure { $0.activeFormat = format }
        let input = try AVCaptureDeviceInput(device: device)
        guard multiCam.canAddInput(input) else { throw RigError("input refused") }
        multiCam.addInputWithNoConnections(input)
        guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType,
                                     sourceDevicePosition: device.position).first else {
            throw RigError("no video port")
        }

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        output.alwaysDiscardsLateVideoFrames = false
        output.setSampleBufferDelegate(sink.delegate, queue: sink.queue)
        guard multiCam.canAddOutput(output) else { throw RigError("output refused") }
        multiCam.addOutputWithNoConnections(output)
        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard multiCam.canAddConnection(connection) else { throw RigError("output connection refused") }
        multiCam.addConnection(connection)
        connection.mirror(mirrored)
        connection.stabilize()

        let layer = onMain { AVCaptureVideoPreviewLayer(sessionWithNoConnection: multiCam) }
        let preview = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
        guard multiCam.canAddConnection(preview) else { throw RigError("preview connection refused") }
        multiCam.addConnection(preview)
        preview.mirror(position == .front)
        preview.rotate(to: 90)

        let coordinator = onMain { AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer) }
        return Camera(device: device, input: input, output: output, connection: connection,
                      layer: layer, coordinator: coordinator)
    }

    private func addMicrophone(sink: CaptureSink) {
        guard let input = makeMicrophoneInput(), multiCam.canAddInput(input) else { return }
        multiCam.addInputWithNoConnections(input)
        // The unspecified position is the all-round microphone, which sounds the same on both sides of a flip.
        let ports = input.ports(for: .audio, sourceDeviceType: input.device.deviceType,
                                sourceDevicePosition: .unspecified)
        guard let port = ports.first ?? input.ports.first(where: { $0.mediaType == .audio }) else { return }
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(sink.delegate, queue: sink.queue)
        guard multiCam.canAddOutput(output) else { return }
        multiCam.addOutputWithNoConnections(output)
        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        if multiCam.canAddConnection(connection) { multiCam.addConnection(connection) }
    }

    private func setFormats(_ quality: VideoQuality) throws {
        for camera in cameras.values {
            guard let format = DeviceCatalog.format(for: camera.device, dimensions: quality.dimensions,
                                                    frameRate: quality.frameRate, multiCam: true) else {
                throw RigError("no \(quality.title) format on \(camera.device.localizedName)")
            }
            camera.device.configure {
                $0.activeFormat = format
                if format.supportedColorSpaces.contains(.sRGB) { $0.activeColorSpace = .sRGB }
                $0.setFrameRate(quality.frameRate)
            }
            // Reserves only what this frame rate needs.
            camera.input.videoMinFrameDurationOverride = CMTime(value: 1, timescale: CMTimeScale(quality.frameRate))
        }
    }

    private func apply(_ quality: VideoQuality) -> Bool {
        multiCam.beginConfiguration()
        defer { multiCam.commitConfiguration() }
        do { try setFormats(quality) } catch { return false }
        return true
    }

    /// Adds a zoom slider to Camera Control on iPhones that have it.
    private func addZoomControl(sink: CaptureSink) {
        guard multiCam.supportsControls, let delegate = sink.delegate as? CameraControlHandling else { return }
        let slider = AVCaptureSlider("Zoom", symbolName: "plus.magnifyingglass", in: 0.5...10)
        slider.setActionQueue(delegate.controlQueue) { [weak delegate] value in
            delegate?.cameraControl(didChooseZoom: CGFloat(value))
        }
        // The value may only be changed on the action queue, which is the queue this runs on.
        slider.value = 1
        guard multiCam.canAddControl(slider) else { return }
        multiCam.addControl(slider)
        multiCam.setControlsDelegate(delegate, queue: delegate.controlQueue)
    }

    // MARK: Running

    func position(of output: AVCaptureOutput) -> CameraPosition? {
        cameras.first { $0.value.output === output }?.key
    }

    func switchTo(_ position: CameraPosition) throws {
        self.position = position
        applyFrameRates()
    }

    var captureAngle: CGFloat { cameras[position]!.coordinator.videoRotationAngleForHorizonLevelCapture }

    func applyCaptureRotation() {
        for camera in cameras.values {
            camera.connection.rotate(to: camera.coordinator.videoRotationAngleForHorizonLevelCapture)
        }
    }

    func observeRotation(_ handler: @escaping @Sendable () -> Void) {
        observers = cameras.values.map {
            $0.coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { _, _ in handler() }
        }
    }

    func setThrottled(_ throttled: Bool) {
        guard throttled != self.throttled else { return }
        self.throttled = throttled
        applyFrameRates()
    }

    /// When the phone is hot, the camera that is not in use runs at half speed.
    private func applyFrameRates() {
        for (key, camera) in cameras {
            let rate = throttled && key != position ? quality.frameRate / 2 : quality.frameRate
            camera.device.configure { $0.setFrameRate(rate) }
        }
    }
}
