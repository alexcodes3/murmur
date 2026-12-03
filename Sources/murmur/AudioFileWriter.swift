import AVFoundation
import Foundation

/// Serial, thread-safe writer that converts incoming buffers to the file's fixed format.
///
/// Recordings are written as ADTS AAC (`.aac`): every frame is self-contained, so the file
/// stays readable even if the app crashes or is killed mid-meeting (unlike `.m4a`).
final class AudioFileWriter: @unchecked Sendable {
    let format: AVAudioFormat
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private let queue: DispatchQueue
    private let label: String
    /// Session clock: the file position of a buffer is its arrival time relative to this moment.
    private let startedAt: Date
    /// Frames written so far in `format`; touched only on `queue`.
    private var framesWritten: AVAudioFramePosition = 0

    /// Frames written so far (in the file's format). Used by watchdogs to see whether capture is alive.
    var writtenFrames: AVAudioFramePosition { queue.sync { framesWritten } }

    init(url: URL, sampleRate: Double, channels: AVAudioChannelCount, label: String, startedAt: Date) throws {
        self.label = label
        self.startedAt = startedAt
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: channels, interleaved: false) else {
            throw CoreAudioError.status("writer format", -1)
        }
        self.format = format
        queue = DispatchQueue(label: "murmur.writer.\(label)")
        file = try AVAudioFile(forWriting: url, settings: aacSettings(sampleRate: sampleRate, channels: channels),
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private let pauseLock = NSLock()
    private var pauseGate = PauseGate()

    /// While paused, incoming audio is replaced with zeros before it reaches the file: nothing said during
    /// a pause is stored, and the time axis stays intact. `at` is host time in seconds (see `hostNow`).
    func setPaused(_ value: Bool, at time: TimeInterval) {
        pauseLock.lock()
        defer { pauseLock.unlock() }
        pauseGate.set(paused: value, at: time)
    }

    private func isMuted(capturedAt: TimeInterval?, duration: TimeInterval) -> Bool {
        pauseLock.lock()
        defer { pauseLock.unlock() }
        return pauseGate.mutes(capturedAt: capturedAt, duration: duration, now: hostNow())
    }

    /// Takes ownership of `buffer` (it must not be reused by the caller).
    ///
    /// If the file lags behind the session clock (capture started late or had a gap), the hole is filled
    /// with silence first, so both tracks stay on the same time axis.
    ///
    /// `capturedAt`: host time (seconds) of the buffer's first sample, nil if unknown.
    func write(_ buffer: AVAudioPCMBuffer, capturedAt: TimeInterval? = nil, arrivedAt: Date = Date()) {
        guard buffer.format.sampleRate > 0 else { return }
        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        if isMuted(capturedAt: capturedAt, duration: duration) { buffer.zero() }
        // A buffer may arrive late (delivered in a burst): it belongs to the moment it was captured.
        // A timestamp too far off is not believed (age 0: by arrival).
        let lag = capturedAt.map { hostNow() - ($0 + duration) } ?? 0
        let age = (0...5).contains(lag) ? lag : 0
        queue.async { [self] in
            guard let file else { return }
            padSilence(to: arrivedAt.timeIntervalSince(startedAt) - age - duration, file: file)
            do {
                if buffer.format == format {
                    try file.write(from: buffer)
                    framesWritten += AVAudioFramePosition(buffer.frameLength)
                } else if let converted = convert(buffer) {
                    try file.write(from: converted)
                    framesWritten += AVAudioFramePosition(converted.frameLength)
                }
            } catch {
                log("write error: \(error)")
            }
        }
    }

    /// Appends silence so the file is `seconds` long; gaps under 0.5 s are ignored. Runs on `queue`.
    private func padSilence(to seconds: TimeInterval, file: AVAudioFile) {
        var missing = AVAudioFramePosition(seconds * format.sampleRate) - framesWritten
        guard missing > AVAudioFramePosition(format.sampleRate / 2) else { return }
        log("\(label): padding \(String(format: "%.1f", Double(missing) / format.sampleRate)) s of silence")
        let chunk = AVAudioFrameCount(format.sampleRate)
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        silence.frameLength = chunk  // mDataByteSize follows frameLength; set it before zeroing
        silence.zero()
        do {
            while missing > 0 {
                silence.frameLength = AVAudioFrameCount(min(missing, AVAudioFramePosition(chunk)))
                try file.write(from: silence)
                framesWritten += AVAudioFramePosition(silence.frameLength)
                missing -= AVAudioFramePosition(silence.frameLength)
            }
        } catch {
            log("\(label): padding error: \(error)")
        }
    }

    func close() {
        queue.sync { file = nil }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            if buffer.format.channelCount == 1, format.channelCount == 2 {
                converter?.channelMap = [0, 0]
            }
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if let error { log("convert error: \(error)"); return nil }
        return out
    }
}

/// Monotonic host time in seconds: the clock of audio timestamps (`mHostTime`, `AVAudioTime.hostTime`).
func hostNow() -> TimeInterval { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

/// Decides which buffers fall into a pause. Judged by capture time, because a delayed buffer can arrive
/// long after the pause ended (and a late one can arrive after it began while holding earlier speech).
struct PauseGate {
    private var intervals: [(start: TimeInterval, end: TimeInterval?)] = []
    private static let before: TimeInterval = 0.05   // margins: drop a bit of speech rather than leak some
    private static let after: TimeInterval = 0.2
    private static let trusted: TimeInterval = 2     // an older timestamp is not taken at its word
    private static let unknownTimeGrace: TimeInterval = 0.5

    private var isPaused: Bool { intervals.last.map { $0.end == nil } ?? false }

    mutating func set(paused: Bool, at time: TimeInterval) {
        guard paused != isPaused else { return }
        if paused { intervals.append((time, nil)) } else { intervals[intervals.count - 1].end = time }
    }

    func mutes(capturedAt: TimeInterval?, duration: TimeInterval, now: TimeInterval) -> Bool {
        guard !intervals.isEmpty else { return false }
        let byCapture = capturedAt.map { start in
            intervals.contains { start + duration > $0.start - Self.before && start < ($0.end ?? .infinity) + Self.after }
        }
        if let start = capturedAt, let byCapture, start <= now + 0.5, start + duration >= now - Self.trusted { return byCapture }
        // Unusable or very old timestamp: mute if either clock says it belongs to a pause.
        return byCapture == true || intervals.contains { $0.start <= now && now < ($0.end ?? .infinity) + Self.unknownTimeGrace }
    }
}

func aacSettings(sampleRate: Double, channels: AVAudioChannelCount) -> [String: Any] {
    [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: channels,
        AVEncoderBitRateKey: channels > 1 ? 128_000 : 64_000,
    ]
}

extension AVAudioPCMBuffer {
    func zero() {
        for b in UnsafeMutableAudioBufferListPointer(mutableAudioBufferList) {
            if let data = b.mData { memset(data, 0, Int(b.mDataByteSize)) }
        }
    }

    func deepCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let src = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (s, d) in zip(src, dst) {
            guard let sData = s.mData, let dData = d.mData else { continue }
            memcpy(dData, sData, Int(min(s.mDataByteSize, d.mDataByteSize)))
        }
        return copy
    }
}
