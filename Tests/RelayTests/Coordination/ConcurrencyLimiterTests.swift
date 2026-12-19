//
//  ConcurrencyLimiterTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/19.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization
import Testing
@testable import Relay
import RelayTesting

@Suite(.timeLimit(.minutes(1)))
struct ConcurrencyLimiterTests {
    private enum Failure: Error { case expected }
    private final class Box { var value = 0 }

    @Test(arguments: [1, 2, 4])
    func sharedLimitBoundsOverlappingOperations(limit: Int) async throws {
        let limiter = ConcurrencyLimiter(limit: limit)
        let starts = Mutex<[Duration]>([])
        try await withTestScheduler { scheduler in
            for _ in 0..<(limit * 3) {
                scheduler.addTask { clock in
                    try await limiter.withPermit {
                        starts.withLock { $0.append(clock.now.offset) }
                        try await clock.sleep(for: .seconds(1))
                    }
                }
            }
        }
        let expected = (0..<(limit * 3)).map { Duration.seconds($0 / limit) }
        #expect(starts.withLock { $0 } == expected)
    }

    @Test
    func singlePermitAdmitsCallersInRegistrationOrder() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        let arrivals = Mutex<[Int]>([])
        let starts = Mutex<[Int]>([])
        try await withTestScheduler { scheduler in
            for id in 0..<8 {
                scheduler.addTask { clock in
                    // Each job on this serial executor runs up to its first suspension.
                    arrivals.withLock { $0.append(id) }
                    try await limiter.withPermit {
                        starts.withLock { $0.append(id) }
                        try await clock.sleep(for: .seconds(1))
                    }
                }
            }
        }
        let order = arrivals.withLock { $0 }
        #expect(order.count == 8)
        #expect(starts.withLock { $0 } == order)
    }

    @Test
    @MainActor
    func inheritsIsolationAndReturnsNonSendableResultAfterFailure() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        let box = Box()
        do {
            try await limiter.withPermit { throw Failure.expected }
            Issue.record("The operation should have thrown")
        } catch Failure.expected {}

        let result = try await limiter.withPermit {
            await Task.yield()
            MainActor.assertIsolated()
            box.value += 1
            return box
        }
        #expect(result === box)
        #expect(box.value == 1)
    }

    @Test
    func alreadyCancelledCallerDoesNotStart() async {
        let limiter = ConcurrencyLimiter(limit: 1)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await limiter.withPermit { _ = Issue.record("Cancelled operation started") }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test
    @MainActor
    func cancellingAQueuedCallerDoesNotWaitForTheOwner() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        try await limiter.withPermit {
            let started = AsyncStream<Never>.makeStream()
            let queued = Task {
                started.continuation.finish()
                try await limiter.withPermit { _ = Issue.record("Cancelled waiter ran") }
            }
            // The waiter runs on this same actor until it suspends in acquire.
            for await _ in started.stream {}
            queued.cancel()
            await #expect(throws: CancellationError.self) { try await queued.value }
        }
        #expect(try await limiter.withPermit { 42 } == 42)
    }

    @Test
    @MainActor
    func cancellingAfterReleaseHandsTheReservationToTheNextCaller() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)

        @MainActor
        func enqueue(_ id: Int) async -> Task<Int, any Error> {
            let started = AsyncStream<Never>.makeStream()
            let task = Task {
                started.continuation.finish()
                return try await limiter.withPermit { id }
            }
            // This actor cannot resume here until the caller has suspended in acquire.
            for await _ in started.stream {}
            return task
        }

        let (first, second) = try await limiter.withPermit {
            let first = await enqueue(1)
            let second = await enqueue(2)
            return (first, second)
        }
        // The owner has released its permit. Cancel before yielding this actor to first.
        first.cancel()

        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await second.value == 2)
        #expect(try await limiter.withPermit { 3 } == 3)
    }

    @Test
    @MainActor
    func runningCancellationKeepsPermitUntilOperationExits() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        let entered = AsyncStream<Never>.makeStream()
        let gate = AsyncStream<Never>.makeStream()
        let cleanup = Task { for await _ in gate.stream {} }
        var exited = false
        let owner = Task {
            try await limiter.withPermit {
                entered.continuation.finish()
                await cleanup.value
                exited = true
                try Task.checkCancellation()
            }
        }
        for await _ in entered.stream {}
        owner.cancel()

        let started = AsyncStream<Never>.makeStream()
        let successor = Task {
            started.continuation.finish()
            return try await limiter.withPermit { exited }
        }
        for await _ in started.stream {}
        gate.continuation.finish()
        await #expect(throws: CancellationError.self) { try await owner.value }
        #expect(try await successor.value)
    }

    @Test
    func onlyTheReservedIdentityCanClaimAfterSlotReuse() throws {
        var state = ConcurrencyLimiter.State(available: 1)
        #expect(state.acquireOrEnqueue() == nil)
        let first = try state.enqueue()
        #expect(throws: CancellationError.self) { try state.claim(first) }
        #expect(state.release() === first)

        // A new arrival cannot steal the reservation, even with an empty FIFO.
        let second = try state.enqueue()
        #expect(second.index != first.index)
        try state.claim(first)
        let third = try state.enqueue()
        #expect(third.index == first.index)
        #expect(state.withdraw(first) == nil)
        #expect(state.release() === second)
        try state.claim(second)
        #expect(state.release() === third)
        #expect(throws: CancellationError.self) { try state.claim(first) }
        #expect(state.withdraw(first) == nil)
        try state.claim(third)
        #expect(state.release() == nil)
        #expect(state.available == 1)
    }

    @Test
    func cancelledReservationTransfersExactlyOnceDespiteLateWakeup() async throws {
        var state = ConcurrencyLimiter.State(available: 1)
        #expect(state.acquireOrEnqueue() == nil)
        let first = try state.enqueue()
        let second = try state.enqueue()
        let reserved = state.release()
        let delayed = try #require(reserved)
        let transferred = state.withdraw(first)
        let successor = try #require(transferred)
        #expect(successor === second)
        delayed.resume()
        try await first.wait()
        #expect(throws: CancellationError.self) { try state.claim(first) }
        #expect(state.withdraw(first) == nil)
        #expect(state.available == 0)
        try state.claim(second)
        #expect(state.withdraw(second) == nil)
        #expect(state.release() == nil)
        #expect(state.available == 1)
    }

    @Test
    func reservationsFollowRegistrationOrderEvenWhenClaimedInReverse() throws {
        var state = ConcurrencyLimiter.State(available: 2)
        #expect(state.acquireOrEnqueue() == nil)
        #expect(state.acquireOrEnqueue() == nil)
        let first = try state.enqueue()
        let middle = try state.enqueue()
        let last = try state.enqueue()
        #expect(state.withdraw(middle) == nil)
        let replacement = try state.enqueue()
        #expect(state.release() === first)
        #expect(state.release() === last)
        try state.claim(last)
        try state.claim(first)
        #expect(state.release() === replacement)
        #expect(state.withdraw(replacement) == nil)
        #expect(state.withdraw(replacement) == nil)
        #expect(state.release() == nil)
        #expect(state.available == 2)
    }
}

private extension ConcurrencyLimiter.State {
    mutating func enqueue() throws -> ConcurrencyLimiter.Waiter {
        let waiter = acquireOrEnqueue()
        return try #require(waiter)
    }
}
