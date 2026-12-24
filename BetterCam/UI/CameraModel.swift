import AVFoundation
import Photos
import SwiftUI
import UIKit

/// Holds what the interface shows and passes the person's actions to the camera.
@MainActor
final class CameraModel: ObservableObject {
    enum Access { case unknown, granted, denied }
    enum RecordingState { case idle, starting, recording, paused, saving }

    struct FocusMark: Equatable {
        var point: CGPoint
        var locked: Bool
        var id = UUID()
    }

    @Published var access = Access.unknown
    @Published private(set) var mode: CaptureMode = .photo
    @Published private(set) var position: CameraPosition = .back
    @Published private(set) var capabilities = CameraCapabilities()
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var recording = RecordingState.idle
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var countdown: Int?
    @Published private(set) var focus: FocusMark?
    @Published private(set) var exposure: Float = 0
    @Published private(set) var iconRotation: Double = 0
    @Published private(set) var shutterBlink = false
    @Published private(set) var isReady = false
    @Published private(set) var blockedMessage: String?
    @Published private(set) var toast: String?
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var lastResult = "none"
    @Published private(set) var capturingLive = 0
    @Published var showsSettings = false
    @Published var torch = false { didSet { if torch != oldValue { camera.setTorch(torch) } } }

    // Choices that are remembered between launches.
    @Published var flash = Stored.value("flash", default: FlashSetting.auto) { didSet { Stored.save(flash, "flash") } }
    @Published var timer = Stored.value("timer", default: TimerSetting.off) { didSet { Stored.save(timer, "timer") } }
    @Published var aspect = Stored.value("aspect", default: PhotoAspect.fourThree) { didSet { Stored.save(aspect, "aspect") } }
    @Published var quality = Stored.value("quality", default: VideoQuality.hd30) { didSet { Stored.save(quality, "quality") } }
    @Published var livePhoto = Stored.flag("live", default: true) { didSet { Stored.save(livePhoto, "live") } }
    @Published var showsGrid = Stored.flag("grid", default: false) { didSet { Stored.save(showsGrid, "grid") } }
    @Published var mirrorFront = Stored.flag("mirrorFront", default: false) { didSet { Stored.save(mirrorFront, "mirrorFront") } }

    let camera: CameraBackend
    private var clock: Timer?
    private var segmentStart: Date?
    private var accumulated: Double = 0
    private var countdownTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var focusTask: Task<Void, Never>?
    private var pinchStart: CGFloat = 1
    private var saveTask = UIBackgroundTaskIdentifier.invalid
    private let shutterHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let selectionHaptic = UISelectionFeedbackGenerator()

    var isRecording: Bool { recording == .recording || recording == .paused }
    var isBusy: Bool { recording != .idle || countdown != nil }
    var canFlip: Bool {
        switch recording {
        case .idle: return countdown == nil
        case .recording, .paused: return mode.canFlipWhileRecording
        case .starting, .saving: return false
        }
    }
    /// Live Photos are recorded in 4:3 only, because the movie half cannot be cropped to match.
    var liveIsOn: Bool { livePhoto && mode == .photo && aspect == .fourThree && capabilities.supportsLivePhoto }

    init() {
        #if targetEnvironment(simulator)
        camera = SimulatedCamera()
        #else
        camera = CameraEngine()
        #endif
        camera.onEvent = { [weak self] event in self?.handle(event) }
        connectPreview()
    }

    // MARK: Start-up

    func start() async {
        #if targetEnvironment(simulator)
        access = .granted
        configure()
        #else
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            access = .denied
            return
        }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        access = .granted
        configure()
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        await refreshThumbnail()
        #endif
    }

    func enteredBackground() {
        countdownTask?.cancel()
        countdown = nil
        if isRecording || recording == .starting {
            beginSaving()
            camera.stopRecording(note: "Recording was saved when you left the app.")
            recording = .saving
        }
    }

    func becameActive() {
        guard access == .granted else {
            if access == .denied, AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                Task { await start() }
            }
            return
        }
        camera.resumeIfNeeded()
        Task { await refreshThumbnail() }
    }

    private func configure() {
        isReady = false
        exposure = 0
        focus = nil
        camera.previewView.coverForChange()
        camera.configure(CaptureConfiguration(mode: mode, position: position, quality: quality,
                                              livePhoto: livePhoto && aspect == .fourThree,
                                              mirrorFront: mirrorFront))
    }

    /// Call after changing a setting that the camera session depends on.
    func applySettings() {
        guard !isBusy else { return }
        configure()
    }

    private func connectPreview() {
        let view = camera.previewView
        view.onTap = { [weak self] point, device in self?.tapFocus(point, device: device, lock: false) }
        view.onLongPress = { [weak self] point, device in self?.tapFocus(point, device: device, lock: true) }
        view.onPinch = { [weak self] scale, began in
            guard let self else { return }
            if began { pinchStart = zoom }
            setZoom(pinchStart * scale)
        }
        view.onVerticalDrag = { [weak self] velocity in
            guard let self, focus != nil else { return }
            setExposure(exposure - Float(velocity) / 12_000)
        }
        view.onSwipe = { [weak self] direction in
            guard let self else { return }
            switch direction {
            case .left: if let next = mode.next { select(next) }
            case .right: if let previous = mode.previous { select(previous) }
            case .up: if focus == nil, !isBusy { withAnimation(.snappy) { self.showsSettings = true } }
            case .down: withAnimation(.snappy) { self.showsSettings = false }
            default: break
            }
        }
        view.onHardwareButton = { [weak self] pressed in if !pressed { self?.shutter() } }
    }

    // MARK: Actions

    func select(_ newMode: CaptureMode) {
        guard newMode != mode, !isBusy else { return }
        selectionHaptic.selectionChanged()
        withAnimation(.snappy) {
            mode = newMode
            showsSettings = false
            focus = nil
        }
        exposure = 0
        torch = false
        configure()
    }

    func flip() {
        guard canFlip else { return }
        shutterHaptic.impactOccurred(intensity: 0.6)
        let target = position.opposite
        // An instant flip needs no cover. Otherwise the picture is hidden while the other camera starts.
        if !capabilities.instantFlip { camera.previewView.coverForChange() }
        position = target
        focus = nil
        exposure = 0
        camera.flip(to: target)
    }

    func shutter() {
        guard access == .granted, isReady else { return }
        if countdown != nil {
            countdownTask?.cancel()
            countdown = nil
            return
        }
        if isRecording { stopRecording(); return }
        guard recording == .idle else { return }
        withAnimation(.snappy) { showsSettings = false }
        guard timer != .off else { fire(); return }
        countdownTask = Task { [weak self] in
            guard let seconds = self?.timer.rawValue else { return }
            for remaining in stride(from: seconds, to: 0, by: -1) {
                self?.countdown = remaining
                self?.selectionHaptic.selectionChanged()
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            self?.countdown = nil
            self?.fire()
        }
    }

    private func fire() {
        if mode.isMovie {
            recording = .starting
            UIApplication.shared.isIdleTimerDisabled = true
            shutterHaptic.impactOccurred()
            camera.startRecording()
        } else {
            camera.capturePhoto(PhotoRequest(flash: flash, livePhoto: liveIsOn, aspect: mode == .photo ? aspect : .fourThree,
                                             portrait: mode == .portrait))
        }
    }

    private func stopRecording() {
        shutterHaptic.impactOccurred()
        beginSaving()
        recording = .saving
        stopClock()
        camera.stopRecording(note: nil)
    }

    func togglePause() {
        guard mode.canPause else { return }
        if recording == .recording {
            camera.pauseRecording()
            stopClock()
            recording = .paused
        } else if recording == .paused {
            camera.resumeRecording()
            startClock()
            recording = .recording
        }
        shutterHaptic.impactOccurred(intensity: 0.6)
    }

    func takeStill() {
        guard recording == .recording, mode == .video else { return }
        camera.captureStillFromVideo()
    }

    func setZoom(_ value: CGFloat, animated: Bool = false) {
        let limited = min(max(value, capabilities.minZoom), capabilities.maxZoom)
        guard limited != zoom else { return }
        zoom = limited
        camera.setZoom(limited, animated: animated)
    }

    func choose(_ lens: LensOption) {
        selectionHaptic.selectionChanged()
        withAnimation(.snappy) { setZoom(lens.zoom, animated: true) }
    }

    func setExposure(_ value: Float) {
        exposure = min(max(value, capabilities.minExposureBias), capabilities.maxExposureBias)
        camera.setExposureBias(exposure)
        if focus != nil { scheduleFocusHide() }
    }

    private func tapFocus(_ point: CGPoint, device: CGPoint, lock: Bool) {
        if showsSettings {
            withAnimation(.snappy) { showsSettings = false }
            return
        }
        exposure = 0
        camera.setExposureBias(0)
        focus = FocusMark(point: point, locked: lock)
        camera.focus(at: device, lock: lock)
        if lock { shutterHaptic.impactOccurred() }
        scheduleFocusHide()
    }

    private func scheduleFocusHide() {
        focusTask?.cancel()
        guard focus?.locked == false else { return }
        focusTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { withAnimation { self?.focus = nil } }
        }
    }

    // MARK: Camera events

    private func handle(_ event: CameraEvent) {
        switch event {
        case .ready(let new):
            update(new)
            isReady = true
            blockedMessage = nil
            camera.previewView.uncover()
        case .capabilitiesChanged(let new):
            update(new)
            camera.previewView.uncover()
        case .recordingStarted:
            guard recording == .starting else { return }
            recording = .recording
            accumulated = 0
            elapsed = 0
            startClock()
        case .recordingFinished(let movie):
            finish(movie)
        case .recordingFailed(let message):
            endRecording()
            endSaving()
            lastResult = "failed"
            show(message)
        case .shutterFired:
            shutterHaptic.impactOccurred(intensity: 0.8)
            blink()
        case .photoCaptured(let photo):
            save(photo)
        case .photoFailed(let message):
            show(message)
        case .interfaceRotation(let degrees):
            rotateIcons(to: degrees)
        case .focusReset:
            exposure = 0
            withAnimation { focus = nil }
        case .interrupted(let message):
            blockedMessage = message
        case .resumed:
            blockedMessage = nil
        case .unavailable(let message):
            blockedMessage = message
            camera.previewView.uncover()
        }
    }

    private func update(_ new: CameraCapabilities) {
        capabilities = new
        position = new.position
        zoom = new.zoom
        if mode == .video, !new.videoQualities.contains(quality) { quality = .hd30 }
    }

    private func rotateIcons(to degrees: Double) {
        // Take the short way round.
        var target = degrees
        while target - iconRotation > 180 { target -= 360 }
        while target - iconRotation < -180 { target += 360 }
        withAnimation(.easeInOut(duration: 0.3)) { iconRotation = target }
    }

    private func blink() {
        shutterBlink = true
        withAnimation(.easeOut(duration: 0.25)) { shutterBlink = false }
        if liveIsOn {
            capturingLive += 1
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                capturingLive = max(0, capturingLive - 1)
            }
        }
    }

    private func finish(_ movie: RecordedMovie) {
        endRecording()
        Task {
            if let image = await PhotoLibrary.thumbnail(ofMovie: movie.url) { thumbnail = image }
            #if targetEnvironment(simulator)
            // Kept where the build can collect it and check the file.
            let folder = PhotoLibrary.documents.appendingPathComponent("Recordings", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.moveItem(
                at: movie.url, to: folder.appendingPathComponent("\(mode.rawValue)-\(PhotoLibrary.stamp()).mov"))
            #else
            do { try await PhotoLibrary.save(movie: movie.url) } catch { show(error.localizedDescription) }
            #endif
            lastResult = String(format: "movie duration=%.1f flips=%d", movie.duration, movie.flips)
            if let note = movie.note { show(note) }
            endSaving()
        }
    }

    private func save(_ photo: CapturedPhoto) {
        beginSaving()
        Task {
            thumbnail = await UIImage(data: photo.data)?.byPreparingThumbnail(ofSize: CGSize(width: 300, height: 300))
                ?? thumbnail
            #if !targetEnvironment(simulator)
            do { try await PhotoLibrary.save(photo: photo) } catch { show(error.localizedDescription) }
            #endif
            lastResult = "photo"
            if !isBusy { endSaving() }
        }
    }

    private func endRecording() {
        stopClock()
        recording = .idle
        elapsed = 0
        accumulated = 0
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: Clock, messages and background time

    private func startClock() {
        segmentStart = Date()
        clock?.invalidate()
        clock = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let start = self.segmentStart else { return }
                self.elapsed = self.accumulated + Date().timeIntervalSince(start)
            }
        }
    }

    private func stopClock() {
        clock?.invalidate()
        clock = nil
        if let start = segmentStart { accumulated += Date().timeIntervalSince(start) }
        segmentStart = nil
    }

    func show(_ message: String) {
        withAnimation { toast = message }
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { withAnimation { self?.toast = nil } }
        }
    }

    /// Asks iOS for time to finish writing if the app is closed now.
    private func beginSaving() {
        guard saveTask == .invalid else { return }
        saveTask = UIApplication.shared.beginBackgroundTask(withName: "Saving") { [weak self] in
            MainActor.assumeIsolated { self?.endSaving() }
        }
    }

    private func endSaving() {
        guard saveTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(saveTask)
        saveTask = .invalid
    }

    func refreshThumbnail() async {
        #if !targetEnvironment(simulator)
        guard let newest = PhotoLibrary.recentAssets(limit: 1).first else { return }
        if let image = await PhotoLibrary.image(for: newest, size: CGSize(width: 200, height: 200)) { thumbnail = image }
        #endif
    }
}

/// Remembers choices between launches.
private enum Stored {
    static func value<Choice: RawRepresentable>(_ key: String, default fallback: Choice) -> Choice {
        (UserDefaults.standard.object(forKey: key) as? Choice.RawValue).flatMap(Choice.init(rawValue:)) ?? fallback
    }
    static func flag(_ key: String, default fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
    static func save<Choice: RawRepresentable>(_ choice: Choice, _ key: String) {
        UserDefaults.standard.set(choice.rawValue, forKey: key)
    }
    static func save(_ flag: Bool, _ key: String) { UserDefaults.standard.set(flag, forKey: key) }
}
