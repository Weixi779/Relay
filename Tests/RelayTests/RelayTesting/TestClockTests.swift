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
