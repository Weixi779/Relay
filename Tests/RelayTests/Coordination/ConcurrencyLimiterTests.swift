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
    private struct Token: ~Copyable { let value: Int }

    @Test
    func copiesSharePermitsAndNewLimitersAreIndependent() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        let copy = limiter
        let independent = ConcurrencyLimiter(limit: 1)
        let starts = Mutex<[Duration]>([])
        try await withTestScheduler { scheduler in
            for handle in [limiter, copy, independent] {
                scheduler.addTask { clock in
                    try await handle.withPermit {
                        starts.withLock { $0.append(clock.now.offset) }
                        try await clock.sleep(for: .seconds(1))
                    }
                }
            }
        }
        #expect(starts.withLock { $0 } == [.zero, .zero, .seconds(1)])
    }

    @Test
    func returnsNoncopyableResult() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        let token = try await limiter.withPermit { Token(value: 42) }
        #expect(token.value == 42)
    }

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
            // The waiter runs on this same actor until it suspends.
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
            // This actor cannot resume here until the caller has suspended.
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

    @Test(arguments: [1, 4])
    func concurrentCancellationPreservesCapacity(limit: Int) async throws {
        let limiter = ConcurrencyLimiter(limit: limit)
        let active = Mutex(0)

        // Race cancellation against release, then fill the same pool again.
        for cancel in [true, false] {
            let full = AsyncStream<Never>.makeStream()
            let release = AsyncStream<Never>.makeStream()
            let gate = Task { for await _ in release.stream {} }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<32 {
                    group.addTask { @Sendable in
                        do {
                            try await limiter.withPermit {
                                let count = active.withLock {
                                    $0 += 1
                                    return $0
                                }
                                defer { active.withLock { $0 -= 1 } }
                                #expect(count <= limit)
                                if count == limit { full.continuation.finish() }
                                await gate.value
                                try Task.checkCancellation()
                            }
                        } catch is CancellationError where cancel {}
                    }
                }
                for await _ in full.stream {}
                release.continuation.finish()
                if cancel { group.cancelAll() }
                try await group.waitForAll()
            }
            #expect(active.withLock { $0 } == 0)
        }
    }

    @Test
    func timeoutWhileQueuedWithdrawsTheWaiter() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        try await withTestClock { clock in
            try await limiter.withPermit {
                await #expect(throws: TimeoutError(duration: .seconds(1))) {
                    try await withTimeout(after: .seconds(1), clock: clock) {
                        try await limiter.withPermit { _ = Issue.record("Timed-out waiter ran") }
                    }
                }
                #expect(clock.now.offset == .seconds(1))
            }
            let result = try await limiter.withPermit { 42 }
            #expect(result == 42)
        }
    }

    @Test
    func timeoutInsideOperationReturnsThePermit() async throws {
        let limiter = ConcurrencyLimiter(limit: 1)
        try await withTestClock { clock in
            await #expect(throws: TimeoutError(duration: .seconds(1))) {
                try await limiter.withPermit {
                    try await withTimeout(after: .seconds(1), clock: clock) {
                        try await clock.sleep(for: .seconds(10))
                    }
                }
            }
            let result = try await limiter.withPermit { 42 }
            #expect(result == 42)
            #expect(clock.now.offset == .seconds(1))
        }
    }

    @Test
    func cancellationBeforeRegistrationRecyclesOnlyAfterClaim() async throws {
        let task = Task {
            var state = ConcurrencyLimiter.State(available: 0)
            let index = try state.allocate()
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(state.withdraw(index) == nil)

            await withCheckedContinuation { continuation in
                let queued = state.enqueueIfNeeded(index, continuation)
                #expect(!queued)
                continuation.resume()
            }
            let other = try state.allocate()
            #expect(other != index)
            #expect(throws: CancellationError.self) { try state.claim(index) }
            #expect(try state.allocate() == index)
            #expect(state.available == 0)
        }
        try await task.value
    }

    @Test
    func releaseBeforeRegistrationReservesTheAvailablePermit() async throws {
        var state = ConcurrencyLimiter.State(available: 0)
        let index = try state.allocate()
        #expect(state.release() == nil)
        #expect(state.available == 1)

        await withCheckedContinuation { continuation in
            let queued = state.enqueueIfNeeded(index, continuation)
            #expect(!queued)
            continuation.resume()
        }
        #expect(state.available == 0)
        try state.claim(index)
        #expect(state.release() == nil)
        #expect(state.available == 1)
    }

    @Test
    func cancelledReservationTransfersBeforeItsSlotCanBeReused() async throws {
        var state = ConcurrencyLimiter.State(available: 0)
        let first = try state.allocate()
        let second = try state.allocate()
        let firstTask = try await state.enqueue(first)
        let secondTask = try await state.enqueue(second)

        // Hold the first wake-up while the successor claims the transferred permit.
        let delayed = state.release()
        let transferred = state.withdraw(first)
        #expect(state.withdraw(first) == nil)
        try #require(transferred).resume()
        await secondTask.value
        let other = try state.allocate()
        #expect(other != first)
        #expect(other != second)
        try state.claim(second)

        try #require(delayed).resume()
        await firstTask.value
        #expect(throws: CancellationError.self) { try state.claim(first) }
        #expect(try state.allocate() == first)
        #expect(state.release() == nil)
        #expect(state.available == 1)
    }

    @Test
    func reservationsFollowEnqueueOrderEvenWhenClaimedInReverse() async throws {
        var state = ConcurrencyLimiter.State(available: 0)
        let last = try state.allocate()
        let first = try state.allocate()
        let middle = try state.allocate()
        let firstTask = try await state.enqueue(first)
        let middleTask = try await state.enqueue(middle)
        let lastTask = try await state.enqueue(last)

        let withdrawn = state.withdraw(middle)
        try #require(withdrawn).resume()
        await middleTask.value
        #expect(throws: CancellationError.self) { try state.claim(middle) }
        let replacement = try state.allocate()
        #expect(replacement == middle)
        let replacementTask = try await state.enqueue(replacement)

        let firstWake = state.release()
        try #require(firstWake).resume()
        await firstTask.value
        let lastWake = state.release()
        try #require(lastWake).resume()
        await lastTask.value
        try state.claim(last)
        try state.claim(first)

        let replacementWake = state.release()
        try #require(replacementWake).resume()
        await replacementTask.value
        try state.claim(replacement)
        #expect(state.release() == nil)
        #expect(state.release() == nil)
        #expect(state.available == 2)
    }
}

private extension ConcurrencyLimiter.State {
    mutating func allocate() throws -> Int {
        let index = acquireOrAllocate()
        return try #require(index)
    }

    mutating func enqueue(_ index: Int) async throws -> Task<Void, Never> {
        let channel = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let task = Task {
            await withCheckedContinuation { continuation in
                channel.continuation.yield(continuation)
            }
        }
        var iterator = channel.stream.makeAsyncIterator()
        let continuation = try #require(await iterator.next())
        if !enqueueIfNeeded(index, continuation) {
            continuation.resume()
            Issue.record("Expected the caller to join the FIFO")
        }
        return task
    }
}
