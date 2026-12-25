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
    /// The mic engine is stuck in Core Audio: this process can't use the mic reliably any more and must restart.
    /// Called when no recording runs. `manual`: a manual recording was cut short because of it, and the next
    /// instance should go on with it. `continues`: a recording was cut for the restart, the next one goes on with it.
    var onAudioStuck: ((_ manual: ManualResume?, _ continues: Bool) -> Void)?
    /// Can Murmur restart because of a stuck mic? `midRecording`: a recording would be cut for it (limited in a row).
    var mayRestartForStuckMic: ((_ midRecording: Bool) -> Bool)?

    private let settings: AppSettings
    private var activeSince: Date?
    private var autoStop: AutoStopTracker?
    private var suppression = AutoSuppression()
    private static let stoppedKey = "manuallyStoppedInputs"
    private func saveSuppression() {
        UserDefaults.standard.set(Array(suppression.blocked), forKey: Self.stoppedKey)
    }
    private var timer: Timer?
    /// Between willSleep and didWake: auto recording must not start (apps may still hold the mic).
    private var sleeping = false
    private var presses = PressFilter()
    private var pausePresses = PressFilter()
    private var pauseCarry: PauseCarry?
    /// Since when some other app has been holding the mic without a break.
    private var micHeldSince: Date?
    /// How long an app must hold the mic to tie a manual recording started without a call to that call:
    /// long enough for a voice message or a device check not to end an offline meeting.
    private static let armDelay: TimeInterval = 60
    /// The mic engine queue hasn't answered this long: the engine is stuck inside Core Audio. Starting an engine can
    /// legitimately block for several seconds while a Bluetooth headset switches profile.
    static let micStuckAfter: TimeInterval = 30
    /// The stuck mic of the current recording was already handled (restart refused: recording on without the mic).
    private var micStuckSeen = false
    /// A recording whose mic engine didn't stop in time. A long Bluetooth switch can do that too, so Murmur restarts
    /// only if the engine stays stuck (see `tick`).
    private var abandonedMic: RecordingSession?
    private var abandonedChecks = 0
    /// Until this host time the next recording continues one cut because of a stuck mic: kept however short.
    private var keepNextUntil: TimeInterval?
    private var keepCurrent = false
    /// The app is restarting: nothing may start any more.
    private var halted = false

    init(settings: AppSettings) {
        self.settings = settings
        if settings.independentAutoStart, let ids = UserDefaults.standard.stringArray(forKey: Self.stoppedKey) {
            suppression.stop(Set(ids))
        }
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
            let inputs = AudioProcesses.inputUsers(ignoring: settings.ignore)
            suppression.stop(Set(inputs.map(\.inputKey)))
            saveSuppression()
            log("recording stopped manually (\(source.name))")
            stop()
        } else {
            sleeping = false
            let users = AudioProcesses.inputUsers(ignoring: settings.ignore)
            micUsers = uniqueNames(users)
            let held = micHeldSince.map { Date().timeIntervalSince($0) } ?? 0
            start(mode: .manual, apps: micUsers.isEmpty ? ["manual"] : micUsers,
                  armedAutoStop: !users.isEmpty && held >= settings.startDelay)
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
    /// `forStuckMic`: cut because the mic got stuck mid-recording; Murmur restarts and records on, so the part is
    /// kept whatever its length.
    func stop(keepPause: Bool = false, forStuckMic: Bool = false) {
        guard let session else { return }
        pauseCarry = keepPause && session.isPaused ? PauseCarry(since: hostNow()) : nil
        let wasManual = mode == .manual
        let wasArmed = autoStop?.armed ?? false
        let minDuration = wasManual || forStuckMic || keepCurrent ? 0 : settings.minDuration
        // The probe already knows the engine is stuck: no point holding the main thread for long.
        if session.stop(minDuration: minDuration, micTimeout: forStuckMic || micStuckSeen ? 0.5 : 5) {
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
        if forStuckMic {
            onAudioStuck?(wasManual ? ManualResume(armed: wasArmed) : nil, true)
        } else if session.micStuck {
            log("mic engine didn't stop in time: Murmur restarts if it stays stuck")
            abandonedMic = session
            abandonedChecks = 0
        }
    }

    /// The user stopped recording the current call by hand (handed to the next instance on a restart).
    var autoSuppressed: Bool { suppression.waitForSilence }

    /// Host time since which the last recording's pause is carried over (handed to the next instance on a restart).
    var pauseCarrySince: TimeInterval? { pauseCarry?.since }

    /// The first thing after a restart because of a stuck mic: take over the pause and go on with a manual recording.
    /// An auto recording starts again by itself while the call holds the mic.
    func restoreAfterRestart(pauseSince: TimeInterval?, manual: ManualResume?, suppressAuto: Bool, continues: Bool) {
        if let pauseSince { pauseCarry = PauseCarry(since: pauseSince) }
        if suppressAuto && !suppression.waitForSilence {
            suppression.stop(Set(AudioProcesses.inputUsers(ignoring: settings.ignore).map(\.inputKey)))
        }
        if continues { keepNextUntil = hostNow() + 600 }
        guard let manual, !isRecording else { return }
        log("going on with the manual recording after the restart")
        let users = AudioProcesses.inputUsers(ignoring: settings.ignore)
        micUsers = uniqueNames(users)
        start(mode: .manual, apps: micUsers.isEmpty ? ["manual"] : micUsers, armedAutoStop: manual.armed, carryPause: true)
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

    /// The app is about to restart: stop ticking and starting anything (the old process may linger a moment).
    func halt() {
        halted = true
        timer?.invalidate()
        timer = nil
    }

    private func start(mode: Mode, apps: [String], armedAutoStop: Bool, carryPause: Bool = false) {
        guard !halted else { return }
        let startPaused = (mode == .auto || carryPause) && pauseCarry?.applies(at: hostNow()) == true
        do {
            let session = try RecordingSession(outputDir: settings.outputDir, apps: apps, paused: startPaused)
            pauseCarry = nil
            micStuckSeen = false
            keepCurrent = keepNextUntil.map { hostNow() < $0 } ?? false
            keepNextUntil = nil
            self.session = session
            self.mode = mode
            // Without the setting a manual recording runs until stopped by hand (or until the Mac sleeps).
            autoStop = mode == .auto || settings.manualEndsWithCall ? AutoStopTracker(armed: armedAutoStop) : nil
            log("recording started [\(mode)] (\(apps.joined(separator: ", "))) -> \(session.folder.lastPathComponent)")
            if startPaused { log("recording starts paused: the previous one ended during a pause") }
            playSound(startPaused ? "Bottle" : "Tink")
        } catch {
            log("failed to start recording: \(error)")
        }
        stateChanged()
        onChange?()
    }

    /// Last logged "mic users" state: who captures input and from which devices.
    private var loggedMicUsers: [String] = []

    /// Logs who captures input from which device, also when only a device or a pid changed (an app moving to
    /// the headset mic during a call). "mic users" are the apps that count as a call, as before; ignored apps
    /// (dictation) and Murmur itself follow separately. Device names are looked up only when something changed.
    private func logMicUsersIfChanged(everyone: [AudioProcessInfo], users: [AudioProcessInfo]) {
        let me = getpid()
        let counted = Set(users.map(\.pid))
        let capturing = everyone.filter { $0.isRunningInput }
        // A lingering old Murmur (after a stuck-mic restart) goes with Murmur, not with the ignored apps.
        let isMurmur: (AudioProcessInfo) -> Bool = { $0.pid == me || $0.bundleID == AudioProcesses.ownBundleID }
        let ignored = capturing.filter { !isMurmur($0) && !counted.contains($0.pid) }
        let own = capturing.filter(isMurmur)
        let groups: [[AudioProcessInfo]] = [users, ignored, own]
        let devices: [[[UInt32]]] = groups.map { $0.map(AudioProcesses.inputDevices) }
        var signature: [String] = []
        for (group, ids) in zip(groups, devices) {
            signature.append(zip(group, ids).map { "\($0.bundleID)[\($0.pid)] \($1)" }.joined(separator: ","))
        }
        guard signature != loggedMicUsers else { return }
        loggedMicUsers = signature
        func describe(_ group: [AudioProcessInfo], _ ids: [[UInt32]]) -> String {
            let parts: [String] = zip(group, ids).map { process, deviceIDs in
                let label = "\(process.bundleID)[\(process.pid)]"
                if deviceIDs.isEmpty { return label }
                let names: String = deviceIDs.map(AudioDevices.name).joined(separator: " + ")
                return "\(label) → \(names)"
            }
            return parts.joined(separator: ", ")
        }
        let callApps: String = users.isEmpty ? "none" : describe(users, devices[0])
        var line = "mic users: " + callApps
        if !ignored.isEmpty { line += " | ignored: " + describe(ignored, devices[1]) }
        let ownDevices: String = own.isEmpty ? "not capturing" : describe(own, devices[2])
        line += " | Murmur: " + ownDevices
        log(line)
    }

    /// Last logged default input / output device IDs.
    private var loggedDefaults: [UInt32] = []
    /// Host time of the last tick (main thread): a late tick means the main thread was blocked. Host time
    /// stands still while the Mac sleeps, so a wake doesn't look like a block.
    private var lastTickAt: TimeInterval?

    /// Logs a default device switch when it happens, not only when a recorder reacts to it (that can be seconds
    /// later), and logs when the main thread was blocked (ticks come every second).
    private func logDefaultsAndLateTick(now: TimeInterval) {
        if let last = lastTickAt, now - last > 2.5 {
            log("tick late by \(String(format: "%.1f", now - last - 1)) s")
        }
        lastTickAt = now
        let input = AudioDevices.defaultID(input: true)
        let output = AudioDevices.defaultID(input: false)
        guard [input, output] != loggedDefaults else { return }
        loggedDefaults = [input, output]
        let inName: String = input == 0 ? "none" : AudioDevices.name(input)
        let outName: String = output == 0 ? "none" : AudioDevices.name(output)
        log("default devices: input \(inName), output \(outName)")
    }

    private func uniqueNames(_ users: [AudioProcessInfo]) -> [String] {
        Array(Set(users.map { displayName(for: $0) })).sorted()
    }

    private func tick() {
        let tickStarted = hostNow()
        logDefaultsAndLateTick(now: tickStarted)
        let everyone = AudioProcesses.all()
        let users = AudioProcesses.inputUsers(in: everyone, ignoring: settings.ignore)
        let names = uniqueNames(users)
        logMicUsersIfChanged(everyone: everyone, users: users)
        let scanTook = hostNow() - tickStarted
        if scanTook >= 1 { log("main thread: reading audio processes took \(String(format: "%.1f", scanTook)) s") }
        micUsers = names
        let now = Date()
        defer { onChange?() }

        if users.isEmpty {
            micHeldSince = nil
        } else if micHeldSince == nil {
            micHeldSince = now
        }
        let previous = suppression.blocked
        let eligible = suppression.update(Set(users.map(\.inputKey)), independent: settings.independentAutoStart)
        if previous != suppression.blocked { saveSuppression() }
        let autoApps = uniqueNames(users.filter { eligible.contains($0.inputKey) })
        if let session { session.noteApps(mode == .auto ? autoApps : micUsers) }

        if let abandoned = abandonedMic {
            let waited = abandoned.micUnresponsiveFor(now: hostNow())
            abandonedChecks += 1
            if waited == 0, abandonedChecks > 1 {
                log("mic engine came back by itself: no restart needed")
                abandonedMic = nil
            } else if waited >= Self.micStuckAfter, session == nil, !sleeping {
                abandonedMic = nil
                if mayRestartForStuckMic?(false) == true {
                    log("mic engine still stuck in Core Audio after \(Int(waited)) s more")
                    onAudioStuck?(nil, false)
                    return
                }
            }
        }

        if let session, !micStuckSeen {
            let stuckFor = session.micUnresponsiveFor(now: hostNow())
            if stuckFor >= Self.micStuckAfter {
                micStuckSeen = true
                if mayRestartForStuckMic?(true) == true {
                    log("mic stuck in Core Audio for \(Int(stuckFor)) s: saving this part, Murmur restarts and records on")
                    stop(keepPause: true, forStuckMic: true)
                    return
                }
                log("mic stuck in Core Audio for \(Int(stuckFor)) s again: recording goes on without the mic")
            }
        }

        if session != nil {
            activeSince = nil
            if autoStop?.shouldStop(micBusy: mode == .auto ? !autoApps.isEmpty : !users.isEmpty, now: now, delay: settings.stopDelay,
                                    armAfter: Self.armDelay) == true {
                log("call ended (no active call for \(Int(settings.stopDelay)) s), stopping recording")
                stop(keepPause: true)
            }
        } else if autoApps.isEmpty || sleeping || !settings.autoRecord {
            activeSince = nil
        } else {
            if activeSince == nil { activeSince = now }
            if now.timeIntervalSince(activeSince!) >= settings.startDelay {
                start(mode: .auto, apps: autoApps, armedAutoStop: true)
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

/// Tells when a recording tied to a call should stop: the mic has been free for `delay` seconds in a row.
/// An unarmed tracker (manual recording started with the mic free) never stops until another app has held
/// the mic for `armAfter` seconds in a row: a call joined later then ends the recording, while a shorter
/// grab (voice message, device check) during an offline meeting does not.
struct AutoStopTracker {
    private(set) var armed: Bool
    private var freeSince: Date?
    private var busySince: Date?

    init(armed: Bool = true) { self.armed = armed }

    mutating func shouldStop(micBusy: Bool, now: Date, delay: TimeInterval, armAfter: TimeInterval = 0) -> Bool {
        if micBusy {
            if !armed {
                let since = busySince ?? now
                busySince = since
                if now.timeIntervalSince(since) >= armAfter { armed = true }
            }
            freeSince = nil
            return false
        }
        busySince = nil
        guard armed else { return false }
        let since = freeSince ?? now
        freeSince = since
        return now.timeIntervalSince(since) >= delay
    }
}

private extension AudioProcessInfo {
    var inputKey: String { "\(bundleID)[\(pid)]" }
}

/// A stopped process becomes eligible again as soon as it releases the mic.
struct AutoSuppression {
    private(set) var blocked: Set<String> = []
    private(set) var waitForSilence = false

    mutating func stop(_ inputs: Set<String>) {
        blocked = inputs
        waitForSilence = !inputs.isEmpty
    }

    mutating func update(_ inputs: Set<String>, independent: Bool) -> Set<String> {
        blocked.formIntersection(inputs)
        if inputs.isEmpty { waitForSilence = false }
        if independent { return inputs.subtracting(blocked) }
        return waitForSilence ? [] : inputs
    }
}
