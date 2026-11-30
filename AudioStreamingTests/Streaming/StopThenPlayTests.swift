import AVFoundation
import XCTest
@testable import AudioStreaming

/// `stop()` followed right away by `play(url:)`, as a player does when the user skips to another
/// item. The new item must start.
final class StopThenPlayTests: XCTestCase {
    private func makeToneFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stop-then-play-\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ])
        let frames = AVAudioFrameCount(44100 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0 ..< 2 {
            let samples = buffer.floatChannelData![channel]
            for frame in 0 ..< Int(frames) {
                samples[frame] = 0.01 * sin(Float(frame) * 2 * .pi * 440 / 44100)
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    private final class StartRecorder: AudioPlayerDelegate {
        var started: [String] = []

        func audioPlayerDidStartPlaying(player _: AudioPlayer, with entryId: AudioEntryId) {
            started.append(entryId.id)
        }

        func audioPlayerDidFinishBuffering(player _: AudioPlayer, with _: AudioEntryId) {}
        func audioPlayerStateChanged(player _: AudioPlayer, with _: AudioPlayerState, previous _: AudioPlayerState) {}
        func audioPlayerDidFinishPlaying(player _: AudioPlayer, entryId _: AudioEntryId, stopReason _: AudioPlayerStopReason, progress _: Double, duration _: Double) {}
        func audioPlayerUnexpectedError(player _: AudioPlayer, error _: AudioPlayerError) {}
        func audioPlayerDidCancel(player _: AudioPlayer, queuedItems _: [AudioEntryId]) {}
        func audioPlayerDidReadMetadata(player _: AudioPlayer, metadata _: [String: String]) {}
    }

    func testPlayRightAfterStopStartsTheNewItem() throws {
        let first = try makeToneFile(seconds: 20)
        let second = try makeToneFile(seconds: 20)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let player = AudioPlayer()
        let recorder = StartRecorder()
        player.delegate = recorder
        defer { player.stop() }

        // The race depends on timing: skip back and forth a few times.
        var current = first
        for round in 0 ..< 6 {
            player.play(url: current)
            XCTAssertTrue(waitUntil(timeout: 5) { player.state == .playing && player.progress > 0.5 },
                          "round \(round): did not play, state \(player.state)")
            current = current == first ? second : first
            player.stop()
            player.play(url: current)
            XCTAssertTrue(waitUntil(timeout: 3) { recorder.started.last == current.absoluteString },
                          "round \(round): the item played after stop() did not start, state \(player.state)")
            XCTAssertTrue(waitUntil(timeout: 3) { player.state == .playing && player.progress > 0.5 },
                          "round \(round): the item played after stop() is stuck, state \(player.state)")
        }
    }
}
