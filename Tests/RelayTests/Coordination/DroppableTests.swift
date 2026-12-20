//
//  DroppableTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/20.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
import Relay

@Suite(.timeLimit(.minutes(1)))
struct DroppableTests {
    private enum Failure: Error { case expected }
    private final class Box { var value = 0 }

    @Test
    @MainActor
    func copiesSkipReentryButNewInstancesAreIndependent() async {
        let submission = Droppable()
        let copy = submission
        let box = Box()
        let performed = await submission.run {
            await Task.yield()
            MainActor.assertIsolated()
            let duplicate = await copy.run { box.value += 10 }
            #expect(!duplicate)
            await Droppable().run { box.value += 1 }
        }
        #expect(performed)
        #expect(box.value == 1)
        #expect(await copy.run {})
    }

    @Test
    func concurrentCallersSkipWithoutWaitingForTheWinner() async {
        let submission = Droppable()
        let release = AsyncStream<Never>.makeStream()
        let count = 32
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<count {
                group.addTask {
                    await submission.run {
                        for await _ in release.stream {}
                    }
                }
            }
            // The winner stays inside run until every other caller has returned.
            for _ in 1..<count {
                #expect(await group.next() == false)
            }
            release.continuation.finish()
            #expect(await group.next() == true)
        }
    }

    @Test
    @MainActor
    func differentKeysCanRunTogetherAndReleaseIndependently() async {
        let expansion = KeyedDroppable<String>()
        let copy = expansion
        let box = Box()
        let performed = await expansion.run(for: "A") {
            let other = await copy.run(for: "B") {
                await Task.yield()
                MainActor.assertIsolated()
                box.value += 1
            }
            #expect(other)
            #expect(await expansion.run(for: "B") {})
            let duplicate = await copy.run(for: "A") { box.value += 10 }
            #expect(!duplicate)
            #expect(await KeyedDroppable<String>().run(for: "A") {})
        }
        #expect(performed)
        #expect(box.value == 1)
        #expect(await copy.run(for: "A") {})
    }

    @Test
    func errorsPropagateAndAllowAnotherRun() async {
        let submission = Droppable()
        await #expect(throws: Failure.expected) {
            try await submission.run { throw Failure.expected }
        }
        #expect(await submission.run {})

        let expansion = KeyedDroppable<Int>()
        await #expect(throws: Failure.expected) {
            try await expansion.run(for: 1) { throw Failure.expected }
        }
        #expect(await expansion.run(for: 1) {})
    }

    @Test
    func preservesTypedErrors() async {
        func fail() async throws(Failure) { throw .expected }

        do throws(Failure) {
            try await Droppable().run(fail)
            Issue.record("Expected the operation to throw")
        } catch {
            #expect(error == .expected)
        }

        do throws(Failure) {
            try await KeyedDroppable<Int>().run(for: 1, fail)
            Issue.record("Expected the keyed operation to throw")
        } catch {
            #expect(error == .expected)
        }
    }

    @Test
    func alreadyCancelledCallerCanRunWithoutCheckingCancellation() async {
        let submission = Droppable()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await submission.run { #expect(Task.isCancelled) }
        }
        #expect(await task.value)
    }

    @Test
    func cancellationKeepsKeyUntilOperationExits() async {
        let expansion = KeyedDroppable<Int>()
        let entered = AsyncStream<Never>.makeStream()
        let release = AsyncStream<Never>.makeStream()
        let cleanup = Task { for await _ in release.stream {} }
        let first = Task {
            try await expansion.run(for: 1) {
                entered.continuation.finish()
                await cleanup.value
                try Task.checkCancellation()
            }
        }
        for await _ in entered.stream {}
        first.cancel()
        let duplicate = await expansion.run(for: 1) { _ = Issue.record("Cancelled operation still owns its key") }
        #expect(!duplicate)
        release.continuation.finish()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await expansion.run(for: 1) {})
    }
}
