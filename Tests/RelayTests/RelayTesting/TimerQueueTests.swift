//
//  TimerQueueTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
@testable import RelayTesting

@Suite(.timeLimit(.minutes(1)))
struct TimerQueueTests {
    @Test
    func equalDeadlinesFollowRegistrationEvenWhenInsertedInReverse() async throws {
        var timers = TimerQueue()
        let deadline = TestClock.Instant(offset: .seconds(3))
        let first = timers.register()
        let second = timers.register()
        #expect(timers.count == 0)

        let secondTask = try await timers.insert(id: second, at: deadline)
        let firstTask = try await timers.insert(id: first, at: deadline)
        #expect(timers.count == 2)
        #expect(timers.next?.id == first)

        let due = timers.pop()
        #expect(due?.id == first)
        #expect(timers.remove(id: first) == nil)
        let cancelled = timers.remove(id: second)
        #expect(cancelled?.id == second)
        #expect(timers.remove(id: second) == nil)
        #expect(timers.count == 0)
        #expect(timers.next == nil)
        try #require(due).resume()
        try #require(cancelled).cancel()
        try await firstTask.value
        await #expect(throws: CancellationError.self) { try await secondTask.value }
    }

    @Test
    func lateCancellationCannotRemoveANewTimerAtTheSameDeadline() async throws {
        var timers = TimerQueue()
        let deadline = TestClock.Instant(offset: .seconds(1))
        let skipped = timers.register()
        #expect(timers.remove(id: skipped) == nil)
        let first = timers.register()
        let firstTask = try await timers.insert(id: first, at: deadline)
        let due = timers.pop()
        try #require(due).resume()
        try await firstTask.value

        let replacement = timers.register()
        let replacementTask = try await timers.insert(id: replacement, at: deadline)
        #expect(timers.remove(id: skipped) == nil)
        #expect(timers.remove(id: first) == nil)
        #expect(timers.next?.id == replacement)
        let remaining = timers.pop()
        try #require(remaining).resume()
        try await replacementTask.value
    }

    @Test
    func newlyRegisteredRetryFollowsExistingTimerAtSameDeadline() async throws {
        var timers = TimerQueue()
        let initial = timers.register()
        let initialTask = try await timers.insert(id: initial, at: .init(offset: .seconds(1)))
        let existing = timers.register()
        let existingTask = try await timers.insert(id: existing, at: .init(offset: .seconds(3)))
        let first = timers.pop()
        #expect(first?.id == initial)
        try #require(first).resume()
        try await initialTask.value

        let retry = timers.register()
        let retryTask = try await timers.insert(id: retry, at: .init(offset: .seconds(3)))
        let second = timers.pop()
        let third = timers.pop()
        #expect(second?.id == existing)
        #expect(third?.id == retry)
        try #require(second).resume()
        try #require(third).resume()
        try await existingTask.value
        try await retryTask.value
    }
}

private extension TimerQueue {
    mutating func insert(id: UInt64, at deadline: TestClock.Instant) async throws -> Task<Void, any Error> {
        let channel = AsyncStream<TimerWaiter.Wake>.makeStream()
        let task = Task {
            try await withCheckedThrowingContinuation { (wake: TimerWaiter.Wake) in
                channel.continuation.yield(wake)
            }
        }
        var iterator = channel.stream.makeAsyncIterator()
        let wake = try #require(await iterator.next())
        insert(id: id, at: deadline, wake: wake)
        return task
    }
}
