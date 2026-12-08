import AppKit
import AVFoundation
import Combine
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = AppSettings.shared
    private lazy var recorder = RecorderController(settings: settings)
    private lazy var transcriber = TranscriptionQueue(settings: settings)
    private lazy var settingsWindow = SettingsWindowController(settings: settings)
    private var statusBar: StatusBarController?
    private var hotKey: GlobalHotKey?
    private var pauseHotKey: GlobalHotKey?
    private var pauseKeyActive = false
    private var cancellables = Set<AnyCancellable>()
    private var terminating = false
    /// Host times of recent restarts because of a stuck mic (carried over by `RestartHandoff`).
    private var stuckRestarts: [TimeInterval] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusBar = StatusBarController(recorder: recorder, transcriber: transcriber, settings: settings) { [weak self] in
            self?.settingsWindow.show()
        }
        recorder.onChange = { [weak self] in
            self?.statusBar?.refresh()
            self?.updatePauseHotKey()
        }
        transcriber.onChange = { [weak self] in self?.statusBar?.refresh() }
        recorder.onSaved = { [weak self] folder in
            guard let self, self.settings.autoTranscribe else { return }
            self.transcriber.enqueue(folder)
        }
        // A stuck Core Audio call stays in this process for good (and may hold Core Audio's locks), so the mic of
        // the next recording would likely fail too: restart right away, handing over what is still to be done.
        recorder.onAudioStuck = { [weak self] manual, continues in
            self?.restartForStuckMic(manual: manual, continues: continues)
        }
        recorder.mayRestartForStuckMic = { [weak self] midRecording in
            guard let self, !self.terminating, Bundle.main.bundleURL.pathExtension == "app" else { return false }
            // The first engine start may wait on the mic permission prompt: a restart would only kill the prompt.
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return false }
            return !midRecording || RestartHandoff.mayRestart(after: self.stuckRestarts, now: hostNow())
        }

        hotKey = GlobalHotKey { [weak self] pressedAt in
            MainActor.assumeIsolated { self?.recorder.toggleManual(source: .hotKey(pressedAt: pressedAt)) }
        }
        pauseHotKey = GlobalHotKey(id: 2) { [weak self] pressedAt in
            MainActor.assumeIsolated { self?.recorder.togglePause(source: .hotKey(pressedAt: pressedAt)) }
        }
        settings.$hotKey.combineLatest(settings.$capturingHotKey)
            .sink { [weak self] combo, capturing in self?.hotKey?.register(capturing ? nil : combo) }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recorder.stopForSleep() }
        }

        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recorder.didWake() }
            }
        }

        enableLaunchAtLoginOnFirstRun()
        if let handoff = RestartHandoff.take(from: .standard, now: hostNow()) {
            let fresh = handoff.isFresh(now: hostNow())
            var notes = ["\(handoff.transcribe.count) recording(s) to transcribe"]
            if !handoff.summarize.isEmpty {
                notes.append("\(handoff.summarize.count) to summarize" + (fresh ? "" : " (dropped: too late)"))
            }
            if handoff.pauseSince != nil { notes.append("pause carried over") }
            if handoff.manual != nil && fresh { notes.append("manual recording goes on") }
            if handoff.suppressAuto { notes.append("this call stays unrecorded") }
            log("restarted because the mic got stuck: " + notes.joined(separator: ", "))
            stuckRestarts = handoff.restarts
            for path in handoff.transcribe { transcriber.enqueue(URL(fileURLWithPath: path)) }
            // A summary sends the transcript to a cloud CLI: only right after the restart, not hours later.
            if fresh {
                for path in handoff.summarize { transcriber.enqueue(URL(fileURLWithPath: path), .summarize) }
            }
            recorder.restoreAfterRestart(pauseSince: handoff.pauseSince, manual: fresh ? handoff.manual : nil,
                                         suppressAuto: handoff.suppressAuto, continues: handoff.continues && fresh)
        }
        recorder.startMonitoring()
        log("Murmur started; recordings -> \(settings.outputDir.path)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        if recorder.isRecording { log("recording stopped: app is terminating") }
        recorder.stop()
        transcriber.cancelAll()
    }

    private func restartForStuckMic(manual: ManualResume?, continues: Bool) {
        guard !terminating else { return }
        let now = hostNow()
        // Counted before trying: if the restart fails, the next stuck mic is not cut again and again.
        stuckRestarts = RestartHandoff.recent(stuckRestarts, now: now) + [now]
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            log("mic stuck, but not restarting: not running from an .app bundle")
            recorder.restoreAfterRestart(pauseSince: nil, manual: manual, suppressAuto: false, continues: continues)
            return
        }
        var handoff = RestartHandoff(writtenAt: now)
        let queued = transcriber.queuedJobs
        handoff.transcribe = queued.filter { $0.1 == .transcribe }.map { $0.0.path }
        handoff.summarize = queued.filter { $0.1 == .summarize }.map { $0.0.path }
        handoff.pauseSince = recorder.pauseCarrySince
        handoff.manual = manual
        handoff.suppressAuto = recorder.autoSuppressed
        handoff.continues = continues
        handoff.restarts = stuckRestarts
        handoff.save(to: .standard)
        UserDefaults.standard.synchronize()
        log("restarting Murmur: the mic engine got stuck in Core Audio")
        // A helper waits for this process to exit, kills it if exiting hangs (Core Audio may block it too), and then
        // opens the app again. Without the wait the new instance would see this one and quit.
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", Self.relaunchScript, "murmur-relaunch",
                            String(ProcessInfo.processInfo.processIdentifier), bundle.path]
        do {
            try helper.run()
        } catch {
            UserDefaults.standard.removeObject(forKey: RestartHandoff.key)
            log("restart failed: \(error)")
            recorder.restoreAfterRestart(pauseSince: nil, manual: manual, suppressAuto: false,
                                         continues: continues)  // go on in this one
            return
        }
        recorder.halt()
        NSApp.terminate(nil)
    }

    /// $1 — pid of this process, $2 — the .app to open.
    static let relaunchScript = """
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do kill -0 "$1" 2>/dev/null || break; sleep 1; done
        if kill -0 "$1" 2>/dev/null; then kill -9 "$1"; fi
        sleep 1
        exec /usr/bin/open "$2"
        """

    /// ⌃⌥P is taken from other apps only while a recording is running (called every second).
    private func updatePauseHotKey() {
        let wanted = recorder.isRecording && !settings.capturingHotKey && !settings.pauseKeyTaken
        guard wanted != pauseKeyActive else { return }
        pauseKeyActive = wanted
        // Not retried every second (that would spam the log); the menu stops advertising ⌃⌥P instead.
        let ok = pauseHotKey?.register(wanted ? .pauseCombo : nil) ?? false
        if wanted { settings.pauseKeyFailed = !ok }
    }

    private func enableLaunchAtLoginOnFirstRun() {
        let key = "didConfigureLaunchAtLogin"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        do { try SMAppService.mainApp.register() } catch { log("launch at login: \(error)") }
    }
}
