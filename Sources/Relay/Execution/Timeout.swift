//
//  Timeout.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Error thrown when an operation fails to complete within its allowed timeout duration.
public struct TimeoutError: Error, Equatable, Hashable, Sendable {
    /// The timeout duration that elapsed.
    public let duration: Duration

    public init(duration: Duration) {
        self.duration = duration
    }
}

private enum TimeoutRaceResult<R: Sendable>: Sendable {
    case completed(R)
    case timedOut
}

/// Run an async operation with a structured timeout, cancelling the operation if the deadline elapses.
///
/// One child task runs the operation, preserving the closure's actor isolation.
/// The closure can transfer non-`Sendable` captures to that child. The result
/// must be `Sendable` to cross the task group boundary.
///
/// Cancellation semantics:
/// - If the parent task is already cancelled or cancelled externally while running, `CancellationError`
///   takes precedence over `TimeoutError`.
/// - When the timeout elapses, `operation` is cancelled and awaited before `TimeoutError` is thrown
///   (structured concurrency guarantees no orphaned child task outlives `withTimeout`).
/// - An operation that completes at or after the deadline has timed out even if the timer wakes late.
/// - A `duration` of `.zero` fails immediately with `TimeoutError(duration: .zero)` unless already cancelled.
///
/// - Parameters:
///   - duration: Maximum duration to wait for `operation` to complete. Must be non-negative.
///   - clock: Clock used to schedule the timeout timer.
///   - operation: Concurrent async operation to race against the timeout.
/// - Returns: The result produced by `operation` before the timeout elapsed.
/// - Throws: `CancellationError` on external cancellation or when the operation reports cancellation,
///   `TimeoutError` when the timeout elapses, or an error thrown by the clock or by `operation`
///   before the deadline.
public nonisolated(nonsending) func withTimeout<R: Sendable, C: Clock<Duration>>(
    after duration: Duration,
    clock: C = ContinuousClock(),
    @_inheritActorContext operation: sending @escaping @isolated(any) () async throws -> R,
) async throws -> R {
    precondition(duration >= .zero, "timeout duration must be >= 0")
    try Task.checkCancellation()

    if duration == .zero {
        throw TimeoutError(duration: .zero)
    }

    let deadline = clock.now.advanced(by: duration)
    var pending = Disconnected(Optional(operation))
    let result: TimeoutRaceResult<R>
    do {
        result = try await withThrowingTaskGroup(of: TimeoutRaceResult<R>.self) { group in
            // Only the operation child receives the closure. The timer never needs it.
            guard let operation = pending.exchange(nil) else {
                preconditionFailure("The task group body must run only once.")
            }
            group.addTask {
                try Task.checkCancellation()
                guard clock.now < deadline else { return .timedOut }

                do {
                    let value = try await operation()
                    return clock.now < deadline ? .completed(value) : .timedOut
                } catch {
                    if error is CancellationError || clock.now < deadline {
                        throw error
                    }
                    return .timedOut
                }
            }

            group.addTask {
                try Task.checkCancellation()
                try await clock.sleep(until: deadline, tolerance: nil)
                return .timedOut
            }

            defer {
                group.cancelAll()
            }

            guard let first = try await group.next() else {
                throw CancellationError()
            }
            return first
        }
    } catch {
        try Task.checkCancellation()
        throw error
    }

    try Task.checkCancellation()

    switch result {
    case .completed(let value):
        return value

    case .timedOut:
        throw TimeoutError(duration: duration)
    }
}
