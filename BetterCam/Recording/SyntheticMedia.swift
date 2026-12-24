import AVFoundation
import CoreMedia
import Foundation

/// Generates test frames and sound, used by the simulator camera and by the automated tests.
final class SyntheticMedia {
    let width: Int
    let height: Int
    private var pool: CVPixelBufferPool?

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
    }

    /// Back frames are blue and front frames are orange, with a light bar that moves over time.
    func frame(from position: CameraPosition, at time: CMTime) -> CMSampleBuffer? {
        guard let pool else { return nil }
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created)
        guard let buffer = created else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            // Pixels are stored as blue, green, red, alpha.
            var background: UInt32 = position == .back ? 0xFF1E_4FA8 : 0xFFD9_7A1E
            var bar: UInt32 = 0xFFF2_F2F2
            let barHeight = max(2, height / 24)
            let barTop = Int((time.seconds * 0.25).truncatingRemainder(dividingBy: 1) * Double(height - barHeight))
            for row in 0..<height {
                let line = base.advanced(by: row * bytesPerRow)
                if row >= barTop, row < barTop + barHeight {
                    memset_pattern4(line, &bar, width * 4)
                } else {
                    memset_pattern4(line, &background, width * 4)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                     formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: format, sampleTiming: &timing,
                                                 sampleBufferOut: &sample)
        return sample
    }

    /// A quiet 440 Hz tone, 16-bit mono.
    static func tone(at time: CMTime, samples: Int, sampleRate: Double = 48_000) -> CMSampleBuffer? {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0,
                                       layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &format)
        guard let format else { return nil }

        let start = time.seconds
        let data: [Int16] = (0..<samples).map { index in
            Int16(3_000 * sin(2 * .pi * 440 * (start + Double(index) / sampleRate)))
        }
        let length = samples * 2
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: samples, presentationTimeStamp: time, packetDescriptions: nil,
            sampleBufferOut: &sample)
        return sample
    }
}
