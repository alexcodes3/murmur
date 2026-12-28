import AppKit
import XCTest
@testable import murmur

final class SettingsLayoutTests: XCTestCase {
    func testPaneHeightLeavesRoomForTitleBarAndTabs() {
        XCTAssertEqual(SettingsLayout.maxPaneHeight(screen: 900, chrome: 90), 810)
    }

    func testPaneHeightHasAFloorOnATinyScreen() {
        XCTAssertEqual(SettingsLayout.maxPaneHeight(screen: 120, chrome: 90), SettingsLayout.minHeight)
    }
}

final class IgnoreListTests: XCTestCase {
    func testSplitsOnCommas() {
        XCTAssertEqual(AppSettings.parseIgnoreList("com.pais.handy, com.apple.replayd ,,"), ["com.pais.handy", "com.apple.replayd"])
    }

    /// The settings field wraps, so a list may come with line breaks in it.
    func testSplitsOnLineBreaks() {
        XCTAssertEqual(AppSettings.parseIgnoreList("com.pais.handy,\ncom.apple.replayd\ncom.openai.codex\n"),
                       ["com.pais.handy", "com.apple.replayd", "com.openai.codex"])
    }
}

/// The window is built off-screen with a made-up screen, so the tests depend neither on the display of the
/// machine nor on its language: `MURMUR_LANG` pins the language for this process only.
@MainActor
final class SettingsWindowTests: XCTestCase {
    private var window: NSWindow!
    private var tabs: SettingsTabViewController!
    private var languageBefore: String?
    private let roomy = NSRect(x: 0, y: 0, width: 2000, height: 3000)

    override func setUp() async throws {
        languageBefore = ProcessInfo.processInfo.environment["MURMUR_LANG"]
        setenv("MURMUR_LANG", "en", 1)
    }

    override func tearDown() async throws {
        if let languageBefore { setenv("MURMUR_LANG", languageBefore, 1) } else { unsetenv("MURMUR_LANG") }
        await MainActor.run {
            window?.close()
            window = nil
            tabs = nil
        }
    }

    private func open(screen: NSRect, origin: NSPoint) {
        tabs = SettingsTabViewController(settings: AppSettings.shared)
        tabs.visibleFrame = { _ in screen }
        window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(origin)
        tabs.fitToScreen(resize: true)
    }

    /// Runs the main loop so that SwiftUI reports sizes and the main queue delivers what was queued on it.
    /// With a condition, waits for it (two seconds at most): how soon that work runs depends on the machine's load.
    private func settle(until done: (() -> Bool)? = nil) {
        let patience: TimeInterval = done == nil ? 0.05 : 2
        let start = Date()
        while Date().timeIntervalSince(start) < patience {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if let done, done() { return }
        }
    }

    /// What is stored for a key, without the registered default that `object(forKey:)` would also return.
    private func stored(_ key: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, kCFPreferencesCurrentApplication)
    }

    private func putBack(_ value: Any?, for key: String) {
        if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Selects a pane the way a click on its tab does; the window has to follow on its own.
    @discardableResult
    private func select(_ pane: SettingsPane) -> NSViewController {
        let index: Int = SettingsPane.allCases.firstIndex(of: pane)!
        tabs.selectedTabViewItemIndex = index
        settle()
        return tabs.tabViewItems[index].viewController!
    }

    func testEveryPaneIsShownWholeWhenTheScreenHasRoom() {
        open(screen: roomy, origin: NSPoint(x: 100, y: 1500))
        for pane in SettingsPane.allCases {
            let controller: NSViewController = select(pane)
            let wanted: CGFloat = controller.preferredContentSize.height
            XCTAssertGreaterThan(wanted, 100, "\(pane) reports its size")
            XCTAssertEqual(controller.view.frame.height, wanted, accuracy: 1, "\(pane) is not cut")
            XCTAssertEqual(window.frame.width, SettingsLayout.width, accuracy: 1)
        }
    }

    /// The bug this guards against: a settings window taller than the screen, with no way to reach its end.
    func testWindowStaysOnASmallScreenAndThePaneScrolls() {
        let screen = NSRect(x: 0, y: 100, width: 1200, height: 360)
        open(screen: screen, origin: NSPoint(x: 200, y: 110))
        var scrolled = 0
        for pane in SettingsPane.allCases {
            let controller: NSViewController = select(pane)
            XCTAssertLessThanOrEqual(window.frame.height, screen.height + 0.5, "\(pane): window taller than the screen")
            XCTAssertGreaterThanOrEqual(window.frame.minY, screen.minY - 0.5, "\(pane): window below the screen")
            XCTAssertLessThanOrEqual(window.frame.maxY, screen.maxY + 0.5, "\(pane): window above the screen")
            if controller.preferredContentSize.height > controller.view.frame.height + 1 { scrolled += 1 }
        }
        XCTAssertGreaterThan(scrolled, 0, "at least one pane is taller than this screen and has to scroll")
    }

    /// The window grows downwards from its top edge: near the bottom of the screen a taller pane must push it up.
    func testSwitchingToATallerPaneAtTheBottomOfTheScreenMovesTheWindowUp() {
        open(screen: roomy, origin: NSPoint(x: 100, y: 1500))
        // Which pane is the tallest depends on the machine (the Notes pane lists the agents found on it).
        var heights: [(pane: SettingsPane, height: CGFloat)] = []
        for pane in SettingsPane.allCases { heights.append((pane, select(pane).preferredContentSize.height)) }
        let shortest = heights.min { $0.height < $1.height }!
        let tallest = heights.max { $0.height < $1.height }!
        XCTAssertGreaterThan(tallest.height, shortest.height + 50, "the panes differ in height")

        select(shortest.pane)
        let before: CGFloat = window.frame.height
        window.setFrameOrigin(NSPoint(x: 100, y: roomy.minY + 5))
        select(tallest.pane)
        XCTAssertGreaterThan(window.frame.height, before + 50)
        XCTAssertGreaterThanOrEqual(window.frame.minY, roomy.minY - 0.5)
    }

    /// A pane can grow without a tab switch: whisper.cpp has more rows than Handy.
    func testPaneGrowingAtTheBottomOfTheScreenMovesTheWindowUp() {
        let settings = AppSettings.shared
        let engineBefore: Any? = stored("engine")
        let engineInUse: String = settings.engine
        defer {
            settings.engine = engineInUse
            putBack(engineBefore, for: "engine")
        }
        settings.engine = "handy"
        open(screen: roomy, origin: NSPoint(x: 100, y: 1500))
        select(.transcription)
        let before: CGFloat = window.frame.height
        window.setFrameOrigin(NSPoint(x: 100, y: roomy.minY + 5))

        settings.engine = "whisper"
        settle { self.window.frame.height > before + 30 }
        XCTAssertGreaterThan(window.frame.height, before + 30, "whisper.cpp needs more rows")
        XCTAssertGreaterThanOrEqual(window.frame.minY, roomy.minY - 0.5)
    }

    /// On a screen lower than the window can get, the title bar and the tabs stay on it.
    func testOnAScreenLowerThanTheWindowTheTopEdgeStaysVisible() {
        let screen = NSRect(x: 0, y: 100, width: 1200, height: 120)
        open(screen: screen, origin: NSPoint(x: 200, y: 110))
        for pane in SettingsPane.allCases {
            select(pane)
            XCTAssertGreaterThan(window.frame.height, screen.height, "\(pane): the window cannot get this low")
            XCTAssertEqual(window.frame.maxY, screen.maxY, accuracy: 0.5, "\(pane): top edge at the top of the screen")
        }
    }

    func testWindowShrinksWhenTheScreenGetsSmaller() {
        open(screen: roomy, origin: NSPoint(x: 100, y: 1500))
        select(.general)
        let small = NSRect(x: 0, y: 0, width: 1200, height: 300)
        XCTAssertGreaterThan(window.frame.height, small.height, "the pane does not fit the smaller screen")
        tabs.visibleFrame = { _ in small }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        XCTAssertLessThanOrEqual(window.frame.height, small.height + 0.5)
        XCTAssertLessThanOrEqual(window.frame.maxY, small.maxY + 0.5)
        XCTAssertGreaterThanOrEqual(window.frame.minY, small.minY - 0.5)
    }

    func testWindowKeepsItsTitleAndOneTabPerPane() {
        open(screen: roomy, origin: NSPoint(x: 100, y: 1500))
        XCTAssertEqual(tabs.tabViewItems.map(\.label), ["General", "Auto-record", "Transcription", "Notes"])
        for pane in SettingsPane.allCases {
            select(pane)
            XCTAssertEqual(window.title, "Murmur — Settings")
        }
    }

    /// The real path: the setting is assigned and stored, and the window follows on the next turn of the main loop.
    func testTabsAndTitleFollowTheAppLanguage() {
        let settings = AppSettings.shared
        let languageStored: Any? = stored(L10n.defaultsKey)
        let languageInUse: String = settings.appLanguage
        defer {
            settings.appLanguage = languageInUse
            putBack(languageStored, for: L10n.defaultsKey)
        }
        unsetenv("MURMUR_LANG")  // tearDown puts it back
        settings.appLanguage = "en"
        open(screen: roomy, origin: NSPoint(x: 100, y: 1500))

        settings.appLanguage = "ru"
        settle { self.tabs.tabViewItems.first?.label == "Основные" }
        XCTAssertEqual(tabs.tabViewItems.map(\.label), ["Основные", "Автозапись", "Расшифровка", "Итоги"])
        XCTAssertEqual(window.title, "Murmur — Настройки")
        select(.notes)
        XCTAssertEqual(window.title, "Murmur — Настройки", "the title survives a tab switch")

        settings.appLanguage = "en"
        settle { self.tabs.tabViewItems.first?.label == "General" }
        XCTAssertEqual(tabs.tabViewItems.map(\.label), ["General", "Auto-record", "Transcription", "Notes"])
        XCTAssertEqual(window.title, "Murmur — Settings")
    }
}
