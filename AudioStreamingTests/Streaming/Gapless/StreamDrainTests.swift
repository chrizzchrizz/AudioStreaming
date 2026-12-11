import XCTest
@testable import AudioStreaming

/// At the end of a stream the converter still holds frames (decoder delay, resampler latency).
/// They are released only by an end-of-input drain, and the entry must queue them.
///
/// Streams with a packet table end their audio before the frames held back, so the drain shows in
/// streams without one.
final class StreamDrainTests: XCTestCase {
    private func assertFrameCount(_ fixtures: [String], _ expected: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode(fixtures)
        XCTAssertEqual(frames.frameCount, expected, "frames decoded from \(fixtures)", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    /// The MP3 decoder holds back 529 frames until end of input: 45551 + 529 = 40 packets of 1152
    func testMp3ReleasesTheDecoderDelay() throws {
        try assertFrameCount(["mp3-untagged.mp3"], 46080)
    }

    /// Formats the converter holds nothing back for keep their count
    func testStreamsWithoutDelayKeepTheirFrames() throws {
        try assertFrameCount(["aac-adts.aac"], 46080)
        try assertFrameCount(["flac.flac"], 44100)
    }

    /// Ogg Vorbis decodes to its last frame: the end of the stream flushes the pages the decode
    /// loop leaves waiting for more data, and opens a file shorter than its first read
    func testOggVorbisDecodesToItsEnd() throws {
        try assertFrameCount(["vorbis-10s.ogg"], 10 * 44100)
        try assertFrameCount(["vorbis.ogg"], 44100)
    }

    /// Data that arrives in small pieces leaves pages incomplete for a while: the decoder waits
    /// for them instead of filling the gap with silence, which would lengthen the song
    func testOggVorbisInSmallChunksGetsNoSilence() throws {
        let whole = try DecodeHarness(bufferSeconds: 20).decode(["vorbis-10s.ogg"], chunkSize: 1 << 20)
        let harness = DecodeHarness(bufferSeconds: 20)
        let pieces = try harness.decode(["vorbis-10s.ogg"], chunkSize: 700)
        XCTAssertEqual(pieces.frameCount, 10 * 44100)
        XCTAssertTrue(pieces == whole, "decoded audio differs when the data comes in small pieces")
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
    }

    /// A 22.05 kHz file resampled to 44.1 kHz: twice its frames, give or take the resampler's edges
    func testUpsampledOggVorbisKeepsItsLength() throws {
        let harness = DecodeHarness(bufferSeconds: 20)
        let frames = try harness.decode(["vorbis-22k.ogg"])
        XCTAssertEqual(Double(frames.frameCount), 441_000, accuracy: 64, "frames decoded")
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
    }

    /// The converter decodes the next entry after a drain
    func testConverterDecodesTheNextEntryAfterADrain() throws {
        try assertFrameCount(["mp3-untagged.mp3", "mp3-untagged.mp3"], 2 * 46080)
    }
}
