import Foundation
import os

/// A small log kept on the phone. It is only shared if you choose to share it from the settings menu.
final class Log: @unchecked Sendable {
    static let shared = Log()

    let url: URL
    private let queue = DispatchQueue(label: "bettercam.log")
    private let logger = Logger(subsystem: "com.bettercam.app", category: "camera")
    private let formatter: DateFormatter

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        url = documents.appendingPathComponent("BetterCam-log.txt")
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 500_000 {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func write(_ message: String) {
        logger.log("\(message, privacy: .public)")
        queue.async { [self] in
            let line = Data("\(formatter.string(from: Date()))  \(message)\n".utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url)
            }
        }
    }
}
