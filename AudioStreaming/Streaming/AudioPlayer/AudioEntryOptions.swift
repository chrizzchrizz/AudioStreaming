//
//  AudioEntryOptions.swift
//  AudioStreaming
//

import Foundation

/// How an entry plays: where it starts and ends, and its gain.
public struct AudioEntryOptions: Equatable, Sendable {
    /// Seconds into the audio where it starts playing; the audio before is decoded and dropped.
    /// Applies when the entry is read from its start, not after a seek. Its `progress` starts here.
    public var startTime: TimeInterval
    /// Seconds into the audio where it ends; `nil` plays it to the end of its stream. Reading stops
    /// there and the next entry follows. The entry's `duration` stays the stream's: an entry ended
    /// here reports a progress below it when it finishes.
    public var endTime: TimeInterval?
    /// The gain applied to the entry's samples, 0…1. Unlike `AudioPlayer.volume` it is part of the
    /// audio, so AirPlay speakers follow it too.
    public var gain: Float
    /// How the entry blends in from the one before it; `nil` follows it gapless.
    public var crossfade: AudioCrossfade?
    /// Seconds into the audio where reading waits until the entry's end is decided: until the next
    /// entry is queued (with or without a crossfade), or until the player runs short of audio. A
    /// crossfade queued later can then still cut the entry, which the renderer output, rendering far
    /// ahead of what is heard, would otherwise have read to its end long before, as would a large
    /// buffer. Reading waits only while more is decoded ahead than the player's `holdMinimumLead`.
    public var holdTime: TimeInterval?

    /// Times that are not finite or beyond `longestTime` count as none: a start of 0, no end.
    /// A gain that is not a number counts as 1.
    public init(startTime: TimeInterval = 0, endTime: TimeInterval? = nil, gain: Float = 1,
                crossfade: AudioCrossfade? = nil, holdTime: TimeInterval? = nil)
    {
        let start = Self.isUsable(startTime) ? max(0, startTime) : 0
        self.startTime = start
        self.endTime = endTime.flatMap { Self.isUsable($0) ? max(start, $0) : nil }
        self.gain = gain.isNaN ? 1 : min(1, max(0, gain))
        self.crossfade = crossfade
        self.holdTime = holdTime.flatMap { Self.isUsable($0) ? max(start, $0) : nil }
    }

    /// The longest time accepted, about 11.6 days: frames at any sample rate fit in `Int` with room
    public static let longestTime: TimeInterval = 1_000_000

    static func isUsable(_ time: TimeInterval) -> Bool {
        time.isFinite && time <= longestTime
    }

    public static let `default` = AudioEntryOptions()
}

/// How an entry blends in from the entry before it in the queue, inside the player: the end of the
/// one before and the start of this one play at once, mixed in the samples.
///
/// When the entry is queued, the entry before it gets `previousEnd` as its end time, unless that
/// entry was already read past it. The blend starts `duration` before that end: the entry before
/// fades out over the whole blend (a cosine curve), this one fades in over `fadeIn` (a sine curve;
/// both together keep the power when `fadeIn` is the whole blend) and becomes the playing entry at
/// the blend's start: it is reported started there, the one before finished.
///
/// The blend needs both ends in the player's buffer at once: `duration` must fit twice into
/// `AudioPlayerConfiguration.bufferSizeInSeconds`, with a second to spare. When the entry before
/// could not be cut at `previousEnd`, or this entry has not decoded the whole blend by the time it
/// starts, there is no blend: the entry before fades out alone and this one follows gapless.
public struct AudioCrossfade: Equatable, Sendable {
    /// Seconds into the entry before where it ends
    public var previousEnd: TimeInterval
    /// Seconds the two entries overlap, up to `previousEnd`
    public var duration: TimeInterval
    /// Seconds this entry takes to reach its full level, at most `duration`
    public var fadeIn: TimeInterval

    public init(previousEnd: TimeInterval, duration: TimeInterval, fadeIn: TimeInterval) {
        let end = AudioEntryOptions.isUsable(previousEnd) ? max(0, previousEnd) : 0
        let length = AudioEntryOptions.isUsable(duration) ? min(max(0, duration), end) : 0
        self.previousEnd = end
        self.duration = length
        self.fadeIn = AudioEntryOptions.isUsable(fadeIn) ? min(max(0, fadeIn), length) : length
    }
}
