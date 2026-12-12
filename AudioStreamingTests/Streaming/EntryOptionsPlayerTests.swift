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
        // the renderer output reads on to the end once it is decided: see the test after this one
        try XCTSkipIf(outputMode == .renderer)
        let first = try makeToneFile(seconds: 8)
        let second = try makeToneFile(seconds: 1)
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 2).with(outputMode: outputMode))
        player.volume = 0
        player.holdMinimumLead.write { $0 = 1 }
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        defer { player.stop() }

        // (the renderer output would read it to its end before the queue call without the hold)
        player.play(url: first, headers: [:], options: AudioEntryOptions(holdTime: 3))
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

/// The hold (`AudioEntryOptions.holdTime`): reading waits before the end until the next entry is queued.
extension PlayerLifecycleTests {
    private func makeHoldingPlayer() -> (AudioPlayer, PlayerEventRecorder) {
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 30).with(outputMode: outputMode))
        player.volume = 0
        // (waits while more than 1 s is rendered ahead)
        player.holdMinimumLead.write { $0 = 1 }
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        return (player, recorder)
    }

    /// The entry before waits at its hold: a crossfade queued later still cuts it, on both outputs
    func testHoldLetsACrossfadeQueuedLaterCutTheEntry() throws {
        let first = try makeToneFile(seconds: 12)
        let second = try makeToneFile(seconds: 1)
        let (player, recorder) = makeHoldingPlayer()
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(holdTime: 3))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        waitUntil(0.5) { false }
        player.queue(url: second, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 0.5, fadeIn: 0.5)))

        XCTAssertTrue(waitUntil(6) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 3.5, accuracy: 0.4, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// Nothing queued: the hold gives way when the player runs short of audio, and the entry plays to its end
    func testHoldGivesWayWhenShortOfAudio() throws {
        let first = try makeToneFile(seconds: 3)
        let (player, recorder) = makeHoldingPlayer()
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(holdTime: 1))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)

        XCTAssertTrue(waitUntil(6) { player.state == .stopped }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 3, accuracy: 0.4, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// A gapless next entry also ends the hold: no wait at the end
    func testHoldEndsWhenTheNextEntryIsQueued() throws {
        let first = try makeToneFile(seconds: 3)
        let second = try makeToneFile(seconds: 1)
        let (player, recorder) = makeHoldingPlayer()
        player.holdMinimumLead.write { $0 = 0.5 }
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(holdTime: 1))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        player.queue(url: second)

        XCTAssertTrue(waitUntil(5) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 3, accuracy: 0.35, "events \(recorder.events)")
    }
}

/// Seek and pause around a blend, on both outputs.
extension PlayerLifecycleTests {
    /// A seek back before the blend: the blend comes again at its time
    func testSeekBeforeTheBlendBlendsAgain() throws {
        let first = try makeToneFile(seconds: 8)
        let second = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(endTime: 4))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        player.queue(url: second, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 1, fadeIn: 1)))
        XCTAssertTrue(waitUntil(4) { player.progress > 1.5 })
        player.seek(to: 1)
        let seeked = Date()

        XCTAssertTrue(waitUntil(5) { recorder.started.count == 2 }, "events \(recorder.events)")
        // from 1 s to the blend's start at 3 s
        XCTAssertEqual(Date().timeIntervalSince(seeked), 2, accuracy: 0.45, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// Paused in the middle of a blend: the change and the rest come after the pause
    func testPauseDuringTheBlend() throws {
        let first = try makeToneFile(seconds: 5)
        let second = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first, headers: [:], options: AudioEntryOptions(endTime: 3))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        player.queue(url: second, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 3, duration: 2, fadeIn: 2)))
        XCTAssertTrue(waitUntil(4) { recorder.started.count == 2 }, "events \(recorder.events)")
        waitUntil(0.5) { false }
        player.pause()
        waitUntil(1) { false }
        let paused = player.progress
        XCTAssertEqual(player.state, .paused)
        player.resume()

        XCTAssertTrue(waitUntil(5) { player.state == .stopped }, "events \(recorder.events)")
        XCTAssertGreaterThan(paused, 0.3)
        XCTAssertLessThan(paused, 1)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }
}

/// A queue change after the renderer output rendered a blend ahead: it renders it again from the
/// tail it kept.
extension PlayerLifecycleSampleBufferTests {
    private func playIntoRenderedBlend(flushQueueOnSeek: Bool = false) throws -> (AudioPlayer, PlayerEventRecorder, start: Date, next: URL) {
        let first = try makeToneFile(seconds: 8)
        let next = try makeToneFile(seconds: 2)
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(flushQueueOnSeek: flushQueueOnSeek, bufferSizeInSeconds: 10)
            .with(outputMode: outputMode))
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        player.play(url: first, headers: [:], options: AudioEntryOptions(endTime: 4))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        player.queue(url: next, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 1, fadeIn: 1)))
        // rendered ahead (about 2 s in the tests), the blend at 3 s too
        XCTAssertTrue(waitUntil(4) { player.progress > 2.4 })
        return (player, recorder, start, next)
    }

    /// The next entry removed: the entry before fades out alone at its end, its finish comes there
    func testRemovedAfterTheBlendWasRenderedFadesOutAlone() throws {
        let (player, recorder, start, next) = try playIntoRenderedBlend()
        defer { player.stop() }
        player.removeFromQueue(url: next)

        XCTAssertTrue(waitUntil(6) { player.state == .stopped }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 4, accuracy: 0.4, "events \(recorder.events)")
        XCTAssertEqual(recorder.started.count, 1, "events \(recorder.events)")
        // (reported on the main queue, after the stop)
        XCTAssertTrue(waitUntil(1) { recorder.finished.count == 1 }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// The next entry removed and a seek right after (as an app that takes the next entry out before
    /// a seek): the seek wins over the queue rendered again, the entry plays on from there
    func testRemovedAfterTheBlendWasRenderedThenASeekPlaysOn() throws {
        for flush in [true, false] {
            let (player, recorder, _, next) = try playIntoRenderedBlend(flushQueueOnSeek: flush)
            defer { player.stop() }
            // the seek comes while the output still drops the old audio
            try XCTUnwrap(sampleBufferOutput(of: player)).delaysNextTruncation = 0.3
            player.removeFromQueue(url: next)
            player.seek(to: 0.5)

            waitUntil(1.5) { false }
            XCTAssertEqual(player.state, .playing, "flush \(flush), events \(recorder.events)")
            // (the seek waits the 0.3 s too)
            XCTAssertEqual(player.progress, 1.8, accuracy: 0.6, "flush \(flush), events \(recorder.events)")
            XCTAssertTrue(recorder.finished.isEmpty, "flush \(flush), events \(recorder.events)")
            // it ends at its end time, faded out alone
            XCTAssertTrue(waitUntil(4) { player.state == .stopped }, "flush \(flush), events \(recorder.events)")
            XCTAssertEqual(recorder.started.count, 1, "flush \(flush), events \(recorder.events)")
            // (reported on the main queue, after the stop)
            XCTAssertTrue(waitUntil(1) { recorder.finished.count == 1 }, "flush \(flush), events \(recorder.events)")
            player.stop()
        }
    }

    /// The URL playing is queued again and removed: the queued one goes and the player stops, without
    /// waiting on itself
    func testRemovingTheURLPlayingStops() throws {
        // (read longer than the buffer holds: the URL queued again waits in the queue)
        let file = try makeToneFile(seconds: 20)
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 3).with(outputMode: outputMode))
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        defer { player.stop() }
        player.play(url: file)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.3 })
        player.queue(url: file)
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            player.removeFromQueue(url: file)
            returned.signal()
        }
        XCTAssertEqual(returned.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(waitUntil(3) { player.state == .stopped }, "events \(recorder.events)")
    }

    /// The next entry removed and another item played right after, while the output still drops the
    /// old audio: the new item plays, nothing of the old queue comes back
    func testRemovedAfterTheBlendWasRenderedThenANewItemPlays() throws {
        let (player, recorder, _, next) = try playIntoRenderedBlend()
        defer { player.stop() }
        try XCTUnwrap(sampleBufferOutput(of: player)).delaysNextTruncation = 0.3
        let other = try makeToneFile(seconds: 6)
        player.removeFromQueue(url: next)
        player.play(url: other)

        XCTAssertTrue(waitUntil(3) { recorder.started.last == other.absoluteString }, "events \(recorder.events)")
        waitUntil(1.5) { false }
        XCTAssertEqual(player.state, .playing, "events \(recorder.events)")
        XCTAssertGreaterThan(player.progress, 0.8, "events \(recorder.events)")
        XCTAssertEqual(recorder.started.count, 2, "events \(recorder.events)")
        XCTAssertFalse(recorder.started.contains(next.absoluteString), "events \(recorder.events)")
    }

    /// Another next entry with the same crossfade: the blend comes at its start again, into it
    func testReplacedAfterTheBlendWasRenderedBlendsIntoTheNewOne() throws {
        let (player, recorder, start, next) = try playIntoRenderedBlend()
        defer { player.stop() }
        let other = try makeToneFile(seconds: 1)
        player.removeFromQueue(url: next)
        player.queue(url: other, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 1, fadeIn: 1)))

        XCTAssertTrue(waitUntil(5) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 3, accuracy: 0.4, "events \(recorder.events)")
        XCTAssertEqual(recorder.started.last, other.absoluteString)
        XCTAssertEqual(recorder.finished.count, 1, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(4) { player.state == .stopped }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 4, accuracy: 0.4, "events \(recorder.events)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// Another next entry with another blend length: the kept tail fades out alone, the new one follows
    func testReplacedWithAnotherBlendLengthFadesOutAloneThenFollows() throws {
        let first = try makeToneFile(seconds: 8)
        let next = try makeToneFile(seconds: 2)
        let other = try makeToneFile(seconds: 1)
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 10).with(outputMode: outputMode))
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        defer { player.stop() }
        player.play(url: first, headers: [:], options: AudioEntryOptions(endTime: 4))
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        let start = Date().addingTimeInterval(-player.progress)
        player.queue(url: next, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 1, fadeIn: 1)))
        XCTAssertTrue(waitUntil(4) { player.progress > 2.4 })
        player.removeFromQueue(url: next)
        player.queue(url: other, headers: [:],
                     options: AudioEntryOptions(crossfade: AudioCrossfade(previousEnd: 4, duration: 0.5, fadeIn: 0.5)))

        XCTAssertTrue(waitUntil(5) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertEqual(recorder.started.last, other.absoluteString)
        XCTAssertEqual(Date().timeIntervalSince(start), 4, accuracy: 0.4, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(3) { player.state == .stopped }, "events \(recorder.events)")
        XCTAssertEqual(Date().timeIntervalSince(start), 5, accuracy: 0.4, "events \(recorder.events)")
    }
}
