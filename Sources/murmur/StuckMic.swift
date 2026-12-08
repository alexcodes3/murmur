import Foundation

/// Tells from the main thread whether a serial queue still runs its work: a probe block is sent to it, and the time
/// without an answer grows while the queue is stuck (an engine call that never returns inside Core Audio).
final class QueueProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var sentAt: TimeInterval?

    /// Seconds the last probe has been waiting; 0 when it was answered (a new probe is sent then).
    func unansweredFor(on queue: DispatchQueue, now: TimeInterval) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        if let sentAt { return max(0, now - sentAt) }
        sentAt = now
        queue.async { [self] in
            lock.lock()
            sentAt = nil
            lock.unlock()
        }
        return 0
    }
}

struct ManualResume: Codable, Equatable {
    /// Its call auto-stop was armed (see `AutoStopTracker`).
    var armed: Bool
}

/// What Murmur hands to its next instance when it restarts because the mic got stuck in Core Audio (kept in
/// UserDefaults): recordings still to transcribe or summarize, a pause to carry over, a manual recording to go on with, and the
/// recent restarts, so that a Core Audio broken system-wide can't make it restart in a loop.
struct RestartHandoff: Codable, Equatable {
    /// Host time (`hostNow`) when it was written: it keeps counting across a restart and starts over after a reboot.
    var writtenAt: TimeInterval
    var transcribe: [String] = []
    /// Recordings waiting for a summary only (asked for from the menu).
    var summarize: [String] = []
    /// `PauseCarry.since` of the stopped recording, if it ended during a pause.
    var pauseSince: TimeInterval?
    /// The stopped recording was a manual one cut short: the next instance goes on with it.
    var manual: ManualResume?
    /// The user stopped recording this call by hand: no auto recording until the mic is free.
    var suppressAuto = false
    /// A recording was cut for the restart: the next one is its continuation and is kept however short.
    var continues = false
    /// Host times of restarts because of a stuck mic.
    var restarts: [TimeInterval] = []

    static let key = "restartHandoff"
    static let lifetime: TimeInterval = 120
    static let restartWindow: TimeInterval = 600
    static let maxRestartsInWindow = 2

    /// Reads and removes the handoff. Nil if there is none, or it was written before a reboot (host time is then
    /// smaller than when it was written). A late one is still returned: its pause and "don't record this call" must
    /// hold whatever happens (they expire by themselves); only what starts something new checks `isFresh`.
    static func take(from defaults: UserDefaults, now: TimeInterval) -> RestartHandoff? {
        guard let data = defaults.data(forKey: key) else { return nil }
        defaults.removeObject(forKey: key)
        guard let handoff = try? JSONDecoder().decode(RestartHandoff.self, from: data),
              now >= handoff.writtenAt else { return nil }
        return handoff
    }

    func isFresh(now: TimeInterval) -> Bool { now - writtenAt < Self.lifetime }

    func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }

    static func recent(_ restarts: [TimeInterval], now: TimeInterval) -> [TimeInterval] {
        restarts.filter { now >= $0 && now - $0 < restartWindow }
    }

    /// May a recording be cut to restart because of a stuck mic? Not more than `maxRestartsInWindow` times in
    /// `restartWindow`: after that the recording goes on without the mic.
    static func mayRestart(after restarts: [TimeInterval], now: TimeInterval) -> Bool {
        recent(restarts, now: now).count < maxRestartsInWindow
    }
}
