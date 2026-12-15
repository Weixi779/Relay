//
//  TimerQueueTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
@testable import RelayTesting

@Suite
struct TimerQueueTests {
    @Test
    func equalDeadlinesFollowInsertionOrder() {
        var timers = TimerQueue()
        let deadline = TestClock.Instant(offset: .seconds(3))
        let first = timers.insert(at: deadline)
        let second = timers.insert(at: deadline)

        #expect(timers.next === first)
        #expect(timers.count == 2)

        let due = timers.pop()
        #expect(due === first)
        let alreadyDue = timers.remove(first)
        #expect(alreadyDue == nil)
        let cancelled = timers.remove(second)
        #expect(cancelled === second)
        let alreadyCancelled = timers.remove(second)
        #expect(alreadyCancelled == nil)
        #expect(timers.count == 0)
        #expect(timers.next == nil)
    }

    @Test
    func matchingRegistrationsInSeparateQueuesHaveDistinctIdentities() {
        var firstQueue = TimerQueue()
        var secondQueue = TimerQueue()
        let first = firstQueue.insert(at: .init())
        let second = secondQueue.insert(at: .init())

        #expect(first != second)
        #expect((first < second) != (second < first))
        let removed = firstQueue.remove(second)
        #expect(removed == nil)
        #expect(firstQueue.next === first)
    }

    @Test
    func newlyRegisteredRetryFollowsExistingTimerAtSameDeadline() {
        var timers = TimerQueue()
        let initial = timers.insert(at: .init(offset: .seconds(1)))
        let existing = timers.insert(at: .init(offset: .seconds(3)))
        let first = timers.pop()
        #expect(first === initial)

        let retry = timers.insert(at: .init(offset: .seconds(3)))
        let second = timers.pop()
        let third = timers.pop()
        #expect(second === existing)
        #expect(third === retry)
    }

    @Test
    func completionBeforeWaitingKeepsFirstResult() async throws {
        let due = TimerWaiter(deadline: .init(), order: 0)
        due.resume()
        due.cancel()
        try await due.wait()

        let cancelled = TimerWaiter(deadline: .init(), order: 1)
        cancelled.cancel()
        cancelled.resume()
        await #expect(throws: CancellationError.self) {
            try await cancelled.wait()
        }
    }
}
