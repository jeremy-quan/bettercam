import AVFoundation
import CoreImage
import UIKit

/// Receives input from the Camera Control button.
protocol CameraControlHandling: AVCaptureSessionControlsDelegate {
    var controlQueue: DispatchQueue { get }
    /// The person picked a zoom that still has to be applied.
    func cameraControl(didChooseZoom zoom: CGFloat)
    /// The system already changed the zoom.
    func cameraControl(didChangeZoomTo zoom: CGFloat)
}

/// Runs the real cameras. Session changes happen on `sessionQueue` and frames arrive on `dataQueue`.
final class CameraEngine: NSObject, CameraBackend, @unchecked Sendable {
    var onEvent: (@MainActor (CameraEvent) -> Void)?
    @MainActor let previewView = PreviewView()

    private let sessionQueue = DispatchQueue(label: "bettercam.session", qos: .userInitiated)
    private let dataQueue = DispatchQueue(label: "bettercam.data", qos: .userInteractive)

    // Used only on sessionQueue.
    private var rig: CaptureRig?
    private var configuration: CaptureConfiguration?
    private var multiCamFailed = false
    private var wantsTorch = false
    private var recorder: RecordingPipeline?
    private var recordingNote: String?
    private var isRecording = false
    private var sloMoFlag = false
    private var photoDelegates: [Int64: PhotoCaptureDelegate] = [:]
    private var pressureObservers: [NSKeyValueObservation] = []
    private var restartAttempts = 0

    // Used only on dataQueue.
    private var routes: [ObjectIdentifier: CameraPosition] = [:]
    private var activeSource: CameraPosition = .back
    private var activePipeline: RecordingPipeline?
    private var wantsStill = false
    private var audioFormat: RecordingPipeline.Audio?
    private lazy var imageContext = CIContext()

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(wasInterrupted(_:)),
                           name: AVCaptureSession.wasInterruptedNotification, object: nil)
        center.addObserver(self, selector: #selector(interruptionEnded(_:)),
                           name: AVCaptureSession.interruptionEndedNotification, object: nil)
        center.addObserver(self, selector: #selector(runtimeError(_:)),
                           name: AVCaptureSession.runtimeErrorNotification, object: nil)
        center.addObserver(self, selector: #selector(subjectAreaChanged(_:)),
                           name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
    }

    private func send(_ event: CameraEvent) {
        DispatchQueue.main.async { self.onEvent?(event) }
    }

    private var now: CMTime {
        CMClockGetTime(rig?.session.synchronizationClock ?? CMClockGetHostTimeClock())
    }

    // MARK: Configuration

    func configure(_ configuration: CaptureConfiguration) {
        sessionQueue.async { [self] in
            guard !isRecording else { return }
            if configuration == self.configuration, let rig, rig.session.isRunning {
                send(.ready(currentCapabilities(rig)))
                return
            }
            self.configuration = configuration
            build(configuration)
        }
    }

    private func build(_ configuration: CaptureConfiguration) {
        teardown()
        let sink = CaptureSink(delegate: self, queue: dataQueue)
        let audio = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        do {
            var built: CaptureRig?
            if configuration.mode.canFlipWhileRecording, !multiCamFailed {
                built = MultiCamVideoSession.make(
                    position: configuration.position,
                    quality: configuration.mode == .timeLapse ? .hd30 : configuration.quality,
                    mirrorFront: configuration.mirrorFront,
                    audio: audio && configuration.mode != .timeLapse, sink: sink)
                if built == nil { Log.shared.write("Using one camera at a time for video.") }
            }
            let rig = try built ?? PhotoSession(
                mode: configuration.mode, position: configuration.position, quality: configuration.quality,
                livePhoto: configuration.livePhoto, mirrorFront: configuration.mirrorFront,
                audio: audio, sink: sink)
            self.rig = rig
            updateRoutes(rig)
            rig.observeRotation { [weak self] in self?.sessionQueue.async { self?.rotationChanged() } }
            observePressure(rig)

            let layers = rig.previewLayers
            let position = rig.position
            onMain { MainActor.assumeIsolated { previewView.install(layers, active: position) } }

            rig.session.startRunning()
            // Haptics are silenced while the microphone is in use unless this is set.
            try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
            applyTorch()
            resetFocusNow()
            send(.interfaceRotation(rig.interfaceRotation))
            send(.ready(currentCapabilities(rig)))
        } catch {
            Log.shared.write("Setup failed: \(error.localizedDescription)")
            send(.unavailable(error.localizedDescription))
        }
    }

    private func teardown() {
        pressureObservers = []
        guard let old = rig else { return }
        if old.activeDevice.hasTorch, old.activeDevice.torchMode != .off {
            old.activeDevice.configure { $0.torchMode = .off }
        }
        old.session.stopRunning()
        dataQueue.sync { routes = [:] }
        rig = nil
    }

    private func currentCapabilities(_ rig: CaptureRig) -> CameraCapabilities {
        let single = rig as? PhotoSession
        return rig.capabilities(mode: configuration?.mode ?? .photo,
                                livePhoto: single?.supportsLivePhoto ?? false,
                                sloMoFrameRate: single?.sloMoFrameRate ?? 240)
    }

    private func updateRoutes(_ rig: CaptureRig) {
        var map: [ObjectIdentifier: CameraPosition] = [:]
        for output in rig.session.outputs {
            if let position = rig.position(of: output) { map[ObjectIdentifier(output)] = position }
        }
        let position = rig.position
        dataQueue.sync {
            routes = map
            activeSource = position
        }
    }

    private func rotationChanged() {
        guard let rig else { return }
        // A movie keeps the orientation it started with.
        if !isRecording { rig.applyCaptureRotation() }
        send(.interfaceRotation(rig.interfaceRotation))
    }

    func resumeIfNeeded() {
        sessionQueue.async { [self] in
            if let rig {
                if !rig.session.isRunning { rig.session.startRunning() }
                applyTorch()
            } else if let configuration {
                build(configuration)
            }
        }
    }

    // MARK: Flip

    func flip(to position: CameraPosition) {
        sessionQueue.async { [self] in
            guard let rig, rig.position != position, var configuration else { return }
            guard !isRecording || configuration.mode.canFlipWhileRecording else { return }
            // With both cameras running, the cut lands on the moment of the tap.
            let tapped = now
            do {
                if rig.activeDevice.hasTorch, rig.activeDevice.torchMode != .off {
                    rig.activeDevice.configure { $0.torchMode = .off }
                }
                try rig.switchTo(position)
                recorder?.flip(to: position, at: rig.isMultiCam ? tapped : now)
                configuration.position = position
                self.configuration = configuration
                updateRoutes(rig)
                if !rig.isMultiCam, !isRecording { rig.applyCaptureRotation() }
                applyTorch()
                resetFocusNow()
            } catch {
                Log.shared.write("Flip failed: \(error.localizedDescription)")
            }
            let actual = rig.position
            DispatchQueue.main.async { self.previewView.setActive(actual) }
            send(.capabilitiesChanged(currentCapabilities(rig)))
        }
    }

    // MARK: Camera settings

    func setZoom(_ zoom: CGFloat, animated: Bool) {
        sessionQueue.async { [self] in rig?.setZoom(zoom, animated: animated) }
    }

    func focus(at devicePoint: CGPoint, lock: Bool) {
        sessionQueue.async { [self] in
            guard let device = rig?.activeDevice else { return }
            device.configure {
                if $0.isFocusPointOfInterestSupported { $0.focusPointOfInterest = devicePoint }
                if $0.isFocusModeSupported(.autoFocus) { $0.focusMode = .autoFocus }
                if $0.isExposurePointOfInterestSupported { $0.exposurePointOfInterest = devicePoint }
                if $0.isExposureModeSupported(lock ? .autoExpose : .continuousAutoExposure) {
                    $0.exposureMode = lock ? .autoExpose : .continuousAutoExposure
                }
                // A locked point stays put when the scene changes.
                $0.isSubjectAreaChangeMonitoringEnabled = !lock
            }
        }
    }

    func resetFocus() {
        sessionQueue.async { [self] in resetFocusNow() }
    }

    private func resetFocusNow() {
        rig?.activeDevice.configure {
            let centre = CGPoint(x: 0.5, y: 0.5)
            if $0.isFocusPointOfInterestSupported { $0.focusPointOfInterest = centre }
            if $0.isFocusModeSupported(.continuousAutoFocus) { $0.focusMode = .continuousAutoFocus }
            if $0.isExposurePointOfInterestSupported { $0.exposurePointOfInterest = centre }
            if $0.isExposureModeSupported(.continuousAutoExposure) { $0.exposureMode = .continuousAutoExposure }
            $0.setExposureTargetBias(0, completionHandler: nil)
            $0.isSubjectAreaChangeMonitoringEnabled = false
        }
    }

    func setExposureBias(_ bias: Float) {
        sessionQueue.async { [self] in
            rig?.activeDevice.configure {
                $0.setExposureTargetBias(min(max(bias, $0.minExposureTargetBias), $0.maxExposureTargetBias),
                                         completionHandler: nil)
            }
        }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async { [self] in
            wantsTorch = on
            applyTorch()
        }
    }

    private func applyTorch() {
        guard let rig, rig.activeDevice.hasTorch else { return }
        let on = wantsTorch && configuration?.mode.isMovie == true
        rig.activeDevice.configure {
            let mode: AVCaptureDevice.TorchMode = on && $0.isTorchAvailable ? .on : .off
            if $0.isTorchModeSupported(mode), $0.torchMode != mode { $0.torchMode = mode }
        }
    }

    // MARK: Photos

    func capturePhoto(_ request: PhotoRequest) {
        sessionQueue.async { [self] in
            guard let rig = rig as? PhotoSession, let output = rig.photoOutput,
                  rig.session.isRunning, let settings = rig.photoSettings(for: request) else {
                send(.photoFailed("The camera is not ready yet."))
                return
            }
            rig.applyCaptureRotation()
            let id = settings.uniqueID
            let delegate = PhotoCaptureDelegate(
                request: request,
                onShutter: { [weak self] in self?.send(.shutterFired) },
                onFinish: { [weak self] result in
                    switch result {
                    case .success(let photo): self?.send(.photoCaptured(photo))
                    case .failure(let error): self?.send(.photoFailed(error.localizedDescription))
                    }
                    self?.sessionQueue.async { self?.photoDelegates[id] = nil }
                })
            photoDelegates[id] = delegate
            output.capturePhoto(with: settings, delegate: delegate)
        }
    }

    func captureStillFromVideo() {
        dataQueue.async { [self] in wantsStill = true }
        send(.shutterFired)
    }

    // MARK: Recording

    func startRecording() {
        sessionQueue.async { [self] in
            guard !isRecording, let rig, let configuration, rig.session.isRunning else {
                send(.recordingFailed("The camera is not ready yet."))
                return
            }
            rig.applyCaptureRotation()
            recordingNote = nil
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("movie-\(UUID().uuidString).mov")

            if let movieOutput = (rig as? PhotoSession)?.movieOutput {
                if let connection = movieOutput.connection(with: .video),
                   movieOutput.availableVideoCodecTypes.contains(.hevc) {
                    movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
                }
                isRecording = true
                movieOutput.startRecording(to: url, recordingDelegate: self)
                return
            }

            let angle = Int(rig.captureAngle.rounded()) % 180
            let size = rig.quality.dimensions
            let portrait = angle == 90
            let timeLapse = configuration.mode == .timeLapse
            let hasMicrophone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && !timeLapse
            let sound = dataQueue.sync { audioFormat }
            let settings = RecordingPipeline.Settings(
                url: url,
                width: Int(portrait ? size.height : size.width),
                height: Int(portrait ? size.width : size.height),
                frameRate: rig.quality.frameRate, bitRate: rig.quality.bitRate,
                audio: hasMicrophone ? (sound ?? .init()) : nil,
                timeLapseInterval: timeLapse ? 0.5 : nil)
            do {
                let pipeline = try RecordingPipeline(settings: settings, position: rig.position,
                                                     startTime: now, queue: dataQueue)
                pipeline.onFailure = { [weak self] error in
                    Log.shared.write("Writer failed: \(error.localizedDescription)")
                    self?.stopRecording(note: "Recording stopped because the file could not be written.")
                }
                recorder = pipeline
                isRecording = true
                dataQueue.async { [self] in activePipeline = pipeline }
                Log.shared.write("Recording started: \(settings.width)x\(settings.height) at \(settings.frameRate)")
                send(.recordingStarted)
            } catch {
                Log.shared.write("Recording failed to start: \(error.localizedDescription)")
                send(.recordingFailed(error.localizedDescription))
            }
        }
    }

    func pauseRecording() {
        sessionQueue.async { [self] in recorder?.pause(at: now) }
    }

    func resumeRecording() {
        sessionQueue.async { [self] in recorder?.resume(at: now) }
    }

    func stopRecording(note: String?) {
        sessionQueue.async { [self] in stopRecordingNow(note: note) }
    }

    private func stopRecordingNow(note: String?) {
        guard isRecording else { return }
        if recordingNote == nil { recordingNote = note }
        if let movieOutput = (rig as? PhotoSession)?.movieOutput {
            if movieOutput.isRecording { movieOutput.stopRecording() } else { sloMoFlag = true }
            return
        }
        guard let pipeline = recorder else { return }
        recorder = nil
        let isTimeLapse = pipeline.settings.timeLapseInterval != nil
        pipeline.stop(at: now) { [weak self] result in
            guard let self else { return }
            dataQueue.async { self.activePipeline = nil }
            switch result {
            case .success(let output):
                Log.shared.write("Recording finished: \(output.frames) frames, \(output.droppedFrames) dropped, "
                                 + "\(output.flips) flips, \(output.duration) s")
                Task {
                    let movie = isTimeLapse
                        ? await TimeLapseCondenser.condense(output.url, duration: output.duration)
                        : (url: output.url, duration: output.duration)
                    self.recordingEnded(.success(RecordedMovie(url: movie.url, duration: movie.duration,
                                                               flips: output.flips)))
                }
            case .failure(let error):
                recordingEnded(.failure(error))
            }
        }
    }

    private func recordingEnded(_ result: Result<RecordedMovie, Error>) {
        sessionQueue.async { [self] in
            isRecording = false
            sloMoFlag = false
            let note = recordingNote
            recordingNote = nil
            switch result {
            case .success(var movie):
                movie.note = note
                send(.recordingFinished(movie))
            case .failure(let error):
                Log.shared.write("Recording failed: \(error.localizedDescription)")
                send(.recordingFailed(error.localizedDescription))
            }
            // Catch up with any turn of the phone that was ignored while recording.
            rotationChanged()
        }
    }

    // MARK: Heat, calls and errors

    private func observePressure(_ rig: CaptureRig) {
        pressureObservers = rig.devices.map { device in
            device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] device, _ in
                let level = device.systemPressureState.level
                self?.sessionQueue.async {
                    let hot = level == .serious || level == .critical || level == .shutdown
                    if level != .nominal { Log.shared.write("System pressure: \(level.rawValue)") }
                    self?.rig?.setThrottled(hot)
                }
            }
        }
    }

    @objc private func wasInterrupted(_ notification: Notification) {
        let value = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
        let reason = value.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
        let message: String
        switch reason {
        case .videoDeviceNotAvailableInBackground: message = "BetterCam moved to the background."
        case .audioDeviceInUseByAnotherClient, .videoDeviceInUseByAnotherClient:
            message = "Another app is using the camera or microphone."
        case .videoDeviceNotAvailableDueToSystemPressure:
            message = "Your iPhone needs to cool down before using the camera."
        default: message = "The camera is unavailable right now."
        }
        sessionQueue.async { [self] in
            guard isCurrent(notification) else { return }
            Log.shared.write("Interrupted: \(message)")
            stopRecordingNow(note: "Recording was saved. " + message)
            send(.interrupted(message))
        }
    }

    @objc private func interruptionEnded(_ notification: Notification) {
        sessionQueue.async { [self] in
            guard isCurrent(notification) else { return }
            if let rig, !rig.session.isRunning { rig.session.startRunning() }
            applyTorch()
            send(.resumed)
        }
    }

    @objc private func runtimeError(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
        sessionQueue.async { [self] in
            guard isCurrent(notification), let rig else { return }
            Log.shared.write("Session error: \(error?.localizedDescription ?? "unknown") (\(error?.errorCode ?? 0))")
            stopRecordingNow(note: "Recording was saved because the camera had to restart.")
            guard restartAttempts < 3, let configuration else {
                send(.unavailable(error?.localizedDescription ?? "The camera stopped."))
                return
            }
            restartAttempts += 1
            // If running both cameras is what failed, fall back to one at a time.
            if rig.isMultiCam, error?.code != .mediaServicesWereReset, restartAttempts > 1 { multiCamFailed = true }
            sessionQueue.asyncAfter(deadline: .now() + 0.5) { [self] in build(configuration) }
            sessionQueue.asyncAfter(deadline: .now() + 30) { [self] in restartAttempts = 0 }
        }
    }

    private func isCurrent(_ notification: Notification) -> Bool {
        guard let session = notification.object as? AVCaptureSession else { return false }
        return session === rig?.session
    }

    @objc private func subjectAreaChanged(_ notification: Notification) {
        sessionQueue.async { [self] in
            guard let device = notification.object as? AVCaptureDevice, device == rig?.activeDevice else { return }
            resetFocusNow()
            send(.focusReset)
        }
    }
}

// MARK: - Frames

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            if audioFormat == nil, let format = CMSampleBufferGetFormatDescription(sampleBuffer),
               let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                audioFormat = .init(sampleRate: description.mSampleRate, channels: Int(description.mChannelsPerFrame))
            }
            activePipeline?.appendAudio(sampleBuffer)
            return
        }
        guard let position = routes[ObjectIdentifier(output)] else { return }
        if wantsStill, position == activeSource, let frame = CMSampleBufferGetImageBuffer(sampleBuffer) {
            wantsStill = false
            saveStill(frame)
        }
        activePipeline?.appendVideo(sampleBuffer, from: position)
    }

    private func saveStill(_ frame: CVPixelBuffer) {
        let context = imageContext
        let image = CIImage(cvPixelBuffer: frame)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9]
            if let data = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space, options: options)
                ?? context.jpegRepresentation(of: image, colorSpace: space, options: options) {
                self?.send(.photoCaptured(CapturedPhoto(data: data)))
            } else {
                self?.send(.photoFailed("The photo could not be created."))
            }
        }
    }
}

// MARK: - Slo-Mo files

extension CameraEngine: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        send(.recordingStarted)
        sessionQueue.async { [self] in
            // Stop was pressed before the file had opened.
            if sloMoFlag { output.stopRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        let finished = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        if finished {
            let duration = output.recordedDuration.seconds
            recordingEnded(.success(RecordedMovie(url: outputFileURL, duration: duration.isFinite ? duration : 0, flips: 0)))
        } else {
            recordingEnded(.failure(error ?? RigError("The recording could not be saved.")))
        }
    }
}

// MARK: - Camera Control

extension CameraEngine: CameraControlHandling {
    var controlQueue: DispatchQueue { sessionQueue }

    func cameraControl(didChooseZoom zoom: CGFloat) {
        guard let rig else { return }
        rig.setZoom(zoom, animated: false)
        send(.capabilitiesChanged(currentCapabilities(rig)))
    }

    func cameraControl(didChangeZoomTo zoom: CGFloat) {
        sessionQueue.async { [self] in
            guard let rig else { return }
            var capabilities = currentCapabilities(rig)
            capabilities.zoom = zoom
            send(.capabilitiesChanged(capabilities))
        }
    }

    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
