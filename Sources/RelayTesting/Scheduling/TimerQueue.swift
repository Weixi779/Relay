//
//  TimerQueue.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Among pending timers with the same deadline, the earliest registration fires first.
struct TimerQueue {
    private var waiters = Heap<TimerWaiter>()
    private var nextID: UInt64 = 0

    var count: Int { waiters.count }
    var next: TimerWaiter? { waiters.peek }

    // A sleep can be cancelled or expire before insertion. Never reuse its number.
    mutating func register() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    mutating func insert(id: UInt64, at deadline: TestClock.Instant, wake: TimerWaiter.Wake) {
        waiters.insert(TimerWaiter(id: id, deadline: deadline, wake: wake))
    }

    mutating func remove(id: UInt64) -> TimerWaiter? {
        waiters.remove(id: id)
    }

    mutating func pop() -> TimerWaiter? {
        waiters.pop()
    }
}
