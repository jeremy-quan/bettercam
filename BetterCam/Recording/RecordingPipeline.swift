import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Writes frames from two cameras and one microphone into a single movie.
///
/// Both cameras deliver frames all the time. The pipeline keeps a timeline of flips and pauses,
/// and uses each frame's own timestamp to decide whether it belongs in the movie. This stays
/// correct when stabilization delivers frames late. It has no dependency on camera hardware.
///
/// Every `append` call must happen on `queue`. Other methods can be called from anywhere.
final class RecordingPipeline: @unchecked Sendable {
    struct Audio: Sendable {
        var sampleRate: Double = 48_000
        var channels: Int = 1
    }

    struct Settings: Sendable {
        var url: URL
        /// Upright size of the movie.
        var width: Int
        var height: Int
        var frameRate: Int
        var bitRate: Int
        var codec: AVVideoCodecType = .hevc
        var audio: Audio?
        /// Seconds between captured frames. Setting it makes the movie a time-lapse.
        var timeLapseInterval: Double?
        var realTime = true
        /// How long to wait for late frames after stopping.
        var drainTimeout: Double = 1.5
    }

    enum PipelineError: LocalizedError {
        case cannotStart(String)
        case noFrames
        case writer(String)

        var errorDescription: String? {
            switch self {
            case .cannotStart(let reason): return "Recording could not start. \(reason)"
            case .noFrames: return "The recording was too short to save."
            case .writer(let reason): return "The recording stopped unexpectedly. \(reason)"
            }
        }
    }

    struct Output: Sendable {
        var url: URL
        var duration: Double
        var frames: Int
        var droppedFrames: Int
        var flips: Int
        /// Seconds of silence added where sound was missing.
        var filledSilence: Double
        /// Longest time one frame took to hand to the encoder, and longest wait between camera frames.
        var slowestAppend: Double
        var longestCameraGap: Double

        var summary: String {
            String(format: "%d frames, %d dropped, %d flips, %.2f s, silence added %.3f s, slowest append %.3f s, longest camera gap %.3f s",
                   frames, droppedFrames, flips, duration, filledSilence, slowestAppend, longestCameraGap)
        }
    }

    typealias Completion = @Sendable (Result<Output, Error>) -> Void

    private enum State { case recording, stopping, finished }
    private struct Pause { var start: CMTime; var end: CMTime? }

    static let timeLapsePlaybackRate: Int32 = 30

    let settings: Settings
    private let queue: DispatchQueue
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let conformer: FrameConformer

    private var state = State.recording
    private let startTime: CMTime
    private var stopTime: CMTime?
    private var sources: [(time: CMTime, position: CameraPosition)]
    private var pauses: [Pause] = []
    private var sessionStarted = false
    private var firstVideoTime = CMTime.invalid
    private var lastVideoTime = CMTime.invalid
    /// Sound is written as one unbroken run of samples counted from `startTime`. The file writer
    /// closes any gap it is given, which would make everything after it play early.
    private var audioFrames: Int64 = 0
    private var silentFrames: Int64 = 0
    private static let audioTolerance = 0.010
    private var slowestAppend = 0.0
    private var longestCameraGap = 0.0
    private var lastArrival: DispatchTime?
    private var pendingAudio: [CMSampleBuffer] = []
    /// Frames waiting for the encoder. Kept short because the cameras have few buffers to lend.
    private var pendingVideo: [(buffer: CVPixelBuffer, time: CMTime)] = []
    private static let maxPendingVideo = 6
    private var videoFinished = false
    private var audioFinished = false
    private var videoReachedStop = false
    private var audioReachedStop = false
    private var frameCount = 0
    private var droppedFrames = 0
    private var flipCount = 0
    private var nextTimeLapseTime: CMTime?
    private var completion: Completion?

    /// Called once on `queue` if the writer fails while recording.
    var onFailure: (@Sendable (Error) -> Void)?
    private var reportedFailure = false

    init(settings: Settings, position: CameraPosition, startTime: CMTime, queue: DispatchQueue) throws {
        self.settings = settings
        self.queue = queue
        self.startTime = startTime
        self.sources = [(startTime, position)]
        conformer = FrameConformer(width: settings.width, height: settings.height)

        try? FileManager.default.removeItem(at: settings.url)
        writer = try AVAssetWriter(outputURL: settings.url, fileType: .mov)
        // Leaves a mostly recoverable file behind if the app is killed mid-recording.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        writer.metadata = Self.metadata()

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: settings.bitRate,
            AVVideoExpectedSourceFrameRateKey: settings.frameRate,
            AVVideoMaxKeyFrameIntervalDurationKey: 1
        ]
        if settings.codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: settings.codec,
            AVVideoWidthKey: settings.width,
            AVVideoHeightKey: settings.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compression
        ]
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw PipelineError.cannotStart("This video format is not supported.")
        }
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = settings.realTime
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput,
                                                       sourcePixelBufferAttributes: nil)
        guard writer.canAdd(videoInput) else {
            throw PipelineError.cannotStart("The video track could not be added.")
        }
        writer.add(videoInput)

        if let audio = settings.audio, settings.timeLapseInterval == nil {
            let channels = min(max(audio.channels, 1), 2)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: min(max(audio.sampleRate, 8_000), 48_000),
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRatePerChannelKey: audio.sampleRate >= 44_100 ? 96_000 : 32_000
            ])
            input.expectsMediaDataInRealTime = settings.realTime
            guard writer.canAdd(input) else {
                throw PipelineError.cannotStart("The audio track could not be added.")
            }
            writer.add(input)
            audioInput = input
        } else {
            audioInput = nil
        }

        guard writer.startWriting() else {
            throw PipelineError.cannotStart(writer.error?.localizedDescription ?? "")
        }
    }

    // MARK: Control

    /// Uses frames from `position` for everything captured at or after `time`.
    func flip(to position: CameraPosition, at time: CMTime) {
        queue.async { [self] in
            guard state == .recording, let last = sources.last, last.position != position else { return }
            sources.append((CMTimeMaximum(time, last.time), position))
            flipCount += 1
        }
    }

    func pause(at time: CMTime) {
        queue.async { [self] in
            guard state == .recording, pauses.last.map({ $0.end != nil }) ?? true else { return }
            pauses.append(Pause(start: CMTimeMaximum(time, startTime), end: nil))
        }
    }

    func resume(at time: CMTime) {
        queue.async { [self] in
            guard state == .recording, let last = pauses.last, last.end == nil else { return }
            pauses[pauses.count - 1].end = CMTimeMaximum(time, last.start)
        }
    }

    /// Ends the movie at `time`. Frames captured before then that arrive late are still included.
    func stop(at time: CMTime, completion: @escaping Completion) {
        queue.async { [self] in
            guard state == .recording else { return }
            state = .stopping
            self.completion = completion
            stopTime = time
            if let last = pauses.last, last.end == nil {
                // Nothing after the pause belongs in the movie.
                finish()
                return
            }
            audioReachedStop = audioInput == nil
            queue.asyncAfter(deadline: .now() + settings.drainTimeout) { [weak self] in self?.finish() }
        }
    }

    /// Whether another frame and audio buffer can be added now. Used when feeding faster than real time.
    var isReadyForMoreMedia: Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        if state == .finished { return true }
        drain()
        return pendingVideo.isEmpty && videoInput.isReadyForMoreMediaData
    }

    // MARK: Frames

    func appendVideo(_ sampleBuffer: CMSampleBuffer, from position: CameraPosition) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard state != .finished,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let arrival = DispatchTime.now()
        if let lastArrival {
            longestCameraGap = max(longestCameraGap, Double(arrival.uptimeNanoseconds - lastArrival.uptimeNanoseconds) / 1e9)
        }
        lastArrival = arrival
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time.isNumeric, time >= startTime else { return }

        if let stopTime, time >= stopTime {
            if position == source(at: stopTime) {
                videoReachedStop = true
                finishIfDrained()
            }
            return
        }
        guard source(at: time) == position, let movieTime = movieTime(for: time) else { return }

        let presentationTime: CMTime
        if let interval = settings.timeLapseInterval {
            if let next = nextTimeLapseTime, time < next { return }
            let step = CMTime(seconds: interval, preferredTimescale: 600)
            let following = CMTimeAdd(nextTimeLapseTime ?? time, step)
            nextTimeLapseTime = following > time ? following : CMTimeAdd(time, step)
            presentationTime = CMTime(value: CMTimeValue(frameCount), timescale: Self.timeLapsePlaybackRate)
        } else {
            presentationTime = movieTime
        }

        // Around a flip the two cameras can overlap by a frame. Time must only move forward.
        if lastVideoTime.isValid, presentationTime <= lastVideoTime { return }
        guard let frame = conformer.conform(pixelBuffer) else { droppedFrames += 1; return }
        guard writer.status == .writing else { reportWriterFailure(); return }

        if !sessionStarted {
            writer.startSession(atSourceTime: presentationTime)
            sessionStarted = true
            firstVideoTime = presentationTime
        }
        drainVideo()
        guard pendingVideo.count < Self.maxPendingVideo else { droppedFrames += 1; return }
        pendingVideo.append((frame, presentationTime))
        lastVideoTime = presentationTime
        frameCount += 1
        drain()
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard state != .finished, audioInput != nil else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let samples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard time.isNumeric, samples > 0,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let rate = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mSampleRate,
              rate > 0 else { return }

        if let stopTime, time >= stopTime {
            audioReachedStop = true
            finishIfDrained()
            return
        }
        let duration = CMTime(value: CMTimeValue(samples), timescale: CMTimeScale(rate))
        guard CMTimeAdd(time, duration) > startTime, let start = movieTime(for: time) else { return }

        // Compare where this sound belongs with where the written sound ends. Missing sound becomes
        // silence and overlap is trimmed. Tiny differences are clock jitter and are left alone.
        let offset = CMTimeSubtract(start, audioTime(rate)).seconds
        var skip = 0
        if offset > Self.audioTolerance {
            addSilence(frames: Int((offset * rate).rounded()), format: format, rate: rate)
        } else if offset < -Self.audioTolerance {
            skip = Int((-offset * rate).rounded())
            guard skip < samples else { return }
        }
        guard let buffer = Self.retimed(sampleBuffer, skipping: skip, of: samples, to: audioTime(rate), rate: rate) else { return }
        audioFrames += Int64(samples - skip)
        pendingAudio.append(buffer)
        drain()
    }

    /// Where the next written sample belongs.
    private func audioTime(_ rate: Double) -> CMTime {
        let scale = CMTimeScale(rate)
        return CMTimeAdd(CMTimeConvertScale(startTime, timescale: scale, method: .default),
                         CMTime(value: audioFrames, timescale: scale))
    }

    private func addSilence(frames: Int, format: CMFormatDescription, rate: Double) {
        guard let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return }
        let planes = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? Int(description.mChannelsPerFrame) : 1
        let frameSize = Int(description.mBytesPerFrame) * planes
        var remaining = frames
        while remaining > 0, frameSize > 0 {
            let count = min(remaining, Int(rate))
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count * frameSize,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: count * frameSize, flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block) == kCMBlockBufferNoErr, let block,
                CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                           dataLength: count * frameSize) == kCMBlockBufferNoErr else { return }
            var sample: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                sampleCount: count, presentationTimeStamp: audioTime(rate), packetDescriptions: nil,
                sampleBufferOut: &sample) == noErr, let sample else { return }
            pendingAudio.append(sample)
            audioFrames += Int64(count)
            silentFrames += Int64(count)
            remaining -= count
        }
    }

    // MARK: Timeline

    private func source(at time: CMTime) -> CameraPosition {
        (sources.last { $0.time <= time } ?? sources[0]).position
    }

    /// Converts a capture time into a movie time, or nil if the recording was paused then.
    private func movieTime(for time: CMTime) -> CMTime? {
        var result = time
        for pause in pauses where time >= pause.start {
            guard let end = pause.end, time >= end else { return nil }
            result = CMTimeSubtract(result, CMTimeSubtract(end, pause.start))
        }
        return result
    }

    private func drain() {
        drainVideo()
        drainAudio()
    }

    private func drainVideo() {
        guard sessionStarted, !videoFinished, writer.status == .writing else { return }
        while let next = pendingVideo.first, videoInput.isReadyForMoreMediaData {
            pendingVideo.removeFirst()
            let began = DispatchTime.now().uptimeNanoseconds
            let accepted = adaptor.append(next.buffer, withPresentationTime: next.time)
            slowestAppend = max(slowestAppend, Double(DispatchTime.now().uptimeNanoseconds - began) / 1e9)
            if !accepted { reportWriterFailure(); return }
        }
    }

    private func drainAudio() {
        guard sessionStarted, let audioInput, !audioFinished, writer.status == .writing else { return }
        while let next = pendingAudio.first, audioInput.isReadyForMoreMediaData {
            pendingAudio.removeFirst()
            let end = CMTimeAdd(CMSampleBufferGetPresentationTimeStamp(next), CMSampleBufferGetDuration(next))
            guard end > firstVideoTime else { continue }
            if !audioInput.append(next) { reportWriterFailure(); return }
        }
    }

    // MARK: Finishing

    private func finishIfDrained() {
        guard state == .stopping, videoReachedStop, audioReachedStop else { return }
        finish()
    }

    private func finish() {
        guard state == .stopping, let completion else { return }
        state = .finished
        self.completion = nil
        guard sessionStarted, frameCount > 0 else {
            if writer.status == .writing { writer.cancelWriting() }
            completion(.failure(PipelineError.noFrames))
            return
        }
        guard writer.status == .writing else {
            completion(.failure(PipelineError.writer(writer.error?.localizedDescription ?? "")))
            return
        }
        let rate = settings.timeLapseInterval == nil ? Int32(settings.frameRate) : Self.timeLapsePlaybackRate
        let end = CMTimeAdd(lastVideoTime, CMTime(value: 1, timescale: rate))
        let output = Output(url: settings.url, duration: CMTimeSubtract(end, firstVideoTime).seconds,
                            frames: frameCount, droppedFrames: droppedFrames, flips: flipCount,
                            filledSilence: Double(silentFrames) / (settings.audio?.sampleRate ?? 48_000),
                            slowestAppend: slowestAppend, longestCameraGap: longestCameraGap)
        writeRemaining(until: .now() + 5) { [self] in
            guard writer.status == .writing else {
                completion(.failure(PipelineError.writer(writer.error?.localizedDescription ?? "")))
                return
            }
            writer.endSession(atSourceTime: end)
            writer.finishWriting { [self] in
                if writer.status == .completed {
                    completion(.success(output))
                } else {
                    completion(.failure(PipelineError.writer(writer.error?.localizedDescription ?? "")))
                }
            }
        }
    }

    /// Hands the encoder everything still waiting, then closes both tracks.
    private func writeRemaining(until deadline: DispatchTime, then done: @escaping () -> Void) {
        drain()
        let expired = DispatchTime.now() >= deadline || writer.status != .writing
        // Closing a track as soon as it is complete lets the other one continue.
        if !videoFinished, pendingVideo.isEmpty || expired {
            videoFinished = true
            if writer.status == .writing { videoInput.markAsFinished() }
        }
        if !audioFinished, pendingAudio.isEmpty || audioInput == nil || expired {
            audioFinished = true
            if writer.status == .writing { audioInput?.markAsFinished() }
        }
        if videoFinished, audioFinished {
            done()
        } else {
            queue.asyncAfter(deadline: .now() + 0.01) { [self] in writeRemaining(until: deadline, then: done) }
        }
    }

    private func reportWriterFailure() {
        guard !reportedFailure else { return }
        reportedFailure = true
        onFailure?(PipelineError.writer(writer.error?.localizedDescription ?? "Unknown writer error."))
    }

    // MARK: Helpers

    private static func retimed(_ buffer: CMSampleBuffer, skipping skip: Int, of total: Int,
                                to time: CMTime, rate: Double) -> CMSampleBuffer? {
        var source = buffer
        if skip > 0 {
            var trimmed: CMSampleBuffer?
            let status = CMSampleBufferCopySampleBufferForRange(
                allocator: kCFAllocatorDefault, sampleBuffer: buffer,
                sampleRange: CFRange(location: skip, length: total - skip), sampleBufferOut: &trimmed)
            guard status == noErr, let trimmed else { return nil }
            source = trimmed
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: source, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleBufferOut: &result)
        return status == noErr ? result : nil
    }

    private static func metadata() -> [AVMetadataItem] {
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        return [
            item(.quickTimeMetadataCreationDate, ISO8601DateFormatter().string(from: Date())),
            item(.quickTimeMetadataSoftware, "BetterCam")
        ]
    }
}

/// Scales a frame to the movie's size when a camera delivers a different one.
/// Frames that already match are passed through untouched.
final class FrameConformer {
    private let width: Int
    private let height: Int
    private var session: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolFormat: OSType = 0

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    func conform(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        if sourceWidth == width, sourceHeight == height { return source }
        // A frame captured before the camera finished rotating would come out sideways.
        if (sourceWidth > sourceHeight) != (width > height) { return nil }

        if session == nil {
            var created: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created)
            guard let created else { return nil }
            VTSessionSetProperty(created, key: kVTPixelTransferPropertyKey_ScalingMode,
                                 value: kVTScalingMode_Trim)
            session = created
        }
        let format = CVPixelBufferGetPixelFormatType(source)
        if pool == nil || poolFormat != format {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            poolFormat = format
        }
        guard let session, let pool else { return nil }
        var output: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output)
        guard let output,
              VTPixelTransferSessionTransferImage(session, from: source, to: output) == noErr else { return nil }
        CVBufferPropagateAttachments(source, output)
        return output
    }
}
