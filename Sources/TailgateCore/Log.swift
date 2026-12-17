import Foundation
import os

/// Tiny logger: unified logging plus a file. On a Mac that is ~/Library/Logs/Tailgate/tailgate.log,
/// which is handy for a headless host over ssh (`tail -f ~/Library/Logs/Tailgate/tailgate.log`); on
/// iOS it is in the app's caches. The file is moved aside at launch once it passes 10 MB.
public enum Log {
    private static let logger = Logger(subsystem: "dev.tailgate", category: "tailgate")
    private static let queue = DispatchQueue(label: "tailgate.log")
    public static var role = "app"
    public static var echoToStderr = isatty(STDERR_FILENO) != 0

    private static let handle: FileHandle? = {
        #if os(macOS)
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Tailgate")
        #else
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs")
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("tailgate.log")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 10_000_000 {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("tailgate.1.log"))
            try? FileManager.default.moveItem(at: url, to: dir.appendingPathComponent("tailgate.1.log"))
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let h = try? FileHandle(forWritingTo: url)
        h?.seekToEndOfFile()
        return h
    }()

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func info(_ message: @autoclosure () -> String) { write("INFO", message()) }
    public static func warn(_ message: @autoclosure () -> String) { write("WARN", message()) }
    public static func error(_ message: @autoclosure () -> String) { write("ERROR", message()) }
    public static func debug(_ message: @autoclosure () -> String) {
        if ProcessInfo.processInfo.environment["TAILGATE_DEBUG"] != nil { write("DEBUG", message()) }
    }

    private static func write(_ level: String, _ message: String) {
        logger.log("\(level, privacy: .public) \(message, privacy: .public)")
        let line = "\(formatter.string(from: Date())) [\(role)] \(level) \(message)\n"
        queue.async {
            if let data = line.data(using: .utf8) { handle?.write(data) }
            if echoToStderr { FileHandle.standardError.write(line.data(using: .utf8)!) }
        }
    }
}
