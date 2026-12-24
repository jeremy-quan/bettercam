import AVFoundation
import CoreGraphics
import Foundation

enum CameraPosition: String, Sendable {
    case back, front

    var opposite: CameraPosition { self == .back ? .front : .back }
    var avPosition: AVCaptureDevice.Position { self == .back ? .back : .front }
}

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case timeLapse, sloMo, video, photo, portrait

    var id: String { rawValue }

    var title: String {
        switch self {
        case .timeLapse: return "Time-Lapse"
        case .sloMo: return "Slo-Mo"
        case .video: return "Video"
        case .photo: return "Photo"
        case .portrait: return "Portrait"
        }
    }

    var isMovie: Bool {
        switch self {
        case .timeLapse, .sloMo, .video: return true
        case .photo, .portrait: return false
        }
    }

    /// Modes in which the camera can be flipped while a recording is running.
    var canFlipWhileRecording: Bool { self == .video || self == .timeLapse }
    var canPause: Bool { self == .video }

    var next: CaptureMode? { Self.neighbour(of: self, offset: 1) }
    var previous: CaptureMode? { Self.neighbour(of: self, offset: -1) }

    private static func neighbour(of mode: CaptureMode, offset: Int) -> CaptureMode? {
        guard let index = allCases.firstIndex(of: mode) else { return nil }
        let target = index + offset
        return allCases.indices.contains(target) ? allCases[target] : nil
    }
}

enum VideoQuality: String, CaseIterable, Identifiable, Sendable {
    case hd30, hd60, uhd30

    var id: String { rawValue }
    var frameRate: Int { self == .hd60 ? 60 : 30 }
    /// Sensor-native (landscape) dimensions.
    var dimensions: CMVideoDimensions {
        self == .uhd30 ? CMVideoDimensions(width: 3840, height: 2160)
                       : CMVideoDimensions(width: 1920, height: 1080)
    }
    var resolutionLabel: String { self == .uhd30 ? "4K" : "HD" }
    var title: String { "\(resolutionLabel) · \(frameRate)" }
    var bitRate: Int {
        switch self {
        case .hd30: return 12_000_000
        case .hd60: return 18_000_000
        case .uhd30: return 36_000_000
        }
    }
}

enum FlashSetting: String, CaseIterable, Identifiable, Sendable {
    case auto, on, off

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .auto: return "bolt.badge.automatic.fill"
        case .on: return "bolt.fill"
        case .off: return "bolt.slash.fill"
        }
    }
    var avMode: AVCaptureDevice.FlashMode {
        switch self {
        case .auto: return .auto
        case .on: return .on
        case .off: return .off
        }
    }
}

enum TimerSetting: Int, CaseIterable, Identifiable, Sendable {
    case off = 0, three = 3, five = 5, ten = 10

    var id: Int { rawValue }
    var title: String { self == .off ? "Off" : "\(rawValue)s" }
}

enum PhotoAspect: String, CaseIterable, Identifiable, Sendable {
    case fourThree, sixteenNine, square

    var id: String { rawValue }
    var title: String {
        switch self {
        case .fourThree: return "4:3"
        case .sixteenNine: return "16:9"
        case .square: return "1:1"
        }
    }
    /// Long side divided by short side.
    var ratio: CGFloat {
        switch self {
        case .fourThree: return 4.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        case .square: return 1
        }
    }
}

struct LensOption: Identifiable, Equatable, Sendable {
    /// Zoom as shown to people, for example 0.5, 1, 2 or 5.
    var zoom: CGFloat
    var id: Int { Int((zoom * 10).rounded()) }
    var label: String { ZoomMath.label(zoom) }
}

struct CameraCapabilities: Equatable, Sendable {
    var position: CameraPosition = .back
    var lenses: [LensOption] = [LensOption(zoom: 1)]
    var minZoom: CGFloat = 1
    var maxZoom: CGFloat = 1
    var zoom: CGFloat = 1
    var hasFlash = false
    var hasTorch = false
    var supportsLivePhoto = false
    var minExposureBias: Float = -2
    var maxExposureBias: Float = 2
    /// True when both cameras are already running, so a flip is immediate.
    var instantFlip = false
    var videoQualities: [VideoQuality] = [.hd30]
    var sloMoFrameRate = 240
}

struct CaptureConfiguration: Equatable, Sendable {
    var mode: CaptureMode
    var position: CameraPosition
    var quality: VideoQuality
    var livePhoto: Bool
    var mirrorFront: Bool
}

struct PhotoRequest: Sendable {
    var flash: FlashSetting
    var livePhoto: Bool
    var aspect: PhotoAspect
    var portrait: Bool
}

struct CapturedPhoto: Sendable {
    var data: Data
    var livePhotoMovie: URL?
}

struct RecordedMovie: Sendable {
    var url: URL
    var duration: Double
    var flips: Int
    /// Set when something other than the person ended the recording.
    var note: String?
}

enum CameraEvent: Sendable {
    case ready(CameraCapabilities)
    case capabilitiesChanged(CameraCapabilities)
    case recordingStarted
    case recordingFinished(RecordedMovie)
    case recordingFailed(String)
    case shutterFired
    case photoCaptured(CapturedPhoto)
    case photoFailed(String)
    /// Degrees that on-screen icons turn, clockwise, to stay upright.
    case interfaceRotation(Double)
    case focusReset
    case interrupted(String)
    case resumed
    case unavailable(String)
}

enum ZoomMath {
    static func label(_ zoom: CGFloat) -> String {
        let rounded = (zoom * 10).rounded() / 10
        if rounded < 1 { return String(format: ".%d", Int((rounded * 10).rounded())) }
        if abs(rounded - rounded.rounded()) < 0.05 { return String(Int(rounded.rounded())) }
        return String(format: "%.1f", Double(rounded))
    }

    /// Builds the lens buttons from the zoom factors a device reports.
    /// - Parameters:
    ///   - multiplier: converts a device zoom factor into the number shown on screen.
    ///   - switchOvers: device zoom factors at which a virtual device changes lens.
    ///   - nativeCrops: device zoom factors that use a full-quality centre crop.
    static func lenses(multiplier: CGFloat, switchOvers: [CGFloat], nativeCrops: [CGFloat],
                       maxZoom: CGFloat) -> [LensOption] {
        var values: [CGFloat] = [multiplier] + (switchOvers + nativeCrops).map { $0 * multiplier }
        if !values.contains(where: { abs($0 - 1) < 0.05 }) { values.append(1) }
        var result: [LensOption] = []
        for value in values.sorted() where value <= maxZoom + 0.01 {
            let option = LensOption(zoom: (value * 10).rounded() / 10)
            if !result.contains(where: { $0.id == option.id }) { result.append(option) }
        }
        return result
    }

    /// The lens button that is highlighted at a given zoom.
    static func selectedLens(for zoom: CGFloat, in lenses: [LensOption]) -> LensOption? {
        lenses.last { $0.zoom <= zoom + 0.05 } ?? lenses.first
    }
}

enum TimeFormat {
    static func recording(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
}
