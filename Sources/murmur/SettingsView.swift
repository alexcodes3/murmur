import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var skillError: String?
    @State private var skillRefresh = 0
    @State private var skillExpanded = false

    var body: some View {
        Form {
            Section(tr("Запись", "Recording")) {
                Picker(tr("Язык приложения", "App language"), selection: $settings.appLanguage) {
                    Text(tr("Как в системе", "Same as system")).tag("system")
                    Text("Русский").tag("ru")
                    Text("English").tag("en")
                }
                LabeledContent(tr("Папка", "Folder")) {
                    HStack {
                        Text(settings.outputPath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button(tr("Выбрать…", "Choose…"), action: chooseFolder)
                    }
                }
                LabeledContent(tr("Горячая клавиша", "Hotkey")) {
                    HotKeyRecorder(settings: settings)
                }
                LabeledContent(tr("Значок при записи", "Recording icon")) {
                    HStack(spacing: 8) {
                        Image(systemName: StatusBarController.icons.first { $0.id == settings.recordingIcon }?.symbol ?? "mic.fill")
                            .foregroundStyle(StatusBarController.colors.first { $0.id == settings.recordingColor }?.color
                                .map(Color.init(nsColor:)) ?? Color.primary)
                        Picker("", selection: $settings.recordingIcon) {
                            ForEach(StatusBarController.icons, id: \.id) { icon in
                                Label(tr(icon.ru, icon.en), systemImage: icon.symbol).tag(icon.id)
                            }
                        }
                        .labelsHidden().fixedSize()
                        ForEach(StatusBarController.colors, id: \.id) { c in
                            let selected = settings.recordingColor == c.id
                            Circle()
                                .fill(c.color.map(Color.init(nsColor:)) ?? Color.primary)
                                .frame(width: 14, height: 14)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(selected ? 0.9 : 0), lineWidth: 2).padding(-3))
                                .padding(3)
                                .contentShape(Circle())
                                .onTapGesture { settings.recordingColor = c.id }
                                .help(tr(c.ru, c.en))
                        }
                    }
                }
                Toggle(tr("Показывать таймер рядом со значком", "Show the timer next to the icon"), isOn: $settings.showTimer)
                Toggle(tr("Звук при начале и конце записи", "Sound when recording starts and stops"), isOn: $settings.playSounds)
            }

            Section(tr("Автозапись встреч", "Auto-record meetings")) {
                Toggle(tr("Записывать, когда приложение использует микрофон", "Record when an app uses the microphone"), isOn: $settings.autoRecord)
                Toggle(tr("После ручной остановки записывать звонки в других приложениях", "After a manual stop, record calls in other apps"), isOn: $settings.independentAutoStart)
                    .disabled(!settings.autoRecord)
                Text(tr("Если первое приложение продолжает держать микрофон, запись начнётся и закончится вместе с новым звонком. В запись попадает весь системный звук.", "Even if the first app keeps the mic open, recording follows the new call. All system audio is captured."))
                    .font(.caption).foregroundStyle(.secondary)
                Stepper(value: $settings.startDelay, in: 0...60, step: 1) {
                    LabeledContent(tr("Начинать через", "Start after"), value: tr("\(Int(settings.startDelay)) с", "\(Int(settings.startDelay)) s"))
                }
                Stepper(value: $settings.stopDelay, in: 1...300, step: 5) {
                    LabeledContent(tr("Останавливать через", "Stop after"), value: tr("\(Int(settings.stopDelay)) с тишины микрофона", "\(Int(settings.stopDelay)) s of mic silence"))
                }
                Stepper(value: $settings.minDuration, in: 0...600, step: 10) {
                    LabeledContent(tr("Удалять записи короче", "Discard recordings shorter than"), value: tr("\(Int(settings.minDuration)) с", "\(Int(settings.minDuration)) s"))
                }
                Toggle(tr("Останавливать ручную запись вместе со звонком", "Stop manual recording when the call ends"), isOn: $settings.manualEndsWithCall)
                Text(tr("Предупреждайте участников вслух, что встреча записывается. Ответственность за запись и хранение лежит на вас, Murmur её не несёт.", "Tell participants out loud that the meeting is recorded. You are responsible for the recording and its storage; Murmur accepts no liability."))
                    .font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    TextField(tr("Игнорировать приложения", "Ignored apps"), text: $settings.ignoreList)
                    Text(tr("Bundle ID через запятую — их использование микрофона не запускает запись.", "Comma-separated bundle IDs. These apps using the microphone will not start a recording."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(tr("Расшифровка", "Transcription")) {
                Toggle(tr("Автоматически расшифровывать после записи", "Transcribe automatically after recording"), isOn: $settings.autoTranscribe)
                Picker(tr("Движок", "Engine"), selection: $settings.engine) {
                    Text("whisper.cpp").tag("whisper")
                    Text("Handy").tag("handy")
                }
                if settings.engine == "handy" {
                    LabeledContent("Handy") {
                        HStack {
                            status(isExecutable(settings.handyPath))
                            Text(settings.handyPath).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                            Button(tr("Выбрать…", "Choose…"), action: chooseHandy)
                        }
                    }
                    Text(tr("Используется модель, выбранная в Handy. Handy запускается на каждую фразу и мелькает в Dock.", "Uses the model selected in Handy. Handy is launched for every phrase and flickers in the Dock."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("whisper-cli") {
                        HStack {
                            status(isExecutable(settings.whisperPath))
                            Text(settings.whisperPath).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                            Button(tr("Выбрать…", "Choose…")) { choose(\.whisperPath, directory: "/opt/homebrew/bin", types: []) }
                        }
                    }
                    LabeledContent(tr("Модель", "Model")) {
                        HStack {
                            status(FileManager.default.fileExists(atPath: NSString(string: settings.whisperModel).expandingTildeInPath))
                            Text((settings.whisperModel as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            Button(tr("Выбрать…", "Choose…")) {
                                let dir = (NSString(string: settings.whisperModel).expandingTildeInPath as NSString).deletingLastPathComponent
                                choose(\.whisperModel, directory: dir, types: [])
                            }
                        }
                    }
                    Picker(tr("Язык", "Language"), selection: $settings.language) {
                        Text(tr("Автоопределение", "Auto-detect")).tag("auto")
                        Text(tr("Русский", "Russian")).tag("ru")
                        Text("English").tag("en")
                    }
                    Text(tr("Установка: brew install whisper-cpp. Если модели нет, она скачается при первой расшифровке (~550 МБ).", "Install: brew install whisper-cpp. If the model is missing, it is downloaded on the first transcription (~550 MB)."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section(tr("Итоги встречи (LLM)", "Meeting notes (LLM)")) {
                Toggle(tr("Делать саммари и список задач после расшифровки", "Write a summary and task list after transcription"), isOn: $settings.autoSummarize)
                Picker(tr("Агент", "Agent"), selection: $settings.summaryProvider) {
                    ForEach(SummaryProvider.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                .onChange(of: settings.summaryProvider) { _, new in
                    if let p = SummaryProvider(rawValue: new), !p.models.contains(settings.summaryModel) {
                        settings.summaryModel = p.defaultModel
                    }
                }
                LabeledContent(tr("Модель", "Model")) {
                    HStack {
                        TextField(tr("по умолчанию", "default"), text: $settings.summaryModel).frame(maxWidth: 170)
                        if !currentProvider.models.isEmpty {
                            Menu("") {
                                ForEach(currentProvider.models, id: \.self) { m in Button(m) { settings.summaryModel = m } }
                            }
                            .menuStyle(.borderlessButton).fixedSize()
                        }
                    }
                }
                LabeledContent("CLI") {
                    HStack {
                        let path = Summarizer.findBinary(currentProvider)
                        status(path != nil)
                        Text(path ?? tr("не найден — установите \(currentProvider.binaryName) и войдите в аккаунт", "not found — install \(currentProvider.binaryName) and sign in"))
                            .lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                    }
                }
                Text(tr("Работает по вашей подписке. Результат — summary.md: кратко, решения, кто кому что должен, ваши задачи.", "Uses your subscription. Output is summary.md: summary, decisions, who owes what to whom, your tasks."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                DisclosureGroup(isExpanded: $skillExpanded) {
                    skillRows
                    Text(tr("Скилл murmur-meeting-notes учит агента (Claude Code, Codex, pi и др.) делать итоги по папке встречи.", "The murmur-meeting-notes skill teaches an agent (Claude Code, Codex, pi, etc.) to write notes from a meeting folder."))
                        .font(.caption).foregroundStyle(.secondary)
                    if let skillError { Text(skillError).font(.caption).foregroundStyle(.red) }
                } label: {
                    HStack {
                        Text(tr("Скилл для агентов", "Agent skill"))
                        Spacer()
                        Text(skillSummary).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation { skillExpanded.toggle() } }
                }
            }

            Section(tr("Система", "System")) {
                Toggle(tr("Запускать при входе в систему", "Launch at login"), isOn: Binding(
                    get: { launchAtLogin },
                    set: { setLaunchAtLogin($0) }
                ))
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.appLanguage) { _, _ in
            NSApp.windows.first { $0.title.hasPrefix("Murmur") }?.title = tr("Murmur — Настройки", "Murmur — Settings")
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var skillRows: some View {
        let installer = SkillInstaller()
        let _ = skillRefresh
        ForEach(installer.availableTargets) { target in
            let state = installer.state(target)
            LabeledContent(target.name) {
                HStack {
                    Text(state == .upToDate ? tr("установлен", "installed") : state == .outdated ? tr("устарел", "outdated") : tr("не установлен", "not installed"))
                        .foregroundStyle(.secondary)
                    Button(state == .notInstalled ? tr("Установить", "Install") : tr("Обновить", "Update")) { runSkill { try installer.install(target) } }
                        .disabled(state == .upToDate || installer.source == nil)
                    if state != .notInstalled {
                        Button(tr("Удалить", "Remove")) { runSkill { try installer.uninstall(target) } }
                    }
                }
            }
        }
    }

    private var skillSummary: String {
        let _ = skillRefresh
        let installer = SkillInstaller()
        let done = installer.availableTargets.filter { installer.state($0) != .notInstalled }.count
        return done == 0 ? tr("не установлен", "not installed") : tr("установлен: \(done)", "installed: \(done)")
    }

    private func runSkill(_ action: () throws -> Void) {
        do { try action(); skillError = nil } catch { skillError = "\(error)" }
        skillRefresh += 1
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.outputDir
        panel.prompt = tr("Выбрать", "Choose")
        if panel.runModal() == .OK, let url = panel.url {
            settings.outputPath = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }

    private var currentProvider: SummaryProvider { SummaryProvider(rawValue: settings.summaryProvider) ?? .copilot }

    private func isExecutable(_ path: String) -> Bool { FileManager.default.isExecutableFile(atPath: path) }

    private func status(_ ok: Bool) -> some View {
        Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(ok ? .green : .orange)
    }

    private func choose(_ keyPath: ReferenceWritableKeyPath<AppSettings, String>, directory: String, types: [UTType]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if !types.isEmpty { panel.allowedContentTypes = types }
        panel.directoryURL = URL(fileURLWithPath: directory)
        panel.prompt = tr("Выбрать", "Choose")
        if panel.runModal() == .OK, let url = panel.url {
            settings[keyPath: keyPath] = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }

    private func chooseHandy() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = tr("Выбрать", "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.pathExtension == "app", let exe = Bundle(url: url)?.executableURL {
            settings.handyPath = exe.path
        } else {
            settings.handyPath = url.path
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct HotKeyRecorder: View {
    @ObservedObject var settings: AppSettings
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button(action: { settings.capturingHotKey ? stopCapture() : startCapture() }) {
                Text(settings.capturingHotKey ? tr("Нажмите сочетание…", "Press a shortcut…") : (settings.hotKey?.display ?? tr("Не задана", "Not set")))
                    .frame(minWidth: 130)
            }
            if settings.hotKey != nil && !settings.capturingHotKey {
                Button { settings.hotKey = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help(tr("Убрать горячую клавишу", "Clear hotkey"))
            }
        }
        .onDisappear(perform: stopCapture)
    }

    private func startCapture() {
        settings.capturingHotKey = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc cancels
                stopCapture()
            } else if let combo = HotKeyCombo(event: event) {
                settings.hotKey = combo
                stopCapture()
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    private func stopCapture() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        settings.capturingHotKey = false
    }
}

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let settings: AppSettings

    init(settings: AppSettings) { self.settings = settings }

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(settings: settings))
            let w = NSWindow(contentViewController: hosting)
            w.title = tr("Murmur — Настройки", "Murmur — Settings")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
