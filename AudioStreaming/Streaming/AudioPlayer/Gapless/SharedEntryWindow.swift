//
//  SharedEntryWindow.swift
//  AudioStreaming
//

/// The reading entry's `EntryWindow`, shared by the decoders and the player: the end can be moved,
/// and a hold released, from any thread while the decoder runs or waits.
///
/// The hold (`AudioEntryOptions.holdTime`): decoding waits at that position until the entry's end
/// is decided (the next entry is queued, or the end set), or until the player is short of audio.
final class SharedEntryWindow {
    private let lock = UnfairLock()
    private var window: EntryWindow?
    private weak var entry: AudioEntry?
    private var holdFrame: Int?

    /// Starts the window of `entry`: from its start, or from `seekTime` after a seek.
    func start(for entry: AudioEntry?, sampleRate: Double, seekTime: Double? = nil) {
        lock.withLock {
            self.entry = entry
            guard let entry else {
                window = nil
                holdFrame = nil
                return
            }
            let options = entry.options
            window = seekTime.map { EntryWindow(options: options, sampleRate: sampleRate, seekTime: $0) }
                ?? EntryWindow(options: options, sampleRate: sampleRate)
            holdFrame = entry.isHoldReleased ? nil : options.holdTime.map { EntryWindow.frames($0, sampleRate) }
        }
    }

    /// Ends the window (the stream closed).
    func clear() {
        lock.withLock {
            window = nil
            entry = nil
            holdFrame = nil
        }
    }

    func admit(_ frames: Int) -> (drop: Int, keep: Int) {
        lock.withLock { window?.admit(frames) ?? (0, frames) }
    }

    func peek(_ frames: Int) -> (drop: Int, keep: Int) {
        lock.withLock { window?.peek(frames) ?? (0, frames) }
    }

    var reachedEnd: Bool {
        lock.withLock { window?.reachedEnd ?? false }
    }

    func rebase(to position: Int) {
        lock.withLock { window?.rebase(to: position) }
    }

    /// Moves the end of `entry` to `frame` (`nil`: the end of its stream). `apply` changes its options
    /// to match, under the same lock as `start(for:)`, which makes a window from them.
    ///
    /// - Returns: Whether it ends there now: also when its stream is not open yet (the window is made
    ///   from its options then), not when it was read past the end or to the end of its stream.
    @discardableResult
    func setEnd(_ frame: Int?, for entry: AudioEntry, apply: () -> Void = {}) -> Bool {
        lock.withLock {
            let moved: Bool
            if self.entry === entry {
                moved = window?.setEnd(frame) ?? true
            } else {
                // not open yet, or read already
                moved = entry.lock.withLock { entry.framesState.lastFrameQueued < 0 }
            }
            if moved { apply() }
            return moved
        }
    }

    // MARK: Hold

    /// Whether decoding waits at the hold now
    var isHolding: Bool {
        lock.withLock {
            guard let holdFrame, let window else { return false }
            return window.position >= holdFrame
        }
    }

    /// The frames that may be decoded before the hold; `nil` without one
    var framesBeforeHold: Int? {
        lock.withLock {
            guard let holdFrame, let window else { return nil }
            return max(0, holdFrame - window.position)
        }
    }

    /// Decoding goes on past the hold of `entry` (`nil`: of the entry read now).
    func releaseHold(of entry: AudioEntry? = nil) {
        lock.withLock {
            if let entry { entry.isHoldReleased = true }
            if entry == nil || entry === self.entry {
                holdFrame = nil
            }
        }
    }

    /// The end of `entry` is open again (its next entry left the queue): it holds again, unless read
    /// past its hold.
    func rearmHold(of entry: AudioEntry, sampleRate: Double) {
        lock.withLock {
            guard let holdTime = entry.options.holdTime else { return }
            entry.isHoldReleased = false
            guard entry === self.entry, let window else { return }
            let frame = EntryWindow.frames(holdTime, sampleRate)
            if window.position < frame { holdFrame = frame }
        }
    }
}
