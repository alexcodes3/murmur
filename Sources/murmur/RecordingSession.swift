import Foundation

/// One meeting recording: a folder with mic.aac, system.aac and meta.json.
final class RecordingSession {
    let folder: URL
    let startedAt = Date()
    private(set) var apps: Set<String>
    /// Pauses in seconds from the start; `end` is nil while the pause is still on.
    private(set) var pauses: [(start: TimeInterval, end: TimeInterval?)] = []
    /// Set by `stop` when the mic engine did not stop in time (stuck in Core Audio).
    private(set) var micStuck = false
    private let mic = MicRecorder()
    private let system = SystemAudioRecorder()

    init(outputDir: URL, apps: [String], paused: Bool = false) throws {
        self.apps = Set(apps)
        let stamp = DateFormatter.fileStamp.string(from: startedAt)
        let label = apps.first.map { "_" + Self.shortName($0) } ?? ""
        folder = outputDir.appendingPathComponent(stamp + label, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Both start muted if asked to, so nothing gets in before the pause takes effect. The mic is asynchronous
        // (see MicRecorder), so it doesn't depend on system audio, which can hang (permission prompt, Core Audio).
        if paused { pauses.append((0, nil)) }
        do {
            try mic.start(to: folder.appendingPathComponent("mic.aac"), startedAt: startedAt, paused: paused)
        } catch { log("mic start failed: \(error)") }
        do {
            try system.start(to: folder.appendingPathComponent("system.aac"), startedAt: startedAt, paused: paused)
        } catch { log("system audio start failed: \(error)") }
        writeMeta(endedAt: nil)
    }

    var isPaused: Bool { pauses.last.map { $0.end == nil } ?? false }

    /// Main thread: for how long the mic engine queue hasn't answered (see `MicRecorder.unresponsiveFor`).
    func micUnresponsiveFor(now: TimeInterval) -> TimeInterval { mic.unresponsiveFor(now: now) }

    func setPaused(_ value: Bool) {
        guard value != isPaused else { return }
        let time = hostNow()
        mic.setPaused(value, at: time)
        system.setPaused(value, at: time)
        let now = Date().timeIntervalSince(startedAt)
        if value { pauses.append((now, nil)) } else { pauses[pauses.count - 1].end = now }
        writeMeta(endedAt: nil)
    }

    func noteApps(_ more: [String]) {
        apps.formUnion(more)
    }

    /// Stops recording; returns false if the session was discarded as too short.
    @discardableResult
    func stop(minDuration: TimeInterval, micTimeout: TimeInterval = 5) -> Bool {
        // The files close first: stopping the devices may block for seconds, and nothing may be recorded meanwhile.
        let endedAt = Date()
        mic.closeFile()
        system.closeFile()
        system.stop()
        micStuck = !mic.stop(timeout: micTimeout)
        let duration = endedAt.timeIntervalSince(startedAt)
        if isPaused { pauses[pauses.count - 1].end = duration }
        if duration < minDuration {
            try? FileManager.default.removeItem(at: folder)
            return false
        }
        writeMeta(endedAt: endedAt)
        return true
    }

    private func writeMeta(endedAt: Date?) {
        let iso = ISO8601DateFormatter()
        var meta: [String: Any] = ["started_at": iso.string(from: startedAt), "apps": apps.sorted()]
        if !pauses.isEmpty {
            meta["pauses"] = pauses.map { p -> [String: Any] in
                var d: [String: Any] = ["start": (p.start * 10).rounded() / 10]
                if let end = p.end { d["end"] = (end * 10).rounded() / 10 }
                return d
            }
        }
        if let endedAt {
            meta["ended_at"] = iso.string(from: endedAt)
            meta["duration_sec"] = Int(endedAt.timeIntervalSince(startedAt))
        }
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent("meta.json"))
        }
    }

    private static func shortName(_ bundleID: String) -> String {
        let last = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        return last.filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }
}

extension DateFormatter {
    static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()
}

private let logFile: FileHandle? = {
    if NSClassFromString("XCTestCase") != nil { return nil }  // tests must not write to the user's log
    let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Murmur.log").path
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    return fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
}()

func log(_ message: String) {
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n".data(using: .utf8)!
    if isatty(STDERR_FILENO) != 0 { FileHandle.standardError.write(line) }
    logFile?.write(line)
}
