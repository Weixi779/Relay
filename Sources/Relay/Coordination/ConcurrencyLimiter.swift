//
//  ConcurrencyLimiter.swift
//  Relay
//
//  Created by weixi on 2026/12/19.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// Limits concurrent operations across all callers sharing this instance.
///
/// Permits are reserved in registration order. Tasks can resume in a different
/// order. A cancelled waiter passes its reservation to the next waiter.
public final class ConcurrencyLimiter: Sendable {
    private let state: Mutex<State>

    /// Creates a limiter that admits up to `limit` overlapping operations.
    ///
    /// - Precondition: `limit` must be positive.
    public init(limit: Int) {
        precondition(limit > 0, "limit must be positive")
        state = Mutex(State(available: limit))
    }

    /// Waits for a permit and runs `operation` in the caller's isolation domain.
    ///
    /// Cancellation while waiting throws `CancellationError`. Once started,
    /// the operation keeps its permit until it returns or throws, even when
    /// cancelled. The result or error is forwarded to the caller.
    ///
    /// Nested calls to the same limiter can deadlock if every permit holder
    /// waits for another permit. With a limit of one, a single nested call suffices.
    public nonisolated(nonsending) func withPermit<Value>(
        _ operation: () async throws -> Value,
    ) async throws -> Value {
        try await acquire()
        defer { release() }

        try Task.checkCancellation()
        return try await operation()
    }

    private nonisolated(nonsending) func acquire() async throws {
        try Task.checkCancellation()
        guard let waiter = state.withLock({ $0.acquireOrEnqueue() }) else { return }

        do {
            try await withTaskCancellationHandler {
                try await waiter.wait()
                try state.withLock { try $0.claim(waiter) }
            } onCancel: {
                withdraw(waiter)
            }
        } catch {
            // The stream can observe cancellation before onCancel runs.
            // Complete withdrawal before returning to the caller in either order.
            withdraw(waiter)
            throw error
        }
    }

    private func withdraw(_ waiter: Waiter) {
        let next = state.withLock { $0.withdraw(waiter) }
        next?.resume()
    }

    private func release() {
        let next = state.withLock { $0.release() }
        next?.resume()
    }

    // One channel per registration. A finish before wait() is preserved.
    final class Waiter: Sendable {
        let index: Int
        private let channel = AsyncStream<Never>.makeStream()

        fileprivate init(index: Int) {
            self.index = index
        }

        func wait() async throws {
            for await _ in channel.stream {}
            try Task.checkCancellation()
        }

        func resume() {
            channel.continuation.finish()
        }
    }

    struct State {
        private struct Node {
            enum Phase { case waiting, reserved }

            let waiter: Waiter
            var previous: Int?
            var next: Int?
            var phase: Phase = .waiting
        }

        private(set) var available: Int
        private var head: Int?
        private var tail: Int?

        // Only waiting nodes are linked. A reservation keeps its slot until
        // claim or withdrawal. Reuse vacant slots without moving live indices.
        // Both arrays retain capacity after a burst of waiters.
        private var nodes: [Node?] = []
        private var freeList: [Int] = []

        init(available: Int) { self.available = available }

        mutating func acquireOrEnqueue() -> Waiter? {
            if available > 0 {
                available -= 1
                return nil
            }

            let index = freeList.popLast() ?? nodes.count
            let waiter = Waiter(index: index)
            let node = Node(waiter: waiter, previous: tail)
            if index == nodes.count {
                nodes.append(node)
            } else {
                nodes[index] = node
            }

            if let tail {
                nodes[tail]!.next = index
            } else {
                head = index
            }
            tail = index
            return waiter
        }

        // Reserve under the lock before waking the task. A new caller must
        // not take the permit while the selected waiter is still suspended.
        mutating func release() -> Waiter? {
            guard let head else {
                available += 1
                return nil
            }

            unlink(at: head)
            // The former head already has no predecessor.
            nodes[head]!.next = nil
            nodes[head]!.phase = .reserved
            return nodes[head]!.waiter
        }

        mutating func claim(_ waiter: Waiter) throws {
            let index = waiter.index
            guard let node = nodes[index], node.waiter === waiter, node.phase == .reserved else {
                throw CancellationError()
            }
            recycle(index)
        }

        mutating func withdraw(_ waiter: Waiter) -> Waiter? {
            let index = waiter.index
            // A late cancellation or cleanup can observe a new occupant at the same index.
            guard let node = nodes[index], node.waiter === waiter else { return nil }
            switch node.phase {
            case .waiting:
                unlink(at: index)
                recycle(index)
                return nil
            case .reserved:
                recycle(index)
                return release()
            }
        }

        private mutating func unlink(at index: Int) {
            let previous = nodes[index]!.previous
            let next = nodes[index]!.next
            if let previous {
                nodes[previous]!.next = next
            } else {
                head = next
            }
            if let next {
                nodes[next]!.previous = previous
            } else {
                tail = previous
            }
        }

        private mutating func recycle(_ index: Int) {
            nodes[index] = nil
            freeList.append(index)
        }
    }
}
