import Foundation
import os.lock

/// Thread-safe bounded rotating logger at ~/Library/Logs/DjiMic/djimic.log
final class Log {
    static let logDirectory: URL = {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DjiMic", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    static let logFileURL: URL = logDirectory.appendingPathComponent("djimic.log")
    private static let backupFileURL: URL = logDirectory.appendingPathComponent("djimic.log.1")
    private static let maxBytes: UInt64 = 2 * 1024 * 1024

    private static var lock = os_unfair_lock()
    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    static func write(_ message: String) {
        let ts = formatter.string(from: Date())
        let line = "[\(ts)] \(message)\n"
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxBytes {
            try? fm.removeItem(at: backupFileURL)
            try? fm.moveItem(at: logFileURL, to: backupFileURL)
        }

        if !fm.fileExists(atPath: logFileURL.path) {
            fm.createFile(atPath: logFileURL.path, contents: nil)
        }

        if let data = line.data(using: .utf8),
           let handle = try? FileHandle(forWritingTo: logFileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
    }
}
