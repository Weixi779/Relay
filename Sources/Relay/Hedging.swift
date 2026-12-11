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
    case launchNext(generation: Int)
    case timerFailed(generation: Int, error: any Error)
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
/// - Important: Only use `withHedging` for **idempotent** operations, because multiple attempts
///   may execute concurrently.
///
/// - Parameters:
///   - maxAttempts: Maximum number of total attempts, including the initial attempt. Must be > 0.
///   - delay: Backoff plan computing the stagger delay before launching each subsequent hedge.
///   - clock: Clock used to schedule hedge delays.
///   - operation: Concurrent idempotent async operation to hedge.
/// - Returns: The result of the first attempt to succeed.
/// - Throws: `CancellationError` if the parent task is cancelled or an attempt reports cancellation,
///   the last error if every attempt fails, or an error from the current hedge timer.
public func withHedging<R: Sendable, C: Clock<Duration>>(
    maxAttempts: Int = 2,
    delay: Backoff = .constant(.milliseconds(100)),
    clock: C = ContinuousClock(),
    operation: @Sendable @escaping () async throws -> R,
) async throws -> R {
    precondition(maxAttempts > 0, "maxAttempts must be > 0")
    try Task.checkCancellation()

    let start = clock.now

    let outcome: Result<R, any Error> = await withTaskGroup(of: HedgeEvent<R>.self) { group in
        var startedAttempts = 0
        var inFlightAttempts = 0
        var timerGeneration = 0

        func launchAttempt(in group: inout TaskGroup<HedgeEvent<R>>) -> Bool {
            let added = group.addTaskUnlessCancelled {
                do {
                    try Task.checkCancellation()
                    return .success(try await operation())
                } catch {
                    return .failure(error)
                }
            }
            if added {
                startedAttempts += 1
                inFlightAttempts += 1
            }
            return added
        }

        func scheduleNextHedgeIfNeeded(in group: inout TaskGroup<HedgeEvent<R>>) {
            while startedAttempts < maxAttempts, !Task.isCancelled {
                let context = AttemptContext(
                    attemptIndex: startedAttempts - 1,
                    elapsed: start.duration(to: clock.now),
                )
                let wait = delay.duration(for: context)
                if wait == .zero {
                    guard launchAttempt(in: &group) else { return }
                    continue
                }

                timerGeneration += 1
                let expectedGeneration = timerGeneration
                let deadline = clock.now.advanced(by: wait)
                _ = group.addTaskUnlessCancelled {
                    do {
                        try Task.checkCancellation()
                        try await clock.sleep(until: deadline, tolerance: nil)
                        return .launchNext(generation: expectedGeneration)
                    } catch {
                        return .timerFailed(generation: expectedGeneration, error: error)
                    }
                }
                return
            }
        }

        defer {
            group.cancelAll()
        }

        guard launchAttempt(in: &group) else { return .failure(CancellationError()) }
        scheduleNextHedgeIfNeeded(in: &group)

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

                // Invalidate any pending delay timer and launch the next attempt immediately.
                timerGeneration += 1
                guard launchAttempt(in: &group) else { return .failure(CancellationError()) }
                scheduleNextHedgeIfNeeded(in: &group)

            case .launchNext(let generation):
                guard generation == timerGeneration, startedAttempts < maxAttempts else {
                    continue
                }
                guard launchAttempt(in: &group) else { return .failure(CancellationError()) }
                scheduleNextHedgeIfNeeded(in: &group)

            case .timerFailed(let generation, let error):
                guard generation == timerGeneration else { continue }
                return .failure(error)
            }
        }

        return .failure(CancellationError())
    }

    try Task.checkCancellation()
    return try outcome.get()
}
