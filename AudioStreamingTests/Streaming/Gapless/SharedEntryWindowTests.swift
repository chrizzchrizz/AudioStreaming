import AVFoundation
import XCTest
@testable import AudioStreaming

/// The window the decoders and the player share, and its hold (`AudioEntryOptions.holdTime`).
final class SharedEntryWindowTests: XCTestCase {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 100, channels: 2)!

    private func entry(_ options: AudioEntryOptions = .default) -> AudioEntry {
        AudioEntry(source: StubAudioSource(length: 0, audioFileHint: 0), entryId: AudioEntryId(id: "e"),
                   outputAudioFormat: format, options: options)
    }

    func testHoldsAtItsTimeUntilReleased() {
        let window = SharedEntryWindow()
        let held = entry(AudioEntryOptions(holdTime: 2))
        window.start(for: held, sampleRate: 100)
        XCTAssertEqual(window.framesBeforeHold, 200)
        XCTAssertFalse(window.isHolding)
        _ = window.admit(200)
        XCTAssertTrue(window.isHolding)
        window.releaseHold(of: entry())
        XCTAssertTrue(window.isHolding, "another entry's release")
        window.releaseHold(of: held)
        XCTAssertFalse(window.isHolding)
        XCTAssertNil(window.framesBeforeHold)
    }

    func testAnEntryWhoseEndWasDecidedDoesNotHold() {
        let window = SharedEntryWindow()
        let held = entry(AudioEntryOptions(holdTime: 1))
        held.isHoldReleased = true
        window.start(for: held, sampleRate: 100)
        _ = window.admit(500)
        XCTAssertFalse(window.isHolding)
    }

    func testSetEndOfAnEntryNotOpenYetOrReadAlready() {
        let window = SharedEntryWindow()
        let reading = entry()
        let other = entry()
        window.start(for: reading, sampleRate: 100)
        _ = window.admit(300)
        XCTAssertFalse(window.setEnd(200, for: reading), "read past it")
        XCTAssertTrue(window.setEnd(400, for: reading))
        // not open yet: its options apply when it opens
        XCTAssertTrue(window.setEnd(100, for: other))
        // read to its end already
        other.framesState.lastFrameQueued = 50
        XCTAssertFalse(window.setEnd(100, for: other))
    }

    /// The decoder waits at the hold, and goes on to the end once it is released from another thread
    func testDecoderWaitsAtTheHoldUntilReleased() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        harness.processor.mayHold = { true }
        let done = expectation(description: "decoded")
        var frames: [Float] = []
        DispatchQueue.global().async {
            frames = (try? harness.decode(["aac.m4a"], options: [AudioEntryOptions(holdTime: 0.4)])) ?? []
            done.fulfill()
        }
        // waits at 0.4 s
        let deadline = Date().addingTimeInterval(2)
        while !harness.processor.window.isHolding, Date() < deadline { usleep(1000) }
        XCTAssertTrue(harness.processor.window.isHolding)
        usleep(100_000)
        XCTAssertTrue(harness.processor.window.isHolding)

        harness.processor.window.releaseHold()
        harness.rendererContext.packetsSemaphore.signal()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(frames.frameCount, 44100)
    }

    /// Without leave to wait, the hold is released at once
    func testDecoderGoesOnWhenItMayNotHold() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        harness.processor.mayHold = { false }
        let frames = try harness.decode(["aac.m4a"], options: [AudioEntryOptions(holdTime: 0.4)])
        XCTAssertEqual(frames.frameCount, 44100)
    }

    /// The options change under the window's lock, only when the end moved
    func testSetEndAppliesOnlyWhenItMoved() {
        let window = SharedEntryWindow()
        let reading = entry()
        window.start(for: reading, sampleRate: 100)
        _ = window.admit(300)
        var applied = 0
        window.setEnd(200, for: reading) { applied += 1 }
        XCTAssertEqual(applied, 0)
        window.setEnd(400, for: reading) { applied += 1 }
        XCTAssertEqual(applied, 1)
    }

    /// Its next entry left the queue: it holds again, unless read past the hold
    func testHoldIsArmedAgain() {
        let window = SharedEntryWindow()
        let held = entry(AudioEntryOptions(holdTime: 2))
        window.start(for: held, sampleRate: 100)
        window.releaseHold(of: held)
        XCTAssertTrue(held.isHoldReleased)
        window.rearmHold(of: held, sampleRate: 100)
        XCTAssertFalse(held.isHoldReleased)
        XCTAssertEqual(window.framesBeforeHold, 200)

        window.releaseHold(of: held)
        _ = window.admit(300)
        window.rearmHold(of: held, sampleRate: 100)
        XCTAssertNil(window.framesBeforeHold, "read past it")
    }

    /// A hold days into the audio: no overflow
    func testHoldFarAway() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        harness.processor.mayHold = { true }
        let frames = try harness.decode(["aac.m4a"], options: [AudioEntryOptions(holdTime: 200_000)])
        XCTAssertEqual(frames.frameCount, 44100)
    }
}
