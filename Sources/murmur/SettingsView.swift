import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// The tabs of the settings window.
enum SettingsPane: CaseIterable {
    case general, autoRecord, transcription, notes

    var title: String {
        switch self {
        case .general: return tr("Основные", "General")
        case .autoRecord: return tr("Автозапись", "Auto-record")
        case .transcription: return tr("Расшифровка", "Transcription")
        case .notes: return tr("Итоги", "Notes")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .autoRecord: return "record.circle"
        case .transcription: return "captions.bubble"
        case .notes: return "list.bullet.clipboard"
        }
    }
}

enum SettingsLayout {
    static let width: CGFloat = 520
    static let minHeight: CGFloat = 160

    /// The tallest a pane may be so that the window, with its title bar and tabs (`chrome`), still fits
    /// on a screen with `screen` points of usable height. A pane that needs more scrolls inside the window.
    static func maxPaneHeight(screen: CGFloat, chrome: CGFloat) -> CGFloat {
        let room: CGFloat = screen - chrome
        return max(room, minHeight)
    }
}

struct SettingsView: View {
    let pane: SettingsPane
    @ObservedObject var settings: AppSettings
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var skillError: String?
    @State private var skillRefresh = 0

    var body: some View {
        Form {
            switch pane {
            case .general: general
            case .autoRecord: autoRecord
            case .transcription: transcription
            case .notes: notes
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsLayout.width)
    }

    // MARK: General

    @ViewBuilder private var general: some View {
        Section {
            Picker(tr("Язык приложения", "App language"), selection: $settings.appLanguage) {
                Text(tr("Как в системе", "Same as system")).tag("system")
                Text("Русский").tag("ru")
                Text("English").tag("en")
            }
            LabeledContent(tr("Папка", "Folder")) {
                HStack {
                    Text(settings.outputPath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        .frame(maxWidth: 240, alignment: .trailing)
                    Button(tr("Выбрать…", "Choose…"), action: chooseFolder)
                }
            }
            LabeledContent(tr("Горячая клавиша", "Hotkey")) {
                HotKeyRecorder(settings: settings)
            }
            Toggle(tr("Звук при начале и конце записи", "Sound when recording starts and stops"), isOn: $settings.playSounds)
            Toggle(tr("Запускать при входе в систему", "Launch at login"), isOn: Binding(
                get: { launchAtLogin },
                set: { setLaunchAtLogin($0) }
            ))
            if let loginError {
                Text(loginError).font(.caption).foregroundStyle(.red)
            }
        }

        Section(tr("Значок в строке меню", "Menu bar icon")) {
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
                }
            }
            LabeledContent(tr("Цвет", "Color")) {
                HStack(spacing: 8) {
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
        }
    }

    // MARK: Auto-record

    @ViewBuilder private var autoRecord: some View {
        Section {
            Toggle(tr("Записывать, когда приложение использует микрофон", "Record when an app uses the microphone"), isOn: $settings.autoRecord)
            Toggle(isOn: $settings.independentAutoStart) {
                titled(tr("После ручной остановки записывать звонки в других приложениях", "After a manual stop, record calls in other apps"),
                       note: tr("Если первое приложение продолжает держать микрофон, запись начнётся и закончится вместе с новым звонком. В запись попадает весь системный звук.", "Even if the first app keeps the mic open, recording follows the new call. All system audio is captured."))
            }
            .disabled(!settings.autoRecord)
            Toggle(tr("Останавливать ручную запись вместе со звонком", "Stop manual recording when the call ends"), isOn: $settings.manualEndsWithCall)
        } footer: {
            footnote(tr("Предупреждайте участников вслух, что встреча записывается. Ответственность за запись и хранение лежит на вас, Murmur её не несёт.", "Tell participants out loud that the meeting is recorded. You are responsible for the recording and its storage; Murmur accepts no liability."))
        }

        Section {
            delay(tr("Начинать через", "Start after"), value: $settings.startDelay, in: 0...60, step: 1,
                  shown: tr("\(Int(settings.startDelay)) с", "\(Int(settings.startDelay)) s"))
            delay(tr("Останавливать через", "Stop after"), value: $settings.stopDelay, in: 1...300, step: 5,
                  shown: tr("\(Int(settings.stopDelay)) с тишины микрофона", "\(Int(settings.stopDelay)) s of mic silence"))
            delay(tr("Удалять записи короче", "Discard recordings shorter than"), value: $settings.minDuration, in: 0...600, step: 10,
                  shown: tr("\(Int(settings.minDuration)) с", "\(Int(settings.minDuration)) s"))
        }

        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("Игнорировать приложения", "Ignored apps"))
                TextField(tr("Игнорировать приложения", "Ignored apps"), text: $settings.ignoreList, axis: .vertical)
                    .labelsHidden().lineLimit(1...4).textFieldStyle(.roundedBorder)
            }
        } footer: {
            footnote(tr("Bundle ID через запятую — их использование микрофона не запускает запись.", "Comma-separated bundle IDs. These apps using the microphone will not start a recording."))
        }
    }

    // MARK: Transcription

    @ViewBuilder private var transcription: some View {
        Section {
            Toggle(tr("Автоматически расшифровывать после записи", "Transcribe automatically after recording"), isOn: $settings.autoTranscribe)
            Picker(tr("Движок", "Engine"), selection: $settings.engine) {
                Text("whisper.cpp").tag("whisper")
                Text("Handy").tag("handy")
            }
        }

        if settings.engine == "handy" {
            Section {
                file("Handy", ok: isExecutable(settings.handyPath), path: settings.handyPath, truncation: .head, action: chooseHandy)
            } footer: {
                footnote(tr("Используется модель, выбранная в Handy. Handy запускается на каждую фразу и мелькает в Dock.", "Uses the model selected in Handy. Handy is launched for every phrase and flickers in the Dock."))
            }
        } else {
            Section {
                file("whisper-cli", ok: isExecutable(settings.whisperPath), path: settings.whisperPath, truncation: .head) {
                    choose(\.whisperPath, directory: "/opt/homebrew/bin", types: [])
                }
                file(tr("Модель", "Model"),
                     ok: FileManager.default.fileExists(atPath: NSString(string: settings.whisperModel).expandingTildeInPath),
                     path: (settings.whisperModel as NSString).lastPathComponent, tooltip: settings.whisperModel, truncation: .middle) {
                    let dir = (NSString(string: settings.whisperModel).expandingTildeInPath as NSString).deletingLastPathComponent
                    choose(\.whisperModel, directory: dir, types: [])
                }
                Picker(tr("Язык", "Language"), selection: $settings.language) {
                    Text(tr("Автоопределение", "Auto-detect")).tag("auto")
                    Text(tr("Русский", "Russian")).tag("ru")
                    Text("English").tag("en")
                }
            } footer: {
                footnote(tr("Установка: brew install whisper-cpp. Если модели нет, она скачается при первой расшифровке (~550 МБ).", "Install: brew install whisper-cpp. If the model is missing, it is downloaded on the first transcription (~550 MB)."))
            }
        }
    }

    // MARK: Notes

    @ViewBuilder private var notes: some View {
        Section {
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
                    TextField(tr("Модель", "Model"), text: $settings.summaryModel, prompt: Text(tr("по умолчанию", "default")))
                        .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 190)
                    if !currentProvider.models.isEmpty {
                        Menu("") {
                            ForEach(currentProvider.models, id: \.self) { m in Button(m) { settings.summaryModel = m } }
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                    }
                }
            }
            let cli = Summarizer.findBinary(currentProvider)
            LabeledContent {
                Text(cli ?? tr("не найден — установите \(currentProvider.binaryName) и войдите в аккаунт", "not found — install \(currentProvider.binaryName) and sign in"))
                    .lineLimit(2).truncationMode(.head).multilineTextAlignment(.trailing).foregroundStyle(.secondary)
                    .frame(maxWidth: 320, alignment: .trailing)
            } label: {
                marked("CLI", ok: cli != nil)
            }
        } footer: {
            footnote(tr("Работает по вашей подписке. Результат — summary.md: кратко, решения, кто кому что должен, ваши задачи.", "Uses your subscription. Output is summary.md: summary, decisions, who owes what to whom, your tasks."))
        }

        Section {
            skillRows
            if let skillError { Text(skillError).font(.caption).foregroundStyle(.red) }
        } header: {
            Text(tr("Скилл для агентов", "Agent skill"))
        } footer: {
            footnote(tr("Скилл murmur-meeting-notes учит агента (Claude Code, Codex, pi и др.) делать итоги по папке встречи.", "The murmur-meeting-notes skill teaches an agent (Claude Code, Codex, pi, etc.) to write notes from a meeting folder."))
        }
    }

    @ViewBuilder private var skillRows: some View {
        let installer = SkillInstaller()
        let _ = skillRefresh
        if installer.availableTargets.isEmpty {
            Text(tr("не установлен", "not installed")).foregroundStyle(.secondary)
        }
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

    // MARK: Building blocks

    /// A row title with a small explanation under it.
    private func titled(_ title: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A number of seconds with its stepper on the right.
    private func delay(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double, shown: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(shown).monospacedDigit().foregroundStyle(.secondary)
                Stepper(title, value: value, in: range, step: step).labelsHidden()
            }
        }
    }

    /// A row title with a found / missing mark next to it.
    private func marked(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Text(title)
            status(ok)
        }
    }

    /// A file path with a found / missing mark and a Choose button, kept on one line.
    private func file(_ title: String, ok: Bool, path: String, tooltip: String? = nil, truncation: Text.TruncationMode,
                      action: @escaping () -> Void) -> some View {
        LabeledContent {
            HStack {
                Text(path).lineLimit(1).truncationMode(truncation).foregroundStyle(.secondary)
                    .frame(maxWidth: 240, alignment: .trailing).help(tooltip ?? path)
                Button(tr("Выбрать…", "Choose…"), action: action)
            }
        } label: {
            marked(title, ok: ok)
        }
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

/// One tab per pane, with the tabs in the window toolbar like in the system's own settings windows.
/// The window is as tall as the selected pane needs, but never taller than the screen.
///
/// AppKit already sizes the window to the selected pane: each pane reports its wanted size as
/// `preferredContentSize`, and AppKit holds the pane's view to it with a constraint just strong enough to
/// resize the window. `heightLimit` is a required constraint on top of that, so on a small screen the window
/// stops at the screen's height and the pane (a scrolling form) scrolls.
@MainActor
final class SettingsTabViewController: NSTabViewController {
    private var languageWatch: AnyCancellable?
    private lazy var heightLimit: NSLayoutConstraint = view.heightAnchor.constraint(lessThanOrEqualToConstant: 10_000)
    /// The part of the screen the window may use; replaced in tests.
    var visibleFrame: (NSWindow) -> NSRect? = { ($0.screen ?? NSScreen.main)?.visibleFrame }

    init(settings: AppSettings) {
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        for pane in SettingsPane.allCases {
            let hosting = NSHostingController(rootView: SettingsView(pane: pane, settings: settings))
            // Only report the wanted size: the window decides the real one, and the pane scrolls if it is smaller.
            hosting.sizingOptions = [.preferredContentSize]
            // The window takes its title from the selected tab's view controller.
            hosting.title = Self.windowTitle
            let item = NSTabViewItem(viewController: hosting)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
            addTabViewItem(item)
        }
        // @Published fires before the new language is stored, so relabel on the next turn of the main loop.
        languageWatch = settings.$appLanguage.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.relabel()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static var windowTitle: String { tr("Murmur — Настройки", "Murmur — Settings") }

    override func viewDidLoad() {
        super.viewDidLoad()
        heightLimit.isActive = true
        let center = NotificationCenter.default
        // A pane that changes its own height (another engine, a longer list) resizes the window through
        // AppKit's constraint, with no callback to this controller: follow the window itself.
        center.addObserver(self, selector: #selector(windowOrScreenChanged), name: NSWindow.didResizeNotification, object: nil)
        center.addObserver(self, selector: #selector(windowOrScreenChanged), name: NSWindow.didChangeScreenNotification, object: nil)
        center.addObserver(self, selector: #selector(windowOrScreenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        fitToScreen(resize: true)
    }

    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        if viewController === tabView.selectedTabViewItem?.viewController { fitToScreen() }
    }

    @objc private func windowOrScreenChanged(_ note: Notification) {
        if let other = note.object as? NSWindow, other !== view.window { return }
        // Dragged onto another screen: limit the height, but do not move the window from under the pointer.
        let dragged: Bool = note.name == NSWindow.didChangeScreenNotification && NSEvent.pressedMouseButtons != 0
        fitToScreen(reposition: !dragged)
    }

    /// Limits the window to the height of its screen and keeps it on the screen: the top edge stays where it
    /// is unless the window would then reach past the screen's usable area.
    ///
    /// With `resize` the window is also set to the height of the selected pane, in case AppKit has not done
    /// that itself. Only the user's own actions ask for it (opening the window, picking a tab), never a
    /// notification: the window is then resized here at most once per action and cannot chase AppKit's own
    /// sizing in a loop.
    func fitToScreen(reposition: Bool = true, resize: Bool = false) {
        guard let window = view.window else { return }
        let visible: NSRect? = visibleFrame(window)
        let chrome: CGFloat = window.frame.height - window.contentRect(forFrameRect: window.frame).height
        let limit: CGFloat = visible.map { SettingsLayout.maxPaneHeight(screen: $0.height, chrome: chrome) } ?? 10_000
        heightLimit.constant = limit
        window.layoutIfNeeded()

        var frame: NSRect = window.frame
        let wanted: CGFloat = tabView.selectedTabViewItem?.viewController?.preferredContentSize.height ?? 0
        let height: CGFloat = min(wanted, limit) + chrome
        if resize, wanted > 0, abs(frame.height - height) > 1 {
            frame.origin.y += frame.height - height
            frame.size = NSSize(width: SettingsLayout.width, height: height)
        }
        if reposition, let visible {
            // The top edge wins on a screen lower than the window: the title bar and the tabs stay reachable.
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
        }
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    private func relabel() {
        for (item, pane) in zip(tabViewItems, SettingsPane.allCases) {
            item.viewController?.title = Self.windowTitle
            item.label = pane.title
            item.image?.accessibilityDescription = pane.title
        }
        view.window?.title = Self.windowTitle
    }
}

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let settings: AppSettings

    init(settings: AppSettings) { self.settings = settings }

    func show() {
        if window == nil {
            let tabs = SettingsTabViewController(settings: settings)
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable]
            w.toolbarStyle = .preference
            w.title = SettingsTabViewController.windowTitle
            w.isReleasedWhenClosed = false
            tabs.fitToScreen(resize: true)
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        // The screen may have changed since the window was last open.
        (window?.contentViewController as? SettingsTabViewController)?.fitToScreen(resize: true)
    }
}
