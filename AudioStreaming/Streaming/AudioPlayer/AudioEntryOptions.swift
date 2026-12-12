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

    /// Times that are not finite or beyond `longestTime` count as none: a start of 0, no end.
    /// A gain that is not a number counts as 1.
    public init(startTime: TimeInterval = 0, endTime: TimeInterval? = nil, gain: Float = 1) {
        let start = Self.isUsable(startTime) ? max(0, startTime) : 0
        self.startTime = start
        self.endTime = endTime.flatMap { Self.isUsable($0) ? max(start, $0) : nil }
        self.gain = gain.isNaN ? 1 : min(1, max(0, gain))
    }

    /// The longest time accepted, about 11.6 days: frames at any sample rate fit in `Int` with room
    public static let longestTime: TimeInterval = 1_000_000

    private static func isUsable(_ time: TimeInterval) -> Bool {
        time.isFinite && time <= longestTime
    }

    public static let `default` = AudioEntryOptions()
}
