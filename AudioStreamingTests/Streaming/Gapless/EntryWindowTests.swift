import AVFoundation
import XCTest
@testable import AudioStreaming

/// An entry plays from its start time to its end time (`AudioEntryOptions`).
final class EntryWindowTests: XCTestCase {
    // MARK: The window

    func testKeepsEverythingWithoutStartAndEnd() {
        var window = EntryWindow(start: 0, end: nil)
        XCTAssertEqual(window.admit(100).keep, 100)
        XCTAssertFalse(window.reachedEnd)
    }

    func testDropsBeforeTheStartAcrossChunks() {
        var window = EntryWindow(start: 150, end: nil)
        XCTAssertEqual(window.admit(100).drop, 100)
        XCTAssertEqual(window.admit(100).keep, 50)
        let split = window.admit(100)
        XCTAssertEqual(split.drop, 0)
        XCTAssertEqual(split.keep, 100)
    }

    func testCutsAtTheEndAndReportsIt() {
        var window = EntryWindow(start: 0, end: 250)
        XCTAssertEqual(window.admit(200).keep, 200)
        XCTAssertFalse(window.reachedEnd)
        let split = window.admit(100)
        XCTAssertEqual(split.keep, 50)
        XCTAssertTrue(window.reachedEnd)
        XCTAssertEqual(window.admit(100).keep, 0)
    }

    func testStartAndEndInOneChunk() {
        var window = EntryWindow(start: 10, end: 30)
        let split = window.admit(100)
        XCTAssertEqual(split.drop, 10)
        XCTAssertEqual(split.keep, 20)
        XCTAssertTrue(window.reachedEnd)
    }

    func testAfterASeekCountsFromTheSeekTimeAndKeepsTheEnd() {
        let options = AudioEntryOptions(startTime: 1, endTime: 2)
        var window = EntryWindow(options: options, sampleRate: 100, seekTime: 1.5)
        XCTAssertEqual(window.admit(30).keep, 30)
        XCTAssertEqual(window.admit(30).keep, 20)
        XCTAssertTrue(window.reachedEnd)
    }

    func testRebaseOnlyBeforeTheFirstFrames() {
        var window = EntryWindow(start: 0, end: 100, position: 50)
        window.rebase(to: 90)
        XCTAssertEqual(window.admit(20).keep, 10)
        window.rebase(to: 0)
        XCTAssertTrue(window.reachedEnd)
    }

    func testPeekDoesNotCount() {
        var window = EntryWindow(start: 0, end: 100)
        XCTAssertEqual(window.peek(150).keep, 100)
        XCTAssertFalse(window.reachedEnd)
        XCTAssertEqual(window.admit(60).keep, 60)
    }

    func testTimesThatAreNotFiniteCountAsNone() {
        let options = AudioEntryOptions(startTime: .infinity, endTime: .infinity, gain: .nan)
        XCTAssertEqual(options.startTime, 0)
        XCTAssertNil(options.endTime)
        XCTAssertEqual(options.gain, 1)
        XCTAssertNil(AudioEntryOptions(endTime: 1e300).endTime)
        XCTAssertNil(AudioEntryOptions(endTime: .nan).endTime)
        var window = EntryWindow(options: AudioEntryOptions(startTime: -.infinity, endTime: .infinity), sampleRate: 48000)
        XCTAssertEqual(window.admit(10).keep, 10)
    }

    func testEachEntryHasItsOwnSerial() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let source = StubAudioSource(length: 0, audioFileHint: 0)
        let first = AudioEntry(source: source, entryId: AudioEntryId(id: "a"), outputAudioFormat: format)
        let second = AudioEntry(source: source, entryId: AudioEntryId(id: "a"), outputAudioFormat: format)
        XCTAssertNotEqual(first.serial, second.serial)
    }

    func testCrossfadeEndCanBeTakenBack() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let entry = AudioEntry(source: StubAudioSource(length: 0, audioFileHint: 0), entryId: AudioEntryId(id: "a"),
                               outputAudioFormat: format, options: AudioEntryOptions(endTime: 100))
        let next = AudioEntry(source: StubAudioSource(length: 0, audioFileHint: 0), entryId: AudioEntryId(id: "b"),
                              outputAudioFormat: format)
        entry.setEndTime(90, by: next)
        XCTAssertEqual(entry.options.endTime, 90)
        XCTAssertTrue(entry.endTimeSetBy === next)
        // a loop's next pass uses the options it was made with
        XCTAssertEqual(entry.queuedOptions.endTime, 100)
        entry.restoreEndTime()
        XCTAssertEqual(entry.options.endTime, 100)
        XCTAssertNil(entry.endTimeSetBy)
    }

    func testEndCanMoveUntilItIsReached() {
        var window = EntryWindow(start: 0, end: 100)
        _ = window.admit(50)
        XCTAssertTrue(window.setEnd(nil))
        XCTAssertTrue(window.setEnd(60))
        XCTAssertFalse(window.setEnd(40))
        _ = window.admit(20)
        XCTAssertTrue(window.reachedEnd)
        XCTAssertFalse(window.setEnd(nil))
    }

    func testOptionsAreClamped() {
        let options = AudioEntryOptions(startTime: -1, endTime: -2, gain: 2)
        XCTAssertEqual(options.startTime, 0)
        XCTAssertEqual(options.endTime, 0)
        XCTAssertEqual(options.gain, 1)
        XCTAssertEqual(AudioEntryOptions(startTime: 3, endTime: 1).endTime, 3)
    }

    // MARK: Decoding

    private let reference = GaplessFixture.reference()

    private func assertWindow(_ fixture: String, start: Double, end: Double?, frames expected: Int,
                              file: StaticString = #filePath, line: UInt = #line) throws
    {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode([fixture], options: [AudioEntryOptions(startTime: start, endTime: end)])
        XCTAssertEqual(frames.frameCount, expected, "frames of \(fixture)", file: file, line: line)
        let offset = Int(start * 44100)
        // the chirp's period is short near its end: search less there
        XCTAssertEqual(GaplessFixture.lag(of: frames, startingAt: offset, at: 1000, search: 4), 0,
                       "lag at the start of \(fixture)", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    func testAacPlaysFromItsStartToItsEnd() throws {
        try assertWindow("aac.m4a", start: 0.2, end: 0.7, frames: 22050)
    }

    func testMp3PlaysFromItsStartToItsEnd() throws {
        try assertWindow("mp3-tagged.mp3", start: 0.25, end: 0.5, frames: 11025)
    }

    func testFlacEndsAtItsEnd() throws {
        try assertWindow("flac.flac", start: 0, end: 0.4, frames: 17640)
    }

    func testVorbisPlaysFromItsStartToItsEnd() throws {
        try assertWindow("vorbis.ogg", start: 0.1, end: 0.6, frames: 22050)
    }

    /// The parser is not given the rest of the stream once the end is reached
    func testReadingStopsAtTheEnd() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        _ = try harness.decode(["aac.m4a"], chunkSize: 1024, options: [AudioEntryOptions(endTime: 0.3)])
        XCTAssertTrue(harness.lastEndedAtEndTime)
        let size = try GaplessFixture.data("aac.m4a").count
        // (the header and the packets read ahead come first: only stopping before the end is certain)
        XCTAssertLessThan(harness.lastParsedBytes, size - 2048)
    }

    /// The next entry follows at once, without a gap, after the end of the first
    func testTheNextEntryFollowsTheEnd() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode(["aac.m4a", "aac.m4a"],
                                        options: [AudioEntryOptions(endTime: 0.5), AudioEntryOptions(startTime: 0.5)])
        XCTAssertEqual(frames.frameCount, 44100)
        // the chirp continues where the first ended
        for at in [20000, 22050 - 1024, 22050 + 512, 30000] {
            XCTAssertEqual(GaplessFixture.lag(of: frames, at: at, search: 4), 0, "lag at \(at)")
        }
    }

    // MARK: Gain

    func testScaleRampsFromOneGainToTheOther() {
        var samples: [Float] = Array(repeating: 1, count: 8)
        samples.withUnsafeMutableBufferPointer {
            AudioPlayerRenderProcessor.scale($0.baseAddress!, frames: 4, channels: 2, from: 1, to: 0.5)
        }
        XCTAssertEqual(samples, [0.875, 0.875, 0.75, 0.75, 0.625, 0.625, 0.5, 0.5])
    }

    func testScaleKeepsSamplesAtUnityGain() {
        var samples: [Float] = [0.3, -0.3]
        samples.withUnsafeMutableBufferPointer {
            AudioPlayerRenderProcessor.scale($0.baseAddress!, frames: 1, channels: 2, from: 1, to: 1)
        }
        XCTAssertEqual(samples, [0.3, -0.3])
    }
}
