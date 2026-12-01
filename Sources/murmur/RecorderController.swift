import AppKit
import Foundation

/// Decides when to record: automatically while another app uses the mic, or manually via hotkey/menu.
@MainActor
final class RecorderController: ObservableObject {
    enum Mode { case auto, manual }

    @Published private(set) var session: RecordingSession?
    @Published private(set) var mode: Mode?
    @Published private(set) var micUsers: [String] = []
    private(set) var lastSaved: URL?

    var onChange: (() -> Void)?
    var onSaved: ((URL) -> Void)?

    private let settings: AppSettings
    private var activeSince: Date?
    private var autoStop: AutoStopTracker?
    /// Set when the user manually stops an auto recording; prevents immediate restart until the mic is released.
    private var suppressAuto = false
    private var timer: Timer?
    /// Between willSleep and didWake: auto recording must not start (apps may still hold the mic).
    private var sleeping = false
    private var presses = PressFilter()

    init(settings: AppSettings) {
        self.settings = settings
    }

    var isRecording: Bool { session != nil }

    func startMonitoring() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // .common keeps ticking while the status menu is open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    func toggleManual(source: ToggleSource) {
        guard accepts(source) else { return }
        if isRecording {
            if !micUsers.isEmpty { suppressAuto = true }
            log("recording stopped manually (\(source.name))")
            stop()
        } else {
            sleeping = false
            let users = AudioProcesses.inputUsers(ignoring: settings.ignore)
            micUsers = uniqueNames(users)
            start(mode: .manual, apps: micUsers.isEmpty ? ["manual"] : micUsers)
        }
    }

    private func accepts(_ source: ToggleSource) -> Bool {
        guard case .hotKey(let pressedAt) = source, !presses.accepts(pressedAt: pressedAt) else { return true }
        log("recording hotkey ignored: pressed before the previous change was finished")
        return false
    }

    func stop() {
        guard let session else { return }
        let minDuration = mode == .manual ? 0 : settings.minDuration
        if session.stop(minDuration: minDuration) {
            lastSaved = session.folder
            log("recording saved: \(session.folder.path)")
            onSaved?(session.folder)
        } else {
            log("recording discarded (shorter than \(Int(minDuration))s)")
        }
        self.session = nil
        mode = nil
        activeSince = nil
        autoStop = nil
        playSound("Pop")
        presses.changed(at: eventNow())
        onChange?()
    }

    /// The Mac is going to sleep: nothing can be captured any more, so close the recording.
    func stopForSleep() {
        sleeping = true
        guard isRecording else { return }
        log("system is going to sleep, stopping recording")
        stop()
    }

    func didWake() {
        sleeping = false
        activeSince = nil
    }

    private func start(mode: Mode, apps: [String]) {
        do {
            let session = try RecordingSession(outputDir: settings.outputDir, apps: apps)
            self.session = session
            self.mode = mode
            autoStop = mode == .auto ? AutoStopTracker() : nil
            log("recording started [\(mode)] (\(apps.joined(separator: ", "))) -> \(session.folder.lastPathComponent)")
            playSound("Tink")
        } catch {
            log("failed to start recording: \(error)")
        }
        presses.changed(at: eventNow())
        onChange?()
    }

    private func uniqueNames(_ users: [AudioProcessInfo]) -> [String] {
        Array(Set(users.map { displayName(for: $0) })).sorted()
    }

    private func tick() {
        let users = AudioProcesses.inputUsers(ignoring: settings.ignore)
        let names = uniqueNames(users)
        if names != micUsers {
            log("mic users: \(users.map { "\($0.bundleID)[\($0.pid)]" }.joined(separator: ", "))")
        }
        micUsers = names
        let now = Date()
        defer { onChange?() }

        if users.isEmpty { suppressAuto = false }
        if let session { session.noteApps(micUsers) }

        if session != nil {
            activeSince = nil
            if autoStop?.shouldStop(micBusy: !users.isEmpty, now: now, delay: settings.stopDelay) == true {
                log("call ended (mic free for \(Int(settings.stopDelay)) s), stopping recording")
                stop()
            }
        } else if users.isEmpty || sleeping {
            activeSince = nil
        } else if settings.autoRecord, !suppressAuto {
            if activeSince == nil { activeSince = now }
            if now.timeIntervalSince(activeSince!) >= settings.startDelay {
                start(mode: .auto, apps: micUsers)
            }
        }
    }

    private func displayName(for process: AudioProcessInfo) -> String {
        if let app = NSRunningApplication(processIdentifier: process.pid), let name = app.localizedName {
            return name.replacingOccurrences(of: " Helper", with: "").replacingOccurrences(of: " (Renderer)", with: "")
        }
        return process.bundleID
    }

    private func playSound(_ name: String) {
        guard settings.playSounds else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }
}

enum ToggleSource {
    case hotKey(pressedAt: TimeInterval)
    case menu

    var name: String {
        if case .menu = self { return "menu" }
        return "hotkey"
    }
}

/// Tells when an auto recording should stop: the mic has been free for `delay` seconds in a row.
struct AutoStopTracker {
    private var freeSince: Date?

    mutating func shouldStop(micBusy: Bool, now: Date, delay: TimeInterval) -> Bool {
        if micBusy {
            freeSince = nil
            return false
        }
        let since = freeSince ?? now
        freeSince = since
        return now.timeIntervalSince(since) >= delay
    }
}
