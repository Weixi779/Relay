//
//  TestClock.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// A virtual clock scoped to ``withTestClock(_:)`` or ``withTestScheduler(_:)``.
///
/// The clock starts at zero. After the scope exits, ``now`` retains its final
/// value and new sleeps throw `CancellationError`.
///
/// Advancing and cancelling compete to remove a pending timer under the same lock.
/// Only the caller that removed it signals the waiter, after releasing the lock.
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

    private final class SleepCountObserver: Identifiable, Sendable {
        let targetCount: Int
        let channel = AsyncStream<Never>.makeStream()

        init(targetCount: Int) {
            self.targetCount = targetCount
        }
    }

    private struct State {
        var now = Instant()
        var timers = TimerQueue()
        // Keep one notification outstanding even when several tasks register sleeps.
        var advanceScheduled = false
        var closed = false

        // Manual clocks record sleeps for tests that deliberately simulate late wakeups.
        var recordedSleepDurations: [Duration] = []
        var sleepObservers: [ObjectIdentifier: SleepCountObserver] = [:]

        mutating func recordSleep(until deadline: Instant) -> [SleepCountObserver] {
            recordedSleepDurations.append(max(.zero, now.duration(to: deadline)))
            var ready: [SleepCountObserver] = []
            for (id, observer) in sleepObservers where recordedSleepDurations.count >= observer.targetCount {
                sleepObservers.removeValue(forKey: id)
                ready.append(observer)
            }
            return ready
        }

        mutating func advance(to instant: Instant) -> [TimerWaiter] {
            now = instant
            var due: [TimerWaiter] = []
            while let next = timers.next, next.deadline <= now, let waiter = timers.pop() {
                due.append(waiter)
            }
            return due
        }
    }

    private let state = Mutex(State())
    let executor: TestExecutor?

    public var minimumResolution: Duration { .nanoseconds(1) }

    public var now: Instant {
        state.withLock { $0.now }
    }

    /// All sleep durations requested on this clock (measured relative to `now` at call time).
    var sleepDurations: [Duration] {
        precondition(executor == nil, "Only manual clocks record sleep durations")
        return state.withLock { $0.recordedSleepDurations }
    }

    /// Number of tasks currently suspended in `sleep(until:tolerance:)`.
    var pendingSleepCount: Int {
        state.withLock { $0.timers.count }
    }

    init(executor: TestExecutor? = nil) {
        self.executor = executor
    }

    public func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        try Task.checkCancellation()

        // Establish registration order before concurrent callers can race to insert.
        let (id, ready) = try state.withLock { state -> (UInt64?, [SleepCountObserver]) in
            guard !state.closed else { throw CancellationError() }
            if deadline > state.now { return (state.timers.register(), []) }
            return (nil, executor == nil ? state.recordSleep(until: deadline) : [])
        }
        guard let id else {
            for observer in ready { observer.channel.continuation.finish() }
            try Task.checkCancellation()
            return
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: TimerWaiter.Wake) in
                do {
                    let (pending, observers, schedule) = try state.withLock { state in
                        // The clock may have advanced or closed since the first check.
                        try Task.checkCancellation()
                        guard !state.closed else { throw CancellationError() }
                        let observers = executor == nil ? state.recordSleep(until: deadline) : []
                        let pending = deadline > state.now
                        if pending {
                            state.timers.insert(id: id, at: deadline, wake: wake)
                        }
                        let schedule = executor != nil && pending && !state.advanceScheduled
                        if schedule { state.advanceScheduled = true }
                        return (pending, observers, schedule)
                    }
                    if schedule { executor?.scheduleAdvance(for: self) }
                    for observer in observers { observer.channel.continuation.finish() }
                    if !pending { wake.resume() }
                } catch {
                    wake.resume(throwing: error)
                }
            }
        } onCancel: {
            let removed = state.withLock { $0.timers.remove(id: id) }
            removed?.cancel()
        }

        // A task may be cancelled after expiry but before it runs again.
        try Task.checkCancellation()
    }

    // One outstanding notification per clock, including while the waiter resumes.
    func takeNextWaiter() -> TimerWaiter? {
        state.withLock { state in
            guard let waiter = state.timers.pop() else {
                state.advanceScheduled = false
                return nil
            }
            state.now = waiter.deadline
            return waiter
        }
    }

    @discardableResult
    func close() -> Int {
        let pending = state.withLock { state in
            state.closed = true
            var pending: [TimerWaiter] = []
            while let waiter = state.timers.pop() { pending.append(waiter) }
            return pending
        }
        for waiter in pending { waiter.cancel() }
        return pending.count
    }

    /// Advance the clock by `duration` and resume all sleepers whose deadlines are reached.
    func advance(by duration: Duration) {
        precondition(executor == nil, "The scheduler advances its own clock")
        precondition(duration >= .zero)
        let due = state.withLock { state in
            state.advance(to: state.now.advanced(by: duration))
        }
        for waiter in due { waiter.resume() }
    }

    /// Suspend until at least `count` sleep calls have been recorded on this clock,
    /// or throw `CancellationError` immediately if the waiting task is cancelled.
    func waitForSleepCount(_ count: Int) async throws {
        precondition(executor == nil, "Only manual clocks record sleep counts")
        try Task.checkCancellation()
        let observer = SleepCountObserver(targetCount: count)
        let pending = state.withLock { state in
            guard state.recordedSleepDurations.count < count else { return false }
            state.sleepObservers[observer.id] = observer
            return true
        }
        guard pending else { return }

        for await _ in observer.channel.stream {}
        if Task.isCancelled {
            _ = state.withLock { $0.sleepObservers.removeValue(forKey: observer.id) }
            throw CancellationError()
        }
    }
}
