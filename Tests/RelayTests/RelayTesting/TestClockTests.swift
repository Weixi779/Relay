//
//  TestClockTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
@testable import RelayTesting

@Suite
struct TestClockTests {
    @Test
    func advanceWakesSleepersInOrder() async throws {
        let clock = TestClock()

        let task = Task {
            try await clock.sleep(for: .seconds(5))
            return "woke"
        }

        try await clock.waitForSleepCount(1)
        #expect(clock.pendingSleepCount == 1)
        #expect(clock.sleepDurations == [.seconds(5)])

        clock.advance(by: .seconds(4))
        #expect(clock.pendingSleepCount == 1)

        clock.advance(by: .seconds(1))
        #expect(clock.pendingSleepCount == 0)

        let value = try await task.value
        #expect(value == "woke")
    }

    @Test
    func expiredSleepRecordsOnceWithoutRegisteringATimer() async throws {
        let clock = TestClock()
        let deadline = clock.now
        clock.advance(by: .seconds(1))

        try await clock.sleep(until: deadline)
        try await clock.sleep(until: clock.now)
        #expect(clock.sleepDurations == [.zero, .zero])
        #expect(clock.pendingSleepCount == 0)

        #expect(clock.close() == 0)
        await #expect(throws: CancellationError.self) {
            try await clock.sleep(until: deadline)
        }
        #expect(clock.sleepDurations.count == 2)
    }

    @Test
    func cancellationAfterRemovalIsObservedWhenTheSleeperResumes() async throws {
        let clock = TestClock()
        let sleeper = Task { try await clock.sleep(for: .seconds(1)) }
        try await clock.waitForSleepCount(1)

        // Stop between the executor's removal of the timer and its resume call.
        let due = try #require(clock.takeNextWaiter())
        sleeper.cancel()
        #expect(clock.close() == 0)
        due.resume()
        await #expect(throws: CancellationError.self) { try await sleeper.value }
    }

    @Test
    func closeEndsAPendingSleepWithoutCancellingItsTask() async throws {
        let clock = TestClock()
        let sleeper = Task { try await clock.sleep(for: .seconds(1)) }
        try await clock.waitForSleepCount(1)

        #expect(clock.close() == 1)
        #expect(clock.close() == 0)
        #expect(clock.pendingSleepCount == 0)
        await #expect(throws: CancellationError.self) { try await sleeper.value }
        #expect(!sleeper.isCancelled)
    }

    @Test
    func cancellationWakesSleeperImmediately() async throws {
        let clock = TestClock()

        let task = Task {
            try await clock.sleep(for: .seconds(60))
        }

        try await clock.waitForSleepCount(1)
        #expect(clock.pendingSleepCount == 1)

        task.cancel()
        task.cancel()
        #expect(clock.pendingSleepCount == 0)

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func cancellingOneSleeperKeepsOtherDeadlines() async throws {
        let clock = TestClock()
        let first = Task { try await clock.sleep(for: .seconds(3)) }
        let second = Task { try await clock.sleep(for: .seconds(3)) }
        let earliest = Task { try await clock.sleep(for: .seconds(1)) }
        try await clock.waitForSleepCount(3)

        earliest.cancel()
        await #expect(throws: CancellationError.self) {
            try await earliest.value
        }
        clock.advance(by: .seconds(1))
        #expect(clock.pendingSleepCount == 2)
        clock.advance(by: .seconds(2))
        #expect(clock.pendingSleepCount == 0)
        try await first.value
        try await second.value
    }

    @Test
    func waitForSleepCountRejectsAnAlreadyCancelledTask() async {
        let clock = TestClock()
        let waiting = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await clock.waitForSleepCount(1)
        }
        await #expect(throws: CancellationError.self) {
            try await waiting.value
        }
    }

    @Test
    func waitForSleepCountPropagatesCancellationAfterSuspension() async {
        let clock = TestClock()
        let executor = TestExecutor()
        let waiting = Task(executorPreference: executor) {
            try await clock.waitForSleepCount(1)
        }
        // The serial executor can start this job only after the observer suspends.
        await Task(executorPreference: executor) { waiting.cancel() }.value
        await #expect(throws: CancellationError.self) {
            try await waiting.value
        }
    }
}
