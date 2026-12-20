//
//  Hedging.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

private enum HedgeEvent<R: Sendable>: Sendable {
    case success(R)
    case failure(any Error)
    case timer(nextIndex: Int, result: Result<Void, any Error>)
}

/// Run the same idempotent operation in overlapping attempts, keeping the first success.
///
/// Each attempt preserves the closure's actor isolation. Use the overload that takes
/// an `Attempt` to select a different replica for each request.
public nonisolated(nonsending) func withHedging<R: Sendable, C: Clock<Duration>>(
    maxAttempts: Int = 2,
    delay: Backoff = .constant(.milliseconds(100)),
    clock: C = ContinuousClock(),
    @_inheritActorContext operation: @Sendable @escaping @isolated(any) () async throws -> R,
) async throws -> R {
    try await withHedging(maxAttempts: maxAttempts, delay: delay, clock: clock) { _ in
        try await operation()
    }
}

/// Execute an idempotent async operation with hedged (staggered concurrent) backup attempts
/// to reduce tail latency.
///
/// The first attempt starts immediately. If it does not succeed before the delay computed by
/// `delay` elapses, a concurrent backup attempt is launched without cancelling the in-flight
/// attempt, up to `maxAttempts` total attempts. As soon as any attempt succeeds, all remaining
/// attempts and timers are cancelled and awaited before returning.
///
/// If all currently running attempts fail while additional attempts remain, the next attempt
/// launches immediately without waiting for the pending hedge delay.
///
/// Each attempt preserves the closure's actor isolation. The group assigns a zero-based
/// index and samples elapsed time before adding each child. Children may run in a
/// different order. The delay before the next attempt uses the same snapshot.
///
/// - Important: Only use `withHedging` for **idempotent** operations, because multiple attempts
///   may execute concurrently.
///
/// - Parameters:
///   - maxAttempts: Maximum number of total attempts, including the initial attempt. Must be > 0.
///   - delay: Backoff plan computing the stagger delay before launching each subsequent hedge.
///   - clock: Clock used to schedule hedge delays.
///   - operation: The operation to run with each attempt's index and elapsed time.
/// - Returns: The result of the first attempt to succeed.
/// - Throws: `CancellationError` if the parent task is cancelled or an attempt reports cancellation,
///   the last error if every attempt fails, or an error from the current hedge timer.
public nonisolated(nonsending) func withHedging<R: Sendable, C: Clock<Duration>>(
    maxAttempts: Int = 2,
    delay: Backoff = .constant(.milliseconds(100)),
    clock: C = ContinuousClock(),
    @_inheritActorContext operation: @Sendable @escaping @isolated(any) (Attempt) async throws -> R,
) async throws -> R {
    precondition(maxAttempts > 0, "maxAttempts must be > 0")
    try Task.checkCancellation()

    let start = clock.now
    let outcome: Result<R, any Error> = await withTaskGroup(of: HedgeEvent<R>.self) { group in
        var startedAttempts = 0
        var inFlightAttempts = 0

        func launchAttempts(in group: inout TaskGroup<HedgeEvent<R>>) {
            while startedAttempts < maxAttempts, !Task.isCancelled {
                let attempt = Attempt(index: startedAttempts, elapsed: start.duration(to: clock.now))
                let added = group.addTaskUnlessCancelled {
                    do {
                        try Task.checkCancellation()
                        return .success(try await operation(attempt))
                    } catch {
                        return .failure(error)
                    }
                }
                guard added else { return }
                startedAttempts += 1
                inFlightAttempts += 1

                guard startedAttempts < maxAttempts, !Task.isCancelled else { return }
                let wait = delay.duration(for: attempt)
                if wait == .zero { continue }

                // An early failure can launch this index before the timer fires.
                let nextIndex = startedAttempts
                let deadline = clock.now.advanced(by: wait)
                _ = group.addTaskUnlessCancelled {
                    do {
                        try Task.checkCancellation()
                        try await clock.sleep(until: deadline, tolerance: nil)
                        return .timer(nextIndex: nextIndex, result: .success(()))
                    } catch {
                        return .timer(nextIndex: nextIndex, result: .failure(error))
                    }
                }
                return
            }
        }

        defer {
            group.cancelAll()
        }

        launchAttempts(in: &group)
        while let event = await group.next() {
            if Task.isCancelled {
                return .failure(CancellationError())
            }

            switch event {
            case .success(let value):
                return .success(value)

            case .failure(let error):
                if error is CancellationError {
                    return .failure(error)
                }

                inFlightAttempts -= 1
                guard inFlightAttempts == 0 else { continue }
                guard startedAttempts < maxAttempts else { return .failure(error) }

            case .timer(let nextIndex, let result):
                guard nextIndex == startedAttempts else { continue }
                if case .failure(let error) = result { return .failure(error) }
            }

            launchAttempts(in: &group)
        }

        return .failure(CancellationError())
    }

    try Task.checkCancellation()
    return try outcome.get()
}
