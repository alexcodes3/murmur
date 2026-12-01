import AppKit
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
        recorder.startMonitoring()
        log("Murmur started; recordings -> \(settings.outputDir.path)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        if recorder.isRecording { log("recording stopped: app is terminating") }
        recorder.stop()
        transcriber.cancelAll()
    }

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
