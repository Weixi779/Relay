//
//  TestSchedulerTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization
import Testing
import Relay
@testable import RelayTesting

@Suite(.timeLimit(.minutes(1)))
struct TestSchedulerTests {
    private enum Failure: Error { case transient }

    @Test
    func returnsRetryResultAfterExponentialBackoff() async throws {
        let result = try await withTestClock { clock in
            var attempts = 0
            let result = try await withRetry(
                attempts: .max(3),
                backoff: .exponential(initial: .seconds(1), multiplier: 2),
                clock: clock,
            ) {
                attempts += 1
                if attempts < 3 { throw Failure.transient }
                return attempts
            }
            #expect(clock.now.offset == .seconds(3))
            return result
        }
        #expect(result == 3)
    }

    @Test
    func nestedChildRunsBeforeNextDeadline() async throws {
        struct Event: Equatable {
            let name: String
            let time: Duration
        }
        let events = Mutex<[Event]>([])
        @Sendable func record(_ name: String, _ clock: TestClock) {
            let event = Event(name: name, time: clock.now.offset)
            events.withLock { $0.append(event) }
        }

        try await withTestScheduler { scheduler in
            scheduler.addTask { clock in
                var attempts = 0
                try await withRetry(
                    attempts: .max(3),
                    backoff: .exponential(initial: .seconds(1), multiplier: 2),
                    clock: clock,
                ) { () async throws -> Void in
                    attempts += 1
                    record("A", clock)
                    if attempts == 2 {
                        await withTaskGroup(of: Void.self) { group in
                            group.addTask { record("child", clock) }
                        }
                    }
                    if attempts < 3 { throw Failure.transient }
                }
            }
            scheduler.addTask { clock in
                var attempts = 0
                try await withRetry(backoff: .constant(.seconds(3)), clock: clock) { () throws -> Void in
                    attempts += 1
                    record("B", clock)
                    if attempts == 1 { throw Failure.transient }
                }
            }
            #expect(events.withLock { $0.isEmpty })
        }

        let actual = events.withLock { $0 }
        #expect(actual == [
            Event(name: "A", time: .zero),
            Event(name: "B", time: .zero),
            Event(name: "A", time: .seconds(1)),
            Event(name: "child", time: .seconds(1)),
            Event(name: "B", time: .seconds(3)),
            Event(name: "A", time: .seconds(3)),
        ])
    }

    @Test(arguments: [1, 2, 3])
    func timeoutHonorsDeadlineAndCancelsLoser(workSeconds: Int) async throws {
        try await withTestClock { clock in
            do {
                try await withTimeout(after: .seconds(2), clock: clock) {
                    try await clock.sleep(for: .seconds(workSeconds))
                }
                #expect(workSeconds < 2)
            } catch is TimeoutError {
                #expect(workSeconds >= 2)
            }
            #expect(clock.now.offset == .seconds(min(workSeconds, 2)))
        }
    }

    @Test
    func hedgeCancelsSlowAttemptWithoutAdvancingToItsDeadline() async throws {
        try await withTestClock { clock in
            let attempts = Mutex(0)
            let winner = try await withHedging(delay: .constant(.milliseconds(300)), clock: clock) {
                let index = attempts.withLock { count in
                    count += 1
                    return count
                }
                if index == 1 { try await clock.sleep(for: .seconds(60)) }
                return index
            }
            #expect(winner == 2)
            #expect(clock.now.offset == .milliseconds(300))
        }
    }

    @Test
    func failureCancelsSiblingAtSameDeadlineAndWaitsForCleanup() async {
        let cleanedUp = Mutex(false)
        await #expect(throws: Failure.transient) {
            try await withTestScheduler { scheduler in
                scheduler.addTask { clock in
                    try await clock.sleep(for: .seconds(1))
                    throw Failure.transient
                }
                scheduler.addTask { clock in
                    defer { cleanedUp.withLock { $0 = true } }
                    try await clock.sleep(for: .seconds(1))
                    Issue.record("The cancelled timer should not have resumed normally")
                }
            }
        }
        #expect(cleanedUp.withLock { $0 })
    }

    @Test
    func equalDeadlinesPreserveRegistrationOrder() async throws {
        let completions = Mutex<[Int]>([])
        let indices = 0..<1000
        try await withTestScheduler { scheduler in
            for index in indices {
                scheduler.addTask { clock in
                    try await clock.sleep(for: .milliseconds(300))
                    completions.withLock { $0.append(index) }
                }
            }
        }
        #expect(completions.withLock { $0 } == Array(indices))
    }

    @Test
    func parentCancellationWaitsForChildCleanup() async {
        let started = AsyncStream<Never>.makeStream()
        let cleanedUp = Mutex(false)
        let parent = Task {
            try await withTestScheduler { scheduler in
                scheduler.addTask { clock in
                    defer { cleanedUp.withLock { $0 = true } }
                    started.continuation.finish()
                    while !Task.isCancelled {
                        try await clock.sleep(for: .seconds(1))
                    }
                    try Task.checkCancellation()
                }
            }
        }
        for await _ in started.stream {}
        parent.cancel()
        await #expect(throws: CancellationError.self) { try await parent.value }
        #expect(cleanedUp.withLock { $0 })
    }

    @Test
    @MainActor
    func resumesOnMainActorAfterSleeping() async throws {
        @MainActor @Sendable func run(_ clock: TestClock) async throws {
            try await clock.sleep(for: .seconds(1))
            MainActor.assertIsolated()
            try await clock.sleep(for: .seconds(2))
            MainActor.assertIsolated()
        }
        let elapsed = try await withTestClock { clock in
            try await run(clock)
            return clock.now.offset
        }
        MainActor.assertIsolated()
        #expect(elapsed == .seconds(3))
    }

    @Test
    func scopeReportsAndCancelsAnEscapedSleep() async throws {
        let escaped = Mutex<Task<Void, any Error>?>(nil)
        await #expect(throws: UnfinishedSleepsError(count: 1)) {
            try await withTestClock { clock in
                let executor = try #require(clock.executor)
                let sleeper = Task(executorPreference: executor) {
                    try await clock.sleep(for: .seconds(10))
                }
                escaped.withLock { $0 = sleeper }
                // This job runs after the sleeper suspends, before time can advance.
                let pending = await Task(executorPreference: executor) { clock.pendingSleepCount }.value
                #expect(pending == 1)
            }
        }
        let sleeper = try #require(escaped.withLock { $0 })
        await #expect(throws: CancellationError.self) { try await sleeper.value }
    }

    @Test
    func escapedClockRejectsNewSleeps() async throws {
        let clock = try await withTestClock { clock in
            try await clock.sleep(for: .seconds(1))
            return clock
        }
        await #expect(throws: CancellationError.self) {
            try await clock.sleep(for: .seconds(1))
        }
        #expect(clock.now.offset == .seconds(1))
    }
}
