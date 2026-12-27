import AppKit
import Foundation

enum DiagnosticLogger {
    private static let maxLogFileSizeBytes: UInt64 = 128 * 1024
    private static let queue = DispatchQueue(
        label: "com.translatebot.diagnostic-logger",
        qos: .utility
    )

    static var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/TranslateBot.log")
    }

    static func log(_ message: String) {
        let sanitized = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let timestamp = formatTimestamp(Date())
        let line = "[\(timestamp)] \(sanitized)\n"

        queue.async {
            appendLine(line)
        }
    }

    static func ensureLogFileExists() {
        queue.sync {
            createLogFileIfNeeded()
        }
    }

    static func openLogFile() {
        ensureLogFileExists()
        NSWorkspace.shared.open(logFileURL)
    }

    // MARK: - Private

    private static func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    private static func createLogFileIfNeeded() {
        let fm = FileManager.default
        let url = logFileURL
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: Data())
        }
    }

    private static func appendLine(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        let url = logFileURL

        createLogFileIfNeeded()

        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64,
           size + UInt64(data.count) > maxLogFileSizeBytes
        {
            let backupURL = url.deletingLastPathComponent()
                .appendingPathComponent("TranslateBot.log.1")
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: url, to: backupURL)
            fm.createFile(atPath: url.path, contents: Data())
        }

        guard let handle = try? FileHandle(forWritingTo: url) else {
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Silently ignore logging I/O failures (e.g., restricted sandbox).
        }
    }
}
