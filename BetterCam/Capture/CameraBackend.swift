import CoreGraphics
import Foundation

/// What the interface needs from a camera. `CameraEngine` drives the real hardware and
/// `SimulatedCamera` stands in for it in the simulator.
protocol CameraBackend: AnyObject {
    /// Always called on the main thread.
    var onEvent: (@MainActor (CameraEvent) -> Void)? { get set }
    @MainActor var previewView: PreviewView { get }

    func configure(_ configuration: CaptureConfiguration)
    /// Restarts the camera after the app returns to the foreground.
    func resumeIfNeeded()

    func flip(to position: CameraPosition)
    func setZoom(_ zoom: CGFloat, animated: Bool)
    func focus(at devicePoint: CGPoint, lock: Bool)
    func resetFocus()
    func setExposureBias(_ bias: Float)
    func setTorch(_ on: Bool)

    func capturePhoto(_ request: PhotoRequest)
    /// Saves the current video frame as a photo.
    func captureStillFromVideo()

    func startRecording()
    func pauseRecording()
    func resumeRecording()
    /// - Parameter note: explains why the recording ended, if the person did not end it.
    func stopRecording(note: String?)
}
