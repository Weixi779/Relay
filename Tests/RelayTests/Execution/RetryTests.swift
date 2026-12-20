//
//  RetryTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
import Relay
@testable import RelayTesting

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

private struct AutoAdvancingRetryClock: Clock {
    let timeline = TestClock()

    var now: TestClock.Instant { timeline.now }
    var minimumResolution: Duration { timeline.minimumResolution }

    func sleep(until deadline: TestClock.Instant, tolerance: Duration?) async throws {
        timeline.advance(by: max(.zero, now.duration(to: deadline)))
        try await timeline.sleep(until: deadline, tolerance: tolerance)
    }
}

@Suite
struct RetryTests {
    private struct Token: ~Copyable, Sendable { let value: Int }

    @Test
    func errorRetriesRestoreDefaultBackoffAfterAnOverride() async throws {
        let clock = AutoAdvancingRetryClock()
        var starts: [Duration] = []
        let token = try await withRetry(
            attempts: .max(4),
            backoff: .constant(.seconds(2)),
            clock: clock,
            decision: { _, attempt in
                attempt.index == 1 ? .retryWith(.none) : .retry
            },
        ) {
            starts.append(clock.now.offset)
            if starts.count < 4 { throw SampleError.transient }
            return Token(value: 42)
        }
        #expect(token.value == 42)
        #expect(starts == [.zero, .seconds(2), .seconds(2), .seconds(4)])
    }

    @Test
    func cancellationReleasesAnUndeliveredNoncopyableValueOnce() async throws {
        struct Resource: ~Copyable {
            let releases: NonSendableBox
            deinit { releases.value += 1 }
        }

        let task = Task {
            let releases = NonSendableBox(0)
            do {
                _ = try await withRetry {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return Resource(releases: releases)
                }
                Issue.record("Delivered a resource after cancellation")
            } catch is CancellationError {}
            return releases.value
        }
        #expect(try await task.value == 1)
    }

    @Test
    func decisionReceivesTheFailedAttemptBeforeBackoff() async throws {
        let clock = AutoAdvancingRetryClock()
        var failures: [Attempt] = []
        let value = try await withRetry(clock: clock, decision: { _, attempt in
            failures.append(attempt)
            return .retry(after: .seconds(2))
        }) {
            guard failures.count == 2 else { throw SampleError.transient }
            return 42
        }

        #expect(value == 42)
        #expect(failures == [Attempt(index: 0), Attempt(index: 1, elapsed: .seconds(2))])
    }

    @Test
    func elapsedBudgetAllowsAnInProgressAttemptToSucceed() async throws {
        let clock = TestClock()
        let value = try await withRetry(elapsed: .max(.seconds(1)), clock: clock) {
            clock.advance(by: .seconds(3))
            return 42
        }

        #expect(value == 42)
    }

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
    func singleAttemptSkipsDecisionOnFailure() async {
        await #expect(throws: SampleError.transient) {
            try await withRetry(
                attempts: .max(1),
                decision: { _, _ in
                    Issue.record("No attempts remain for a retry")
                    return .stop
                },
            ) {
                throw SampleError.transient
            }
        }
    }

    @Test
    func shouldRetrySkipsTheFinalFailure() async {
        var attempts = 0
        var decisions: [Int] = []
        await #expect(throws: SampleError.terminal) {
            try await withRetry(
                attempts: .max(2),
                shouldRetry: { _, attempt in
                    decisions.append(attempt.index)
                    return true
                },
            ) {
                attempts += 1
                throw attempts == 1 ? SampleError.transient : SampleError.terminal
            }
        }
        #expect(attempts == 2)
        #expect(decisions == [0])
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
        clock.advance(by: .seconds(1))

        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(2))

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
                    return .retry
                },
            ) {
                attempts += 1
                throw SampleError.transient
            }
        }
        #expect(attempts == 1)
    }

    @Test
    func elapsedLimitExceededWhileComputingBackoffSkipsSleep() async {
        let clock = AutoAdvancingRetryClock()
        let backoff = Backoff.custom { _ in
            clock.timeline.advance(by: .seconds(3))
            return .seconds(1)
        }

        await #expect(
            throws: RetryExhaustedError(reason: .elapsedLimitReached, attempts: 1, elapsed: .seconds(3)),
        ) {
            try await withRetry(
                elapsed: .max(.seconds(2)),
                backoff: backoff,
                clock: clock,
            ) { () -> RetryResult<String> in
                .retry
            }
        }
        #expect(clock.timeline.sleepDurations.isEmpty)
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

    @Test(arguments: [RetryDecision.stop, .retry, .retryWith(.none)])
    func cancellationInsideAsyncDecisionPropagates(_ decision: RetryDecision) async throws {
        let clock = TestClock()
        let task = Task {
            try await withRetry(
                attempts: .max(2),
                decision: { _, _ in
                    try? await clock.sleep(for: .seconds(1))
                    return decision
                },
            ) {
                throw SampleError.transient
            }
        }
        try await clock.waitForSleepCount(1)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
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
                    return .retry
                },
            ) {
                operationCalls += 1
                throw CancellationError()
            }
        }
        #expect(operationCalls == 1)
        #expect(decisionCalls == 0)

        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await withRetry(attempts: .max(3)) {
                operationCalls += 1
                return "should not run"
            }
        }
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

    // MARK: - RetryResult (Polling)

    @Test
    func decisionWithoutExplicitBackoffInfersThePolledValue() async throws {
        var attempts = 0
        // Leave the result type inferred to catch selection of the plain R overload.
        let token = try await withRetry(decision: { _, _ in .retry }) { () async throws -> RetryResult<Token> in
            attempts += 1
            switch attempts {
            case 1: return .retry
            case 2: throw SampleError.transient
            default: return .done(Token(value: 42))
            }
        }
        #expect(attempts == 3)
        #expect(token.value == 42)
    }

    @Test
    func pollingAndErrorPredicateShareTheDefaultBackoff() async throws {
        let clock = AutoAdvancingRetryClock()
        var starts: [Duration] = []
        let token = try await withRetry(
            attempts: .max(4),
            backoff: .constant(.seconds(2)),
            clock: clock,
            shouldRetry: { _, _ in true },
        ) { () async throws -> RetryResult<Token> in
            starts.append(clock.now.offset)
            switch starts.count {
            case 1: return .retryWith(.none)
            case 2: throw SampleError.transient
            case 3: return .retry
            default: return .done(Token(value: 42))
            }
        }
        #expect(token.value == 42)
        #expect(starts == [.zero, .zero, .seconds(2), .seconds(4)])
    }

    @Test
    func retryResultPollsUntilDoneWithoutThrowingFakeErrors() async throws {
        let clock = TestClock()

        let task = Task {
            var attempts = 0
            return try await withRetry(
                attempts: .unlimited,
                backoff: .constant(.seconds(1)),
                clock: clock,
            ) { () async throws -> RetryResult<String> in
                attempts += 1
                return attempts < 3 ? .retry : .done("ready")
            }
        }

        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(1))

        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(1))

        let value = try await task.value
        #expect(value == "ready")
        #expect(clock.sleepDurations == [.seconds(1), .seconds(1)])
    }

    @Test
    func retryResultSupportsPerStepBackoffOverrideAndTransientErrors() async throws {
        let clock = TestClock()

        let task = Task {
            var attempts = 0
            return try await withRetry(
                attempts: .unlimited,
                elapsed: .max(.seconds(10)),
                backoff: .constant(.seconds(1)),
                clock: clock,
                decision: { error, _ in
                    if let sample = error as? SampleError, sample == .transient {
                        return .retry(after: .seconds(2))
                    }
                    return .stop
                },
            ) { () async throws -> RetryResult<String> in
                attempts += 1
                switch attempts {
                case 1: return .retry(after: .seconds(3))
                case 2: throw SampleError.transient
                default: return .done("extracted")
                }
            }
        }

        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(3))

        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(2))

        let payload = try await task.value
        #expect(payload == "extracted")
        #expect(clock.sleepDurations == [.seconds(3), .seconds(2)])
    }

    @Test
    func retryResultThrowsRetryExhaustedErrorOnAttemptAndElapsedLimits() async throws {
        var attempts = 0
        await #expect(
            throws: RetryExhaustedError(reason: .attemptsExhausted, attempts: 2, elapsed: .zero),
        ) {
            _ = try await withRetry(
                attempts: .max(2),
                backoff: .none,
                clock: TestClock(),
            ) { () async throws -> RetryResult<String> in
                attempts += 1
                return .retry
            }
        }
        #expect(attempts == 2)

        let clock = TestClock()
        let task = Task {
            try await withRetry(
                attempts: .unlimited,
                elapsed: .max(.seconds(2)),
                backoff: .constant(.seconds(1)),
                clock: clock,
            ) { () async throws -> RetryResult<String> in
                .retry
            }
        }

        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(1))

        await #expect(
            throws: RetryExhaustedError(reason: .elapsedLimitReached, attempts: 2, elapsed: .seconds(1)),
        ) {
            _ = try await task.value
        }
    }

    @Test
    func retryResultStopsBeforeNextAttemptWhenSleepWakesLate() async throws {
        let clock = TestClock()

        let task = Task {
            try await withRetry(
                attempts: .unlimited,
                elapsed: .max(.seconds(2)),
                backoff: .constant(.seconds(1)),
                clock: clock,
            ) { () async throws -> RetryResult<String> in
                .retry
            }
        }

        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(3))

        await #expect(
            throws: RetryExhaustedError(reason: .elapsedLimitReached, attempts: 1, elapsed: .seconds(3)),
        ) {
            _ = try await task.value
        }
    }

    @Test
    @MainActor
    func retryResultInheritsMainActorIsolationForNonSendableValues() async throws {
        var attempts = 0
        let box = try await withRetry(attempts: .max(3)) { () async throws -> RetryResult<NonSendableBox> in
            MainActor.assertIsolated()
            attempts += 1
            return attempts < 2 ? .retry : .done(NonSendableBox(99))
        }

        #expect(box.value == 99)
        #expect(attempts == 2)
    }
}
