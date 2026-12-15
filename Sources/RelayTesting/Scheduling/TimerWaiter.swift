//
//  TimerWaiter.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

/// A single sleep registered with a virtual clock.
///
/// Reference identity lets the cancellation handler remove this exact sleep
/// from ``TimerQueue``, even when several tasks share a deadline. The queue
/// tracks heap positions, so the waiter needs no mutable index.
///
/// The clock removes the waiter under its lock, then calls ``resume()`` or
/// ``cancel()`` after releasing the lock. The stream carries no elements.
/// It preserves the first completion even if it arrives before ``wait()`` starts.
final class TimerWaiter: Identifiable, Comparable, Sendable {
    /// The virtual instant at which this sleep becomes due.
    let deadline: TestClock.Instant

    /// Breaks deadline ties because the heap does not preserve insertion order.
    /// If B schedules a retry for 3s at 0s and A schedules one for 3s at 1s,
    /// B comes out first even if A's task started earlier.
    let order: UInt64

    private let channel = AsyncThrowingStream<Never, any Error>.makeStream()

    init(deadline: TestClock.Instant, order: UInt64) {
        self.deadline = deadline
        self.order = order
    }

    /// Waits for completion on behalf of a single sleeping task.
    ///
    /// - Throws: `CancellationError` if ``cancel()`` ends the wait or the task
    ///   is already cancelled at the final cancellation check.
    func wait() async throws {
        for try await _ in channel.stream {}
        // A cancelled iterator can end normally.
        try Task.checkCancellation()
    }

    /// Signals that the deadline has been reached. The task may run later.
    func resume() {
        channel.continuation.finish()
    }

    /// Ends a pending wait with `CancellationError` without cancelling the task itself.
    func cancel() {
        channel.continuation.finish(throwing: CancellationError())
    }

    static func == (lhs: TimerWaiter, rhs: TimerWaiter) -> Bool {
        lhs === rhs
    }

    static func < (lhs: TimerWaiter, rhs: TimerWaiter) -> Bool {
        // Registration order is unique within a queue. Only separate queues can tie.
        (lhs.deadline, lhs.order, lhs.id) < (rhs.deadline, rhs.order, rhs.id)
    }
}
