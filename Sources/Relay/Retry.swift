//
//  Retry.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Decision returned by a retry policy after an attempt fails.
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

/// Execute an async operation with retry logic, inheriting the caller's actor isolation.
///
/// Cancellation is never retried: if the current task is cancelled or `operation` throws
/// `CancellationError`, it propagates immediately without invoking `decision`.
///
/// - Parameters:
///   - attempts: Maximum number of total attempts, including the initial attempt.
///   - elapsed: Maximum total elapsed duration across the retry session.
///   - clock: Clock used to measure elapsed time and sleep between attempts.
///   - decision: Async policy mapping `(any Error, AttemptContext)` to `RetryDecision`.
///   - operation: The async operation to execute.
/// - Returns: The successful result of `operation`.
/// - Throws: `CancellationError` if cancelled, or the last error from `operation` when
///   retries stop or limits are exhausted.
public nonisolated(nonsending) func withRetry<R, C: Clock<Duration>>(
    attempts: AttemptLimit = .max(3),
    elapsed: ElapsedLimit = .unlimited,
    clock: C = ContinuousClock(),
    decision: (any Error, AttemptContext) async -> RetryDecision,
    operation: () async throws -> R,
) async throws -> R {
    attempts.validate()
    elapsed.validate()

    let start = clock.now
    var attemptIndex = 0

    while true {
        try Task.checkCancellation()

        do {
            return try await operation()
        } catch {
            if error is CancellationError {
                throw error
            }
            try Task.checkCancellation()

            let currentElapsed = start.duration(to: clock.now)
            if elapsed.isReached(by: currentElapsed) {
                throw error
            }

            let context = AttemptContext(
                attemptIndex: attemptIndex,
                elapsed: currentElapsed,
            )

            let decisionResult = await decision(error, context)
            try Task.checkCancellation()

            switch decisionResult {
            case .stop:
                throw error

            case .retry(let backoff):
                guard attempts.allowsNextAttempt(afterAttemptAt: attemptIndex) else {
                    throw error
                }

                let elapsedAfterDecision = start.duration(to: clock.now)
                guard !elapsed.isReached(by: elapsedAfterDecision) else {
                    throw error
                }

                let delay = backoff.duration(for: context)
                guard elapsed.allowsSleep(elapsed: elapsedAfterDecision, delay: delay) else {
                    throw error
                }

                try Task.checkCancellation()
                if delay > .zero {
                    try await clock.sleep(for: delay)
                }
                try Task.checkCancellation()

                let elapsedAfterSleep = start.duration(to: clock.now)
                guard !elapsed.isReached(by: elapsedAfterSleep) else {
                    throw error
                }

                attemptIndex += 1
            }
        }
    }
}

/// Convenience overload for common retry flows with a fixed backoff plan and predicate.
public nonisolated(nonsending) func withRetry<R, C: Clock<Duration>>(
    attempts: AttemptLimit = .max(3),
    elapsed: ElapsedLimit = .unlimited,
    backoff: Backoff = .none,
    clock: C = ContinuousClock(),
    shouldRetry: (any Error, AttemptContext) async -> Bool = { _, _ in true },
    operation: () async throws -> R,
) async throws -> R {
    try await withRetry(
        attempts: attempts,
        elapsed: elapsed,
        clock: clock,
        decision: { error, context in
            await shouldRetry(error, context) ? .retry(backoff: backoff) : .stop
        },
        operation: operation,
    )
}
