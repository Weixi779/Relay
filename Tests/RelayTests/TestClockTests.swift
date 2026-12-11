//
//  TestClockTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
import RelayTesting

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

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func waitForSleepCountPropagatesCancellationWithoutHanging() async {
        let clock = TestClock()

        let preCancelled = Task {
            try await clock.waitForSleepCount(1)
        }
        preCancelled.cancel()
        await #expect(throws: CancellationError.self) {
            try await preCancelled.value
        }

        let waiting = Task {
            try await clock.waitForSleepCount(1)
        }
        await Task.yield()
        waiting.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiting.value
        }
    }
}
