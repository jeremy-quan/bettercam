import AVFoundation
import XCTest
@testable import BetterCam

/// Drives the real recording code with generated media and inspects the movies it writes.
final class RecordingPipelineTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.data")
    private let origin = CMTime(value: 1_000 * 48_000, timescale: 48_000)

    private enum Action { case flip(CameraPosition), pause, resume }

    private struct Report {
        var output: RecordingPipeline.Output
        var videoTimes: [Double]
        /// Which camera each frame came from, read back from the frame's colour.
        var cameras: [CameraPosition]
        var videoDuration: Double
        var audioDuration: Double?
        var size: CGSize
    }

    private func time(_ seconds: Double) -> CMTime {
        CMTimeAdd(origin, CMTime(seconds: seconds, preferredTimescale: 48_000))
    }

    private func outputURL(_ name: String) throws -> URL {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TestOutput", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(name).mov")
    }

    /// Runs a recording. `frontOffset` shifts the front camera's frames in time, as real sensors do.
    /// `lateFrames` delivers video that many frames after its audio, as stabilization does.
    private func record(_ name: String, seconds: Double, actions: [(Double, Action)] = [],
                        start: CameraPosition = .back, frameRate: Int = 30, audio: Bool = true,
                        frontOffset: Double = 0.007, frontScale: Int = 1, lateFrames: Int = 0,
                        timeLapse: Double? = nil, landscape: Bool = false,
                        missingSound: ClosedRange<Double>? = nil, live: Bool = true) async throws -> Report {
        let width = landscape ? 640 : 360
        let height = landscape ? 360 : 640
        let settings = RecordingPipeline.Settings(
            url: try outputURL(name), width: width, height: height, frameRate: frameRate,
            bitRate: 2_000_000, codec: .h264, audio: audio ? .init() : nil,
            timeLapseInterval: timeLapse, realTime: live, drainTimeout: 5)
        let pipeline = try RecordingPipeline(settings: settings, position: start, startTime: origin, queue: queue)
        let back = SyntheticMedia(width: width, height: height)
        let front = SyntheticMedia(width: width * frontScale, height: height * frontScale)

        enum Item { case video(CameraPosition, Double), audio(Double, CMTime), action(Action, Double) }
        var schedule: [(Double, Item)] = actions.map { ($0.0, .action($0.1, $0.0)) }
        let tail = 0.4 // media that keeps arriving after stop
        let delay = Double(lateFrames) / Double(frameRate)
        for index in 0..<Int((seconds + tail) * Double(frameRate)) {
            let base = Double(index) / Double(frameRate)
            schedule.append((base + delay, .video(.back, base)))
            schedule.append((base + frontOffset + delay, .video(.front, base + frontOffset)))
        }
        for index in 0..<Int((seconds + tail) * 48_000 / 1_024) {
            let stamp = CMTimeAdd(origin, CMTime(value: CMTimeValue(index * 1_024), timescale: 48_000))
            let base = Double(index * 1_024) / 48_000
            if missingSound?.contains(base) == true { continue }
            schedule.append((base, .audio(base, stamp)))
        }
        let ordered = schedule.enumerated().sorted {
            $0.element.0 == $1.element.0 ? $0.offset < $1.offset : $0.element.0 < $1.element.0
        }.map(\.element)

        let finished = expectation(description: "\(name) finished")
        let box = ResultBox()
        var stopped = false
        let began = Date()
        var fedEarly = Set<Int>()
        func feedAudio(_ stamp: CMTime) throws {
            let sample = try XCTUnwrap(SyntheticMedia.tone(at: stamp, samples: 1_024))
            queue.sync { pipeline.appendAudio(sample) }
        }
        /// Sound keeps arriving while the encoder is busy, as it does from a real microphone.
        func feedNextAudio(after index: Int) throws {
            for next in ordered.indices where next > index && !fedEarly.contains(next) {
                if ordered[next].0 >= seconds { return }
                switch ordered[next].1 {
                case .action: return
                case .video: continue
                case .audio(_, let stamp):
                    fedEarly.insert(next)
                    try feedAudio(stamp)
                    return
                }
            }
        }
        for (index, (when, item)) in ordered.enumerated() where !fedEarly.contains(index) {
            if live {
                // Same writer mode and same pace as a real recording.
                let early = when - Date().timeIntervalSince(began)
                if early > 0 { try await Task.sleep(for: .seconds(early)) }
            }
            if !stopped, when >= seconds {
                stopped = true
                pipeline.stop(at: time(seconds)) { box.value = $0; finished.fulfill() }
            }
            // Sound is never held back. Only video waits for the encoder.
            if case .audio(_, let stamp) = item {
                try feedAudio(stamp)
                continue
            }
            var waited = 0
            while !queue.sync(execute: { pipeline.isReadyForMoreMedia }), waited < 2_000 {
                usleep(1_000)
                waited += 1
                if waited % 5 == 0 { try feedNextAudio(after: index) }
            }
            XCTAssertLessThan(waited, 2_000, "The recorder stalled in \(name)")
            switch item {
            case .action(.flip(let position), let at): pipeline.flip(to: position, at: time(at))
            case .action(.pause, let at): pipeline.pause(at: time(at))
            case .action(.resume, let at): pipeline.resume(at: time(at))
            case .video(let position, let at):
                let media = position == .back ? back : front
                let sample = try XCTUnwrap(media.frame(from: position, at: time(at)))
                queue.sync { pipeline.appendVideo(sample, from: position) }
            case .audio: break
            }
        }
        await fulfillment(of: [finished], timeout: 30)
        return try await inspect(try XCTUnwrap(box.value).get())
    }

    private final class ResultBox: @unchecked Sendable {
        var value: Result<RecordingPipeline.Output, Error>?
    }

    private func inspect(_ output: RecordingPipeline.Output) async throws -> Report {
        let asset = AVURLAsset(url: output.url)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(videoTracks.count, 1, "The movie must have exactly one video track")
        let track = try XCTUnwrap(videoTracks.first)
        let size = try await track.load(.naturalSize)
        let videoRange = try await track.load(.timeRange)
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let audioRange = try await audioTrack?.load(.timeRange)

        let reader = try AVAssetReader(asset: asset)
        let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(trackOutput)
        XCTAssertTrue(reader.startReading())
        var times: [Double] = []
        var cameras: [CameraPosition] = []
        while let sample = trackOutput.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
            cameras.append(camera(in: buffer))
        }
        XCTAssertEqual(reader.status, .completed)
        return Report(output: output, videoTimes: times, cameras: cameras,
                      videoDuration: videoRange.duration.seconds,
                      audioDuration: audioRange?.duration.seconds, size: size)
    }

    private func camera(in buffer: CVPixelBuffer) -> CameraPosition {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        var blueWins = 0
        // Three rows, so the moving bar cannot hide the background in more than one.
        for row in [height / 8, height / 2, height * 7 / 8] {
            let pixel = base.advanced(by: row * bytesPerRow + 40 * 4)
            if pixel[0] > pixel[2] { blueWins += 1 }
        }
        return blueWins >= 2 ? .back : .front
    }

    private func assertContinuous(_ report: Report, seconds: Double, frameRate: Double = 30,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let gaps = zip(report.videoTimes.dropFirst(), report.videoTimes).map { $0 - $1 }
        XCTAssertTrue(gaps.allSatisfy { $0 > 0 }, "Timestamps must always increase", file: file, line: line)
        XCTAssertLessThan(gaps.max() ?? 0, 2.5 / frameRate, "Gap in the video", file: file, line: line)
        XCTAssertEqual(report.videoDuration, seconds, accuracy: 0.1, file: file, line: line)
        if let audio = report.audioDuration {
            XCTAssertEqual(audio, report.videoDuration, accuracy: 0.05, "Audio and video differ",
                           file: file, line: line)
        }
        XCTAssertEqual(report.output.droppedFrames, 0, file: file, line: line)
    }

    private func changes(_ cameras: [CameraPosition]) -> [CameraPosition] {
        cameras.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }

    // MARK: Tests

    func testPlainRecording() async throws {
        let report = try await record("plain", seconds: 2)
        assertContinuous(report, seconds: 2)
        XCTAssertEqual(changes(report.cameras), [.back])
        XCTAssertNotNil(report.audioDuration)
        XCTAssertEqual(report.size, CGSize(width: 360, height: 640))
    }

    func testRepeatedFlipsMakeOneContinuousMovie() async throws {
        let flips: [(Double, Action)] = [(0.8, .flip(.front)), (1.7, .flip(.back)), (2.2, .flip(.front)),
                                         (3.1, .flip(.back)), (4.05, .flip(.front))]
        let report = try await record("flips", seconds: 5, actions: flips)
        assertContinuous(report, seconds: 5)
        XCTAssertEqual(changes(report.cameras), [.back, .front, .back, .front, .back, .front])
        XCTAssertEqual(report.output.flips, 5)
        // Each cut has to land where the flip was made.
        let first = zip(report.videoTimes, report.cameras).first { $0.1 == .front }!.0
        XCTAssertEqual(first - report.videoTimes[0], 0.8, accuracy: 0.07)
    }

    func testVeryFastFlips() async throws {
        let flips = (1...20).map { (Double($0) * 0.1, Action.flip($0 % 2 == 1 ? .front : .back)) }
        let report = try await record("fast-flips", seconds: 2.5, actions: flips)
        assertContinuous(report, seconds: 2.5)
        XCTAssertEqual(report.output.flips, 20)
    }

    func testFlipBeforeFirstFrame() async throws {
        let report = try await record("flip-first", seconds: 1, actions: [(0, .flip(.front))])
        assertContinuous(report, seconds: 1)
        XCTAssertEqual(changes(report.cameras), [.front])
    }

    func testStopRightAfterFlip() async throws {
        let report = try await record("flip-stop", seconds: 1.5, actions: [(1.45, .flip(.front))])
        assertContinuous(report, seconds: 1.5)
    }

    func testStartOnFrontCamera() async throws {
        let report = try await record("front-start", seconds: 1.5, actions: [(0.7, .flip(.back))], start: .front)
        assertContinuous(report, seconds: 1.5)
        XCTAssertEqual(changes(report.cameras), [.front, .back])
    }

    func testPauseIsRemovedFromMovie() async throws {
        let report = try await record("pause", seconds: 4, actions: [(1, .pause), (2.5, .resume)])
        assertContinuous(report, seconds: 2.5)
    }

    func testFlipWhilePaused() async throws {
        let report = try await record("pause-flip", seconds: 4,
                                      actions: [(1, .pause), (1.5, .flip(.front)), (2, .resume), (3, .pause), (3.3, .resume)])
        assertContinuous(report, seconds: 2.7)
        XCTAssertEqual(changes(report.cameras), [.back, .front])
    }

    func testManyPausesStayInSync() async throws {
        let actions = (0..<10).flatMap { index -> [(Double, Action)] in
            [(0.3 + Double(index) * 0.5, .pause), (0.507 + Double(index) * 0.5, .resume)]
        }
        let report = try await record("many-pauses", seconds: 5.5, actions: actions)
        assertContinuous(report, seconds: 5.5 - 10 * 0.207)
    }

    func testMissingSoundBecomesSilence() async throws {
        let report = try await record("missing-sound", seconds: 3, missingSound: 1.0...1.4)
        assertContinuous(report, seconds: 3)
        XCTAssertEqual(report.output.filledSilence, 0.4, accuracy: 0.03)
        let before = try await loudness(of: report.output.url, from: 0.5, to: 0.9)
        let during = try await loudness(of: report.output.url, from: 1.1, to: 1.3)
        let after = try await loudness(of: report.output.url, from: 1.5, to: 1.9)
        XCTAssertGreaterThan(before, 500)
        XCTAssertLessThan(during, 100, "The gap must stay where it happened")
        XCTAssertGreaterThan(after, 500)
    }

    /// Average sample size between two times, read back from the movie.
    private func loudness(of url: URL, from start: Double, to end: Double) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                       end: CMTime(seconds: end, preferredTimescale: 48_000))
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var total = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sample) {
            var values = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            values.withUnsafeMutableBytes {
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }
            total += values.reduce(0) { $0 + abs(Double($1)) }
            count += values.count
        }
        return count == 0 ? 0 : total / Double(count)
    }

    func testStopWhilePaused() async throws {
        let report = try await record("pause-stop", seconds: 3, actions: [(1.5, .pause)])
        assertContinuous(report, seconds: 1.5)
    }

    func testLateVideoFromStabilizationKeepsTheEnd() async throws {
        let report = try await record("late", seconds: 3, actions: [(1.5, .flip(.front))], lateFrames: 8)
        assertContinuous(report, seconds: 3)
        XCTAssertEqual(changes(report.cameras), [.back, .front])
    }

    func testDifferentFrontCameraSizeIsConformed() async throws {
        let report = try await record("scaled", seconds: 2, actions: [(1, .flip(.front))], frontScale: 2)
        assertContinuous(report, seconds: 2)
        XCTAssertEqual(report.size, CGSize(width: 360, height: 640))
        XCTAssertEqual(changes(report.cameras), [.back, .front])
    }

    func testSixtyFramesPerSecond() async throws {
        let report = try await record("sixty", seconds: 2, actions: [(1, .flip(.front))], frameRate: 60)
        assertContinuous(report, seconds: 2, frameRate: 60)
        XCTAssertGreaterThan(report.videoTimes.count, 115)
    }

    func testLandscapeWithoutMicrophone() async throws {
        let report = try await record("landscape-silent", seconds: 1.5, actions: [(0.7, .flip(.front))],
                                      audio: false, landscape: true)
        assertContinuous(report, seconds: 1.5)
        XCTAssertNil(report.audioDuration)
        XCTAssertEqual(report.size, CGSize(width: 640, height: 360))
    }

    func testTimeLapseWithFlip() async throws {
        let report = try await record("timelapse", seconds: 10, actions: [(5, .flip(.front))], timeLapse: 0.5)
        XCTAssertEqual(report.videoTimes.count, 20, accuracy: 1)
        XCTAssertEqual(report.videoDuration, 20.0 / 30.0, accuracy: 0.05)
        XCTAssertNil(report.audioDuration)
        XCTAssertEqual(changes(report.cameras), [.back, .front])
    }

    func testStoppingWithoutFramesReportsAnError() async throws {
        let settings = RecordingPipeline.Settings(url: try outputURL("empty"), width: 360, height: 640,
                                                  frameRate: 30, bitRate: 1_000_000, codec: .h264,
                                                  audio: nil, drainTimeout: 0.1)
        let pipeline = try RecordingPipeline(settings: settings, position: .back, startTime: origin, queue: queue)
        let finished = expectation(description: "finished")
        let box = ResultBox()
        pipeline.stop(at: time(0.1)) { box.value = $0; finished.fulfill() }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertThrowsError(try XCTUnwrap(box.value).get())
    }

    func testLongTimeLapseIsShortened() async throws {
        XCTAssertEqual(TimeLapseCondenser.speedUp(for: 30), 1)
        XCTAssertEqual(TimeLapseCondenser.speedUp(for: 41), 2)
        XCTAssertEqual(TimeLapseCondenser.speedUp(for: 240), 8)
        let report = try await record("condense", seconds: 42, audio: false, live: false)
        let result = await TimeLapseCondenser.condense(report.output.url, duration: report.output.duration)
        XCTAssertEqual(result.duration, 21, accuracy: 0.2)
        let actual = try await AVURLAsset(url: result.url).load(.duration).seconds
        XCTAssertEqual(actual, 21, accuracy: 0.3)
    }
}
