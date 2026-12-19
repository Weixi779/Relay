//
//  Coalescer.swift
//  Relay
//
//  Created by weixi on 2026/12/19.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// Shares one in-flight operation across callers.
///
/// Copies share the same work. Each new coalescer starts independently.
/// Use `KeyedCoalescer` to share work separately for each key.
public struct Coalescer<Value: Sendable>: Sendable {
    private let core = Core<Single<Value>>()

    public init() {}

    /// Runs the first caller's operation in a separate task, preserving the
    /// closure's actor isolation. Callers that join before completion share
    /// its value or error. The next call after completion starts fresh.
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
        try await core.run(for: (), operation)
    }
}

/// Shares one in-flight operation per key. Different keys can run concurrently.
///
/// Copies share all in-flight operations. Each new coalescer starts independently.
public struct KeyedCoalescer<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private let core = Core<Keyed<Key, Value>>()

    public init() {}

    /// Runs the first caller's operation for `key` in a separate task, preserving
    /// the closure's actor isolation. Overlapping callers for that key share
    /// its value or error. Completion removes the key before resuming callers.
    ///
    /// Cancellation withdraws only this caller. A new caller can join the
    /// operation even if everyone else has left. Once completion takes the
    /// caller, cancellation cannot replace its result.
    ///
    /// Awaiting another call for the same key from its own operation deadlocks.
    public nonisolated(nonsending) func run(
        for key: Key,
        @_inheritActorContext _ operation: sending @escaping @isolated(any) () async throws -> Value,
    ) async throws -> Value {
        try await core.run(for: key, operation)
    }
}

private typealias Consumers<Value: Sendable> = [UInt64: CheckedContinuation<Value, any Error>]

private protocol Storage: Sendable {
    associatedtype Key: Sendable
    associatedtype Value: Sendable

    init()

    // nil means idle. An empty dictionary still accepts joins.
    mutating func withConsumers<R>(
        for key: Key,
        _ body: (inout Consumers<Value>?) throws -> R,
    ) rethrows -> R
}

private struct Single<Value: Sendable>: Storage {
    private var group: Consumers<Value>?

    mutating func withConsumers<R>(
        for _: Void,
        _ body: (inout Consumers<Value>?) throws -> R,
    ) rethrows -> R {
        try body(&group)
    }
}

private struct Keyed<Key: Hashable & Sendable, Value: Sendable>: Storage {
    private var groups: [Key: Consumers<Value>] = [:]

    mutating func withConsumers<R>(
        for key: Key,
        _ body: (inout Consumers<Value>?) throws -> R,
    ) rethrows -> R {
        try body(&groups[key])
    }
}

private final class Core<S: Storage>: Sendable {
    typealias Key = S.Key
    typealias Value = S.Value

    private let state = Mutex(State())

    nonisolated(nonsending) func run(
        for key: Key,
        _ operation: sending @escaping @isolated(any) () async throws -> Value,
    ) async throws -> Value {
        var pending = Disconnected(Optional(operation))
        let id = state.withLock { $0.allocateID() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { consumer in
                do {
                    let first = try join(consumer, id: id, for: key)
                    if first, let work = pending.exchange(nil) {
                        start(work, for: key)
                    }
                } catch {
                    consumer.resume(throwing: error)
                }
            }
        } onCancel: {
            let removed = withConsumers(for: key) { $0?.removeValue(forKey: id) }
            removed?.resume(throwing: CancellationError())
        }
    }

    private func withConsumers<R: Sendable>(
        for key: Key,
        _ body: (inout Consumers<Value>?) throws -> R,
    ) rethrows -> R {
        try state.withLock { try $0.storage.withConsumers(for: key, body) }
    }

    private func join(_ consumer: CheckedContinuation<Value, any Error>, id: UInt64, for key: Key) throws -> Bool {
        try withConsumers(for: key) { group in
            // Cancellation may have run before the continuation was registered.
            try Task.checkCancellation()
            if group == nil {
                group = [id: consumer]
                return true
            }
            group?[id] = consumer
            return false
        }
    }

    private func start(_ operation: sending @escaping @isolated(any) () async throws -> Value, for key: Key) {
        Task {
            do {
                finish(.success(try await operation()), for: key)
            } catch {
                finish(.failure(error), for: key)
            }
        }
    }

    private func finish(_ result: Result<Value, any Error>, for key: Key) {
        let recipients = withConsumers(for: key) { $0.take() }
        guard let recipients else { return }
        for consumer in recipients.values {
            consumer.resume(with: result)
        }
    }

    private struct State {
        var storage = S()

        // IDs span runs so a late cancellation cannot withdraw a new caller.
        private var nextID: UInt64 = 0

        mutating func allocateID() -> UInt64 {
            defer { nextID += 1 }
            return nextID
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
