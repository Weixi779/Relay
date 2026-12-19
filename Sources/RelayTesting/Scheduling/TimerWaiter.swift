//
//  TimerWaiter.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

/// A single sleep registered with a virtual clock.
///
/// Only the caller that removes the timer under the clock's lock may
/// resume or cancel it. Both operations run after releasing the lock.
final class TimerWaiter: Identifiable, Comparable, Sendable {
    typealias Wake = CheckedContinuation<Void, any Error>

    /// Queue-local registration number, also used to break deadline ties.
    let id: UInt64
    let deadline: TestClock.Instant
    private let wake: Wake

    init(id: UInt64, deadline: TestClock.Instant, wake: Wake) {
        self.id = id
        self.deadline = deadline
        self.wake = wake
    }

    func resume() { wake.resume() }

    /// Closing the clock also ends sleeps whose tasks have not been cancelled.
    func cancel() { wake.resume(throwing: CancellationError()) }

    static func == (lhs: TimerWaiter, rhs: TimerWaiter) -> Bool {
        (lhs.deadline, lhs.id) == (rhs.deadline, rhs.id)
    }

    static func < (lhs: TimerWaiter, rhs: TimerWaiter) -> Bool {
        (lhs.deadline, lhs.id) < (rhs.deadline, rhs.id)
    }
}
