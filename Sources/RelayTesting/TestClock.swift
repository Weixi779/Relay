//
//  TestClock.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// A deterministic virtual clock for concurrency testing.
///
/// Built with `Synchronization.Mutex` and `CheckedContinuation` so sleeping tasks
/// can be resumed deterministically via `advance(by:)` and cancelled without races.
public final class TestClock: Clock, Sendable {
    public struct Instant: InstantProtocol, Sendable {
        public let offset: Duration

        public init(offset: Duration = .zero) {
            self.offset = offset
        }

        public func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        public func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        public static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct Waiter {
        let id: UInt64
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct SleepCountObserver {
        let id: UInt64
        let targetCount: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Instant
        var nextID: UInt64 = 1
        var activeIDs: Set<UInt64> = []
        var cancelledIDs: Set<UInt64> = []
        var waiters: [UInt64: Waiter] = [:]
        var recordedSleepDurations: [Duration] = []
        var sleepObservers: [UInt64: SleepCountObserver] = [:]

        mutating func allocateID() -> UInt64 {
            let id = nextID
            nextID &+= 1
            activeIDs.insert(id)
            return id
        }
    }

    private let state: Mutex<State>

    public var minimumResolution: Duration { .nanoseconds(1) }

    public var now: Instant {
        state.withLock { $0.now }
    }

    /// All sleep durations requested on this clock (measured relative to `now` at call time).
    public var sleepDurations: [Duration] {
        state.withLock { $0.recordedSleepDurations }
    }

    /// Number of tasks currently suspended in `sleep(until:tolerance:)`.
    public var pendingSleepCount: Int {
        state.withLock { $0.waiters.count }
    }

    public init(now: Instant = Instant()) {
        self.state = Mutex(State(now: now))
    }

    public func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        try Task.checkCancellation()

        let id = state.withLock { state -> UInt64 in
            state.allocateID()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let (immediateResult, countObservers): (Result<Void, any Error>?, [CheckedContinuation<Void, any Error>]) = state.withLock { state in
                    let requested = max(.zero, state.now.duration(to: deadline))
                    state.recordedSleepDurations.append(requested)

                    let count = state.recordedSleepDurations.count
                    var readyObservers: [CheckedContinuation<Void, any Error>] = []
                    for (observerID, observer) in state.sleepObservers where count >= observer.targetCount {
                        state.sleepObservers.removeValue(forKey: observerID)
                        state.activeIDs.remove(observerID)
                        readyObservers.append(observer.continuation)
                    }

                    if state.cancelledIDs.remove(id) != nil {
                        state.activeIDs.remove(id)
                        return (.failure(CancellationError()), readyObservers)
                    }
                    if deadline <= state.now {
                        state.activeIDs.remove(id)
                        return (.success(()), readyObservers)
                    }
                    state.waiters[id] = Waiter(id: id, deadline: deadline, continuation: continuation)
                    return (nil, readyObservers)
                }

                for observer in countObservers {
                    observer.resume()
                }

                if let immediateResult {
                    continuation.resume(with: immediateResult)
                }
            }
        } onCancel: {
            let continuationToCancel: CheckedContinuation<Void, any Error>? = state.withLock { state in
                if let waiter = state.waiters.removeValue(forKey: id) {
                    state.activeIDs.remove(id)
                    return waiter.continuation
                }
                if state.activeIDs.contains(id) {
                    state.cancelledIDs.insert(id)
                }
                return nil
            }
            continuationToCancel?.resume(throwing: CancellationError())
        }
    }

    /// Advance the clock by `duration` and resume all sleepers whose deadlines are reached.
    public func advance(by duration: Duration) {
        precondition(duration >= .zero, "duration must be >= 0")

        let readyWaiters = state.withLock { state -> [Waiter] in
            state.now = state.now.advanced(by: duration)
            let due = state.waiters.values
                .filter { $0.deadline <= state.now }
                .sorted { lhs, rhs in
                    if lhs.deadline != rhs.deadline {
                        return lhs.deadline < rhs.deadline
                    }
                    return lhs.id < rhs.id
                }
            for waiter in due {
                state.waiters.removeValue(forKey: waiter.id)
                state.activeIDs.remove(waiter.id)
            }
            return due
        }

        for waiter in readyWaiters {
            waiter.continuation.resume()
        }
    }

    /// Jump directly to the earliest pending sleep deadline and resume all sleepers due at that instant.
    @discardableResult
    public func advanceToNextSleep() -> Duration? {
        let result = state.withLock { state -> (Duration, [Waiter])? in
            guard let earliestDeadline = state.waiters.values.map(\.deadline).min() else {
                return nil
            }
            let delta = max(.zero, state.now.duration(to: earliestDeadline))
            state.now = max(state.now, earliestDeadline)
            let due = state.waiters.values
                .filter { $0.deadline <= state.now }
                .sorted { $0.id < $1.id }
            for waiter in due {
                state.waiters.removeValue(forKey: waiter.id)
                state.activeIDs.remove(waiter.id)
            }
            return (delta, due)
        }

        guard let (delta, due) = result else {
            return nil
        }
        for waiter in due {
            waiter.continuation.resume()
        }
        return delta
    }

    /// Suspend until at least `count` sleep calls have been recorded on this clock,
    /// or throw `CancellationError` immediately if the waiting task is cancelled.
    public func waitForSleepCount(_ count: Int) async throws {
        try Task.checkCancellation()

        let id = state.withLock { state -> UInt64 in
            state.allocateID()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediateResult: Result<Void, any Error>? = state.withLock { state in
                    if state.cancelledIDs.remove(id) != nil {
                        state.activeIDs.remove(id)
                        return .failure(CancellationError())
                    }
                    if state.recordedSleepDurations.count >= count {
                        state.activeIDs.remove(id)
                        return .success(())
                    }
                    state.sleepObservers[id] = SleepCountObserver(
                        id: id,
                        targetCount: count,
                        continuation: continuation,
                    )
                    return nil
                }

                if let immediateResult {
                    continuation.resume(with: immediateResult)
                }
            }
        } onCancel: {
            let continuationToCancel: CheckedContinuation<Void, any Error>? = state.withLock { state in
                if let observer = state.sleepObservers.removeValue(forKey: id) {
                    state.activeIDs.remove(id)
                    return observer.continuation
                }
                if state.activeIDs.contains(id) {
                    state.cancelledIDs.insert(id)
                }
                return nil
            }
            continuationToCancel?.resume(throwing: CancellationError())
        }
    }
}
