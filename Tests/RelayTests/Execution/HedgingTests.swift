//
//  HedgingTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization
import Testing
import Relay
@testable import RelayTesting

private enum HedgeSampleError: Error, Equatable {
    case failed(Int)
    case timerFailed
}

private struct FailingHedgeClock: Clock {
    let operationClock: TestClock

    var now: TestClock.Instant { operationClock.now }
    var minimumResolution: Duration { operationClock.minimumResolution }

    func sleep(until _: TestClock.Instant, tolerance _: Duration?) async throws {
        try await operationClock.waitForSleepCount(1)
        throw HedgeSampleError.timerFailed
    }
}

@Suite
struct HedgingTests {
    @Test
    func fastFirstAttemptWinsWithoutLaunchingBackup() async throws {
        let clock = TestClock()
        let attempts = Mutex(0)

        let result = try await withHedging(
            maxAttempts: 3,
            delay: .constant(.seconds(1)),
            clock: clock,
        ) {
            let index = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            return "attempt-\(index)"
        }

        #expect(result == "attempt-1")
        #expect(attempts.withLock { $0 } == 1)
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func slowFirstAttemptLaunchesBackupWhichWinsAndCancelsFirst() async throws {
        let clock = TestClock()
        let attempts = Mutex(0)
        let firstCancelled = Mutex(false)

        let task = Task {
            try await withHedging(
                maxAttempts: 2,
                delay: .constant(.seconds(1)),
                clock: clock,
            ) {
                let index = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if index == 1 {
                    return try await withTaskCancellationHandler {
                        try await clock.sleep(for: .seconds(10))
                        return "slow-first"
                    } onCancel: {
                        firstCancelled.withLock { $0 = true }
                    }
                }
                return "fast-backup"
            }
        }

        // Wait for attempt 1's sleep (10s) and the hedge delay timer (1s).
        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(1))

        let result = try await task.value
        #expect(result == "fast-backup")
        #expect(attempts.withLock { $0 } == 2)
        #expect(firstCancelled.withLock { $0 })
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func firstAttemptCanStillWinAfterBackupLaunches() async throws {
        let clock = TestClock()
        let attempts = Mutex(0)
        let backupCancelled = Mutex(false)

        let task = Task {
            try await withHedging(
                maxAttempts: 2,
                delay: .constant(.seconds(1)),
                clock: clock,
            ) {
                let index = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if index == 1 {
                    try await clock.sleep(for: .seconds(3))
                    return "first-won"
                }
                return try await withTaskCancellationHandler {
                    try await clock.sleep(for: .seconds(10))
                    return "backup-slow"
                } onCancel: {
                    backupCancelled.withLock { $0 = true }
                }
            }
        }

        // Attempt 1 sleeps 3s + hedge timer sleeps 1s.
        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(1))

        // Backup attempt 2 launches and sleeps 10s.
        try await clock.waitForSleepCount(3)
        clock.advance(by: .seconds(2))

        let result = try await task.value
        #expect(result == "first-won")
        #expect(backupCancelled.withLock { $0 })
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func earlyFailureLaunchesNextAttemptImmediatelyWithoutWaitingForDelay() async throws {
        let clock = TestClock()
        let attempts = Mutex(0)

        let result = try await withHedging(
            maxAttempts: 2,
            delay: .constant(.seconds(30)),
            clock: clock,
        ) {
            let index = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if index == 1 {
                throw HedgeSampleError.failed(1)
            }
            return "recovered-immediately"
        }

        #expect(result == "recovered-immediately")
        #expect(attempts.withLock { $0 } == 2)
        #expect(clock.now.offset == .zero)
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func operationCancellationStopsHedgingWithoutLaunchingBackup() async {
        let clock = TestClock()
        let attempts = Mutex(0)

        await #expect(throws: CancellationError.self) {
            try await withHedging(clock: clock) {
                let attempt = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 { throw CancellationError() }
                return "backup"
            }
        }
        #expect(attempts.withLock { $0 } == 1)
        #expect(clock.pendingSleepCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func activeTimerFailurePropagatesAndCancelsInFlightAttempt() async {
        let operationClock = TestClock()
        let clock = FailingHedgeClock(operationClock: operationClock)

        await #expect(throws: HedgeSampleError.timerFailed) {
            try await withHedging(clock: clock) {
                try await operationClock.sleep(for: .seconds(10))
                return "pending"
            }
        }
        #expect(operationClock.pendingSleepCount == 0)
    }

    @Test
    func allAttemptsFailingThrowsLastError() async {
        let clock = TestClock()
        let attempts = Mutex(0)

        await #expect(throws: HedgeSampleError.failed(3)) {
            _ = try await withHedging(
                maxAttempts: 3,
                delay: .constant(.seconds(10)),
                clock: clock,
            ) { () async throws -> String in
                let index = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                throw HedgeSampleError.failed(index)
            }
        }

        #expect(attempts.withLock { $0 } == 3)
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func zeroDelayLaunchesAllAttemptsConcurrently() async throws {
        let clock = TestClock()
        let attempts = Mutex(0)

        let result = try await withHedging(
            maxAttempts: 3,
            delay: .none,
            clock: clock,
        ) {
            let index = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if index < 3 {
                try await clock.sleep(for: .seconds(10))
            }
            return "winner-\(index)"
        }

        #expect(result == "winner-3")
        #expect(attempts.withLock { $0 } == 3)
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func externalCancellationCancelsAllInFlightAttempts() async throws {
        let clock = TestClock()
        let cancelledCount = Mutex(0)

        let task = Task {
            try await withHedging(
                maxAttempts: 2,
                delay: .none,
                clock: clock,
            ) {
                try await withTaskCancellationHandler {
                    try await clock.sleep(for: .seconds(60))
                    return "never"
                } onCancel: {
                    cancelledCount.withLock { $0 += 1 }
                }
            }
        }

        try await clock.waitForSleepCount(2)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(cancelledCount.withLock { $0 } == 2)
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func cancellationWhileComputingDelaySkipsRemainingAttempts() async {
        let clock = TestClock()
        let attempts = Mutex(0)
        let backoff = Backoff.custom { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .zero
        }

        let task = Task {
            try await withHedging(maxAttempts: 3, delay: backoff, clock: clock) {
                attempts.withLock { $0 += 1 }
                return "attempt"
            }
        }

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(attempts.withLock { $0 } <= 1)
        #expect(clock.sleepDurations.isEmpty)
    }

    @Test
    func preCancelledTaskNeverStartsAnyAttempt() async {
        let clock = TestClock()
        let attempts = Mutex(0)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await withHedging(maxAttempts: 2, clock: clock) {
                attempts.withLock { $0 += 1 }
                return "should-not-run"
            }
        }

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(attempts.withLock { $0 } == 0)
    }
}
