import AVFoundation
import XCTest
@testable import murmur

private let me = TranscriptionPipeline.meLabel
private let others = TranscriptionPipeline.othersLabel
private let pauseWord = tr("Пауза", "Paused")
private let pauseLine = tr("Пауза: не записывалось._", "Paused: nothing recorded._")

final class SpeechDetectorTests: XCTestCase {
    private let rate = 16_000.0

    private func tone(_ seconds: Double, amplitude: Float = 0.3) -> [Float] {
        (0..<Int(seconds * rate)).map { amplitude * sin(Float($0) * 2 * .pi * 220 / Float(rate)) }
    }

    private func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0.0005, count: Int(seconds * rate))
    }

    func testFindsSeparatedPhrases() {
        let audio = silence(1) + tone(1.5) + silence(2) + tone(1) + silence(1)
        let ranges = SpeechDetector.segments(audio, sampleRate: rate)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(Double(ranges[0].lowerBound) / rate, 0.75, accuracy: 0.1)
        XCTAssertEqual(Double(ranges[1].lowerBound) / rate, 4.25, accuracy: 0.1)
    }

    func testShortPauseKeepsOnePhrase() {
        let audio = silence(1) + tone(1) + silence(0.4) + tone(1) + silence(1)
        XCTAssertEqual(SpeechDetector.segments(audio, sampleRate: rate).count, 1)
    }

    func testSilenceAndTinyInputs() {
        XCTAssertTrue(SpeechDetector.segments(silence(5), sampleRate: rate).isEmpty)
        XCTAssertTrue(SpeechDetector.segments([], sampleRate: rate).isEmpty)
        XCTAssertTrue(SpeechDetector.segments([0.1, 0.2], sampleRate: rate).isEmpty)
    }

    func testLongMonologueIsSplit() {
        let audio = tone(70)
        let ranges = SpeechDetector.segments(audio, sampleRate: rate)
        XCTAssertGreaterThanOrEqual(ranges.count, 3)
        for r in ranges {
            XCTAssertLessThanOrEqual(Double(r.count) / rate, 31)
            XCTAssertLessThanOrEqual(r.upperBound, audio.count)
        }
    }

    func testRangesStayInBoundsWithSpeechAtEdges() {
        let audio = tone(1) + silence(2) + tone(1)
        for r in SpeechDetector.segments(audio, sampleRate: rate) {
            XCTAssertGreaterThanOrEqual(r.lowerBound, 0)
            XCTAssertLessThanOrEqual(r.upperBound, audio.count)
        }
    }
}

final class TranscriptTests: XCTestCase {
    private func seg(_ speaker: String, _ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(speaker: speaker, start: start, end: end, text: text)
    }

    func testEchoOfRemoteSpeechIsRemovedFromMic() {
        let segments = [
            seg(others, 1, 5, "Давайте обсудим план релиза на следующую неделю."),
            seg(me, 1.2, 5.1, "Давайте обсудим план релиза на следующую неделю"),
            seg(me, 7, 9, "Я подготовлю презентацию к пятнице."),
        ]
        let result = TranscriptionPipeline.removeEcho(segments)
        XCTAssertEqual(result.map(\.speaker), [others, me])
        XCTAssertEqual(result.last?.text, "Я подготовлю презентацию к пятнице.")
    }

    func testSameWordsAtDifferentTimeAreKept() {
        let segments = [
            seg(others, 1, 3, "Согласен, давайте так и сделаем."),
            seg(me, 20, 22, "Согласен, давайте так и сделаем."),
        ]
        XCTAssertEqual(TranscriptionPipeline.removeEcho(segments).count, 2)
    }

    func testMarkdownMergesConsecutivePhrasesOfSameSpeaker() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let md = TranscriptionPipeline.markdown([
            seg(me, 0, 2, "Привет."),
            seg(me, 3, 5, "Начнём?"),
            seg(others, 6, 8, "Да."),
            seg(me, 3700, 3702, "Пока."),
        ], folder: folder)

        XCTAssertTrue(md.contains("**[00:00:00] \(me):** Привет. Начнём?"))
        XCTAssertTrue(md.contains("**[00:00:06] \(others):** Да."))
        XCTAssertTrue(md.contains("**[01:01:40] \(me):** Пока."))
    }

    func testMarkdownMarksPauses() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let meta: [String: Any] = ["apps": ["manual"], "pauses": [["start": 10, "end": 70], ["start": 200]]]
        try JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("meta.json"))
        let md = TranscriptionPipeline.markdown([seg(me, 0, 5, "До."), seg(me, 80, 85, "После.")], folder: folder)
        let before = md.range(of: "До.")!, pause = md.range(of: "_[00:00:10–00:01:10] " + pauseLine)!
        let after = md.range(of: "После.")!, open = md.range(of: "_[00:03:20] " + pauseWord)!
        XCTAssertTrue(before.lowerBound < pause.lowerBound && pause.lowerBound < after.lowerBound && after.lowerBound < open.lowerBound)
    }

    func testWavHeader() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try TranscriptionPipeline.writeWav([0, 1, -1, 2], to: url)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, 44 + 8)
        XCTAssertEqual(String(decoding: data[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
        let samples = data[44...].withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(samples, [0, 32767, -32767, 32767]) // clipped
    }

    func testCompactedAudioMapsBackToOriginalTime() {
        let source = [Float](repeating: 0.1, count: 100)
        let compact = TranscriptionPipeline.CompactedAudio(source, ranges: [10..<20, 50..<60], gap: 5)
        XCTAssertEqual(compact.samples.count, 30)
        // sampleRate 10: compact t=0.5 -> original 15; t=1.6 (2nd chunk +1) -> original 51
        XCTAssertEqual(compact.originalTime(0.5, sampleRate: 10), 1.5, accuracy: 1e-9)
        XCTAssertEqual(compact.originalTime(1.6, sampleRate: 10), 5.1, accuracy: 1e-9)
        // inside the gap: clamped to the end of the first chunk
        XCTAssertEqual(compact.originalTime(1.2, sampleRate: 10), 2.0, accuracy: 1e-9)
    }

    func testHallucinationFilter() {
        XCTAssertTrue(TranscriptionPipeline.isHallucination("Продолжение следует..."))
        XCTAssertTrue(TranscriptionPipeline.isHallucination("Субтитры сделал DimaTorzok"))
        XCTAssertTrue(TranscriptionPipeline.isHallucination("[BLANK_AUDIO]"))
        XCTAssertFalse(TranscriptionPipeline.isHallucination("Давай обсудим субботний релиз"))
    }
}

final class AutoStopTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)

    func testStopsOnlyAfterMicIsFreeLongEnough() {
        var tracker = AutoStopTracker()
        XCTAssertFalse(tracker.shouldStop(micBusy: true, now: t0, delay: 150))
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 10, delay: 150))
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 159, delay: 150))
        XCTAssertTrue(tracker.shouldStop(micBusy: false, now: t0 + 160, delay: 150))
    }

    func testBusyMicResetsTheCountdown() {
        var tracker = AutoStopTracker()
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0, delay: 150))
        XCTAssertFalse(tracker.shouldStop(micBusy: true, now: t0 + 140, delay: 150))
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 141, delay: 150))
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 290, delay: 150))
        XCTAssertTrue(tracker.shouldStop(micBusy: false, now: t0 + 291, delay: 150))
    }

    /// Manual recording started with the mic free (⌃⌥R before a call, or right after one ended):
    /// it must not stop on its own until a call actually takes the mic, then ends with that call.
    func testUnarmedTrackerWaitsForTheCallThenEndsWithIt() {
        var tracker = AutoStopTracker(armed: false)
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0, delay: 60))
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 600, delay: 60))  // offline: keeps going
        XCTAssertFalse(tracker.shouldStop(micBusy: true, now: t0 + 700, delay: 60))   // joined a call
        XCTAssertTrue(tracker.armed)
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 2000, delay: 60))
        XCTAssertTrue(tracker.shouldStop(micBusy: false, now: t0 + 2060, delay: 60))
    }

    /// Offline meeting: a browser grabs the mic for a second (device check). That must not arm the
    /// auto-stop; only a hold of `armAfter` seconds in a row does.
    func testBriefMicGrabDoesNotArmManualRecording() {
        var tracker = AutoStopTracker(armed: false)
        XCTAssertFalse(tracker.shouldStop(micBusy: true, now: t0, delay: 60, armAfter: 3))
        XCTAssertFalse(tracker.shouldStop(micBusy: true, now: t0 + 1, delay: 60, armAfter: 3))
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 2, delay: 60, armAfter: 3))
        XCTAssertFalse(tracker.armed)
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 500, delay: 60, armAfter: 3))
        XCTAssertFalse(tracker.shouldStop(micBusy: true, now: t0 + 600, delay: 60, armAfter: 3))
        XCTAssertFalse(tracker.armed, "the earlier grab doesn't count towards this hold")
        XCTAssertFalse(tracker.shouldStop(micBusy: true, now: t0 + 603, delay: 60, armAfter: 3))
        XCTAssertTrue(tracker.armed)
        XCTAssertFalse(tracker.shouldStop(micBusy: false, now: t0 + 1000, delay: 60, armAfter: 3))
        XCTAssertTrue(tracker.shouldStop(micBusy: false, now: t0 + 1060, delay: 60, armAfter: 3))
    }
}

final class StallDetectorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)

    func testGrowingCounterNeverStalls() {
        var d = StallDetector(timeout: 6, maxTimeout: 60)
        for i in 0..<100 { XCTAssertNil(d.check(frames: Int64(i), now: t0 + Double(i) * 2)) }
    }

    func testStuckCounterTriggersRestartWithBackoff() {
        var d = StallDetector(timeout: 6, maxTimeout: 60)
        d.restarted(frames: 100, now: t0)
        XCTAssertNil(d.check(frames: 100, now: t0 + 4))
        XCTAssertEqual(d.check(frames: 100, now: t0 + 6), 6)
        d.restarted(frames: 100, now: t0 + 6)
        XCTAssertNil(d.check(frames: 100, now: t0 + 16))   // second timeout is 12 s
        XCTAssertEqual(d.check(frames: 100, now: t0 + 18), 12)
        d.restarted(frames: 100, now: t0 + 18)
        for i in 1...3 { XCTAssertNil(d.check(frames: 100 + Int64(i), now: t0 + 18 + Double(i) * 2)) }  // steady growth
        XCTAssertEqual(d.check(frames: 103, now: t0 + 30), 6)
    }
}

final class AudioFileWriterTests: XCTestCase {
    private func buffer(_ seconds: Double, rate: Double = 48_000) -> AVAudioPCMBuffer {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(seconds * rate))!
        b.frameLength = b.frameCapacity
        return b
    }

    private func tone(_ seconds: Double, channels: AVAudioChannelCount = 1) -> AVAudioPCMBuffer {
        let f = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(seconds * 48_000))!
        b.frameLength = b.frameCapacity
        for c in 0..<Int(channels) {
            for i in 0..<Int(b.frameLength) { b.floatChannelData![c][i] = 0.5 * sin(Float(i) * 0.05) }
        }
        return b
    }

    /// Decodes the file and returns the peak level of every second.
    private func peaks(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: b)
        let d = b.floatChannelData![0]
        return stride(from: 0, to: Int(b.frameLength) - 47_999, by: 48_000).map { s in
            (s..<(s + 48_000)).map { abs(d[$0]) }.max()!
        }
    }

    func testNothingIsWrittenDuringPauseAndTimeAxisIsKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let t0 = Date()
        let w = try AudioFileWriter(url: url, sampleRate: 48_000, channels: 2, label: "test", startedAt: t0)
        for i in 0..<9 {
            if i == 3 { w.setPaused(true, at: hostNow()) }
            if i == 6 { w.setPaused(false, at: hostNow() - 10) }  // long ago: no grace left
            w.write(tone(1, channels: 2), arrivedAt: t0 + Double(i + 1))
        }
        XCTAssertEqual(Double(w.writtenFrames) / 48_000, 9, accuracy: 0.05)
        w.close()
        let p = try peaks(url)
        XCTAssertGreaterThan(p[1], 0.3)
        XCTAssertLessThan(p[4], 0.001)  // seconds 3–5 are the pause
        XCTAssertGreaterThan(p[7], 0.3)
    }

    func testBuffersLandAtTheirArrivalTime() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let t0 = Date()
        let w = try AudioFileWriter(url: url, sampleRate: 48_000, channels: 1, label: "test", startedAt: t0)
        w.write(buffer(1), arrivedAt: t0 + 5)          // late start: 4 s of silence, then 1 s
        XCTAssertEqual(Double(w.writtenFrames) / 48_000, 5, accuracy: 0.05)
        w.write(buffer(1), arrivedAt: t0 + 6)          // no gap
        XCTAssertEqual(Double(w.writtenFrames) / 48_000, 6, accuracy: 0.05)
        w.write(buffer(1), arrivedAt: t0 + 7.3)        // jitter under 0.5 s is ignored
        XCTAssertEqual(Double(w.writtenFrames) / 48_000, 7, accuracy: 0.05)
        w.write(buffer(1, rate: 44_100), arrivedAt: t0 + 20)  // gap and another sample rate
        XCTAssertEqual(Double(w.writtenFrames) / 48_000, 20, accuracy: 0.1)
        w.close()
    }
}

final class PauseGateTests: XCTestCase {
    private func gate() -> PauseGate {
        var g = PauseGate()
        g.set(paused: true, at: 100)
        g.set(paused: false, at: 110)
        return g
    }

    func testDelayedBuffersFromThePauseAreMutedByCaptureTime() {
        let g = gate()
        XCTAssertTrue(g.mutes(capturedAt: 109, duration: 0.1, now: 112.5))    // arrived 2.4 s after resume
        XCTAssertFalse(g.mutes(capturedAt: 98, duration: 1, now: 100.5))      // before the pause, arrived during it
        XCTAssertTrue(g.mutes(capturedAt: 99.9, duration: 0.2, now: 101))     // straddles the pause start
        XCTAssertFalse(g.mutes(capturedAt: 110.5, duration: 0.1, now: 111))
        XCTAssertTrue(g.mutes(capturedAt: 109, duration: 0.1, now: 130))      // older than 5 s: still muted
    }

    func testOpenPauseMutesEverything() {
        var g = PauseGate()
        XCTAssertFalse(g.mutes(capturedAt: 1, duration: 1, now: 2))
        g.set(paused: true, at: 5)
        XCTAssertTrue(g.mutes(capturedAt: 1000, duration: 1, now: 1001))
    }

    func testUnknownOrAbsurdTimestampsFallBackToArrival() {
        let g = gate()
        for t in [nil, 0, 99_999] as [TimeInterval?] {
            XCTAssertTrue(g.mutes(capturedAt: t, duration: 0.1, now: 105))
            XCTAssertTrue(g.mutes(capturedAt: t, duration: 0.1, now: 110.4))
            XCTAssertFalse(g.mutes(capturedAt: t, duration: 0.1, now: 111))
        }
    }
}

final class PauseAndSpeechDetectorTests: XCTestCase {
    func testLongZeroRunDoesNotTurnRoomNoiseIntoSpeech() {
        let rate = 16_000.0
        var rng = SystemRandomNumberGenerator()
        func noise(_ s: Double) -> [Float] { (0..<Int(s * rate)).map { _ in Float.random(in: -0.004...0.004, using: &rng) } }
        func tone(_ s: Double) -> [Float] { (0..<Int(s * rate)).map { 0.3 * sin(Float($0) * 2 * .pi * 220 / Float(rate)) } }
        let plain = noise(5) + tone(2) + noise(20)
        let paused = noise(5) + tone(2) + noise(20) + [Float](repeating: 0, count: Int(60 * rate))
        let a = SpeechDetector.segments(plain, sampleRate: rate)
        let b = SpeechDetector.segments(paused, sampleRate: rate, pauses: [(27, .infinity)])
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(b.count, a.count)
    }

    func testQuietSpeechOverZerosIsStillFoundWithoutPauses() {
        let rate = 16_000.0
        func tone(_ s: Double, _ a: Float) -> [Float] { (0..<Int(s * rate)).map { a * sin(Float($0) * 2 * .pi * 220 / Float(rate)) } }
        let zeros = [Float](repeating: 0, count: Int(8 * rate))
        let audio = tone(20, 0.08) + zeros + tone(3, 0.008) + zeros + tone(20, 0.08)
        XCTAssertEqual(SpeechDetector.segments(audio, sampleRate: rate).count, 3)
    }

    func testMarkdownDoesNotMergeAcrossAPause() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONSerialization.data(withJSONObject: ["apps": ["manual"], "pauses": [["start": 10.9, "end": 11.8]]])
            .write(to: folder.appendingPathComponent("meta.json"))
        let md = TranscriptionPipeline.markdown([
            TranscriptSegment(speaker: me, start: 5, end: 10.8, text: "До."),
            TranscriptSegment(speaker: me, start: 12, end: 15, text: "После."),
        ], folder: folder)
        XCTAssertTrue(md.range(of: "До.")!.lowerBound < md.range(of: pauseWord)!.lowerBound)
        XCTAssertTrue(md.range(of: pauseWord)!.lowerBound < md.range(of: "После.")!.lowerBound)
    }
}

final class PressAndPauseCarryTests: XCTestCase {
    func testPressesMadeBeforeTheLastChangeAreIgnored() {
        var f = PressFilter()
        XCTAssertTrue(f.accepts(pressedAt: 1))
        f.changed(at: 100)                           // e.g. an auto start that blocked the main thread till 100
        XCTAssertFalse(f.accepts(pressedAt: 90))     // pressed while it was blocked
        XCTAssertFalse(f.accepts(pressedAt: 100.1))
        XCTAssertTrue(f.accepts(pressedAt: 101))
    }

    func testPauseIsCarriedOnlyForAWhile() {
        let carry = PauseCarry(since: 1000)
        XCTAssertTrue(carry.applies(at: 1000))
        XCTAssertTrue(carry.applies(at: 1599))
        XCTAssertFalse(carry.applies(at: 1601))
        XCTAssertTrue(carry.applies(at: 995))  // never fails towards recording
    }

    /// A pause must be on from the very first buffer when a recording starts paused.
    func testWriterStartedPausedKeepsNothing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let w = try AudioFileWriter(url: url, sampleRate: 48_000, channels: 1, label: "test", startedAt: Date())
        w.setPaused(true, at: hostNow())
        let f = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 48_000)!
        b.frameLength = 48_000
        for i in 0..<48_000 { b.floatChannelData![0][i] = 0.5 }
        w.write(b, capturedAt: hostNow() - 1)
        w.close()
        for i in 0..<48_000 { XCTAssertEqual(b.floatChannelData![0][i], 0, "sample \(i)"); if b.floatChannelData![0][i] != 0 { break } }
    }

    func testWriteAfterCloseIsIgnored() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let w = try AudioFileWriter(url: url, sampleRate: 48_000, channels: 1, label: "test", startedAt: Date())
        w.close()
        let f = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 4800)!
        b.frameLength = 4800
        w.write(b)
        XCTAssertEqual(w.writtenFrames, 0)
    }

    /// A burst of buffers delivered late must land where it was captured, not push the track forward.
    func testLateBurstDoesNotShiftTheTrack() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let t0 = Date() - 3, host0 = hostNow()
        let w = try AudioFileWriter(url: url, sampleRate: 48_000, channels: 1, label: "test", startedAt: t0)
        let f = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        func buf() -> AVAudioPCMBuffer { let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 48_000)!; b.frameLength = 48_000; return b }
        for i in 0..<3 {                             // captured at 0–3 s, delivered together at 3 s
            w.write(buf(), capturedAt: host0 - 3 + Double(i), arrivedAt: Date())
        }
        XCTAssertEqual(Double(w.writtenFrames) / 48_000, 3, accuracy: 0.05)
    }
}

final class StallDetectorRecoveryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)

    /// One burst of buffers right after a restart is not a recovery: the backoff must keep growing.
    func testBurstAfterRestartDoesNotResetTheBackoff() {
        var d = StallDetector(timeout: 15, maxTimeout: 60)
        d.restarted(frames: 0, now: t0)
        XCTAssertEqual(d.check(frames: 0, now: t0 + 15), 15)
        d.restarted(frames: 100, now: t0 + 15)
        XCTAssertNil(d.check(frames: 200, now: t0 + 30))   // burst, then silence
        XCTAssertNil(d.check(frames: 200, now: t0 + 45))   // would have been 15 s with a reset
        XCTAssertEqual(d.check(frames: 200, now: t0 + 60), 30)
    }

    func testSteadyGrowthResetsTheBackoff() {
        var d = StallDetector(timeout: 6, maxTimeout: 60)
        d.restarted(frames: 0, now: t0)
        XCTAssertEqual(d.check(frames: 0, now: t0 + 6), 6)
        d.restarted(frames: 0, now: t0 + 6)
        for i in 1...4 { XCTAssertNil(d.check(frames: Int64(i) * 10, now: t0 + 6 + Double(i) * 2)) }
        XCTAssertEqual(d.check(frames: 40, now: t0 + 20), 6)
    }
}

final class ReviewRegressionTests: XCTestCase {
    /// Speech squeezed between pauses, with no audio outside their margins, must still be found.
    func testShortSpeechBetweenPausesIsFound() {
        let rate = 16_000.0
        let zeros = [Float](repeating: 0, count: Int(5 * rate))
        // Types spelled out: without them the Swift compiler of the macos-15 CI runner gives up type-checking this line.
        let speech: [Float] = (0..<Int(0.9 * rate)).map { (i: Int) -> Float in
            let phase: Float = Float(i) * 2 * Float.pi * 220 / Float(rate)
            return 0.3 * sin(phase)
        }
        let audio = zeros + speech + zeros
        let pauses: [(start: Double, end: Double)] = [(0, 5), (5.9, .infinity)]
        XCTAssertEqual(SpeechDetector.segments(audio, sampleRate: rate, pauses: pauses).count, 1)
    }

    /// Growth seen before a stall must not count towards the recovery after it.
    func testStallForgetsEarlierGrowth() {
        let t0 = Date(timeIntervalSince1970: 0)
        var d = StallDetector(timeout: 6, maxTimeout: 60)
        for i in 1...4 { XCTAssertNil(d.check(frames: Int64(i) * 10, now: t0 + Double(i) * 2)) }   // steady growth
        XCTAssertEqual(d.check(frames: 40, now: t0 + 14), 6)
        d.restarted(frames: 40, now: t0 + 14)
        XCTAssertNil(d.check(frames: 50, now: t0 + 16))        // one growth after the restart: not a recovery
        XCTAssertNil(d.check(frames: 50, now: t0 + 22))        // 6 s would restart now; the backoff is 12 s
        XCTAssertEqual(d.check(frames: 50, now: t0 + 28), 12)
    }
}

final class WhisperPauseTests: XCTestCase {
    func testSplitByPauses() {
        let rate = Int(TranscriptionPipeline.sampleRate)
        let ranges = [0..<(2 * rate), (3 * rate)..<(5 * rate), (70 * rate)..<(75 * rate)]
        XCTAssertEqual(TranscriptionPipeline.splitByPauses(ranges, []), [ranges])
        XCTAssertEqual(TranscriptionPipeline.splitByPauses(ranges, [(8, 68)]), [Array(ranges[0...1]), [ranges[2]]])
        XCTAssertEqual(TranscriptionPipeline.splitByPauses(ranges, [(80, .infinity)]), [ranges])
        XCTAssertTrue(TranscriptionPipeline.splitByPauses([], [(8, 68)]).isEmpty)
    }

    /// Speech on both sides of a pause goes to whisper-cli separately, so its times can't slip across the pause.
    func testSpeechAfterAPauseKeepsItsPlace() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONSerialization.data(withJSONObject: ["apps": ["manual"], "pauses": [["start": 8, "end": 68]]])
            .write(to: folder.appendingPathComponent("meta.json"))

        let f = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 48_000 * 75)!
        b.frameLength = b.frameCapacity
        let d = b.floatChannelData![0]
        for i in 0..<Int(b.frameLength) {
            let t = Double(i) / 48_000
            d[i] = t < 5 || t >= 70 ? 0.3 * sin(Float(i) * 0.03) : 0
        }
        let start = Date()
        let w = try AudioFileWriter(url: folder.appendingPathComponent("mic.aac"), sampleRate: 48_000, channels: 1,
                                    label: "test", startedAt: start)
        w.write(b, arrivedAt: start + 75)
        w.close()

        // A stand-in for whisper-cli: every call returns one phrase that starts right at the beginning of its audio.
        let cli = folder.appendingPathComponent("fake-whisper.sh")
        try """
        #!/bin/bash
        while [ $# -gt 0 ]; do [ "$1" = -of ] && of="$2"; shift; done
        echo '{"transcription":[{"text":"фраза","offsets":{"from":0,"to":4000}}]}' > "$of.json"
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let model = folder.appendingPathComponent("model.bin")
        try Data().write(to: model)

        _ = try TranscriptionPipeline(engine: .whisper(cli: cli.path, model: model.path, language: "ru")).run(folder: folder)
        let segments = try JSONDecoder().decode([TranscriptSegment].self,
                                                from: Data(contentsOf: folder.appendingPathComponent("transcript.json")))
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments.first?.start ?? -1, 0, accuracy: 1)
        XCTAssertEqual(segments.last?.start ?? -1, 70, accuracy: 1.5)
        let md = try String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8)
        let lines = md.components(separatedBy: "\n").filter { $0.contains("фраза") || $0.contains(pauseWord) }
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines.count == 3 && lines[1].contains(pauseWord))
    }
}

final class StuckEngineTests: XCTestCase {
    /// A queue stuck forever (an engine call that never returns in Core Audio) must not hold up the caller.
    func testWaitOnStuckQueueGivesUpAfterTimeout() {
        let queue = DispatchQueue(label: "test.stuck")
        let release = DispatchSemaphore(value: 0)
        queue.async { release.wait() }
        defer { release.signal() }

        let returned = expectation(description: "runOnQueue returned")
        var result: Bool?
        var ranLater = false
        let ran = expectation(description: "work ran once the queue was free")
        DispatchQueue.global().async {
            result = runOnQueue(queue, timeout: 0.3) {
                ranLater = true
                ran.fulfill()
            }
            returned.fulfill()
        }
        wait(for: [returned], timeout: 3)
        XCTAssertEqual(result, false)
        XCTAssertFalse(ranLater)

        release.signal()
        wait(for: [ran], timeout: 3)
    }

    func testWaitOnFreeQueueRunsTheWork() {
        let queue = DispatchQueue(label: "test.free")
        var ran = false
        XCTAssertTrue(runOnQueue(queue, timeout: 3) { ran = true })
        XCTAssertTrue(ran)
    }
}

final class QueueProbeTests: XCTestCase {
    func testStuckQueueIsSeenAndAWorkingOneIsNot() {
        let probe = QueueProbe()
        let queue = DispatchQueue(label: "test.probe")
        XCTAssertEqual(probe.unansweredFor(on: queue, now: 100), 0)
        queue.sync {}  // the probe block has run
        XCTAssertEqual(probe.unansweredFor(on: queue, now: 200), 0, "an answered probe must not count as stuck")

        let release = DispatchSemaphore(value: 0)
        queue.sync {}
        queue.async { release.wait() }  // the queue is stuck from now on
        XCTAssertEqual(probe.unansweredFor(on: queue, now: 300), 0)  // the probe of t=200 was answered; new one sent
        XCTAssertEqual(probe.unansweredFor(on: queue, now: 340), 40)
        XCTAssertEqual(probe.unansweredFor(on: queue, now: 345), 45)
        release.signal()
        queue.sync {}
        XCTAssertEqual(probe.unansweredFor(on: queue, now: 350), 0, "a queue that is free again is not stuck")
    }
}

final class RestartHandoffTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "murmur.tests.handoff"  // fixed: cfprefsd may write the file again after the teardown
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock {
            d.removePersistentDomain(forName: name)
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(name).plist")
            try? FileManager.default.removeItem(at: plist)
        }
        return d
    }

    func testHandoffIsTakenOnceAndKeepsEverything() {
        let d = defaults()
        var h = RestartHandoff(writtenAt: 1000)
        h.transcribe = ["/r/a", "/r/b"]
        h.summarize = ["/r/c"]
        h.pauseSince = 990
        h.manual = ManualResume(armed: true)
        h.suppressAuto = true
        h.continues = true
        h.restarts = [700, 1000]
        h.save(to: d)
        XCTAssertEqual(RestartHandoff.take(from: d, now: 1010), h)
        XCTAssertNil(RestartHandoff.take(from: d, now: 1011), "taken once")
    }

    func testLateHandoffKeepsThePauseAndPreRebootOneIsIgnored() {
        let d = defaults()
        var paused = RestartHandoff(writtenAt: 1000)
        paused.pauseSince = 990
        paused.save(to: d)
        let late = RestartHandoff.take(from: d, now: 1000 + RestartHandoff.lifetime + 1)
        XCTAssertEqual(late?.pauseSince, 990, "a late handoff still carries the pause")
        XCTAssertEqual(late?.isFresh(now: 1000 + RestartHandoff.lifetime + 1), false)
        XCTAssertEqual(RestartHandoff(writtenAt: 1000).isFresh(now: 1010), true)
        RestartHandoff(writtenAt: 1000).save(to: d)
        XCTAssertNil(RestartHandoff.take(from: d, now: 50), "host time went back: a reboot")
        XCTAssertNil(d.data(forKey: RestartHandoff.key), "an ignored handoff is removed too")
    }

    func testRestartsAreLimitedWithinTheWindow() {
        XCTAssertTrue(RestartHandoff.mayRestart(after: [], now: 1000))
        XCTAssertTrue(RestartHandoff.mayRestart(after: [900], now: 1000))
        XCTAssertFalse(RestartHandoff.mayRestart(after: [900, 950], now: 1000))
        XCTAssertTrue(RestartHandoff.mayRestart(after: [100, 950], now: 1000), "old restarts don't count")
        XCTAssertTrue(RestartHandoff.mayRestart(after: [5000, 950], now: 1000), "restarts from before a reboot don't count")
    }
}

final class SkillInstallerTests: XCTestCase {
    func testInstallUpdateAndRemove() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("skill-\(UUID().uuidString)")
        let home = tmp.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let source = tmp.appendingPathComponent("SKILL.md")
        try "v1".write(to: source, atomically: true, encoding: .utf8)

        let installer = SkillInstaller(source: source, home: home)
        let codex = try XCTUnwrap(installer.availableTargets.first { $0.name == "Codex" })
        XCTAssertFalse(installer.availableTargets.contains { $0.name == "Claude Code" })
        XCTAssertEqual(installer.state(codex), .notInstalled)

        try installer.install(codex)
        XCTAssertEqual(installer.state(codex), .upToDate)
        let installed = home.appendingPathComponent(".codex/skills/murmur-meeting-notes/SKILL.md")
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "v1")

        try "v2".write(to: source, atomically: true, encoding: .utf8)
        XCTAssertEqual(installer.state(codex), .outdated)
        try installer.install(codex)
        XCTAssertEqual(installer.state(codex), .upToDate)

        try installer.uninstall(codex)
        XCTAssertEqual(installer.state(codex), .notInstalled)
    }
}

final class L10nTests: XCTestCase {
    func testInAppChoiceOverridesSystem() {
        let old = UserDefaults.standard.object(forKey: L10n.defaultsKey)
        defer { UserDefaults.standard.set(old, forKey: L10n.defaultsKey) }
        guard ProcessInfo.processInfo.environment["MURMUR_LANG"] == nil else { return }
        UserDefaults.standard.set("ru", forKey: L10n.defaultsKey)
        XCTAssertEqual(L10n.language, "ru")
        UserDefaults.standard.set("en", forKey: L10n.defaultsKey)
        XCTAssertEqual(L10n.language, "en")
        UserDefaults.standard.set("system", forKey: L10n.defaultsKey)
        XCTAssertEqual(L10n.language, L10n.resolve(Locale.preferredLanguages))
    }

    func testFollowsSystemPriorityAndFallsBackToEnglish() {
        XCTAssertEqual(L10n.resolve(["ru-RU", "en-US"]), "ru")
        XCTAssertEqual(L10n.resolve(["en-GB", "ru"]), "en")
        XCTAssertEqual(L10n.resolve(["de-DE", "ru-RU"]), "ru")
        XCTAssertEqual(L10n.resolve(["de-DE", "fr"]), "en")
        XCTAssertEqual(L10n.resolve([]), "en")
    }
}

final class SummaryLanguageTests: XCTestCase {
    func testDetectsRussianVersusOtherLanguages() {
        XCTAssertTrue(Summarizer.isMostlyRussian("# Встреча\n\n**Я** [00:01]: Привет, как дела? OK"))
        XCTAssertFalse(Summarizer.isMostlyRussian("# Meeting\n\n**Me** [00:01]: Hello, how are you?"))
    }
}

final class AudioProcessesTests: XCTestCase {
    func testBundleIDResolution() {
        let claude = "/Users/me/.local/share/claude/versions/2.1.309"
        XCTAssertEqual(AudioProcesses.bundleID(reported: nil, path: claude), "com.anthropic.claude-code")
        XCTAssertEqual(AudioProcesses.bundleID(reported: "2.1.309", path: claude), "com.anthropic.claude-code")
        XCTAssertEqual(AudioProcesses.bundleID(reported: "us.zoom.xos", path: "/Applications/zoom.us"), "us.zoom.xos")
        XCTAssertEqual(AudioProcesses.bundleID(reported: "", path: "/opt/homebrew/bin/rec"), "rec")
        XCTAssertNil(AudioProcesses.bundleID(reported: nil, path: nil))
    }
}
