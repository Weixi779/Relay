//
//  Poll.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Decision returned by a polling policy for a probe result.
public enum PollDecision<Output> {
    /// Stop polling and return the final output value.
    case finish(Output)
    /// Continue polling after delaying according to the given backoff plan.
    case `continue`(backoff: Backoff)
    /// Stop polling immediately and throw the given error.
    case fail(any Error)

    /// Convenience factory for continuing after a fixed delay.
    public static func `continue`(after delay: Duration) -> PollDecision<Output> {
        .continue(backoff: .constant(delay))
    }
}

extension PollDecision: Sendable where Output: Sendable {}

/// Error thrown when polling exhausts its attempt or elapsed-time limit without finishing.
public struct PollExhaustedError: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case attemptsExhausted
        case elapsedLimitReached
    }

    public let reason: Reason
    public let attempts: Int
    public let elapsed: Duration

    public init(reason: Reason, attempts: Int, elapsed: Duration) {
        self.reason = reason
        self.attempts = attempts
        self.elapsed = elapsed
    }
}

/// Poll an async operation until `decision` finishes, fails, or limits are reached.
///
/// Unlike `withRetry`, polling treats intermediate values as normal data rather than errors:
/// `decision` receives `Result<Probe, any Error>` and may transform the completed probe into
/// `Output` via `.finish(output)`.
///
/// Cancellation is never swallowed: if the task is cancelled or `operation` throws
/// `CancellationError`, it propagates immediately.
public nonisolated(nonsending) func withPolling<Probe, Output, C: Clock<Duration>>(
    attempts: AttemptLimit = .unlimited,
    elapsed: ElapsedLimit = .unlimited,
    clock: C = ContinuousClock(),
    decision: (Result<Probe, any Error>, AttemptContext) async -> PollDecision<Output>,
    operation: () async throws -> Probe,
) async throws -> Output {
    attempts.validate()
    elapsed.validate()

    let start = clock.now
    var attemptIndex = 0

    while true {
        try Task.checkCancellation()

        let result: Result<Probe, any Error>
        do {
            result = .success(try await operation())
        } catch {
            if error is CancellationError {
                throw error
            }
            try Task.checkCancellation()
            result = .failure(error)
        }

        try Task.checkCancellation()

        let currentElapsed = start.duration(to: clock.now)
        let context = AttemptContext(
            attemptIndex: attemptIndex,
            elapsed: currentElapsed,
        )

        let decisionResult = await decision(result, context)
        try Task.checkCancellation()

        switch decisionResult {
        case .finish(let output):
            return output

        case .fail(let error):
            throw error

        case .continue(let backoff):
            guard attempts.allowsNextAttempt(afterAttemptAt: attemptIndex) else {
                throw PollExhaustedError(
                    reason: .attemptsExhausted,
                    attempts: attemptIndex + 1,
                    elapsed: start.duration(to: clock.now),
                )
            }

            let elapsedAfterDecision = start.duration(to: clock.now)
            guard !elapsed.isReached(by: elapsedAfterDecision) else {
                throw PollExhaustedError(
                    reason: .elapsedLimitReached,
                    attempts: attemptIndex + 1,
                    elapsed: elapsedAfterDecision,
                )
            }

            let delay = backoff.duration(for: context)
            guard elapsed.allowsSleep(elapsed: elapsedAfterDecision, delay: delay) else {
                throw PollExhaustedError(
                    reason: .elapsedLimitReached,
                    attempts: attemptIndex + 1,
                    elapsed: elapsedAfterDecision,
                )
            }

            try Task.checkCancellation()
            if delay > .zero {
                try await clock.sleep(for: delay)
            }
            try Task.checkCancellation()

            let elapsedAfterSleep = start.duration(to: clock.now)
            guard !elapsed.isReached(by: elapsedAfterSleep) else {
                throw PollExhaustedError(
                    reason: .elapsedLimitReached,
                    attempts: attemptIndex + 1,
                    elapsed: elapsedAfterSleep,
                )
            }

            attemptIndex += 1
        }
    }
}

/// Convenience overload for polling until a value satisfies `isComplete`.
///
/// Errors thrown by `operation` stop polling immediately and are rethrown.
public nonisolated(nonsending) func withPolling<Value, C: Clock<Duration>>(
    attempts: AttemptLimit = .unlimited,
    elapsed: ElapsedLimit = .unlimited,
    backoff: Backoff = .constant(.seconds(1)),
    clock: C = ContinuousClock(),
    until isComplete: (Value) async -> Bool,
    operation: () async throws -> Value,
) async throws -> Value {
    try await withPolling(
        attempts: attempts,
        elapsed: elapsed,
        clock: clock,
        decision: { result, _ in
            switch result {
            case .success(let value):
                return await isComplete(value) ? .finish(value) : .continue(backoff: backoff)
            case .failure(let error):
                return .fail(error)
            }
        },
        operation: operation,
    )
}
