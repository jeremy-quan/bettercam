import AVFoundation

/// Runs one camera at a time. Used for photos, portraits and slow motion, and for video on
/// iPhones that cannot run both cameras together.
final class PhotoSession: CaptureRig {
    let session = AVCaptureSession()
    let mode: CaptureMode
    private let sink: CaptureSink
    private let mirrorFront: Bool
    private let wantsLivePhoto: Bool

    private var input: AVCaptureDeviceInput
    private var coordinator: AVCaptureDevice.RotationCoordinator
    private let layer: AVCaptureVideoPreviewLayer
    private var observer: NSKeyValueObservation?
    private var rotationHandler: (@Sendable () -> Void)?

    let photoOutput: AVCapturePhotoOutput?
    let movieOutput: AVCaptureMovieFileOutput?
    private let videoOutput: AVCaptureVideoDataOutput?

    private(set) var position: CameraPosition
    private(set) var quality: VideoQuality
    private(set) var qualities: [VideoQuality] = [.hd30]
    private(set) var sloMoFrameRate = 240
    private(set) var zoomRanges: [ClosedRange<CGFloat>]?

    var isMultiCam: Bool { false }
    var activeDevice: AVCaptureDevice { input.device }
    var devices: [AVCaptureDevice] { [input.device] }
    var previewLayers: [CameraPosition: AVCaptureVideoPreviewLayer] { [.back: layer, .front: layer] }
    var supportsLivePhoto: Bool { photoOutput?.isLivePhotoCaptureSupported ?? false }

    init(mode: CaptureMode, position: CameraPosition, quality: VideoQuality, livePhoto: Bool,
         mirrorFront: Bool, audio: Bool, sink: CaptureSink) throws {
        self.mode = mode
        self.position = position
        self.quality = quality
        self.sink = sink
        self.mirrorFront = mirrorFront
        wantsLivePhoto = livePhoto && mode == .photo

        guard let device = DeviceCatalog.camera(position, depth: mode == .portrait) else {
            throw RigError("This iPhone has no \(position.rawValue) camera available.")
        }
        input = try AVCaptureDeviceInput(device: device)
        let session = session
        let layer = onMain { AVCaptureVideoPreviewLayer(session: session) }
        self.layer = layer
        coordinator = onMain { AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer) }

        switch mode {
        case .photo, .portrait:
            photoOutput = AVCapturePhotoOutput()
            movieOutput = nil
            videoOutput = nil
        case .sloMo:
            photoOutput = nil
            movieOutput = AVCaptureMovieFileOutput()
            videoOutput = nil
        case .video, .timeLapse:
            photoOutput = nil
            movieOutput = nil
            videoOutput = AVCaptureVideoDataOutput()
        }

        session.beginConfiguration()
        do {
            session.sessionPreset = photoOutput != nil ? .photo : .high
            guard session.canAddInput(input) else { throw RigError("The camera is in use by something else.") }
            session.addInput(input)
            if audio, mode != .timeLapse, mode != .portrait, mode != .photo || wantsLivePhoto,
               let microphone = makeMicrophoneInput(), session.canAddInput(microphone) {
                session.addInput(microphone)
            }
            for output in [photoOutput, movieOutput, videoOutput].compactMap({ $0 as AVCaptureOutput? }) {
                guard session.canAddOutput(output) else { throw RigError("The camera output was refused.") }
                session.addOutput(output)
            }
            if let videoOutput {
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                ]
                videoOutput.setSampleBufferDelegate(sink.delegate, queue: sink.queue)
                let sound = AVCaptureAudioDataOutput()
                sound.setSampleBufferDelegate(sink.delegate, queue: sink.queue)
                if session.canAddOutput(sound) { session.addOutput(sound) }
            }
            photoOutput?.maxPhotoQualityPrioritization = .quality
            try setVideoFormat()
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()
        finishSetup()
    }

    /// Picks a format where the preset is not enough. Call inside a configuration block.
    private func setVideoFormat() throws {
        let device = input.device
        switch mode {
        case .photo, .portrait:
            return
        case .sloMo:
            guard let choice = DeviceCatalog.sloMoFormat(for: device) else {
                throw RigError("Slo-Mo is not available on this camera.")
            }
            sloMoFrameRate = choice.frameRate
            device.configure {
                $0.activeFormat = choice.format
                $0.setFrameRate(choice.frameRate)
            }
        case .video, .timeLapse:
            qualities = VideoQuality.allCases.filter { quality in
                [CameraPosition.back, .front].allSatisfy { position in
                    DeviceCatalog.camera(position).flatMap {
                        DeviceCatalog.format(for: $0, dimensions: quality.dimensions,
                                             frameRate: quality.frameRate, multiCam: false)
                    } != nil
                }
            }
            if !qualities.contains(quality) { quality = .hd30 }
            guard let format = DeviceCatalog.format(for: device, dimensions: quality.dimensions,
                                                    frameRate: quality.frameRate, multiCam: false) else {
                throw RigError("Video is not available on this camera.")
            }
            let rate = quality.frameRate
            device.configure {
                $0.activeFormat = format
                $0.setFrameRate(rate)
            }
        }
    }

    /// Settings that depend on the format chosen when the configuration was committed.
    private func finishSetup() {
        if let photoOutput {
            session.beginConfiguration()
            let depth = mode == .portrait && photoOutput.isDepthDataDeliverySupported
            photoOutput.isDepthDataDeliveryEnabled = depth
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = depth && photoOutput.isPortraitEffectsMatteDeliverySupported
            photoOutput.isLivePhotoCaptureEnabled = wantsLivePhoto && photoOutput.isLivePhotoCaptureSupported
            // 24 megapixels where offered, like Apple's default. Phones may still return 12 in low light.
            let sizes = input.device.activeFormat.supportedMaxPhotoDimensions
            let pixels = { (size: CMVideoDimensions) in Int(size.width) * Int(size.height) }
            if let size = sizes.filter({ pixels($0) <= 25_000_000 }).max(by: { pixels($0) < pixels($1) }) ?? sizes.first {
                photoOutput.maxPhotoDimensions = size
            }
            if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
            session.commitConfiguration()
            zoomRanges = depth ? input.device.activeFormat.supportedVideoZoomRangesForDepthDataDelivery : nil
        }
        for output in [photoOutput, movieOutput, videoOutput].compactMap({ $0 as AVCaptureOutput? }) {
            guard let connection = output.connection(with: .video) else { continue }
            connection.mirror(position == .front && mirrorFront)
            if photoOutput == nil, mode != .sloMo { connection.stabilize() }
        }
        layer.connection?.rotate(to: 90)
        input.device.configure { _ in }
        setZoom(1, animated: false)
        applyCaptureRotation()
        addCameraControls()
        Log.shared.write("\(mode.title) ready on \(input.device.localizedName)")
    }

    private func addCameraControls() {
        guard session.supportsControls, let delegate = sink.delegate as? CameraControlHandling else { return }
        session.beginConfiguration()
        session.controls.forEach { session.removeControl($0) }
        let device = input.device
        let zoom = AVCaptureSystemZoomSlider(device: device) { [weak delegate] factor in
            delegate?.cameraControl(didChangeZoomTo: factor * device.displayVideoZoomFactorMultiplier)
        }
        let exposure = AVCaptureSystemExposureBiasSlider(device: device)
        for control in [zoom, exposure] as [AVCaptureControl] where session.canAddControl(control) {
            session.addControl(control)
        }
        session.setControlsDelegate(delegate, queue: delegate.controlQueue)
        session.commitConfiguration()
    }

    // MARK: Running

    func position(of output: AVCaptureOutput) -> CameraPosition? {
        output === videoOutput ? position : nil
    }

    func switchTo(_ newPosition: CameraPosition) throws {
        guard newPosition != position else { return }
        guard let device = DeviceCatalog.camera(newPosition, depth: mode == .portrait) else {
            throw RigError("The \(newPosition.rawValue) camera is not available.")
        }
        let newInput = try AVCaptureDeviceInput(device: device)
        let oldInput = input
        let oldPosition = position

        session.beginConfiguration()
        session.removeInput(oldInput)
        guard session.canAddInput(newInput) else {
            session.addInput(oldInput)
            session.commitConfiguration()
            throw RigError("The \(newPosition.rawValue) camera could not start.")
        }
        session.addInput(newInput)
        input = newInput
        position = newPosition
        do {
            try setVideoFormat()
        } catch {
            session.removeInput(newInput)
            if session.canAddInput(oldInput) { session.addInput(oldInput) }
            input = oldInput
            position = oldPosition
            session.commitConfiguration()
            finishSetup()
            throw error
        }
        session.commitConfiguration()

        let layer = layer
        coordinator = onMain { AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer) }
        if let rotationHandler { observeRotation(rotationHandler) }
        finishSetup()
    }

    var captureAngle: CGFloat { coordinator.videoRotationAngleForHorizonLevelCapture }

    func applyCaptureRotation() {
        for output in [photoOutput, movieOutput, videoOutput].compactMap({ $0 as AVCaptureOutput? }) {
            output.connection(with: .video)?.rotate(to: captureAngle)
        }
    }

    func observeRotation(_ handler: @escaping @Sendable () -> Void) {
        rotationHandler = handler
        observer = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { _, _ in handler() }
    }

    func setThrottled(_ throttled: Bool) {}

    func photoSettings(for request: PhotoRequest) -> AVCapturePhotoSettings? {
        guard let photoOutput, photoOutput.connection(with: .video)?.isActive == true else { return nil }
        let settings = photoOutput.availablePhotoCodecTypes.contains(.hevc)
            ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            : AVCapturePhotoSettings()
        settings.photoQualityPrioritization = .quality
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        if photoOutput.supportedFlashModes.contains(request.flash.avMode) { settings.flashMode = request.flash.avMode }
        if request.livePhoto, photoOutput.isLivePhotoCaptureEnabled, !photoOutput.isLivePhotoCaptureSuspended {
            settings.livePhotoMovieFileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("live-\(UUID().uuidString).mov")
        }
        if photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
            settings.isPortraitEffectsMatteDeliveryEnabled = photoOutput.isPortraitEffectsMatteDeliveryEnabled
        }
        return settings
    }
}
