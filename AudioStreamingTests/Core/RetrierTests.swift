import XCTest
@testable import AudioStreaming

final class RetrierTests: XCTestCase {
    func test_Interval_Grows_With_Each_Retry_Up_To_The_Maximum() {
        let retrier = Retrier(interval: .seconds(1), maxInterval: 3, underlyingQueue: nil)
        for expected in [2, 3, 3] {
            retrier.retry {}
            XCTAssertEqual(retrier.nextInterval, seconds(expected))
            retrier.cancel()
        }
    }

    /// Every reconnect closes the source, which cancels the retrier: that must not undo the backoff
    func test_Cancel_Keeps_The_Grown_Interval() {
        let retrier = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: nil)
        retrier.retry {}
        retrier.cancel()
        retrier.retry {}
        retrier.cancel()
        XCTAssertEqual(retrier.nextInterval, seconds(3))
    }

    func test_Reset_Starts_The_Intervals_Over() {
        let retrier = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: nil)
        retrier.retry {}
        retrier.cancel()
        retrier.reset()
        XCTAssertEqual(retrier.nextInterval, seconds(1))
    }

    func test_A_Cancelled_Retry_Does_Not_Fire() {
        let fired = expectation(description: "cancelled retry fired")
        fired.isInverted = true
        let retrier = Retrier(interval: .milliseconds(100), maxInterval: 5, underlyingQueue: nil)
        retrier.retry { fired.fulfill() }
        retrier.cancel()
        wait(for: [fired], timeout: 0.5)
    }

    func test_A_Retry_Fires_After_A_Cancelled_One() {
        let fired = expectation(description: "retry fired")
        let retrier = Retrier(interval: .milliseconds(100), maxInterval: 5, underlyingQueue: nil)
        retrier.retry {}
        retrier.cancel()
        retrier.retry { fired.fulfill() }
        wait(for: [fired], timeout: 2)
    }

    func test_A_Sub_Second_Interval_Grows_Too() {
        let retrier = Retrier(interval: .milliseconds(500), maxInterval: 2, underlyingQueue: nil)
        for expected in [1500, 2000, 2000] {
            retrier.retry {}
            XCTAssertEqual(retrier.nextInterval, .nanoseconds(expected * Int(NSEC_PER_MSEC)))
            retrier.cancel()
        }
    }

    /// A handler already on its way when `cancel()` ran must not call the callback
    func test_A_Handler_Of_A_Cancelled_Retry_Does_Nothing() {
        let fired = expectation(description: "cancelled retry fired")
        fired.isInverted = true
        let timerQueue = DispatchQueue(label: "retrier.tests.timer")
        let retrier = Retrier(interval: .milliseconds(50), maxInterval: 5, underlyingQueue: timerQueue)
        retrier.retry { fired.fulfill() }
        // Hold the timer's queue so the event is pending, then cancel before it runs
        timerQueue.sync {
            Thread.sleep(forTimeInterval: 0.2)
            retrier.cancel()
        }
        wait(for: [fired], timeout: 0.5)
    }

    private func seconds(_ value: Int) -> DispatchTimeInterval {
        .nanoseconds(value * Int(NSEC_PER_SEC))
    }
}
