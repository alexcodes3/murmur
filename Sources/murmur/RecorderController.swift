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
    private var pausePresses = PressFilter()
    private var pauseCarry: PauseCarry?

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

    var isPaused: Bool { session?.isPaused ?? false }

    /// Pause: audio is not written (and so not transcribed) until resumed. The call still ends the recording.
    /// Without `target` the state is toggled (hotkey); a menu click carries the state it was showing.
    func togglePause(source: ToggleSource, to target: Bool? = nil) {
        guard let session else { return }
        let value = target ?? !session.isPaused
        // A press that only leads to a pause is always taken: losing it would record what must not be recorded.
        guard value != session.isPaused, value || accepts(source, "pause", pausePresses) else { return }
        session.setPaused(value)
        onChange?()  // the icon first: the user judges by it whether the press worked
        log(session.isPaused ? "recording paused" : "recording resumed")
        playSound(session.isPaused ? "Bottle" : "Tink")
        pausePresses.changed(at: eventNow())
    }

    func toggleManual(source: ToggleSource) {
        guard accepts(source, "recording", presses) else { return }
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

    private func accepts(_ source: ToggleSource, _ what: String, _ filter: PressFilter) -> Bool {
        guard case .hotKey(let pressedAt) = source, !filter.accepts(pressedAt: pressedAt) else { return true }
        log("\(what) hotkey ignored: pressed before the previous change was finished")
        return false
    }

    /// Both hotkeys: a start or a stop changes what either press would do.
    private func stateChanged() {
        presses.changed(at: eventNow())
        pausePresses.changed(at: eventNow())
    }

    /// A pause must survive a recording that ends by itself (call glitch, sleep): `keepPause` makes the next
    /// auto recording start paused. When the user ends it, the pause is over.
    func stop(keepPause: Bool = false) {
        guard let session else { return }
        pauseCarry = keepPause && session.isPaused ? PauseCarry(since: hostNow()) : nil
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
        stateChanged()
        onChange?()
    }

    /// The Mac is going to sleep: nothing can be captured any more, so close the recording.
    func stopForSleep() {
        sleeping = true
        guard isRecording else { return }
        log("system is going to sleep, stopping recording")
        stop(keepPause: true)
    }

    func didWake() {
        sleeping = false
        activeSince = nil
    }

    private func start(mode: Mode, apps: [String]) {
        let startPaused = mode == .auto && pauseCarry?.applies(at: hostNow()) == true
        do {
            let session = try RecordingSession(outputDir: settings.outputDir, apps: apps, paused: startPaused)
            pauseCarry = nil
            self.session = session
            self.mode = mode
            autoStop = mode == .auto ? AutoStopTracker() : nil
            log("recording started [\(mode)] (\(apps.joined(separator: ", "))) -> \(session.folder.lastPathComponent)")
            if startPaused { log("recording starts paused: the previous one ended during a pause") }
            playSound(startPaused ? "Bottle" : "Tink")
        } catch {
            log("failed to start recording: \(error)")
        }
        stateChanged()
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
                stop(keepPause: true)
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

/// Remembers that a recording ended during a pause. Times are host time (`hostNow`), which stands still while
/// the Mac sleeps and can't be moved by a clock change.
struct PauseCarry {
    let since: TimeInterval
    private static let lifetime: TimeInterval = 600

    init(since: TimeInterval) { self.since = since }

    func applies(at now: TimeInterval) -> Bool { now - since < Self.lifetime }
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
