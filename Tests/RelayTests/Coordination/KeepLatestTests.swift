//
//  KeepLatestTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/20.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization
import Testing
@testable import Relay

@Suite(.timeLimit(.minutes(1)))
struct KeepLatestTests {
    private enum Failure: Error { case expected }
    private typealias Caller = Task<Bool, any Error>

    @Test
    @MainActor
    func copiesReplaceOnlyThePendingCaller() async throws {
        let saves = KeepLatest()
        let copy = saves
        var events: [String] = []
        var last: Caller?
        let first = try await saves.run {
            events.append("A")
            let replaced = await enqueue(saves) { events.append("B") }
            last = await enqueue(copy) { events.append("C") }
            #expect(try await replaced.value == false)
            try await KeepLatest().run { events.append("independent") }
            #expect(events == ["A", "independent"])
        }
        let pending = try #require(last)
        #expect(first)
        #expect(try await pending.value)
        #expect(events == ["A", "independent", "C"])
    }

    @Test
    @MainActor
    func newerCallCanFinishBeforeTheSignalledWaiterClaims() async throws {
        let saves = KeepLatest()
        var waiter: Caller?
        try await saves.run {
            waiter = await enqueue(saves) { Issue.record("Replaced waiter ran") }
        }
        // Stay on this actor until the new call has taken and released the slot.
        let performed = try await saves.run { MainActor.assertIsolated() }
        let replaced = try #require(waiter)
        #expect(performed)
        #expect(try await replaced.value == false)
    }

    @Test
    @MainActor
    func cancellationWithdrawsTheWaiterAndFailureReleasesTheSlot() async throws {
        let saves = KeepLatest()
        var successor: Caller?
        do {
            try await saves.run {
                let cancelled = await enqueue(saves) { Issue.record("Cancelled waiter ran") }
                cancelled.cancel()
                await #expect(throws: CancellationError.self) { try await cancelled.value }
                successor = await enqueue(saves) {}
                throw Failure.expected
            }
            Issue.record("Expected operation failure")
        } catch Failure.expected {}
        let pending = try #require(successor)
        #expect(try await pending.value)
    }

    @Test
    @MainActor
    func cancellationAfterWakePreventsClaim() async throws {
        let saves = KeepLatest()
        var waiter: Caller?
        try await saves.run {
            waiter = await enqueue(saves) { Issue.record("Cancelled waiter ran") }
        }
        let cancelled = try #require(waiter)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await saves.run {})
    }

    @Test
    @MainActor
    func cancelledOwnerKeepsTheSlotUntilItExits() async throws {
        let saves = KeepLatest()
        let entered = AsyncStream<Never>.makeStream()
        let release = AsyncStream<Never>.makeStream()
        let cleanup = Task { for await _ in release.stream {} }
        var exited = false
        let owner = Task {
            try await saves.run {
                entered.continuation.finish()
                await cleanup.value
                exited = true
                try Task.checkCancellation()
            }
        }
        for await _ in entered.stream {}
        owner.cancel()
        let pending = await enqueue(saves) { #expect(exited) }
        release.continuation.finish()
        await #expect(throws: CancellationError.self) { try await owner.value }
        #expect(try await pending.value)
    }

    @Test
    func concurrentCancellationPreservesExclusiveAccess() async throws {
        let saves = KeepLatest()
        let active = Mutex(0)

        for cancelBeforeRelease in [true, false] {
            let entered = AsyncStream<Never>.makeStream()
            let release = AsyncStream<Never>.makeStream()
            let gate = Task { for await _ in release.stream {} }
            try await withThrowingTaskGroup(of: Bool.self) { group in
                defer { release.continuation.finish() }
                for _ in 0..<32 {
                    group.addTask { @Sendable in
                        try await saves.run {
                            let count = active.withLock {
                                $0 += 1
                                return $0
                            }
                            defer { active.withLock { $0 -= 1 } }
                            #expect(count == 1)
                            entered.continuation.finish()
                            await gate.value
                            try Task.checkCancellation()
                        }
                    }
                }

                // While the owner is blocked, only a replaced waiter can finish.
                for await _ in entered.stream {}
                let first = try await group.next()
                #expect(first == false)
                if cancelBeforeRelease { group.cancelAll() }
                release.continuation.finish()
                if !cancelBeforeRelease { group.cancelAll() }

                do {
                    try await group.waitForAll()
                    if cancelBeforeRelease { Issue.record("The blocked owner missed cancellation") }
                } catch is CancellationError {}
            }
            #expect(active.withLock { $0 } == 0)
            #expect(try await saves.run {})
        }
    }

    @Test
    func lateRegistrationAndWithdrawalCannotAffectANewerCaller() async throws {
        var state = KeepLatest.State()
        #expect(state.acquire().id == nil)
        let old = try #require(state.acquire().id)
        let latest = try #require(state.acquire().id)
        await withCheckedContinuation { wake in
            let installed = state.install(wake, for: old)
            #expect(!installed)
            wake.resume()
        }
        #expect(state.withdraw(old) == nil)
        #expect(state.release() == nil)
        let staleClaim = state.claim(old)
        #expect(!staleClaim)
        // The owner finished before the latest caller obtained its continuation.
        await withCheckedContinuation { wake in
            let installed = state.install(wake, for: latest)
            #expect(!installed)
            wake.resume()
        }
        let claimed = state.claim(latest)
        #expect(claimed)
    }

    @Test
    func cancellationBeforeInstallInvalidatesTheRegistration() async throws {
        var state = KeepLatest.State()
        #expect(state.acquire().id == nil)
        let id = try #require(state.acquire().id)
        #expect(state.withdraw(id) == nil)
        await withCheckedContinuation { wake in
            let installed = state.install(wake, for: id)
            #expect(!installed)
            wake.resume()
        }
        #expect(state.release() == nil)
        let claimed = state.claim(id)
        #expect(!claimed)
    }

    @MainActor
    private func enqueue(_ saves: KeepLatest, _ body: @escaping @MainActor () -> Void) async -> Caller {
        let started = AsyncStream<Never>.makeStream()
        let caller = Task {
            started.continuation.finish()
            return try await saves.run { body() }
        }
        // This actor resumes here only after the caller has run to suspension.
        for await _ in started.stream {}
        return caller
    }
}
