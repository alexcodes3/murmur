import AVFoundation
import Foundation

/// Records the default input device (your microphone) and follows device changes (e.g. AirPods connect).
/// Control methods (`start`, `stop`, `setPaused`) are called on the main thread; every AVAudioEngine
/// operation runs on a private serial queue, because creating/starting an engine can block for many
/// seconds while a Bluetooth headset switches profile, and the main thread must stay responsive
/// (hotkeys, pause, the other track's start).
///
/// After a device switch a reused AVAudioEngine can "start" without errors yet deliver no
/// buffers, so every restart builds a fresh engine, a watchdog restarts input when buffers stop arriving,
/// and gaps are padded with silence so "Я" stays aligned with the system track.
final class MicRecorder {
    private let queue = DispatchQueue(label: "murmur.mic.engine")
    /// Set by `stop` before it waits for `queue`, so that nothing queued before it starts an engine again.
    private let stopped = Flag()

    // Main thread only.
    private var fileWriter: AudioFileWriter?
    private let probe = QueueProbe()

    /// Main thread: for how long the engine queue hasn't run anything (a long time = stuck in Core Audio).
    func unresponsiveFor(now: TimeInterval) -> TimeInterval {
        probe.unansweredFor(on: queue, now: now)
    }

    // `queue` only.
    private var engine: AVAudioEngine?
    private var writer: AudioFileWriter?
    private var observer: NSObjectProtocol?
    private var retryWork: DispatchWorkItem?
    private var retryCount = 0
    private var restartPending = false
    private var lastConfigRestart: Date?
    private var configDelay: TimeInterval = 0.5
    private var watchdog: DispatchSourceTimer?
    private var stall = StallDetector(timeout: 6, maxTimeout: 60)

    func start(to url: URL, startedAt: Date, paused: Bool = false) throws {
        let writer = try AudioFileWriter(url: url, sampleRate: 48_000, channels: 1, label: "mic", startedAt: startedAt)
        fileWriter = writer
        if paused { writer.setPaused(true, at: hostNow()) }
        // A moment later, so that a headset switching profile doesn't hold up the start of system audio.
        queue.asyncAfter(deadline: .now() + 0.5) { [self] in
            guard !stopped.isSet else { return }
            self.writer = writer
            restart()
            startWatchdog()
        }
    }

    /// From here on nothing is recorded and no engine is started any more (`stop` still has to follow).
    func closeFile() {
        stopped.set()
        fileWriter?.close()
    }

    /// Waits for an engine operation in progress (if any), but not forever: an engine call can get stuck inside
    /// Core Audio for good (seen 2026-12-02: a device change at the end of a call, `inputNode.outputFormat` never
    /// returned), and waiting for it froze the whole app with the recording unsaved. Returns false if the engine
    /// was left behind stuck; the file is closed either way.
    @discardableResult
    func stop(timeout: TimeInterval = 5) -> Bool {
        stopped.set()
        fileWriter?.close()
        fileWriter = nil
        let finished = runOnQueue(queue, timeout: timeout) { [self] in
            watchdog?.cancel()
            watchdog = nil
            retryWork?.cancel()
            retryWork = nil
            let tearingDown = Date()
            teardownEngine()
            let took = Date().timeIntervalSince(tearingDown)
            if took >= 1 { log("mic: stopping the engine blocked for \(String(format: "%.1f", took)) s") }
            writer = nil
        }
        if !finished {
            log("mic engine stuck in Core Audio for \(timeout) s, leaving it behind")
        }
        return finished
    }

    func setPaused(_ value: Bool, at time: TimeInterval) { fileWriter?.setPaused(value, at: time) }

    private func teardownEngine() {
        dispatchPrecondition(condition: .onQueue(queue))
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, let writer = self.writer, self.retryWork == nil, !self.restartPending else { return }
            if let silentFor = self.stall.check(frames: writer.writtenFrames, now: Date()) {
                log("mic stalled: no buffers for \(Int(silentFor)) s, restarting input")
                self.restart()
            }
        }
        timer.resume()
        watchdog = timer
    }

    /// Bursts of notifications (Bluetooth switches send several) collapse into one restart. Changes that keep
    /// coming right after a restart are delayed more and more: some devices answer every start with one.
    /// A notification of an engine that has already been replaced says nothing about the current one.
    private func scheduleRestart(from source: AVAudioEngine) {
        guard writer != nil, !restartPending, source === engine, !stopped.isSet else { return }
        restartPending = true
        let calm = lastConfigRestart.map { Date().timeIntervalSince($0) > 30 } ?? true
        configDelay = calm ? 0.5 : min(configDelay * 2, 4)
        queue.asyncAfter(deadline: .now() + configDelay) { [weak self] in
            guard let self else { return }
            self.restartPending = false
            guard self.writer != nil, !self.stopped.isSet else { return }
            self.lastConfigRestart = Date()
            log("mic configuration changed, restarting input")
            self.stall.reset()
            self.restart()
        }
    }

    private func restart() {
        guard writer != nil, !stopped.isSet else { return }
        retryWork?.cancel()
        retryWork = nil
        let began = Date()
        do {
            try startEngine()
            retryCount = 0
        } catch {
            let took = String(format: "%.1f", Date().timeIntervalSince(began))
            // Input often reports 0 Hz for a moment while Bluetooth routes switch; retry with backoff.
            teardownEngine()
            retryCount += 1
            let delay = min(Double(retryCount), 10)
            log("mic start failed after \(took) s (\(error)), retrying in \(Int(delay))s")
            let work = DispatchWorkItem { [weak self] in
                self?.retryWork = nil
                self?.restart()
            }
            retryWork = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func startEngine() throws {
        dispatchPrecondition(condition: .onQueue(queue))
        // Timed for the log: opening a Bluetooth mic has taken up to 30 s (headset profile switch).
        let tearingDown = Date()
        teardownEngine()
        let teardownTook = Date().timeIntervalSince(tearingDown)
        if teardownTook >= 1 { log("mic: stopping the old engine blocked for \(String(format: "%.1f", teardownTook)) s") }
        // No device reads here: this queue is timed by the stuck-mic check. Devices are logged by the controller.
        log("mic: opening input")
        let opening = Date()
        let engine = AVAudioEngine()
        self.engine = engine
        // queue: nil + async: the engine posts this from its internal queue, which must never wait for
        // `queue` (that one may itself be inside an engine call: deadlock).
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { [weak self, weak engine] _ in
            guard let self else { return }
            self.queue.async {
                guard let engine else { return }
                self.scheduleRestart(from: engine)
            }
        }
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        let formatTook = Date().timeIntervalSince(opening)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0, let writer else {
            throw CoreAudioError.status("no input device", -1)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, when in
            // Keep only the first channel; the writer resamples to the file format.
            guard let copy = buffer.deepCopy() else { return }
            writer.write(copy.firstChannel() ?? copy,
                         capturedAt: when.isHostTimeValid && when.hostTime > 0 ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil)
        }
        engine.prepare()
        try engine.start()
        stall.restarted(frames: writer.writtenFrames, now: Date())
        let took = String(format: "opening took %.1f s, of which engine + input format %.1f s", Date().timeIntervalSince(opening), formatTook)
        log("mic input started: \(Int(inFormat.sampleRate)) Hz, \(inFormat.channelCount) ch (\(took))")
    }
}

/// Runs `work` on `queue` and waits for it at most `timeout` seconds. Returns false on timeout; `work` then
/// still runs whenever the queue gets to it.
func runOnQueue(_ queue: DispatchQueue, timeout: TimeInterval, _ work: @escaping () -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    queue.async {
        work()
        done.signal()
    }
    return done.wait(timeout: .now() + timeout) == .success
}

/// A flag that can be set from one thread and read from another.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock(); defer { lock.unlock() }
        value = true
    }
}

/// Detects that a frame counter stopped growing. After every fruitless restart the timeout doubles
/// (up to `maxTimeout`), so a dead device doesn't cause an endless tight restart loop. Only growth seen in
/// several checks in a row counts as recovery: one burst right after a restart doesn't.
struct StallDetector {
    private let timeout: TimeInterval
    private let maxTimeout: TimeInterval
    private var current: TimeInterval
    private var lastFrames: Int64 = -1
    private var lastGrowth: Date?
    private var growths = 0
    private static let recovered = 3

    init(timeout: TimeInterval, maxTimeout: TimeInterval) {
        self.timeout = timeout
        self.maxTimeout = maxTimeout
        current = timeout
    }

    /// Forget the backoff: the restart has an outside reason (device change), not a dead device.
    mutating func reset() { current = timeout }

    /// Capture was just (re)started: give it a full timeout before judging it.
    mutating func restarted(frames: Int64, now: Date) {
        lastFrames = frames
        lastGrowth = now
        growths = 0
    }

    /// Returns how long the counter has been stuck if it's time to restart, else nil.
    mutating func check(frames: Int64, now: Date) -> TimeInterval? {
        guard let since = lastGrowth, frames == lastFrames else {
            lastFrames = frames
            lastGrowth = now
            growths += 1
            if growths >= Self.recovered { current = timeout }
            return nil
        }
        growths = 0
        let stuck = now.timeIntervalSince(since)
        guard stuck >= current else { return nil }
        current = min(current * 2, maxTimeout)
        lastGrowth = now
        return stuck
    }
}

private extension AVAudioPCMBuffer {
    func firstChannel() -> AVAudioPCMBuffer? {
        guard format.channelCount > 1, !format.isInterleaved,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: frameLength),
              let src = floatChannelData?[0], let dst = out.floatChannelData?[0] else { return nil }
        out.frameLength = frameLength
        memcpy(dst, src, Int(frameLength) * MemoryLayout<Float>.size)
        return out
    }
}
