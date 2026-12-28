// Two log sinks, deliberately.
//
// os_log is the structured one you can stream live:
//     log stream --predicate 'subsystem == "com.owlcleaner.owl-cleaner"'
//
// The plain file is what actually answers "what went wrong last time" —
// Shortcuts runs an intent in a process you aren't watching, fails with a
// generic message, and by the time you go looking the moment has passed:
//     tail -f ~/Library/Logs/Owl\ Cleaner/app.log
//
// Everything is logged .public: these are our own diagnostics, and os_log
// redacts interpolated values to <private> by default, which turns a useful
// error into a row of angle brackets.

import Foundation
import OSLog

enum OwlLog {
    static let subsystem = "com.owlcleaner.owl-cleaner"
    private static let logger = Logger(subsystem: subsystem, category: "app")
    private static let queue = DispatchQueue(label: "com.owlcleaner.log")
    private static let maxBytes = 1_000_000

    static let fileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Owl Cleaner", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("app.log")
    }()

    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func write(_ level: String, _ category: String, _ message: String) {
        logger.log("[\(category, privacy: .public)] \(message, privacy: .public)")
        queue.async {
            let line = "\(stamp.string(from: Date())) \(level) [\(category)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            let fm = FileManager.default
            // Cheap rotation: one truncation rather than an unbounded file.
            if let size = try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? Int,
               size > maxBytes {
                try? fm.removeItem(at: fileURL)
            }
            if let h = try? FileHandle(forWritingTo: fileURL) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL)
            }
        }
    }

    static func info(_ category: String, _ message: String) { write("INFO ", category, message) }
    static func warn(_ category: String, _ message: String) { write("WARN ", category, message) }
    static func error(_ category: String, _ message: String) { write("ERROR", category, message) }
}
