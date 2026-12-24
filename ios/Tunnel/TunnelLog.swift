import Foundation
import VpnClientFramework
import NetlaneCore

/// The journal in the app group's folder: the engine's lines and ours. The previous file is kept once.
enum TunnelLog {
    private static let limit = 262_144
    private static let queue = DispatchQueue(label: "netlane.tunnel.log", qos: .utility)
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "dd.MM.yyyy HH:mm:ss.SSS"
        return formatter
    }()
    private static var handle: FileHandle?
    private static var written = 0

    static func start() {
        NativeLogger.setCallback { level, message in write(message, name(level)) }
    }
    static func write(_ message: String, _ level: String = "INFO") {
        let now = Date()
        queue.async {
            guard let file = Shared.log, let data = (stamp.string(from: now) + " " + level + " " + message + "\n").data(using: .utf8) else { return }
            if handle == nil || written > limit { open(file) }
            try? handle?.write(contentsOf: data)
            written += data.count
        }
    }
    /// Everything written so far is in the file: the extension's process may end right after the session.
    static func flush() { queue.sync {} }

    private static func open(_ file: URL) {
        try? handle?.close()
        LogFile.rotate(file.path, limit: limit)
        if !FileManager.default.fileExists(atPath: file.path) { _ = FileManager.default.createFile(atPath: file.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: file)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }
    private static func name(_ level: VpnClientFramework.LogLevel) -> String {
        switch level {
        case .error: return "ERROR"
        case .warn: return "WARN"
        case .info: return "INFO"
        case .debug: return "DEBUG"
        case .trace: return "TRACE"
        @unknown default: return "INFO"
        }
    }
}
