//
//  Coalescer.swift
//  Relay
//
//  Created by weixi on 2026/12/19.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// Shares one in-flight operation across callers of the same instance.
///
/// The first caller supplies the operation. Callers that join before completion
/// share its value or error. The next call after completion starts fresh.
public final class Coalescer<Value: Sendable>: Sendable {
    private typealias Consumer = CheckedContinuation<Value, any Error>
    private let state = Mutex(State())

    public init() {}

    /// Runs the first caller's operation in a separate task, preserving the
    /// closure's actor isolation. Other callers' operations are never invoked.
    ///
    /// Cancellation withdraws only this caller. The operation keeps running
    /// even if everyone leaves. If completion takes the caller first, the
    /// caller receives the original result even when cancelled before resuming.
    ///
    /// Awaiting another call on this instance from inside its own operation
    /// deadlocks because the nested call waits for the same result.
    public nonisolated(nonsending) func run(
        @_inheritActorContext _ operation: sending @escaping @isolated(any) () async throws -> Value,
    ) async throws -> Value {
        var pending = Disconnected(Optional(operation))
        let id = state.withLock { $0.allocateID() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { consumer in
                do {
                    let first = try state.withLock { try $0.join(consumer, id: id) }
                    if first, let work = pending.exchange(nil) {
                        start(work)
                    }
                } catch {
                    consumer.resume(throwing: error)
                }
            }
        } onCancel: {
            let removed = state.withLock { $0.consumers?.removeValue(forKey: id) }
            removed?.resume(throwing: CancellationError())
        }
    }

    private func start(_ operation: sending @escaping @isolated(any) () async throws -> Value) {
        Task {
            do {
                finish(.success(try await operation()))
            } catch {
                finish(.failure(error))
            }
        }
    }

    private func finish(_ result: Result<Value, any Error>) {
        let recipients = state.withLock { $0.consumers.take() }
        guard let recipients else { return }
        for consumer in recipients.values {
            consumer.resume(with: result)
        }
    }

    private struct State {
        // IDs span runs so a late cancellation cannot withdraw a new caller.
        private var nextID: UInt64 = 0

        // nil means idle. An empty dictionary still accepts joins.
        var consumers: [UInt64: Consumer]?

        mutating func allocateID() -> UInt64 {
            defer { nextID += 1 }
            return nextID
        }

        mutating func join(_ consumer: Consumer, id: UInt64) throws -> Bool {
            // Cancellation may have run before the continuation was registered.
            try Task.checkCancellation()
            if consumers == nil {
                consumers = [id: consumer]
                return true
            }
            consumers?[id] = consumer
            return false
        }
    }
}

// Both writes require a disconnected value. Exclusive replacement is the only
// way to get the old value out. A borrowed getter could leak an alias.
private struct Disconnected<Value: ~Copyable>: ~Copyable, Sendable {
    private nonisolated(unsafe) var value: Value

    init(_ value: consuming sending Value) {
        self.value = value
    }

    mutating func exchange(_ newValue: consuming sending Value) -> sending Value {
        Swift.exchange(&value, with: newValue)
    }
}
