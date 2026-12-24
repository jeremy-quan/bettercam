#if targetEnvironment(simulator)
import AVFoundation
import UIKit

/// Stands in for the cameras in the simulator, which has none. It feeds generated frames from a
/// "back" and a "front" camera through the same recording code that the real app uses.
final class SimulatedCamera: CameraBackend, @unchecked Sendable {
    var onEvent: (@MainActor (CameraEvent) -> Void)?
    @MainActor let previewView = PreviewView()

    private let queue = DispatchQueue(label: "bettercam.simulated")
    private let media = SyntheticMedia(width: 540, height: 960)
    private var timer: DispatchSourceTimer?
    private var configuration: CaptureConfiguration?
    private var position: CameraPosition = .back
    private var zoom: CGFloat = 1
    private var pipeline: RecordingPipeline?
    private var note: String?
    private var nextAudioSample: Int64?

    private var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    private func send(_ event: CameraEvent) {
        DispatchQueue.main.async { self.onEvent?(event) }
    }

    private var capabilities: CameraCapabilities {
        let back = position == .back
        return CameraCapabilities(
            position: position,
            lenses: back ? [0.5, 1, 2, 5].map { LensOption(zoom: $0) } : [LensOption(zoom: 1)],
            minZoom: back ? 0.5 : 1, maxZoom: back ? 25 : 4, zoom: zoom, hasFlash: true, hasTorch: back,
            supportsLivePhoto: true, instantFlip: true, videoQualities: VideoQuality.allCases)
    }

    func configure(_ configuration: CaptureConfiguration) {
        queue.async { [self] in
            guard pipeline == nil else { return }
            let first = self.configuration == nil
            self.configuration = configuration
            position = configuration.position
            zoom = 1
            let position = position
            DispatchQueue.main.async { [self] in
                if first { previewView.install(Self.scenes(), active: position) }
                previewView.setActive(position)
            }
            startTimer()
            send(.ready(capabilities))
        }
    }

    func resumeIfNeeded() {}

    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30.0, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        guard let pipeline else { return }
        let time = now
        for source in [CameraPosition.back, .front] {
            if let frame = media.frame(from: source, at: time) { pipeline.appendVideo(frame, from: source) }
        }
        var sample = nextAudioSample ?? Int64(time.seconds * 48_000)
        while Double(sample + 1_024) / 48_000 <= time.seconds {
            if let tone = SyntheticMedia.tone(at: CMTime(value: sample, timescale: 48_000), samples: 1_024) {
                pipeline.appendAudio(tone)
            }
            sample += 1_024
        }
        nextAudioSample = sample
    }

    func flip(to position: CameraPosition) {
        queue.async { [self] in
            self.position = position
            zoom = 1
            pipeline?.flip(to: position, at: now)
            DispatchQueue.main.async { self.previewView.setActive(position) }
            send(.capabilitiesChanged(capabilities))
        }
    }

    func setZoom(_ zoom: CGFloat, animated: Bool) { queue.async { self.zoom = zoom } }
    func focus(at devicePoint: CGPoint, lock: Bool) {}
    func resetFocus() {}
    func setExposureBias(_ bias: Float) {}
    func setTorch(_ on: Bool) {}

    func capturePhoto(_ request: PhotoRequest) {
        queue.async { [self] in
            send(.shutterFired)
            makePhoto(portrait: request.portrait, aspect: request.aspect)
        }
    }

    func captureStillFromVideo() {
        queue.async { [self] in
            send(.shutterFired)
            makePhoto(portrait: false, aspect: .fourThree)
        }
    }

    private func makePhoto(portrait: Bool, aspect: PhotoAspect) {
        let colour: UIColor = position == .back ? .systemBlue : .systemOrange
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 1_200), format: format)
            .jpegData(withCompressionQuality: 0.9) { context in
                colour.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 900, height: 1_200))
            }
        let result = aspect == .fourThree ? data : PhotoProcessor.crop(data, to: aspect) ?? data
        send(.photoCaptured(CapturedPhoto(data: result)))
    }

    func startRecording() {
        queue.async { [self] in
            guard pipeline == nil, let configuration else { return }
            let timeLapse = configuration.mode == .timeLapse
            let settings = RecordingPipeline.Settings(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("movie-\(UUID().uuidString).mov"),
                width: 540, height: 960, frameRate: 30, bitRate: 3_000_000, codec: .h264,
                audio: timeLapse ? nil : .init(), timeLapseInterval: timeLapse ? 0.5 : nil)
            do {
                note = nil
                nextAudioSample = nil
                pipeline = try RecordingPipeline(settings: settings, position: position, startTime: now, queue: queue)
                send(.recordingStarted)
            } catch {
                send(.recordingFailed(error.localizedDescription))
            }
        }
    }

    func pauseRecording() { queue.async { self.pipeline?.pause(at: self.now) } }
    func resumeRecording() { queue.async { self.pipeline?.resume(at: self.now) } }

    func stopRecording(note: String?) {
        queue.async { [self] in
            guard let pipeline else { return }
            self.note = note
            pipeline.stop(at: now) { [self] result in
                queue.async { self.pipeline = nil }
                switch result {
                case .success(let output):
                    Log.shared.write("Recording finished: \(output.summary)")
                    send(.recordingFinished(RecordedMovie(url: output.url, duration: output.duration,
                                                          flips: output.flips, note: self.note)))
                case .failure(let error):
                    send(.recordingFailed(error.localizedDescription))
                }
            }
        }
    }

    @MainActor private static func scenes() -> [CameraPosition: CALayer] {
        func scene(_ colours: [UIColor]) -> CALayer {
            let layer = CAGradientLayer()
            layer.colors = colours.map(\.cgColor)
            layer.startPoint = CGPoint(x: 0.2, y: 0)
            layer.endPoint = CGPoint(x: 0.8, y: 1)
            return layer
        }
        return [
            .back: scene([UIColor(red: 0.36, green: 0.62, blue: 0.86, alpha: 1),
                          UIColor(red: 0.75, green: 0.84, blue: 0.86, alpha: 1),
                          UIColor(red: 0.27, green: 0.42, blue: 0.27, alpha: 1)]),
            .front: scene([UIColor(red: 0.95, green: 0.78, blue: 0.58, alpha: 1),
                           UIColor(red: 0.72, green: 0.42, blue: 0.32, alpha: 1)])
        ]
    }
}
#endif
