//
//  CoalescerTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/19.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
import Relay

@Suite(.timeLimit(.minutes(1)))
struct CoalescerTests {
    private enum Failure: Error { case expected, unexpectedStart }
    private final class Box { var value = 0 }

    @Test
    @MainActor
    func copiesShareAnInFlightRefreshButNewCoalescersAreIndependent() async throws {
        let refreshes = Coalescer<String>()
        let copy = refreshes
        let started = AsyncStream<Never>.makeStream()
        let release = AsyncStream<Never>.makeStream()
        let first = Task {
            try await refreshes.run {
                started.continuation.finish()
                for await _ in release.stream {}
                return "token"
            }
        }
        for await _ in started.stream {}
        let second = await join(copy)
        let independent = try await Coalescer<String>().run { "another account" }
        #expect(independent == "another account")
        release.continuation.finish()

        #expect(try await first.value == "token")
        #expect(try await second.value == "token")
        #expect(try await refreshes.run { "new token" } == "new token")
    }

    @Test
    @MainActor
    func failureReachesRemainingCallersAndAllowsAnotherRun() async throws {
        let group = Coalescer<Int?>()
        let started = AsyncStream<Never>.makeStream()
        let release = AsyncStream<Never>.makeStream()
        let first = Task {
            try await group.run {
                started.continuation.finish()
                for await _ in release.stream {}
                throw Failure.expected
            }
        }
        for await _ in started.stream {}
        let cancelled = await join(group)
        let remaining = await join(group)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        release.continuation.finish()

        for task in [first, remaining] {
            await #expect(throws: Failure.expected) { try await task.value }
        }
        #expect(try await group.run { nil } == nil)
    }

    @Test
    @MainActor
    func newCallerCanJoinAfterTheLastConsumerCancels() async throws {
        let group = Coalescer<Int>()
        let started = AsyncStream<Never>.makeStream()
        let release = AsyncStream<Never>.makeStream()
        let first = Task {
            try await group.run {
                started.continuation.finish()
                for await _ in release.stream {}
                try Task.checkCancellation()
                return 42
            }
        }
        for await _ in started.stream {}
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        let next = await join(group)
        release.continuation.finish()
        #expect(try await next.value == 42)
    }

    @Test
    func alreadyCancelledCallerDoesNotStart() async throws {
        let group = Coalescer<Int>()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await group.run {
                Issue.record("Cancelled caller started the operation")
                return 0
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await group.run { 42 } == 42)
    }

    @Test
    @MainActor
    func keyedCopyCanRejoinAnEmptyGroupAndRetryAfterFailure() async throws {
        let group = KeyedCoalescer<String, Int>()
        let copy = group
        let started = AsyncStream<Never>.makeStream()
        let release = AsyncStream<Never>.makeStream()
        let first = Task {
            try await group.run(for: "A") {
                started.continuation.finish()
                for await _ in release.stream {}
                try Task.checkCancellation()
                throw Failure.expected
            }
        }
        for await _ in started.stream {}
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        let entered = AsyncStream<Never>.makeStream()
        let next = Task {
            entered.continuation.finish()
            return try await copy.run(for: "A") { throw Failure.unexpectedStart }
        }
        for await _ in entered.stream {}
        let independent = try await KeyedCoalescer<String, Int>().run(for: "A") { 1 }
        #expect(independent == 1)
        release.continuation.finish()

        await #expect(throws: Failure.expected) { try await next.value }
        #expect(try await group.run(for: "A") { 2 } == 2)
    }

    @Test
    @MainActor
    func coalescingByImageBeforeLimitingUsesOnePermitPerDownload() async throws {
        let downloads = KeyedCoalescer<Int, Int>()
        let limiter = ConcurrencyLimiter(limit: 2)
        let started = AsyncStream<Never>.makeStream()
        let release = AsyncStream<Never>.makeStream()
        var starts: [Int] = []

        @MainActor
        func request(_ image: Int) async -> Task<Int, any Error> {
            let entered = AsyncStream<Never>.makeStream()
            let task = Task {
                entered.continuation.finish()
                return try await downloads.run(for: image) {
                    try await limiter.withPermit {
                        starts.append(image)
                        if image == 0 {
                            started.continuation.finish()
                            for await _ in release.stream {}
                        }
                        return image
                    }
                }
            }
            for await _ in entered.stream {}
            return task
        }

        var viewers = [await request(0)]
        for await _ in started.stream {}
        for _ in 1..<4 {
            viewers.append(await request(0))
        }
        let other = await request(1)
        #expect(try await other.value == 1)
        release.continuation.finish()
        for viewer in viewers {
            #expect(try await viewer.value == 0)
        }
        #expect(starts == [0, 1])
        #expect(try await downloads.run(for: 0) { 42 } == 42)
    }

    @Test
    func transfersNonSendableCaptureToProducer() async throws {
        let box = Box()
        let value = try await Coalescer<Int>().run {
            box.value += 1
            return box.value
        }
        #expect(value == 1)
    }

    @Test
    func inheritsActorIsolationAndResumesOnTheCaller() async throws {
        actor Counter {
            var count = 0

            func increment() async throws -> Int {
                let value = try await Coalescer<Int>().run {
                    await Task.yield()
                    self.assertIsolated()
                    self.count += 1
                    return self.count
                }
                assertIsolated()
                return value
            }
        }
        #expect(try await Counter().increment() == 1)
    }

    @MainActor
    private func join<Value: Sendable>(_ group: Coalescer<Value>) async -> Task<Value, any Error> {
        let entered = AsyncStream<Never>.makeStream()
        let task = Task {
            entered.continuation.finish()
            return try await group.run { throw Failure.unexpectedStart }
        }
        // The caller runs on this same actor until it suspends in run.
        for await _ in entered.stream {}
        return task
    }
}
