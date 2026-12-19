//
//  ConcurrencyLimiter.swift
//  Relay
//
//  Created by weixi on 2026/12/19.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// Limits the number of overlapping operations.
///
/// Copies share the same permits. Each new limiter has its own pool.
///
/// Permits are reserved in registration order. Tasks can resume in a different
/// order. A cancelled waiter passes its reservation to the next waiter.
public struct ConcurrencyLimiter: Sendable {
    private let storage: Storage

    /// Creates a limiter that admits up to `limit` overlapping operations.
    ///
    /// - Precondition: `limit` must be positive.
    public init(limit: Int) {
        precondition(limit > 0, "limit must be positive")
        storage = Storage(limit: limit)
    }

    /// Waits for a permit and runs `operation` in the caller's isolation domain.
    ///
    /// Cancellation while waiting throws `CancellationError`. Once started,
    /// the operation keeps its permit until it returns or throws, even when
    /// cancelled. The result or error is forwarded to the caller.
    ///
    /// Nested calls to the same limiter can deadlock if every permit holder
    /// waits for another permit. With a limit of one, a single nested call suffices.
    public nonisolated(nonsending) func withPermit<Value: ~Copyable>(
        _ operation: () async throws -> Value,
    ) async throws -> Value {
        try Task.checkCancellation()
        if let index = storage.state.withLock({ $0.acquireOrAllocate() }) {
            try await waitForPermit(index)
        }
        defer { release() }

        try Task.checkCancellation()
        return try await operation()
    }

    private nonisolated(nonsending) func waitForPermit(_ index: Int) async throws {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let queued = storage.state.withLock { $0.enqueueIfNeeded(index, continuation) }
                if !queued { continuation.resume() }
            }
        } onCancel: {
            let waiter = storage.state.withLock { $0.withdraw(index) }
            waiter?.resume()
        }

        // Only this caller recycles the slot, after onCancel can no longer use its index.
        try storage.state.withLock { try $0.claim(index) }
    }

    private func release() {
        let waiter = storage.state.withLock { $0.release() }
        waiter?.resume()
    }

    private final class Storage: Sendable {
        let state: Mutex<State>

        init(limit: Int) {
            state = Mutex(State(available: limit))
        }
    }

    // CheckedContinuation has a resilient layout on Apple platforms. A reference
    // keeps Node fixed-layout and avoids an indirect return from State.release()
    // even when the uncontended path returns nil.
    final class Waiter: Sendable {
        private let continuation: CheckedContinuation<Void, Never>

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        func resume() {
            continuation.resume()
        }
    }

    struct State {
        private struct Node {
            enum Phase {
                case waiting(Waiter)
                case reserved
            }

            var previous: Int?
            var next: Int?
            let phase: Phase
        }

        private(set) var available: Int
        private var head: Int?
        private var tail: Int?

        // Only waiting nodes are linked. A nil slot outside the free list belongs
        // to a caller before registration or after withdrawal. Both arrays retain
        // capacity after a burst of waiters.
        private var nodes: [Node?] = []
        private var freeList: [Int] = []

        init(available: Int) { self.available = available }

        // A nil result means the caller already owns a permit.
        mutating func acquireOrAllocate() -> Int? {
            if available > 0 {
                available -= 1
                return nil
            }

            if let index = freeList.popLast() { return index }
            let index = nodes.count
            nodes.append(nil)
            return index
        }

        // FIFO order starts here. Cancellation or release can precede registration.
        mutating func enqueueIfNeeded(_ index: Int, _ continuation: CheckedContinuation<Void, Never>) -> Bool {
            guard !Task.isCancelled else { return false }
            if available > 0 {
                available -= 1
                nodes[index] = Node(phase: .reserved)
                return false
            }

            nodes[index] = Node(previous: tail, phase: .waiting(Waiter(continuation)))
            if let tail {
                nodes[tail]!.next = index
            } else {
                head = index
            }
            tail = index
            return true
        }

        // Reserve under the lock before waking the task. A new caller must
        // not take the permit while the selected waiter is still suspended.
        mutating func release() -> Waiter? {
            guard let index = head else {
                available += 1
                return nil
            }

            guard case let .waiting(waiter) = nodes[index]!.phase else {
                preconditionFailure("Only waiting nodes belong in the FIFO")
            }
            unlink(at: index)
            nodes[index] = Node(phase: .reserved)
            return waiter
        }

        mutating func claim(_ index: Int) throws {
            defer {
                nodes[index] = nil
                freeList.append(index)
            }
            guard let node = nodes[index] else { throw CancellationError() }
            guard case .reserved = node.phase else {
                preconditionFailure("A queued caller cannot claim a permit")
            }
        }

        mutating func withdraw(_ index: Int) -> Waiter? {
            guard let node = nodes[index] else { return nil }
            switch node.phase {
            case let .waiting(waiter):
                unlink(at: index)
                nodes[index] = nil
                return waiter
            case .reserved:
                // The releaser already owns this wake-up. Transfer the permit immediately.
                nodes[index] = nil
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
    }
}
