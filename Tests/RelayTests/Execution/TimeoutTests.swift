//
//  TimeoutTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization
import Testing
import Relay
@testable import RelayTesting

private enum TimeoutSampleError: Error, Equatable {
    case boom
}

private struct DelayedTimerClock: Clock {
    let timeline = TestClock()
    let timer = TestClock()

    var now: TestClock.Instant { timeline.now }
    var minimumResolution: Duration { timeline.minimumResolution }

    func sleep(until deadline: TestClock.Instant, tolerance: Duration?) async throws {
        try await timer.sleep(until: deadline, tolerance: tolerance)
    }
}

@Suite
struct TimeoutTests {
    @Test
    func completesBeforeTimeoutAndCancelsTimer() async throws {
        let clock = TestClock()

        let value = try await withTimeout(after: .seconds(5), clock: clock) {
            "fast"
        }

        #expect(value == "fast")
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func throwsTimeoutErrorAndCancelsInFlightOperation() async throws {
        let clock = TestClock()
        let operationCancelled = Mutex(false)

        let task = Task {
            try await withTimeout(after: .seconds(3), clock: clock) { @Sendable in
                try await withTaskCancellationHandler {
                    try await clock.sleep(for: .seconds(60))
                    return "late"
                } onCancel: {
                    operationCancelled.withLock { $0 = true }
                }
            }
        }

        // Both operation sleep (60s) and timeout timer sleep (3s) are registered.
        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(3))

        await #expect(throws: TimeoutError(duration: .seconds(3))) {
            _ = try await task.value
        }
        #expect(operationCancelled.withLock { $0 })
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func propagatesOperationErrorBeforeTimeout() async {
        let clock = TestClock()

        await #expect(throws: TimeoutSampleError.boom) {
            _ = try await withTimeout(after: .seconds(5), clock: clock) { () async throws -> String in
                throw TimeoutSampleError.boom
            }
        }
        #expect(clock.pendingSleepCount == 0)
    }

    @Test(arguments: [Duration.seconds(1), .seconds(2)], [false, true])
    func rejectsCompletionAtOrAfterDeadlineWhileTimerIsSuspended(
        completedAfter: Duration,
        throwsError: Bool,
    ) async {
        let clock = DelayedTimerClock()

        await #expect(throws: TimeoutError(duration: .seconds(1))) {
            _ = try await withTimeout(after: .seconds(1), clock: clock) {
                try await clock.timer.waitForSleepCount(1)
                clock.timeline.advance(by: completedAfter)
                if throwsError { throw TimeoutSampleError.boom }
                return "late"
            }
        }
        #expect(clock.timer.pendingSleepCount == 0)
    }

    @Test
    func operationCancellationPropagatesWithTimerStillSuspended() async {
        let clock = DelayedTimerClock()

        await #expect(throws: CancellationError.self) {
            try await withTimeout(after: .seconds(1), clock: clock) {
                try await clock.timer.waitForSleepCount(1)
                clock.timeline.advance(by: .seconds(2))
                throw CancellationError()
            }
        }
        #expect(clock.timer.pendingSleepCount == 0)
    }

    @Test
    func externalCancellationTakesPrecedenceOverTimeout() async throws {
        let clock = TestClock()

        let task = Task {
            try await withTimeout(after: .seconds(5), clock: clock) {
                try await clock.sleep(for: .seconds(60))
                return "never"
            }
        }

        try await clock.waitForSleepCount(2)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func zeroDurationAndPreCancelledBehavior() async {
        let clock = TestClock()
        let ran = Mutex(false)

        await #expect(throws: TimeoutError(duration: .zero)) {
            _ = try await withTimeout(after: .zero, clock: clock) { @Sendable in
                ran.withLock { $0 = true }
                return "should-not-run"
            }
        }
        #expect(!ran.withLock { $0 })

        let preCancelled = Task { @Sendable in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await withTimeout(after: .zero, clock: clock) { @Sendable in
                ran.withLock { $0 = true }
                return "should-not-run"
            }
        }

        await #expect(throws: CancellationError.self) {
            _ = try await preCancelled.value
        }
        #expect(!ran.withLock { $0 })
    }

    @Test
    func transfersNonSendableCaptureToOperation() async throws {
        final class Box { var value = 0 }
        let box = Box()

        let value = try await withTimeout(after: .seconds(5), clock: TestClock()) {
            box.value += 1
            return box.value
        }

        #expect(value == 1)
    }

    @Test
    func inheritsActorIsolationInOperation() async throws {
        actor Counter {
            var count = 0

            func increment() async throws -> Int {
                try await withTimeout(after: .seconds(5), clock: TestClock()) {
                    await Task.yield()
                    self.assertIsolated()
                    self.count += 1
                    return self.count
                }
            }
        }

        #expect(try await Counter().increment() == 1)
    }

    @Test
    @MainActor
    func inheritsMainActorAndReturnsToMainActor() async throws {
        let clock = TestClock()

        let result = try await withTimeout(after: .seconds(5), clock: clock) {
            MainActor.assertIsolated()
            return "from-child-task"
        }

        MainActor.assertIsolated()
        #expect(result == "from-child-task")
    }

    @Test
    func perAttemptTimeoutComposesWithRetry() async throws {
        let clock = TestClock()
        let attempts = Mutex(0)

        let task = Task {
            try await withRetry(attempts: .max(3), backoff: .none, clock: clock) {
                try await withTimeout(after: .seconds(2), clock: clock) { @Sendable in
                    let current = attempts.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if current == 1 {
                        // First attempt hangs until per-attempt timeout fires.
                        try await clock.sleep(for: .seconds(60))
                    }
                    return "succeeded-on-\(current)"
                }
            }
        }

        // Wait for attempt 1's operation sleep + timeout timer sleep.
        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(2))

        let result = try await task.value
        #expect(result == "succeeded-on-2")
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test
    func outerTimeoutInterruptsHangingInFlightOperationInsideRetry() async throws {
        let clock = TestClock()

        let task = Task {
            try await withTimeout(after: .seconds(5), clock: clock) {
                try await withRetry(attempts: .max(3), backoff: .none, clock: clock) {
                    try await clock.sleep(for: .seconds(60))
                    return "never"
                }
            }
        }

        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(5))

        await #expect(throws: TimeoutError(duration: .seconds(5))) {
            _ = try await task.value
        }
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    func perProbeTimeoutComposesWithRetryResultPolling() async throws {
        let clock = TestClock()
        let attempts = Mutex(0)

        let task = Task {
            try await withRetry(
                attempts: .max(3),
                backoff: .none,
                clock: clock,
                shouldRetry: { error, _ in error is TimeoutError },
            ) { () async throws -> RetryResult<String> in
                let value = try await withTimeout(after: .seconds(2), clock: clock) { @Sendable in
                    let current = attempts.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if current == 1 {
                        try await clock.sleep(for: .seconds(60))
                    }
                    return current == 2 ? "pending" : "probe-\(current)"
                }
                return value == "pending" ? .retry : .done(value)
            }
        }

        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(2))

        let result = try await task.value
        #expect(result == "probe-3")
        #expect(attempts.withLock { $0 } == 3)
    }
}
