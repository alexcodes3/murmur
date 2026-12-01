import AVFoundation
import XCTest
@testable import murmur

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
            seg("Собеседники", 1, 5, "Давайте обсудим план релиза на следующую неделю."),
            seg("Я", 1.2, 5.1, "Давайте обсудим план релиза на следующую неделю"),
            seg("Я", 7, 9, "Я подготовлю презентацию к пятнице."),
        ]
        let result = TranscriptionPipeline.removeEcho(segments)
        XCTAssertEqual(result.map(\.speaker), ["Собеседники", "Я"])
        XCTAssertEqual(result.last?.text, "Я подготовлю презентацию к пятнице.")
    }

    func testSameWordsAtDifferentTimeAreKept() {
        let segments = [
            seg("Собеседники", 1, 3, "Согласен, давайте так и сделаем."),
            seg("Я", 20, 22, "Согласен, давайте так и сделаем."),
        ]
        XCTAssertEqual(TranscriptionPipeline.removeEcho(segments).count, 2)
    }

    func testMarkdownMergesConsecutivePhrasesOfSameSpeaker() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let md = TranscriptionPipeline.markdown([
            seg("Я", 0, 2, "Привет."),
            seg("Я", 3, 5, "Начнём?"),
            seg("Собеседники", 6, 8, "Да."),
            seg("Я", 3700, 3702, "Пока."),
        ], folder: folder)

        XCTAssertTrue(md.contains("**[00:00:00] Я:** Привет. Начнём?"))
        XCTAssertTrue(md.contains("**[00:00:06] Собеседники:** Да."))
        XCTAssertTrue(md.contains("**[01:01:40] Я:** Пока."))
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

final class PressAndPauseCarryTests: XCTestCase {
    func testPressesMadeBeforeTheLastChangeAreIgnored() {
        var f = PressFilter()
        XCTAssertTrue(f.accepts(pressedAt: 1))
        f.changed(at: 100)                           // e.g. an auto start that blocked the main thread till 100
        XCTAssertFalse(f.accepts(pressedAt: 90))     // pressed while it was blocked
        XCTAssertFalse(f.accepts(pressedAt: 100.1))
        XCTAssertTrue(f.accepts(pressedAt: 101))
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
