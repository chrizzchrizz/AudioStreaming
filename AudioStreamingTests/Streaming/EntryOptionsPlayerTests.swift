import AVFoundation
import XCTest
@testable import AudioStreaming

/// Start time, end time and gain of entries (`AudioEntryOptions`) with the real player, on both
/// outputs (`PlayerLifecycleSampleBufferTests` inherits these).
extension PlayerLifecycleTests {
    func testEntryEndsAtItsEndTimeAndTheNextFollows() throws {
        let first = try makeToneFile(seconds: 4)
        let second = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(endTime: 1))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        player.queue(url: second)
        var lastProgressOfFirst = 0.0
        XCTAssertTrue(waitUntil(4) {
            if recorder.started.count < 2 { lastProgressOfFirst = player.progress }
            return recorder.started.count == 2
        }, "events \(recorder.events)")

        // the first plays to 1 s, not to its end at 4 s
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "events \(recorder.events)")
        XCTAssertLessThan(lastProgressOfFirst, 1.1)
        XCTAssertEqual(recorder.finished.first?.id, first.absoluteString)
        // (RemoteIO reports a gapless change with the player's stop reason, `.none`)
        XCTAssertNotEqual(recorder.finished.first?.reason, .userAction)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    func testEntryStartsAtItsStartTime() throws {
        let url = try makeToneFile(seconds: 3)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url, headers: [:], options: AudioEntryOptions(startTime: 2))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        XCTAssertGreaterThanOrEqual(player.progress, 2)
        let start = Date()

        // one second is left
        XCTAssertTrue(waitUntil(4) { recorder.finished.contains { $0.reason == .eof } }, "events \(recorder.events)")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.8, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// The next entry's progress starts at its start time, not 0
    func testQueuedEntryProgressStartsAtItsStartTime() throws {
        let first = try makeToneFile(seconds: 1)
        let second = try makeToneFile(seconds: 4)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        player.queue(url: second, headers: [:], options: AudioEntryOptions(startTime: 2))
        XCTAssertTrue(waitUntil(5) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(1) { player.progress > 2 })
        XCTAssertLessThan(player.progress, 2.6)
    }

    /// A seek to the start keeps the end time
    func testSeekKeepsTheEndTime() throws {
        let url = try makeToneFile(seconds: 6)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url, headers: [:], options: AudioEntryOptions(endTime: 2))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.3 })
        player.seek(to: 1.2)
        let start = Date()

        XCTAssertTrue(waitUntil(4) { recorder.finished.contains { $0.reason == .eof } }, "events \(recorder.events)")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "events \(recorder.events)")
    }
}

/// The gain in what is heard: the sample buffer output hands frame filters the audio heard.
extension PlayerLifecycleSampleBufferTests {
    /// The peak of what is heard: the gain is in the samples, not in the output's volume
    private func heardPeak(of player: AudioPlayer, for seconds: TimeInterval) -> Float {
        let lock = NSLock()
        var peak: Float = 0
        player.frameFiltering.add(entry: "peak") { buffer, _ in
            guard let data = buffer.floatChannelData else { return }
            var bufferPeak: Float = 0
            for channel in 0 ..< Int(buffer.format.channelCount) {
                for frame in 0 ..< Int(buffer.frameLength) {
                    bufferPeak = max(bufferPeak, abs(data[channel][frame]))
                }
            }
            lock.withLock { peak = max(peak, bufferPeak) }
        }
        waitUntil(seconds) { false }
        player.frameFiltering.remove(entry: "peak")
        return lock.withLock { peak }
    }

    func testGainIsInTheSamples() throws {
        let url = try makeToneFile(seconds: 4)
        let (player, _) = makePlayer()
        defer { player.stop() }

        player.play(url: url, headers: [:], options: AudioEntryOptions(gain: 0.5))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        // the tone's peak is 0.1
        XCTAssertEqual(heardPeak(of: player, for: 0.5), 0.05, accuracy: 0.005)
    }

    func testGainChangeOfThePlayingEntry() throws {
        let url = try makeToneFile(seconds: 6)
        let (player, _) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        player.setGain(0.25, for: url)
        // what was rendered ahead plays at the old gain first; the test lets the renderer run ahead
        XCTAssertTrue(waitUntil(5) { heardPeak(of: player, for: 0.3) < 0.03 })
    }

    func testEachEntryKeepsItsGain() throws {
        let first = try makeToneFile(seconds: 1)
        let second = try makeToneFile(seconds: 3)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(gain: 1))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        player.queue(url: second, headers: [:], options: AudioEntryOptions(gain: 0.5))
        XCTAssertEqual(heardPeak(of: player, for: 0.4), 0.1, accuracy: 0.01)
        XCTAssertTrue(waitUntil(5) { recorder.started.count == 2 && player.progress > 0.3 }, "events \(recorder.events)")
        XCTAssertEqual(heardPeak(of: player, for: 0.5), 0.05, accuracy: 0.005)
    }
}

extension PlayerLifecycleTests {
    /// Looping one entry keeps its options for the next pass: both passes play 0.5 s, not 4 s
    func testLoopKeepsTheEntryOptions() throws {
        let url = try makeToneFile(seconds: 4)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.loopMode = .single(times: 1)
        player.play(url: url, headers: [:], options: AudioEntryOptions(startTime: 2.5, endTime: 3))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        let start = Date()
        XCTAssertGreaterThanOrEqual(player.progress, 2.5)
        XCTAssertTrue(waitUntil(4) { recorder.events.filter { $0.hasPrefix("buffered") }.count == 2 },
                      "events \(recorder.events)")
        XCTAssertTrue(waitUntil(4) { player.state == .stopped }, "events \(recorder.events)")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.8, "events \(recorder.events)")
    }
}

/// Blends inside the player (`AudioCrossfade`), on both outputs.
extension PlayerLifecycleTests {
    /// The next entry comes in at the blend's start: one second before the end of the one before
    func testCrossfadeChangesEntryAtTheBlendStart() throws {
        let first = try makeToneFile(seconds: 5)
        let second = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(endTime: 3))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        player.queue(url: second, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 3, duration: 1, fadeIn: 1)))

        XCTAssertTrue(waitUntil(4) { recorder.started.count == 2 }, "events \(recorder.events)")
        // at 2 s, not at 3 s
        XCTAssertEqual(Date().timeIntervalSince(start), 2, accuracy: 0.35, "events \(recorder.events)")
        XCTAssertEqual(recorder.finished.first?.id, first.absoluteString)
        XCTAssertLessThan(player.progress, 0.4)
        // the second plays all of its 2 s from there
        XCTAssertTrue(waitUntil(4) { player.state == .stopped }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 4, accuracy: 0.4, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// The entry before, still being read, gets the end the crossfade asks for
    func testCrossfadeCutsTheEntryBeforeWhileItIsRead() throws {
        // the renderer output reads ahead without a limit: the entry is read before the queue call
        try XCTSkipIf(outputMode == .renderer)
        let first = try makeToneFile(seconds: 12)
        let second = try makeToneFile(seconds: 1)
        // decoded about 2 s ahead of what is heard: the end at 4 s is not read yet
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 2).with(outputMode: outputMode))
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        player.queue(url: second, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 0.5, fadeIn: 0.5)))

        XCTAssertTrue(waitUntil(6) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 3.5, accuracy: 0.35, "events \(recorder.events)")
    }

    /// Queued too late (the entry before was read past the end): gapless at its end
    func testCrossfadeQueuedTooLateIsGapless() throws {
        let first = try makeToneFile(seconds: 2)
        let second = try makeToneFile(seconds: 1)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        // the whole file fits the buffer: read to its end already
        waitUntil(0.3) { false }
        player.queue(url: second, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 1.5, duration: 0.5, fadeIn: 0.5)))

        XCTAssertTrue(waitUntil(4) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 2, accuracy: 0.35, "events \(recorder.events)")
    }
}

extension PlayerLifecycleTests {
    /// Removing the entry of a crossfade gives the entry before its end back
    func testRemovingACrossfadeEntryGivesTheEndBack() throws {
        try XCTSkipIf(outputMode == .renderer)
        let first = try makeToneFile(seconds: 8)
        let second = try makeToneFile(seconds: 1)
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 2).with(outputMode: outputMode))
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        player.queue(url: second, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 0.5, fadeIn: 0.5)))
        waitUntil(0.3) { false }
        player.removeFromQueue(url: second)

        // plays on past 4 s
        XCTAssertTrue(waitUntil(6) { player.progress > 4.6 }, "events \(recorder.events)")
        XCTAssertEqual(recorder.started.count, 1, "events \(recorder.events)")
    }
}
