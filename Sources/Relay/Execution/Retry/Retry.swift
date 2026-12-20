//
//  Retry.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Decision returned by a retry policy after an attempt throws an error.
public enum RetryDecision: Sendable {
    /// Retry after computing a delay from the given backoff plan.
    case retry(backoff: Backoff)
    /// Stop retrying immediately and rethrow the error.
    case stop

    /// Convenience factory for retrying after a fixed duration.
    public static func retry(after delay: Duration) -> RetryDecision {
        .retry(backoff: .constant(delay))
    }
}

/// Result returned by an attempt that distinguishes completion from a non-error retryable state.
///
/// Use `RetryResult` when polling or waiting for a value to converge without throwing fake errors.
public enum RetryResult<Value> {
    /// The operation completed with its final value.
    case done(Value)
    /// The operation reached a normal intermediate state and should be retried.
    /// Pass a `Backoff` to override the session's default backoff for this step, or `nil` to use the default.
    case retry(backoff: Backoff?)

    /// Retry using the session's default backoff.
    public static var retry: RetryResult<Value> {
        .retry(backoff: nil)
    }

    /// Retry after a fixed delay, overriding the session's default backoff for this step.
    public static func retry(after delay: Duration) -> RetryResult<Value> {
        .retry(backoff: .constant(delay))
    }
}

extension RetryResult: Sendable where Value: Sendable {}

/// Error thrown when `withRetry` exhausts its attempt or elapsed-time budget after an attempt
/// returned `RetryResult.retry` (so there is no underlying operation error to rethrow).
public struct RetryExhaustedError: Error, Equatable, Hashable, Sendable {
    public enum Reason: Equatable, Hashable, Sendable {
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

/// Execute an async operation that returns `RetryResult<R>`, supporting both value-based polling
/// and error-based retry in a single structured loop while inheriting the caller's actor isolation.
///
/// Cancellation is never swallowed or retried: if the current task is cancelled or `operation`
/// throws `CancellationError`, it propagates immediately.
///
/// - Parameters:
///   - attempts: Maximum number of total attempts, including the initial attempt.
///   - elapsed: Budget for starting further attempts. An in-progress attempt can succeed after this budget expires.
///   - backoff: Default backoff plan used when `operation` returns `.retry` without an override.
///   - clock: Clock used to measure elapsed time and sleep between attempts.
///   - decision: Called on failure only while both the attempt and elapsed-time budgets allow another attempt.
///   - operation: Async operation returning `.done(value)` to finish or `.retry` to continue.
/// - Returns: The final value extracted from `.done(value)`.
/// - Throws: `CancellationError` if cancelled, `RetryExhaustedError` when limits are reached after
///   `.retry`, or the last error thrown by `operation` when stopped or exhausted on failure.
public nonisolated(nonsending) func withRetry<R, C: Clock<Duration>>(
    attempts: AttemptLimit = .max(3),
    elapsed: ElapsedLimit = .unlimited,
    backoff: Backoff = .none,
    clock: C = ContinuousClock(),
    decision: (any Error, Attempt) async -> RetryDecision,
    operation: () async throws -> RetryResult<R>,
) async throws -> R {
    attempts.validate()
    elapsed.validate()

    let start = clock.now
    var attemptIndex = 0

    while true {
        try Task.checkCancellation()

        let attemptResult: Result<RetryResult<R>, any Error>
        do {
            attemptResult = .success(try await operation())
        } catch {
            if error is CancellationError {
                throw error
            }
            try Task.checkCancellation()
            attemptResult = .failure(error)
        }

        try Task.checkCancellation()

        let nextBackoff: Backoff
        let attempt: Attempt
        let underlyingError: (any Error)?

        switch attemptResult {
        case .success(.done(let value)):
            return value

        case .success(.retry(let overrideBackoff)):
            guard attempts.allowsNextAttempt(afterAttemptAt: attemptIndex) else {
                throw RetryExhaustedError(
                    reason: .attemptsExhausted,
                    attempts: attemptIndex + 1,
                    elapsed: start.duration(to: clock.now),
                )
            }
            nextBackoff = overrideBackoff ?? backoff
            attempt = Attempt(
                index: attemptIndex,
                elapsed: start.duration(to: clock.now),
            )
            underlyingError = nil

        case .failure(let error):
            guard attempts.allowsNextAttempt(afterAttemptAt: attemptIndex) else { throw error }
            let currentElapsed = start.duration(to: clock.now)
            if elapsed.isReached(by: currentElapsed) {
                throw error
            }

            attempt = Attempt(
                index: attemptIndex,
                elapsed: currentElapsed,
            )

            let decisionResult = await decision(error, attempt)
            try Task.checkCancellation()

            switch decisionResult {
            case .stop:
                throw error
            case .retry(let errorBackoff):
                nextBackoff = errorBackoff
                underlyingError = error
            }
        }

        let elapsedBeforeBackoff = start.duration(to: clock.now)
        guard !elapsed.isReached(by: elapsedBeforeBackoff) else {
            throw underlyingError ?? RetryExhaustedError(
                reason: .elapsedLimitReached,
                attempts: attemptIndex + 1,
                elapsed: elapsedBeforeBackoff,
            )
        }

        let delay = nextBackoff.duration(for: attempt)
        try Task.checkCancellation()

        let sleepStart = clock.now
        let elapsedBeforeSleep = start.duration(to: sleepStart)
        guard elapsed.allowsSleep(elapsed: elapsedBeforeSleep, delay: delay) else {
            throw underlyingError ?? RetryExhaustedError(
                reason: .elapsedLimitReached,
                attempts: attemptIndex + 1,
                elapsed: elapsedBeforeSleep,
            )
        }

        if delay > .zero {
            try await clock.sleep(until: sleepStart.advanced(by: delay), tolerance: nil)
        }
        try Task.checkCancellation()

        let elapsedAfterSleep = start.duration(to: clock.now)
        guard !elapsed.isReached(by: elapsedAfterSleep) else {
            throw underlyingError ?? RetryExhaustedError(
                reason: .elapsedLimitReached,
                attempts: attemptIndex + 1,
                elapsed: elapsedAfterSleep,
            )
        }

        attemptIndex += 1
    }
}

/// Convenience overload for `RetryResult`-based polling/retry flows with a default backoff and error predicate.
/// A failure that exhausts either budget is rethrown without calling `shouldRetry`.
public nonisolated(nonsending) func withRetry<R, C: Clock<Duration>>(
    attempts: AttemptLimit = .max(3),
    elapsed: ElapsedLimit = .unlimited,
    backoff: Backoff = .none,
    clock: C = ContinuousClock(),
    shouldRetry: (any Error, Attempt) async -> Bool = { _, _ in true },
    operation: () async throws -> RetryResult<R>,
) async throws -> R {
    try await withRetry(
        attempts: attempts,
        elapsed: elapsed,
        backoff: backoff,
        clock: clock,
        decision: { error, attempt in
            await shouldRetry(error, attempt) ? .retry(backoff: backoff) : .stop
        },
        operation: operation,
    )
}

/// Execute an async operation with error-based retry logic, inheriting the caller's actor isolation.
/// A failure that exhausts either budget is rethrown without calling `decision`.
public nonisolated(nonsending) func withRetry<R, C: Clock<Duration>>(
    attempts: AttemptLimit = .max(3),
    elapsed: ElapsedLimit = .unlimited,
    clock: C = ContinuousClock(),
    decision: (any Error, Attempt) async -> RetryDecision,
    operation: () async throws -> R,
) async throws -> R {
    try await withRetry(
        attempts: attempts,
        elapsed: elapsed,
        backoff: .none,
        clock: clock,
        decision: decision,
        operation: { .done(try await operation()) },
    )
}

/// Convenience overload for error-based retry flows with a fixed backoff plan and predicate.
/// A failure that exhausts either budget is rethrown without calling `shouldRetry`.
public nonisolated(nonsending) func withRetry<R, C: Clock<Duration>>(
    attempts: AttemptLimit = .max(3),
    elapsed: ElapsedLimit = .unlimited,
    backoff: Backoff = .none,
    clock: C = ContinuousClock(),
    shouldRetry: (any Error, Attempt) async -> Bool = { _, _ in true },
    operation: () async throws -> R,
) async throws -> R {
    try await withRetry(
        attempts: attempts,
        elapsed: elapsed,
        clock: clock,
        decision: { error, attempt in
            await shouldRetry(error, attempt) ? .retry(backoff: backoff) : .stop
        },
        operation: operation,
    )
}
