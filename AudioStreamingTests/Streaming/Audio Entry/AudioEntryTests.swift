//
//  AudioEntryTests.swift
//  AudioStreamingTests
//

import AVFoundation
import XCTest
@testable import AudioStreaming

class AudioEntryTests: XCTestCase {
    func test_AudioDataLengthBytes_Is_Zero_When_DataOffset_Exceeds_Length() {
        // a live stream can report a length smaller than the parsed header offset
        let entry = audioEntry(length: 100)
        entry.audioStreamState.dataOffset = 200

        XCTAssertEqual(entry.audioDataLengthBytes(), 0)
    }

    func test_AudioDataLengthBytes_Is_Zero_When_DataOffset_Equals_Length() {
        let entry = audioEntry(length: 100)
        entry.audioStreamState.dataOffset = 100

        XCTAssertEqual(entry.audioDataLengthBytes(), 0)
    }

    func test_AudioDataLengthBytes_Subtracts_DataOffset_From_Length() {
        let entry = audioEntry(length: 1000)
        entry.audioStreamState.dataOffset = 200

        XCTAssertEqual(entry.audioDataLengthBytes(), 800)
    }

    func test_AudioDataLengthBytes_Prefers_Explicit_ByteCount() {
        let entry = audioEntry(length: 100)
        entry.audioStreamState.dataOffset = 200
        entry.audioStreamState.dataByteCount = 5000

        XCTAssertEqual(entry.audioDataLengthBytes(), 5000)
    }

    func test_Duration_Is_Zero_When_DataOffset_Exceeds_Length() {
        let entry = audioEntry(length: 100)
        entry.sampleRate = 44100
        entry.audioStreamState.bitRate = 128_000
        entry.audioStreamState.dataOffset = 200

        XCTAssertEqual(entry.duration(), 0)
    }

    func test_MeasuredBitRate_Is_Nil_Before_Enough_Packets() {
        let entry = audioEntry(length: 0)
        entry.packetDuration = 1024.0 / 44100
        entry.processedPacketsState.count = 64
        entry.processedPacketsState.sizeTotal = 64 * 557

        XCTAssertNil(entry.measuredBitRate())
    }

    func test_MeasuredBitRate_Uses_Mean_Packet_Size_And_Ignores_Header_BitRate() {
        // 557 bytes per 1024-frame AAC packet at 44.1 kHz is about 192 kbit/s
        let entry = audioEntry(length: 0)
        entry.packetDuration = 1024.0 / 44100
        entry.audioStreamState.bitRate = 320_000
        entry.processedPacketsState.count = 100
        entry.processedPacketsState.sizeTotal = 100 * 557 + 50

        let bitRate = try? XCTUnwrap(entry.measuredBitRate())
        XCTAssertEqual(bitRate ?? 0, 557.5 * 8 * 44100 / 1024, accuracy: 0.01)
    }

    func test_MeasuredBitRate_Is_Nil_Without_Packet_Duration() {
        let entry = audioEntry(length: 0)
        entry.processedPacketsState.count = 100
        entry.processedPacketsState.sizeTotal = 100 * 557

        XCTAssertNil(entry.measuredBitRate())
    }

    func test_Ogg_Reports_Neither_Format_Nor_BitRate() {
        // the Vorbis processor stores the decoded PCM format and counts PCM frames
        let source = FixedLengthSource(length: 0)
        source.audioFileHint = kAudioFileOggType
        let entry = AudioEntry(source: source, entryId: AudioEntryId(id: "ogg"), outputAudioFormat: AVAudioFormat())
        entry.packetDuration = 1.0 / 44100
        entry.audioStreamFormat.mFormatID = kAudioFormatLinearPCM
        entry.processedPacketsState.count = 1000
        entry.processedPacketsState.sizeTotal = 4000

        XCTAssertNil(entry.formatID)
        XCTAssertNil(entry.measuredBitRate())
    }

    func test_FormatID_Is_Nil_Until_Data_Format_Is_Known() {
        let entry = audioEntry(length: 0)
        XCTAssertNil(entry.formatID)

        entry.audioStreamFormat.mFormatID = kAudioFormatMPEG4AAC
        XCTAssertEqual(entry.formatID, kAudioFormatMPEG4AAC)
    }
}

private final class FixedLengthSource: CoreAudioStreamSource {
    let position = 0
    let length: Int
    weak var delegate: AudioStreamSourceDelegate?
    var audioFileHint: AudioFileTypeID = kAudioFileMP3Type
    let underlyingQueue = DispatchQueue(label: "audio-entry-tests")

    init(length: Int) { self.length = length }

    func close() {}
    func suspend() {}
    func resume() {}
    func seek(at _: Int) {}
}

private func audioEntry(length: Int) -> AudioEntry {
    AudioEntry(source: FixedLengthSource(length: length),
               entryId: AudioEntryId(id: "entry"),
               outputAudioFormat: AVAudioFormat())
}
