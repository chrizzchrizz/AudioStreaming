//
//  Created by Dimitrios Chatzieleftheriou on 13/11/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

/// An object that coordinates the retrying of a method (closure)
///
/// The delay grows by 1 second with every retry, up to `maxInterval`. `cancel()` only stops a
/// pending retry and keeps the delay, so a reconnect that closes the source does not undo the
/// backoff; `reset()` starts it over (a request that recovered, or a seek by the player).
final class Retrier {
    private let initialInterval: UInt64
    /// The delay of the next retry, in nanoseconds
    private var interval: UInt64
    private var callback: (() -> Void)?
    /// Counts the retries scheduled and cancelled: a handler of an older retry that was already
    /// on its way when `cancel()` or a new `retry` came does nothing
    private var generation = 0

    private let maxInterval: UInt64
    private let timeoutTimer: DispatchTimerSource
    /// `retry`, `cancel` and `reset` come from the network queue, the player queue and the timer's queue
    private let lock = UnfairLock()

    private static let step = UInt64(NSEC_PER_SEC)

    /// Initializes a new object with the given parameters
    /// - Parameters:
    ///   - interval: The delay of the first retry.
    ///   - maxInterval: The maximum delay in seconds; never shorter than `interval`.
    ///   - underlyingQueue: An optional `DispatchQueue` objects to be assigned on the timer.
    init(interval: DispatchTimeInterval, maxInterval: Int, underlyingQueue: DispatchQueue?) {
        let initial = Self.nanoseconds(of: interval)
        initialInterval = initial
        self.interval = initial
        self.maxInterval = max(UInt64(max(maxInterval, 0)) * Self.step, initial)
        timeoutTimer = DispatchTimerSource(queue: underlyingQueue)
    }

    /// The delay the next `retry` waits
    var nextInterval: DispatchTimeInterval {
        lock.withLock { .nanoseconds(Int(clamping: interval)) }
    }

    /// Starts the process of retrying, this should be called each time the need for retry.
    ///
    /// Each retry waits 1 second longer than the one before, up to `maxInterval`.
    ///
    /// - Parameter callback: The method to be executed when timer is fired.
    func retry(callback: @escaping () -> Void) {
        lock.withLock {
            guard !timeoutTimer.isRunning else { return }
            stopTimer()
            self.callback = callback
            let scheduled = generation
            timeoutTimer.schedule(interval: .nanoseconds(Int(clamping: interval)), repeats: false)
            timeoutTimer.add { [weak self] in
                guard let self else { return }
                let callback = self.lock.withLock { () -> (() -> Void)? in
                    guard self.generation == scheduled else { return nil }
                    return self.callback
                }
                callback?()
            }
            timeoutTimer.activate()
            interval = min(interval + Self.step, maxInterval)
        }
    }

    /// Cancels a pending retry; the next one keeps the grown delay
    func cancel() {
        lock.withLock { stopTimer() }
    }

    /// Starts the delays over; a pending retry keeps its delay
    func reset() {
        lock.withLock { interval = initialInterval }
    }

    // MARK: - Private

    /// Called with `lock` held
    private func stopTimer() {
        generation += 1
        callback = nil
        timeoutTimer.removeHandler()
        timeoutTimer.suspend()
    }

    private static func nanoseconds(of interval: DispatchTimeInterval) -> UInt64 {
        switch interval {
        case let .seconds(value): return UInt64(max(value, 0)) * NSEC_PER_SEC
        case let .milliseconds(value): return UInt64(max(value, 0)) * NSEC_PER_MSEC
        case let .microseconds(value): return UInt64(max(value, 0)) * NSEC_PER_USEC
        case let .nanoseconds(value): return UInt64(max(value, 0))
        case .never: return step
        @unknown default: return step
        }
    }
}
