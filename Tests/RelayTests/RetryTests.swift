//
//  RetryTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
import Relay
import RelayTesting

private enum SampleError: Error, Equatable {
    case transient
    case terminal
}

private final class NonSendableBox {
    var value: Int
    init(_ value: Int) { self.value = value }
}

private actor CounterActor {
    var attempts = 0
    var state = NonSendableBox(0)

    func runRetry() async throws -> Int {
        let box: NonSendableBox = try await withRetry(attempts: .max(3)) {
            self.attempts += 1
            self.state.value = self.attempts
            if self.attempts < 3 {
                throw SampleError.transient
            }
            return self.state
        }
        return box.value
    }
}

@Suite
struct RetryTests {
    @Test
    func retriesSucceedWithinAttemptLimit() async throws {
        var attempts = 0
        let result = try await withRetry(attempts: .max(3)) {
            attempts += 1
            if attempts < 3 { throw SampleError.transient }
            return "ok"
        }
        #expect(result == "ok")
        #expect(attempts == 3)
    }

    @Test
    func retriesExhaustAttemptLimit() async {
        var attempts = 0
        await #expect(throws: SampleError.transient) {
            try await withRetry(attempts: .max(2)) {
                attempts += 1
                throw SampleError.transient
            }
        }
        #expect(attempts == 2)
    }

    @Test
    func deterministicBackoffTimingWithTestClock() async throws {
        let clock = TestClock()

        let task = Task {
            var attempts = 0
            return try await withRetry(
                attempts: .max(3),
                backoff: .exponential(initial: .seconds(1), multiplier: 2),
                clock: clock,
            ) {
                attempts += 1
                if attempts < 3 { throw SampleError.transient }
                return attempts
            }
        }

        try await clock.waitForSleepCount(1)
        #expect(clock.advanceToNextSleep() == .seconds(1))

        try await clock.waitForSleepCount(2)
        #expect(clock.advanceToNextSleep() == .seconds(2))

        let result = try await task.value
        #expect(result == 3)
        #expect(clock.sleepDurations == [.seconds(1), .seconds(2)])
    }

    @Test
    func elapsedLimitPreventsOversleeping() async throws {
        let clock = TestClock()

        let task = Task {
            var attempts = 0
            return try await withRetry(
                attempts: .max(5),
                elapsed: .max(.seconds(2)),
                backoff: .exponential(initial: .seconds(1), multiplier: 2),
                clock: clock,
            ) {
                attempts += 1
                throw SampleError.transient
            }
        }

        // First retry sleeps 1s (elapsed becomes 1s). Second retry would sleep 2s (1s + 2s >= 2s), so it stops.
        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(1))

        await #expect(throws: SampleError.transient) {
            _ = try await task.value
        }
        #expect(clock.sleepDurations == [.seconds(1)])
    }

    @Test
    func elapsedLimitExceededDuringAsyncDecisionPreventsNextAttempt() async {
        let clock = TestClock()
        var attempts = 0

        await #expect(throws: SampleError.transient) {
            try await withRetry(
                attempts: .max(3),
                elapsed: .max(.seconds(1)),
                clock: clock,
                decision: { _, _ in
                    clock.advance(by: .seconds(2))
                    return .retry(backoff: .none)
                },
            ) {
                attempts += 1
                throw SampleError.transient
            }
        }
        #expect(attempts == 1)
    }

    @Test
    func elapsedLimitExceededWhenSleepWakesLatePreventsNextAttempt() async throws {
        let clock = TestClock()

        let task = Task {
            var attempts = 0
            do {
                _ = try await withRetry(
                    attempts: .max(3),
                    elapsed: .max(.seconds(2)),
                    backoff: .constant(.seconds(1)),
                    clock: clock,
                ) {
                    attempts += 1
                    throw SampleError.transient
                }
            } catch SampleError.transient {
                return attempts
            }
            return attempts
        }

        try await clock.waitForSleepCount(1)
        // Overshoot the 2s budget when waking up from the 1s sleep.
        clock.advance(by: .seconds(3))

        let attempts = try await task.value
        #expect(attempts == 1)
    }

    @Test
    func cancellationInsideAsyncDecisionPropagatesEvenWhenExhaustedOrStopped() async throws {
        let exhaustedClock = TestClock()
        let exhaustedTask = Task {
            try await withRetry(
                attempts: .max(1),
                decision: { _, _ in
                    _ = try? await exhaustedClock.sleep(for: .seconds(1))
                    return .retry(backoff: .none)
                },
            ) {
                throw SampleError.transient
            }
        }
        try await exhaustedClock.waitForSleepCount(1)
        exhaustedTask.cancel()

        await #expect(throws: CancellationError.self) {
            try await exhaustedTask.value
        }

        let stopClock = TestClock()
        let stopTask = Task {
            try await withRetry(
                attempts: .max(3),
                decision: { _, _ in
                    _ = try? await stopClock.sleep(for: .seconds(1))
                    return .stop
                },
            ) {
                throw SampleError.transient
            }
        }
        try await stopClock.waitForSleepCount(1)
        stopTask.cancel()

        await #expect(throws: CancellationError.self) {
            try await stopTask.value
        }
    }

    @Test
    func asyncDecisionCanStopOrDelay() async {
        var attempts = 0
        await #expect(throws: SampleError.terminal) {
            try await withRetry(
                attempts: .max(5),
                decision: { error, _ in
                    await Task.yield()
                    if let sample = error as? SampleError, sample == .terminal {
                        return .stop
                    }
                    return .retry(after: .zero)
                },
            ) {
                attempts += 1
                throw attempts == 1 ? SampleError.transient : SampleError.terminal
            }
        }
        #expect(attempts == 2)
    }

    @Test
    func cancellationErrorIsNeverRetriedAndPreCancelledTaskSkipsOperation() async {
        var operationCalls = 0
        var decisionCalls = 0

        await #expect(throws: CancellationError.self) {
            try await withRetry(
                attempts: .max(5),
                decision: { _, _ in
                    decisionCalls += 1
                    return .retry(backoff: .none)
                },
            ) {
                operationCalls += 1
                throw CancellationError()
            }
        }
        #expect(operationCalls == 1)
        #expect(decisionCalls == 0)

        let cancelledTask = Task {
            try await withRetry(attempts: .max(3)) {
                operationCalls += 1
                return "should not run"
            }
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
    }

    @Test
    func cancellationDuringBackoffSleepPropagatesImmediately() async throws {
        let clock = TestClock()

        let task = Task {
            try await withRetry(
                attempts: .max(5),
                backoff: .constant(.seconds(30)),
                clock: clock,
            ) {
                throw SampleError.transient
            }
        }

        try await clock.waitForSleepCount(1)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    @MainActor
    func inheritsMainActorIsolationForNonSendableValues() async throws {
        var attempts = 0
        let box = try await withRetry(attempts: .max(3)) {
            MainActor.assertIsolated()
            attempts += 1
            if attempts < 2 { throw SampleError.transient }
            return NonSendableBox(42)
        }
        #expect(box.value == 42)
        #expect(attempts == 2)
    }

    @Test
    func inheritsCustomActorIsolation() async throws {
        let actor = CounterActor()
        let count = try await actor.runRetry()
        #expect(count == 3)
    }
}
