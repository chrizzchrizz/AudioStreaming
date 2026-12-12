//
//  EntryWindow.swift
//  AudioStreaming
//

/// Keeps the decoded frames of an entry between the start and end its `AudioEntryOptions` ask for.
///
/// Counts output frames of the entry's audio (after the gapless trim), from the start of the audio
/// or, after a seek, from the position sought to.
struct EntryWindow {
    /// The position, in output frames, of the next decoded frame
    private(set) var position: Int
    /// Whether no frame was admitted yet
    private(set) var isUntouched = true

    private let keepFrom: Int
    private var end: Int?

    /// - parameter start: The first frame to keep; frames before it are dropped.
    /// - parameter end: The frame the entry ends at; `nil` plays it to the end of its stream.
    /// - parameter position: The position of the first decoded frame.
    init(start: Int, end: Int?, position: Int = 0) {
        keepFrom = max(0, start)
        self.end = end.map { max(0, $0) }
        self.position = position
    }

    /// Makes the window for an entry read from its start, in frames at `sampleRate`.
    init(options: AudioEntryOptions, sampleRate: Double) {
        self.init(start: Self.frames(options.startTime, sampleRate),
                  end: options.endTime.map { Self.frames($0, sampleRate) })
    }

    /// Makes the window for an entry read from `seekTime`: nothing is dropped at its start.
    init(options: AudioEntryOptions, sampleRate: Double, seekTime: Double) {
        self.init(start: 0,
                  end: options.endTime.map { Self.frames($0, sampleRate) },
                  position: Self.frames(seekTime, sampleRate))
    }

    /// Whether the end was reached: every frame decoded from now on is dropped
    var reachedEnd: Bool {
        end.map { position >= $0 } ?? false
    }

    /// Splits the next decoded frames: the first `drop` are before the start, the `keep` after them
    /// are inside the window, and any left after those are past its end.
    mutating func admit(_ frames: Int) -> (drop: Int, keep: Int) {
        let split = peek(frames)
        guard frames > 0 else { return split }
        isUntouched = false
        position += frames
        return split
    }

    /// The split `admit` would make, without counting the frames.
    func peek(_ frames: Int) -> (drop: Int, keep: Int) {
        guard frames > 0 else { return (0, 0) }
        let start = position
        let finish = start + frames
        let keepStart = min(max(start, keepFrom), finish)
        let keepEnd = end.map { max(keepStart, min(finish, $0)) } ?? finish
        return (keepStart - start, keepEnd - keepStart)
    }

    /// Moves the end to `frame` (`nil`: the end of the stream), while no frame past it was decoded
    /// and the old end was not reached.
    ///
    /// - Returns: Whether the end moved.
    mutating func setEnd(_ frame: Int?) -> Bool {
        guard !reachedEnd, frame.map({ position <= $0 }) ?? true else { return false }
        end = frame
        return true
    }

    /// The position of the first decoded frame turned out different (a FLAC seek): moves it while
    /// nothing was admitted yet.
    mutating func rebase(to position: Int) {
        guard isUntouched else { return }
        self.position = position
    }

    static func frames(_ seconds: Double, _ sampleRate: Double) -> Int {
        Int((seconds * sampleRate).rounded())
    }
}
