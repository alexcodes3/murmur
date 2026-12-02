import Carbon.HIToolbox
import Foundation

/// System-wide hotkey via Carbon (works without Accessibility permission).
final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let id: UInt32
    private let action: (_ pressedAt: TimeInterval) -> Void

    /// `pressedAt` is when the key was pressed (clock: `eventNow`): the action itself may run much later,
    /// after the main thread was blocked.
    init(id: UInt32 = 1, action: @escaping (_ pressedAt: TimeInterval) -> Void) {
        self.id = id
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return noErr }
            let me = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            // Every instance gets every hotkey event: pass on the ones that belong to another instance.
            var pressed = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            guard status == noErr, pressed.id == me.id else { return OSStatus(eventNotHandledErr) }
            let pressedAt = GetEventTime(event)
            DispatchQueue.main.async { me.action(pressedAt) }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
    }

    /// Returns false if the shortcut is already taken by another app.
    @discardableResult
    func register(_ combo: HotKeyCombo?) -> Bool {
        unregister()
        guard let combo else { return true }
        let id = EventHotKeyID(signature: OSType(0x4D52_4D52), id: self.id) // 'MRMR'
        let status = RegisterEventHotKey(combo.keyCode, combo.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr { log("hotkey \(combo.display) registration failed: \(status)") }
        return status == noErr
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
    }
}

/// Current time on the clock of hotkey events.
func eventNow() -> TimeInterval { GetCurrentEventTime() }

/// Drops hotkey presses made before the last start, stop or pause was finished. Presses queued while the
/// main thread is blocked arrive together afterwards: a second "nothing happened" press must not undo what
/// the first one (or an auto start) has just done.
struct PressFilter {
    private var lastChange: TimeInterval = -.infinity

    mutating func changed(at time: TimeInterval) { lastChange = time }

    func accepts(pressedAt: TimeInterval) -> Bool { pressedAt > lastChange + 0.3 }
}
