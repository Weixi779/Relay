//
//  PollTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
import Relay
import RelayTesting

private enum JobStatus: Equatable, Sendable {
    case pending
    case done(String)
}

private enum PollSampleError: Error, Equatable {
    case transient
    case fatal
}

private final class NonSendablePayload {
    let text: String
    init(_ text: String) { self.text = text }
}

@Suite
struct PollTests {
    @Test
    func simpleUntilPollingSucceedsWithoutThrowingFakeErrors() async throws {
        let clock = TestClock()

        let task = Task {
            var attempts = 0
            return try await withPolling(
                backoff: .constant(.seconds(1)),
                clock: clock,
                until: { $0 == .done("ready") },
            ) {
                attempts += 1
                return attempts < 3 ? JobStatus.pending : JobStatus.done("ready")
            }
        }

        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(1))

        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(1))

        let status = try await task.value
        #expect(status == .done("ready"))
        #expect(clock.sleepDurations == [.seconds(1), .seconds(1)])
    }

    @Test
    func decisionCanTransformProbeIntoOutputAndTolerateTransientErrors() async throws {
        let clock = TestClock()

        let task = Task {
            var attempts = 0
            return try await withPolling(
                elapsed: .max(.seconds(10)),
                clock: clock,
                decision: { (result: Result<JobStatus, any Error>, _) -> PollDecision<String> in
                    switch result {
                    case .success(.done(let payload)):
                        return .finish(payload)
                    case .success(.pending):
                        return .continue(after: .seconds(1))
                    case .failure(PollSampleError.transient):
                        return .continue(after: .seconds(2))
                    case .failure(let error):
                        return .fail(error)
                    }
                },
            ) {
                attempts += 1
                switch attempts {
                case 1: return JobStatus.pending
                case 2: throw PollSampleError.transient
                default: return JobStatus.done("extracted")
                }
            }
        }

        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(1))

        try await clock.waitForSleepCount(2)
        clock.advance(by: .seconds(2))

        let payload = try await task.value
        #expect(payload == "extracted")
        #expect(clock.sleepDurations == [.seconds(1), .seconds(2)])
    }

    @Test
    func pollStopsOnDecisionFail() async {
        var attempts = 0
        await #expect(throws: PollSampleError.fatal) {
            try await withPolling(
                decision: { (result: Result<JobStatus, any Error>, _) -> PollDecision<String> in
                    switch result {
                    case .success(.done(let value)): return .finish(value)
                    case .success(.pending): return .continue(after: .zero)
                    case .failure(let error): return .fail(error)
                    }
                },
            ) {
                attempts += 1
                throw PollSampleError.fatal
            }
        }
        #expect(attempts == 1)
    }

    @Test
    func pollThrowsPollExhaustedErrorOnAttemptLimit() async {
        var attempts = 0
        await #expect(
            throws: PollExhaustedError(reason: .attemptsExhausted, attempts: 2, elapsed: .zero),
        ) {
            try await withPolling(
                attempts: .max(2),
                backoff: .none,
                clock: TestClock(),
                until: { $0 == .done("never") },
            ) {
                attempts += 1
                return JobStatus.pending
            }
        }
        #expect(attempts == 2)
    }

    @Test
    func pollThrowsPollExhaustedErrorOnElapsedLimit() async throws {
        let clock = TestClock()

        let task = Task {
            try await withPolling(
                elapsed: .max(.seconds(2)),
                backoff: .constant(.seconds(1)),
                clock: clock,
                until: { $0 == .done("never") },
            ) {
                JobStatus.pending
            }
        }

        // First attempt at 0s sleeps 1s (0 + 1 < 2). Second attempt at 1s would reach 2s (1 + 1 >= 2) -> exhausted.
        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(1))

        await #expect(
            throws: PollExhaustedError(reason: .elapsedLimitReached, attempts: 2, elapsed: .seconds(1)),
        ) {
            _ = try await task.value
        }
    }

    @Test
    func pollElapsedLimitExceededDuringAsyncDecisionPreventsNextAttempt() async {
        let clock = TestClock()
        var attempts = 0

        await #expect(
            throws: PollExhaustedError(reason: .elapsedLimitReached, attempts: 1, elapsed: .seconds(2)),
        ) {
            _ = try await withPolling(
                elapsed: .max(.seconds(1)),
                clock: clock,
                decision: { (_: Result<JobStatus, any Error>, _) -> PollDecision<String> in
                    clock.advance(by: .seconds(2))
                    return .continue(backoff: .none)
                },
            ) {
                attempts += 1
                return JobStatus.pending
            }
        }
        #expect(attempts == 1)
    }

    @Test
    func pollElapsedLimitExceededWhenSleepWakesLatePreventsNextAttempt() async throws {
        let clock = TestClock()

        let task = Task {
            try await withPolling(
                elapsed: .max(.seconds(2)),
                backoff: .constant(.seconds(1)),
                clock: clock,
                until: { $0 == .done("never") },
            ) {
                JobStatus.pending
            }
        }

        try await clock.waitForSleepCount(1)
        clock.advance(by: .seconds(3))

        await #expect(
            throws: PollExhaustedError(reason: .elapsedLimitReached, attempts: 1, elapsed: .seconds(3)),
        ) {
            _ = try await task.value
        }
    }

    @Test
    func pollCancellationInsideUntilPropagatesInsteadOfReturningValue() async throws {
        let clock = TestClock()
        let task = Task {
            try await withPolling(
                until: { _ in
                    _ = try? await clock.sleep(for: .seconds(1))
                    return true
                },
            ) {
                JobStatus.done("should-not-return")
            }
        }
        try await clock.waitForSleepCount(1)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test
    func pollCancellationPropagatesDuringSleep() async throws {
        let clock = TestClock()

        let task = Task {
            try await withPolling(
                backoff: .constant(.seconds(10)),
                clock: clock,
                until: { _ in false },
            ) {
                JobStatus.pending
            }
        }

        try await clock.waitForSleepCount(1)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(clock.pendingSleepCount == 0)
    }

    @Test
    @MainActor
    func inheritsMainActorIsolationForNonSendableOutput() async throws {
        var attempts = 0
        let payload: NonSendablePayload = try await withPolling(
            decision: { (result: Result<JobStatus, any Error>, _) in
                MainActor.assertIsolated()
                switch result {
                case .success(.done(let text)):
                    return .finish(NonSendablePayload(text))
                case .success(.pending):
                    return .continue(after: .zero)
                case .failure(let error):
                    return .fail(error)
                }
            },
        ) {
            MainActor.assertIsolated()
            attempts += 1
            return attempts < 2 ? JobStatus.pending : JobStatus.done("main-actor-ok")
        }

        #expect(payload.text == "main-actor-ok")
        #expect(attempts == 2)
    }
}
