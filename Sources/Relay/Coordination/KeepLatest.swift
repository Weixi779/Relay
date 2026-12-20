//
//  KeepLatest.swift
//  Relay
//
//  Created by weixi on 2026/12/20.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// Runs one operation at a time and keeps only the latest pending caller.
///
/// Copies share the same slot. Calls register when they first acquire the lock.
/// A newer call can replace a waiter even after it wakes, until it claims the slot.
public struct KeepLatest: Sendable {
    private let storage = Storage()

    public init() {}

    /// Runs `operation` in the caller's task and isolation domain. Returns `false`
    /// if replaced, or `true` after the operation succeeds. Errors propagate.
    ///
    /// Cancellation observed while waiting takes precedence over replacement.
    /// Once admitted, the operation keeps ownership until it returns or throws.
    /// Awaiting a nested call on the same instance can deadlock.
    @discardableResult
    public nonisolated(nonsending) func run(
        _ operation: () async throws -> Void,
    ) async throws -> Bool {
        guard try await acquire() else { return false }
        defer {
            let wake = storage.state.withLock { $0.release() }
            wake?.resume()
        }

        try Task.checkCancellation()
        try await operation()
        return true
    }

    private nonisolated(nonsending) func acquire() async throws -> Bool {
        let (id, displaced) = try storage.state.withLock { state in
            try Task.checkCancellation()
            return state.acquire()
        }
        guard let id else { return true }
        displaced?.resume()

        await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                let installed = storage.state.withLock { $0.install(wake, for: id) }
                if !installed { wake.resume() }
            }
        } onCancel: {
            let wake = storage.state.withLock { $0.withdraw(id) }
            wake?.resume()
        }

        // Release, replacement and cancellation all wake the caller. Only a
        // successful claim transfers ownership, after the cancellation handler exits.
        if storage.state.withLock({ $0.claim(id) }) { return true }
        try Task.checkCancellation()
        return false
    }

    private final class Storage: Sendable {
        let state = Mutex(State())
    }

    struct State {
        typealias Wake = CheckedContinuation<Void, Never>

        private var generation: UInt64 = 0
        private var running = false
        private var wake: Wake?

        mutating func acquire() -> (id: UInt64?, displaced: Wake?) {
            // Register before installing the continuation. Even a direct start
            // invalidates a signalled caller that has yet to claim.
            generation += 1
            if running { return (generation, wake.take()) }
            running = true
            return (nil, nil)
        }

        mutating func install(_ continuation: Wake, for id: UInt64) -> Bool {
            // Replacement, cancellation or release may have won since registration.
            guard id == generation, running else { return false }
            wake = continuation
            return true
        }

        mutating func release() -> Wake? {
            precondition(running)
            running = false
            return wake.take()
        }

        mutating func claim(_ id: UInt64) -> Bool {
            guard id == generation, !running else { return false }
            running = true
            return true
        }

        mutating func withdraw(_ id: UInt64) -> Wake? {
            guard id == generation else { return nil }
            // Invalidate the caller even before install or after release took the wake.
            generation += 1
            return wake.take()
        }
    }
}
