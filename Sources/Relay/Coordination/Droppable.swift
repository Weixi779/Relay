//
//  Droppable.swift
//  Relay
//
//  Created by weixi on 2026/12/20.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// Skips overlapping calls. Copies share the same running state.
/// Use `KeyedDroppable` to track operations separately for each key.
public struct Droppable: Sendable {
    private let storage = Storage()

    public init() {}

    /// Returns `false` immediately if an operation is already running.
    /// Otherwise runs `operation` in the caller's isolation domain and returns
    /// `true` on success. The operation decides how to handle cancellation.
    /// Returning or throwing allows another call to start. Errors propagate
    /// with the operation's declared error type.
    @discardableResult
    public nonisolated(nonsending) func run<E: Error>(
        _ operation: () async throws(E) -> Void,
    ) async throws(E) -> Bool {
        // A failed attempt drops the call without retrying, so a spurious
        // failure from weak CAS could skip an operation while idle.
        // Only the winner needs to acquire the previous run's release.
        let result = storage.isRunning.compareExchange(
            expected: false,
            desired: true,
            successOrdering: .acquiring,
            failureOrdering: .relaxed,
        )
        guard result.exchanged else { return false }
        defer { storage.isRunning.store(false, ordering: .releasing) }

        try await operation()
        return true
    }

    private final class Storage: Sendable {
        let isRunning = Atomic<Bool>(false)
    }
}

/// Skips overlapping calls for the same key. Different keys can run concurrently.
/// Copies share the same set of running keys.
public struct KeyedDroppable<Key: Hashable & Sendable>: Sendable {
    private let storage = Storage()

    public init() {}

    /// Returns `false` immediately if an operation for `key` is already running.
    /// Otherwise runs `operation` in the caller's isolation domain and returns
    /// `true` on success. The operation decides how to handle cancellation.
    /// Returning or throwing releases only this key. Errors propagate with
    /// the operation's declared error type.
    @discardableResult
    public nonisolated(nonsending) func run<E: Error>(
        for key: Key,
        _ operation: () async throws(E) -> Void,
    ) async throws(E) -> Bool {
        let started = storage.runningKeys.withLock { $0.insert(key).inserted }
        guard started else { return false }
        defer { storage.runningKeys.withLock { _ = $0.remove(key) } }

        try await operation()
        return true
    }

    private final class Storage: Sendable {
        let runningKeys = Mutex<Set<Key>>([])
    }
}
