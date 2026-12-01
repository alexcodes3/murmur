import AppKit
import Foundation

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let recorder: RecorderController
    private let transcriber: TranscriptionQueue
    private let settings: AppSettings
    private let openSettings: () -> Void
    private let menu = NSMenu()

    init(recorder: RecorderController, transcriber: TranscriptionQueue, settings: AppSettings,
         openSettings: @escaping () -> Void) {
        self.recorder = recorder
        self.transcriber = transcriber
        self.settings = settings
        self.openSettings = openSettings
        super.init()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageLeading
        refresh()
    }

    func refresh() {
        guard let button = statusItem.button else { return }
        if recorder.isPaused {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            button.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "Пауза")?
                .withSymbolConfiguration(config)
            button.image?.isTemplate = false
            button.title = ""
        } else if let session = recorder.session {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Запись")?
                .withSymbolConfiguration(config)
            button.image?.isTemplate = false
            button.title = " " + formatElapsed(Date().timeIntervalSince(session.startedAt))
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        } else if transcriber.isBusy {
            button.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "Расшифровка")
            button.image?.isTemplate = true
            button.title = " \(Int(transcriber.progress * 100))%"
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        } else {
            let symbol = settings.autoRecord ? "mic" : "mic.slash"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Murmur")
            button.image?.isTemplate = true
            button.title = ""
        }
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status: String
        if let session = recorder.session {
            let apps = session.apps.filter { $0 != "manual" }.sorted().joined(separator: ", ")
            let kind = recorder.mode == .manual ? "Ручная запись" : "Запись встречи"
            let paused = session.pauses.last.flatMap { $0.end == nil ? Date().timeIntervalSince(session.startedAt) - $0.start : nil }
            status = (paused.map { "⏸ Пауза \(formatElapsed($0)), звук не пишется · " } ?? "")
                + "● \(kind) · \(formatElapsed(Date().timeIntervalSince(session.startedAt)))" + (apps.isEmpty ? "" : " · \(apps)")
        } else if !settings.autoRecord {
            status = "Автозапись выключена"
        } else if !recorder.micUsers.isEmpty {
            status = "Микрофон занят: \(recorder.micUsers.joined(separator: ", "))"
        } else {
            status = "Ожидание встречи…"
        }
        let header = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if let current = transcriber.current {
            var text = "\(transcriber.stage): \(current.lastPathComponent)"
            if transcriber.stage != "Саммари" { text += " · \(Int(transcriber.progress * 100))%" }
            if transcriber.queuedCount > 0 { text += " (+\(transcriber.queuedCount) в очереди)" }
            let t = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            t.isEnabled = false
            menu.addItem(t)
        }
        menu.addItem(.separator())

        let toggle = item(recorder.isRecording ? "Остановить запись" : "Начать запись",
                          symbol: recorder.isRecording ? "stop.circle" : "record.circle",
                          action: #selector(toggleRecording(_:)))
        toggle.tag = recorder.isRecording ? 0 : 1  // what the click should do, fixed when the menu opened
        toggle.representedObject = recorder.session
        if let hk = settings.hotKey { toggle.title += "    \(hk.display)" }
        menu.addItem(toggle)

        if recorder.isRecording {
            let pause = item(recorder.isPaused ? "Продолжить запись" : "Пауза (не записывать)",
                             symbol: recorder.isPaused ? "play.circle" : "pause.circle",
                             action: #selector(togglePause(_:)))
            pause.tag = recorder.isPaused ? 0 : 1  // what the click should do, fixed when the menu opened
            pause.representedObject = recorder.session
            if !settings.pauseKeyTaken && !settings.pauseKeyFailed { pause.title += "    \(HotKeyCombo.pauseCombo.display)" }
            menu.addItem(pause)
        }

        let auto = item("Автозапись встреч", symbol: "waveform", action: #selector(toggleAuto))
        auto.state = settings.autoRecord ? .on : .off
        menu.addItem(auto)
        menu.addItem(.separator())

        menu.addItem(item("Открыть папку записей", symbol: "folder", action: #selector(openFolder), key: "o"))
        let recentItem = NSMenuItem(title: "Последние записи", action: nil, keyEquivalent: "")
        recentItem.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        recentItem.submenu = recentMenu()
        menu.addItem(recentItem)
        menu.addItem(.separator())

        menu.addItem(item("Настройки…", symbol: "gearshape", action: #selector(showSettings), key: ","))
        menu.addItem(item("Выйти", symbol: "power", action: #selector(quit), key: "q"))
    }

    private func recentMenu() -> NSMenu {
        let sub = NSMenu()
        let recordings = RecordingInfo.list(in: settings.outputDir, limit: 15)
            .filter { $0.folder.standardizedFileURL != recorder.session?.folder.standardizedFileURL }
        if recordings.isEmpty {
            let empty = NSMenuItem(title: "Пока нет записей", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            sub.addItem(empty)
        }
        for rec in recordings {
            let transcript = rec.folder.appendingPathComponent("transcript.md")
            let hasTranscript = FileManager.default.fileExists(atPath: transcript.path)
            let queued = transcriber.isQueued(rec.folder)
            let mi = NSMenuItem(title: rec.title, action: nil, keyEquivalent: "")
            mi.image = NSImage(systemSymbolName: queued ? "hourglass" : (hasTranscript ? "doc.text" : "waveform"),
                               accessibilityDescription: nil)
            let actions = NSMenu()
            let summary = rec.folder.appendingPathComponent("summary.md")
            let hasSummary = FileManager.default.fileExists(atPath: summary.path)
            if hasSummary {
                let open = item("Открыть итоги", symbol: "list.bullet.clipboard", action: #selector(openTranscript(_:)))
                open.representedObject = summary
                actions.addItem(open)
            }
            if hasTranscript {
                let open = item("Открыть расшифровку", symbol: "doc.text", action: #selector(openTranscript(_:)))
                open.representedObject = transcript
                actions.addItem(open)
            }
            let reveal = item("Показать в Finder", symbol: "folder", action: #selector(revealRecording(_:)))
            reveal.representedObject = rec.folder
            actions.addItem(reveal)
            let run = item(hasTranscript ? "Расшифровать заново" : "Расшифровать", symbol: "text.bubble",
                           action: #selector(transcribeRecording(_:)))
            run.representedObject = rec.folder
            run.isEnabled = !queued
            actions.addItem(run)
            if hasTranscript {
                let sum = item(hasSummary ? "Пересобрать итоги" : "Сделать итоги", symbol: "sparkles",
                               action: #selector(summarizeRecording(_:)))
                sum.representedObject = rec.folder
                sum.isEnabled = !queued
                actions.addItem(sum)
            }
            mi.submenu = actions
            sub.addItem(mi)
        }
        return sub
    }

    private func item(_ title: String, symbol: String?, action: Selector, key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = self
        if let symbol { mi.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return mi
    }

    // MARK: Actions

    /// Recording may have started or stopped by itself while the menu was open: a stale item does nothing.
    @objc private func toggleRecording(_ sender: NSMenuItem) {
        let opened = sender.representedObject as? RecordingSession
        guard opened === recorder.session, (sender.tag == 1) == !recorder.isRecording else { return }
        recorder.toggleManual(source: .menu)
    }

    @objc private func togglePause(_ sender: NSMenuItem) {
        guard let session = sender.representedObject as? RecordingSession, session === recorder.session else { return }
        recorder.togglePause(source: .menu, to: sender.tag == 1)
    }

    @objc private func toggleAuto() {
        settings.autoRecord.toggle()
        refresh()
    }

    @objc private func openFolder() {
        try? FileManager.default.createDirectory(at: settings.outputDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(settings.outputDir)
    }

    @objc private func revealRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func openTranscript(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func transcribeRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        transcriber.enqueue(url)
    }

    @objc private func summarizeRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        transcriber.enqueue(url, .summarize)
    }

    @objc private func showSettings() { openSettings() }

    @objc private func quit() {
        if recorder.isRecording { log("recording stopped: Quit from the menu") }
        recorder.stop()
        NSApp.terminate(nil)
    }
}

func formatElapsed(_ t: TimeInterval) -> String {
    let s = Int(t)
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
        : String(format: "%02d:%02d", s / 60, s % 60)
}

struct RecordingInfo {
    let folder: URL
    let title: String

    static func list(in dir: URL, limit: Int) -> [RecordingInfo] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        let display = DateFormatter()
        display.locale = Locale(identifier: "ru_RU")
        display.dateFormat = "d MMM, HH:mm"

        return entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .prefix(limit)
            .map { folder in
                var title = folder.lastPathComponent
                if let data = try? Data(contentsOf: folder.appendingPathComponent("meta.json")),
                   let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let started = (meta["started_at"] as? String).flatMap(ISO8601DateFormatter().date(from:)) {
                    var parts = [display.string(from: started)]
                    let apps = (meta["apps"] as? [String] ?? []).filter { $0 != "manual" }
                    if !apps.isEmpty { parts.append(apps.joined(separator: ", ")) }
                    if let d = meta["duration_sec"] as? Int { parts.append(d >= 60 ? "\(d / 60) мин" : "\(d) с") }
                    title = parts.joined(separator: " · ")
                }
                return RecordingInfo(folder: folder, title: title)
            }
    }
}
