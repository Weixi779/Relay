//
//  Retry.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Decision returned by a retry policy after an attempt throws an error.
public enum RetryDecision: Sendable {
    /// Stop retrying immediately and rethrow the error.
    case stop
    /// Retry using the session's default backoff.
    case retry
    /// Override the backoff for this retry only. Use `.retryWith(.none)` to retry immediately.
    case retryWith(Backoff)

    /// Retry after a fixed delay for this step only.
    public static func retry(after delay: Duration) -> Self {
        .retryWith(.constant(delay))
    }
}

/// Result returned by an attempt that distinguishes completion from a non-error retryable state.
///
/// Use `RetryResult` when polling or waiting for a value to converge without throwing fake errors.
public enum RetryResult<Value: ~Copyable>: ~Copyable {
    /// Finish and transfer the value to the caller.
    case done(Value)
    /// Retry using the session's default backoff.
    case retry
    /// Override the backoff for this retry only. Use `.retryWith(.none)` to retry immediately.
    case retryWith(Backoff)

    /// Retry after a fixed delay for this step only.
    public static func retry(after delay: Duration) -> Self {
        .retryWith(.constant(delay))
    }
}

extension RetryResult: Copyable where Value: Copyable {}
extension RetryResult: Sendable where Value: Sendable & ~Copyable {}

/// The attempt or elapsed-time budget prevented another poll while the value was still pending.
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
///   - backoff: Default delay strategy when either `operation` or `decision` returns `.retry`.
///   - clock: Clock used to measure elapsed time and sleep between attempts.
///   - decision: Called on failure only while both the attempt and elapsed-time budgets allow another attempt.
///   - operation: Return `.done(value)` to finish. Use `.retry` or `.retryWith(_:)` to continue polling.
/// - Returns: The final value, which can be noncopyable.
/// - Throws: `CancellationError` if cancelled, `RetryExhaustedError` if the value is still pending
///   at exhaustion, or the last operation error when stopped or exhausted on failure.
public nonisolated(nonsending) func withRetry<R: ~Copyable, C: Clock<Duration>>(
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

        switch consume attemptResult {
        case .success(let result):
            switch consume result {
            case .done(let value):
                return value
            case .retry:
                nextBackoff = backoff
            case .retryWith(let override):
                nextBackoff = override
            }

            guard attempts.allowsNextAttempt(afterAttemptAt: attemptIndex) else {
                throw RetryExhaustedError(
                    reason: .attemptsExhausted,
                    attempts: attemptIndex + 1,
                    elapsed: start.duration(to: clock.now),
                )
            }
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
            case .retry:
                nextBackoff = backoff
            case .retryWith(let override):
                nextBackoff = override
            }
            underlyingError = error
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
public nonisolated(nonsending) func withRetry<R: ~Copyable, C: Clock<Duration>>(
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
            await shouldRetry(error, attempt) ? .retry : .stop
        },
        operation: operation,
    )
}

// Keep the parameter lists aligned so Swift prefers the polling overload for RetryResult<R>.

/// Execute an async operation with error-based retry logic, inheriting the caller's actor isolation.
/// Returning `.retry` from `decision` uses `backoff`. A per-retry override applies only once.
/// A failure that exhausts either budget is rethrown without calling `decision`.
public nonisolated(nonsending) func withRetry<R: ~Copyable, C: Clock<Duration>>(
    attempts: AttemptLimit = .max(3),
    elapsed: ElapsedLimit = .unlimited,
    backoff: Backoff = .none,
    clock: C = ContinuousClock(),
    decision: (any Error, Attempt) async -> RetryDecision,
    operation: () async throws -> R,
) async throws -> R {
    try await withRetry(
        attempts: attempts,
        elapsed: elapsed,
        backoff: backoff,
        clock: clock,
        decision: decision,
        operation: { .done(try await operation()) },
    )
}

/// Convenience overload for error-based retry flows with a fixed backoff plan and predicate.
/// A failure that exhausts either budget is rethrown without calling `shouldRetry`.
public nonisolated(nonsending) func withRetry<R: ~Copyable, C: Clock<Duration>>(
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
        backoff: backoff,
        clock: clock,
        decision: { error, attempt in
            await shouldRetry(error, attempt) ? .retry : .stop
        },
        operation: operation,
    )
}
