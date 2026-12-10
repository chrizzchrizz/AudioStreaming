//
//  AudioStreamInfo.swift
//  AudioStreaming
//

import AudioToolbox

/// Format and bitrate of an entry, as read from its data.
public struct AudioStreamInfo: Equatable {
    /// The entry these values belong to.
    public var entryId: AudioEntryId
    /// The format of the audio data, e.g. `kAudioFormatMPEG4AAC`; nil before it was read
    /// and for Ogg.
    public var formatID: AudioFormatID?
    /// The average bitrate in bits per second, measured from the size of the first packets (up
    /// to 4096) rather than taken from a file header. nil until enough packets were read (about
    /// 1.5 s of AAC), for formats read without packet descriptions (PCM) and for Ogg.
    public var measuredBitRate: Double?

    public init(entryId: AudioEntryId, formatID: AudioFormatID?, measuredBitRate: Double?) {
        self.entryId = entryId
        self.formatID = formatID
        self.measuredBitRate = measuredBitRate
    }
}
