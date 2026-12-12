//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation

public struct AudioEntryId: Equatable {
    var unique = UUID()
    public var id: String
}

class AudioEntry {
    private let estimationMinPackets = 2
    private let estimationMinPacketsPreferred = 64

    let lock = UnfairLock()

    weak var delegate: AudioStreamSourceDelegate?

    let id: AudioEntryId

    /// Unique per entry made in this process, unlike its address, which a later entry may reuse
    let serial: UInt64 = AudioEntry.makeSerial()

    private static let nextSerial = Atomic<UInt64>(0)

    private static func makeSerial() -> UInt64 {
        var serial: UInt64 = 0
        nextSerial.write {
            $0 += 1
            serial = $0
        }
        return serial
    }

    /// Where the entry starts and ends; see `AudioEntryOptions`. Its end time can change until the
    /// entry is read past it (a crossfade of the entry after it).
    var options: AudioEntryOptions {
        lock.withLock { _options }
    }

    private var _options: AudioEntryOptions

    /// The options the entry was made with, before a crossfade moved its end (a loop's next pass uses them)
    let queuedOptions: AudioEntryOptions

    /// The entry whose crossfade set the end time (under `lock`)
    private weak var _endTimeSetBy: AudioEntry?

    var endTimeSetBy: AudioEntry? {
        lock.withLock { _endTimeSetBy }
    }

    /// Sets the end time for the crossfade of `entry`
    func setEndTime(_ endTime: TimeInterval, by entry: AudioEntry? = nil) {
        lock.withLock {
            _options.endTime = max(_options.startTime, endTime)
            _endTimeSetBy = entry
        }
    }

    /// Puts back the end time the entry was made with
    func restoreEndTime() {
        lock.withLock {
            _options.endTime = queuedOptions.endTime
            _endTimeSetBy = nil
        }
    }

    /// Whether reading stopped at the end time of `options`, not at the end of the stream. Set and
    /// read on the player's source queue.
    var endedAtEndTime = false

    /// Whether the end was decided: reading no longer waits at `options.holdTime` (also when read again)
    var isHoldReleased: Bool {
        get { lock.withLock { _isHoldReleased } }
        set { lock.withLock { _isHoldReleased = newValue } }
    }

    private var _isHoldReleased = false

    /// The gain applied to the entry's samples, read by the render step (under `lock`)
    var gain: Float {
        get { lock.withLock { _gain } }
        // (not a number counts as 1, as in `AudioEntryOptions`)
        set { lock.withLock { _gain = newValue.isNaN ? 1 : min(1, max(0, newValue)) } }
    }

    private var _gain: Float

    /// `gain` for a caller that holds `lock`
    var gainLocked: Float { _gain }

    /// The sample rate from the `audioStreamFormat`
    var sampleRate: Float

    var audioFileHint: AudioFileTypeID {
        source.audioFileHint
    }

    var length: Int {
        source.length
    }

    var progress: Double {
        lock.lock(); defer { lock.unlock() }
        return seekTime + (Double(framesState.played) / outputAudioFormat.sampleRate)
    }

    var framesPlayed: Int {
        lock.lock(); defer { lock.unlock() }
        return framesState.played
    }

    var audioStreamFormat = AudioStreamBasicDescription()

    /// Set (under `lock`) by the Vorbis processor, which keeps the decoded PCM format in
    /// `audioStreamFormat` and counts PCM frames as packets
    var isDecodedByVorbisProcessor = false

    /// Hold the seek time, if a seek was requested
    var seekTime: Double

    private(set) var seekRequest: SeekRequest
    private(set) var audioStreamState: AudioStreamState
    private(set) var framesState: EntryFramesState
    private(set) var processedPacketsState: ProcessedPacketsState

    var packetDuration: Double

    private var averagePacketByteSize: Double {
        let packets = processedPacketsState
        guard !packets.isEmpty else { return 0 }
        return Double(packets.sizeTotal / packets.count)
    }

    private let source: CoreAudioStreamSource
    private let outputAudioFormat: AVAudioFormat

    init(source: CoreAudioStreamSource, entryId: AudioEntryId, outputAudioFormat: AVAudioFormat,
         options: AudioEntryOptions = .default)
    {
        self.source = source
        self.outputAudioFormat = outputAudioFormat
        id = entryId
        _options = options
        queuedOptions = options
        _gain = options.gain

        seekTime = options.startTime
        seekRequest = SeekRequest()
        processedPacketsState = ProcessedPacketsState()
        framesState = EntryFramesState()
        audioStreamState = AudioStreamState()
        sampleRate = 0
        packetDuration = 0
    }

    func close() {
        source.delegate = nil
        source.close()
    }

    func suspend() {
        source.suspend()
    }

    func resume() {
        source.resume()
    }

    func seek(at offset: Int) {
        source.delegate = self
        source.seek(at: offset)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        framesState.played = 0
        framesState.queued = 0
        framesState.lastFrameQueued = -1
    }

    func has(same source: CoreAudioStreamSource) -> Bool {
        source === self.source
    }

    /// The average bitrate of the packets read so far, in bits per second: their mean size over
    /// the packet duration. Unlike `calculatedBitrate()` it ignores the bitrate a file header
    /// states and returns nil instead of a guess: until more than
    /// `estimationMinPacketsPreferred` packets were read, and for formats read without packet
    /// descriptions (PCM), and for Ogg.
    func measuredBitRate() -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard !isDecodedByVorbisProcessor else { return nil }
        let packets = processedPacketsState
        guard packetDuration > 0, packets.count > estimationMinPacketsPreferred else { return nil }
        return Double(packets.sizeTotal) / Double(packets.count) / packetDuration * 8
    }

    /// The format of the entry's audio data, e.g. `kAudioFormatMPEG4AAC`; nil before it was read,
    /// and for Ogg, whose processor keeps only the decoded PCM format.
    var formatID: AudioFormatID? {
        lock.lock(); defer { lock.unlock() }
        guard !isDecodedByVorbisProcessor else { return nil }
        let formatID = audioStreamFormat.mFormatID
        return formatID == 0 ? nil : formatID
    }

    func calculatedBitrate() -> Double {
        lock.lock(); defer { lock.unlock() }
        if let explicitBitRate = audioStreamState.bitRate, explicitBitRate > 0 {
            return explicitBitRate
        }
        let packets = processedPacketsState
        if packetDuration > 0 {
            let packetsCount = packets.count
            if packetsCount > estimationMinPacketsPreferred ||
                (audioStreamFormat.mBytesPerFrame == 0 && packetsCount > estimationMinPackets)
            {
                return averagePacketByteSize / packetDuration * 8
            }
        }
        return (Double(audioStreamFormat.mBytesPerFrame) * audioStreamFormat.mSampleRate) * 8
    }

    func duration() -> Double {
        lock.lock()
        guard sampleRate > 0 else {
            lock.unlock()
            return 0
        }

        if let validFrames = audioStreamState.gaplessInfo?.validFrames, audioStreamFormat.mSampleRate > 0 {
            let duration = Double(validFrames) / audioStreamFormat.mSampleRate
            lock.unlock()
            return duration
        }

        if let audioDataPacketOffset = audioStreamState.dataPacketOffset {
            let framesPerPacket = UInt64(audioStreamFormat.mFramesPerPacket)
            if audioDataPacketOffset > 0, framesPerPacket > 0 {
                let duration = Double(audioDataPacketOffset * framesPerPacket) / audioStreamFormat.mSampleRate
                lock.unlock()
                return duration
            }
        }
        lock.unlock()
        let calculatedBitrate = self.calculatedBitrate()
        if calculatedBitrate < 1.0 || source.length == 0 {
            return 0
        }
        return Double(audioDataLengthBytes()) / (calculatedBitrate / 8)
    }

    func audioDataLengthBytes() -> UInt {
        if let byteCount = audioStreamState.dataByteCount {
            return UInt(byteCount)
        }
        let length = UInt64(max(source.length, 0))
        let dataOffset = audioStreamState.dataOffset
        // A live stream can report a length smaller than the parsed header offset;
        // an unsigned subtraction would trap there.
        guard length > dataOffset else { return 0 }
        return UInt(length - dataOffset)
    }
}

extension AudioEntry: AudioStreamSourceDelegate {
    func dataAvailable(source: CoreAudioStreamSource, data: Data) {
        delegate?.dataAvailable(source: source, data: data)
    }

    func errorOccurred(source: CoreAudioStreamSource, error: Error) {
        delegate?.errorOccurred(source: source, error: error)
    }

    func endOfFileOccurred(source: CoreAudioStreamSource) {
        delegate?.endOfFileOccurred(source: source)
    }

    func metadataReceived(data: [String: String]) {
        delegate?.metadataReceived(data: data)
    }
}

extension AudioEntry: Equatable {
    public static func == (lhs: AudioEntry, rhs: AudioEntry) -> Bool {
        lhs.id == rhs.id
    }
}

extension AudioEntry: CustomDebugStringConvertible {
    public var debugDescription: String {
        "[AudioEntry: \(id)]"
    }
}
