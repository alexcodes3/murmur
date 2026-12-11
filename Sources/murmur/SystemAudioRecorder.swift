import AVFoundation
import CoreAudio
import Foundation

/// Records all system output audio (other meeting participants) via a global Core Audio process tap.
///
/// The private aggregate device contains only the tap (no hardware sub-device), so headset inputs are
/// never activated and the capture keeps working when the output device changes. If the tap format
/// changes (e.g. switching to a device with another sample rate) the capture is rebuilt and the writer
/// resamples into the file's fixed format. All control methods must be called on the main thread.
final class SystemAudioRecorder {
    private var writer: AudioFileWriter?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var failedAttempts = 0
    private var retryPending = false
    private var watchdog: DispatchSourceTimer?
    private var stall = StallDetector(timeout: 15, maxTimeout: 60)

    /// Never throws for capture errors (e.g. `get tfmt failed: !obj` while Core Audio is reconfiguring at call
    /// start): it retries with backoff, a watchdog restarts capture when buffers stop, and the writer pads
    /// gaps with silence so "Собеседники" stay aligned with the mic track.
    func start(to url: URL, startedAt: Date, paused: Bool = false) throws {
        writer = try AudioFileWriter(url: url, sampleRate: 48_000, channels: 2, label: "system", startedAt: startedAt)
        if paused { writer?.setPaused(true, at: hostNow()) }
        addListener(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        attemptStart()
        startWatchdog()
    }

    func closeFile() { writer?.close() }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        removeListeners()
        stopCapture()
        writer?.close()
        writer = nil
    }

    func setPaused(_ value: Bool, at time: TimeInterval) { writer?.setPaused(value, at: time) }

    private var isCapturing: Bool { aggregateID != kAudioObjectUnknown }

    private func attemptStart() {
        guard writer != nil, !isCapturing else { return }
        // Timed for the log: this runs on the main thread, and a start has blocked it for 10 s.
        let began = Date()
        defer {
            let took = Date().timeIntervalSince(began)
            if took >= 1 { log("system audio: start attempt blocked for \(String(format: "%.1f", took)) s") }
        }
        do {
            try startCapture()
            if failedAttempts > 0 { log("system audio: capture started after \(failedAttempts) failed attempt(s)") }
            failedAttempts = 0
        } catch {
            failedAttempts += 1
            log("system audio start failed (attempt \(failedAttempts)): \(error)")
            removeListeners(on: tapID)
            stopCapture()  // drop a half-created tap/aggregate before retrying
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard !retryPending else { return }
        retryPending = true
        let delays: [Double] = [1, 2, 5, 10]
        let delay = failedAttempts <= delays.count ? delays[failedAttempts - 1] : 30
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryPending = false
            self.attemptStart()
        }
    }

    /// Buffers come only while some app is playing (the aggregate auto-starts with the tap). No new frames
    /// while somebody plays means the tap died silently; silence itself is not a failure.
    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self, let writer = self.writer else { return }
            if !self.isCapturing {
                if !self.retryPending { self.attemptStart() }
            } else if !AudioProcesses.anyOutputRunning() {
                self.stall.restarted(frames: writer.writtenFrames, now: Date())
            } else if let silentFor = self.stall.check(frames: writer.writtenFrames, now: Date()) {
                self.restartCapture(reason: "no audio buffers for \(Int(silentFor)) s")
            }
        }
        timer.resume()
        watchdog = timer
    }

    private func startCapture() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "Murmur Tap"
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Murmur Aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "AudioHardwareCreateAggregateDevice")

        var asbd: AudioStreamBasicDescription = try readValue(tapID, kAudioTapPropertyFormat,
                                                              default: AudioStreamBasicDescription())
        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0, asbd.mBytesPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &asbd) else {
            throw CoreAudioError.status("tap format", -1)
        }
        tapFormat = format
        let writer = self.writer
        // The tap's streams are the last buffers of the aggregate's input list.
        let tapBufferCount = format.isInterleaved ? 1 : Int(format.channelCount)

        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { _, inInput, inInputTime, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            guard list.count >= tapBufferCount, let first = list.last, first.mDataByteSize > 0 else { return }
            let frames = first.mDataByteSize / format.streamDescription.pointee.mBytesPerFrame
            guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            copy.frameLength = frames
            let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for (i, src) in list.suffix(tapBufferCount).enumerated() where i < dst.count {
                guard let s = src.mData, let d = dst[i].mData else { continue }
                memcpy(d, s, Int(min(src.mDataByteSize, dst[i].mDataByteSize)))
            }
            let stamp = inInputTime.pointee
            let valid = stamp.mFlags.contains(.hostTimeValid) && stamp.mHostTime > 0
            writer?.write(copy, capturedAt: valid ? AVAudioTime.seconds(forHostTime: stamp.mHostTime) : nil)
        }, "AudioDeviceCreateIOProcIDWithBlock")

        try check(AudioDeviceStart(aggregateID, ioProcID), "AudioDeviceStart")
        addListener(tapID, kAudioTapPropertyFormat)
        // The format may have changed while the device was starting, before the listener was in place.
        var current: AudioStreamBasicDescription = try readValue(tapID, kAudioTapPropertyFormat,
                                                                 default: AudioStreamBasicDescription())
        guard AVAudioFormat(streamDescription: &current) == format else {
            throw CoreAudioError.status("tap format changed during start", -1)
        }
        if let writer { stall.restarted(frames: writer.writtenFrames, now: Date()) }
    }

    private func stopCapture() {
        // Timed for the log: this runs on the main thread too, and Core Audio teardown can block.
        let began = Date()
        defer {
            let took = Date().timeIntervalSince(began)
            if took >= 1 { log("system audio: stopping capture blocked for \(String(format: "%.1f", took)) s") }
        }
        if aggregateID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func restartCapture(reason: String) {
        guard writer != nil else { return }
        log("system audio: \(reason), restarting capture (output: \(AudioDevices.defaultName(input: false)))")
        removeListeners(on: tapID)
        stopCapture()
        attemptStart()
    }

    private func addListener(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        var addr = address(selector)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            if selector == kAudioTapPropertyFormat {
                // A queued block may fire after that tap is gone.
                guard object == self.tapID, self.isCapturing else { return }
                var asbd = (try? readValue(self.tapID, kAudioTapPropertyFormat, default: AudioStreamBasicDescription()))
                    ?? AudioStreamBasicDescription()
                if let new = AVAudioFormat(streamDescription: &asbd), new == self.tapFormat { return }
                self.stall.reset()
                self.restartCapture(reason: "tap format changed")
            } else {
                self.stall.reset()
                self.restartCapture(reason: "output device changed")
            }
        }
        if AudioObjectAddPropertyListenerBlock(object, &addr, .main, block) == noErr {
            listeners.append((object, addr, block))
        }
    }

    private func removeListeners(on object: AudioObjectID? = nil) {
        listeners.removeAll { entry in
            guard object == nil || entry.0 == object else { return false }
            var addr = entry.1
            AudioObjectRemovePropertyListenerBlock(entry.0, &addr, .main, entry.2)
            return true
        }
    }
}
