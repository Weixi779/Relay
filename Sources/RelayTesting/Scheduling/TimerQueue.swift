//
//  TimerQueue.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Timers with the same deadline fire in registration order.
struct TimerQueue {
    private var waiters = Heap<TimerWaiter>()

    // Each sleep gets a fresh sequence number. Using count would reuse numbers
    // after a cancellation or pop while other timers are still pending.
    private var registrationOrder: UInt64 = 0

    var count: Int { waiters.count }
    var next: TimerWaiter? { waiters.peek }

    mutating func insert(at deadline: TestClock.Instant) -> TimerWaiter {
        let waiter = TimerWaiter(deadline: deadline, order: registrationOrder)
        registrationOrder += 1
        waiters.insert(waiter)
        return waiter
    }

    mutating func remove(_ waiter: TimerWaiter) -> TimerWaiter? {
        waiters.remove(id: waiter.id)
    }

    mutating func pop() -> TimerWaiter? {
        waiters.pop()
    }
}
