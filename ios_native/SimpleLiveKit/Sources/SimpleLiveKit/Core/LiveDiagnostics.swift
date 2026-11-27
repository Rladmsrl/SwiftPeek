import Foundation

/// Local JSON-lines diagnostics. No stream URLs, signatures, cookies or chat content.
/// One serial writer, at most 4 x 2 MiB, independent of the playback thread.
public enum LiveDiagnostics {
    public static let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/SimpleLive", isDirectory: true)
    private static let queue = DispatchQueue(label: "com.simplelive.diagnostics", qos: .utility)
    private static let run = UUID().uuidString
    private static let writer = DiagnosticWriter(directory: directory)
    private static let stateLock = NSLock()
    // Opt in for each installation; never log before settings load.
    private static var enabled = false

    private static var isEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return enabled
    }

    public static func setEnabled(_ value: Bool) {
        let next = value && ProcessInfo.processInfo.environment["SIMPLELIVE_DISABLE_DIAGNOSTICS"] != "1"
        stateLock.lock()
        enabled = next
        stateLock.unlock()
    }

    public static func clear() throws {
        try queue.sync { try writer.clear() }
    }

    public static func record(_ event: String, roomID: String? = nil, fields: @autoclosure () -> [String: String] = [:]) {
        guard isEnabled else { return }
        let timestamp = Date()
        let capturedFields = fields()
        queue.async {
            guard isEnabled else { return }
            var entry = capturedFields.mapValues { redact($0) }
            entry["event"] = redact(event)
            entry["time"] = timestamp.ISO8601Format()
            entry["run"] = run
            entry["pid"] = String(ProcessInfo.processInfo.processIdentifier)
            if let roomID { entry["room"] = redact(roomID) }
            writer.append(entry)
        }
    }

    public static func flush() { queue.sync {} }

    private static let urlRegex = try! NSRegularExpression(pattern: #"(?i)(?:https?|wss?|rtmps?|file)://[^\s\"<>]+"#)
    private static let cookieRegex = try! NSRegularExpression(pattern: #"(?i)(cookie)\s*[:=]\s*[^\r\n\"<>]+"#)
    private static let bearerRegex = try! NSRegularExpression(pattern: #"(?i)(authorization\"?\s*[:=]\s*\"?(?:bearer|basic)\s+)[^\s\"&,;<>]+"#)
    private static let secretRegex = try! NSRegularExpression(pattern: #"(?i)(\"?(?:sign|wsAuth|wsSecret|txSecret|token|authorization|did|tt)\"?\s*[=:]\s*\"?)[^\s\"&,;<>}]+"#)
    private static let pathRegex = try! NSRegularExpression(pattern: #"/(?:Users|home)/[^\s\"<>]+"#)

    static func redact(_ value: String) -> String {
        let clipped = String(value.prefix(2048))
        var text = clipped
        let fullRange = { NSRange(text.startIndex..<text.endIndex, in: text) }
        text = urlRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: "[URL]")
        text = cookieRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: "$1=[redacted]")
        text = bearerRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: "$1[redacted]")
        text = secretRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: "$1[redacted]")
        text = pathRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: "[LOCAL_PATH]")
        return String(text.prefix(1024))
    }
}

final class DiagnosticWriter {
    private let directory: URL
    private let maxBytes: Int
    private let backups: Int
    private var bytes = 0
    private var initialized = false

    init(directory: URL, maxBytes: Int = 2 * 1024 * 1024, backups: Int = 3) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.backups = max(1, backups)
    }

    private func file(_ index: Int) -> URL {
        directory.appendingPathComponent(index == 0 ? "playback.log" : "playback.\(index).log")
    }

    func clear() throws {
        let manager = FileManager.default
        for index in 0...backups where manager.fileExists(atPath: file(index).path) {
            try manager.removeItem(at: file(index))
        }
        bytes = 0
        initialized = false
    }

    func append(_ entry: [String: String]) {
        do {
            let manager = FileManager.default
            if !initialized {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                bytes = (try? manager.attributesOfItem(atPath: file(0).path)[.size] as? Int) ?? 0
                initialized = true
            }
            var data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            data.append(0x0A)
            if bytes + data.count > maxBytes {
                for index in stride(from: backups, through: 1, by: -1) {
                    if manager.fileExists(atPath: file(index).path) { try manager.removeItem(at: file(index)) }
                    if manager.fileExists(atPath: file(index - 1).path) {
                        try manager.moveItem(at: file(index - 1), to: file(index))
                    }
                }
                bytes = 0
            }
            if !manager.fileExists(atPath: file(0).path) {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                manager.createFile(atPath: file(0).path, contents: nil, attributes: [.posixPermissions: 0o600])
                bytes = 0
            }
            let handle = try FileHandle(forWritingTo: file(0))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            bytes += data.count
        } catch {
            // 文件夹可能被用户从访达移走：下次重试重新初始化，但不中断播放。
            initialized = false
        }
    }
}
