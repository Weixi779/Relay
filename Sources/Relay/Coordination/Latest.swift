//
//  Latest.swift
//  Relay
//
//  Created by weixi on 2026/12/20.
//  Copyright © 2026 Relay. All rights reserved.
//

import Synchronization

/// Issues tickets for checking whether a result is still current.
///
/// Copies share one issuer. Keep a copy alive for as long as its tickets
/// should remain valid. Releasing the last copy invalidates them all.
public struct Latest: Sendable {
    private let owner = Owner()

    public init() {}

    /// Invalidates earlier tickets and returns a ticket for the new input.
    /// Issue synchronously when the input arrives to preserve input order.
    public func issue() -> Ticket {
        let id = owner.state.advance()
        // Read through owner again so it stays alive until after advance().
        // Owner.deinit must invalidate this generation after we issue it.
        return Ticket(state: owner.state, id: id)
    }

    /// Invalidates outstanding tickets without starting or cancelling any work.
    public func invalidate() {
        owner.state.advance()
    }

    /// A copyable snapshot of one generation. Tickets do not retain the issuer.
    public struct Ticket: Sendable {
        fileprivate let state: State
        fileprivate let id: UInt64

        /// Whether the ticket is current at the time of the check.
        ///
        /// Another caller can invalidate it immediately afterward. Serialize
        /// issuance, invalidation and the final check and write together, for
        /// example on the same actor without suspension or reentrant callbacks.
        public var isCurrent: Bool {
            state.generation.load(ordering: .relaxed) == id
        }
    }

    // Only Latest handles retain the owner. Reading a ticket cannot delay its deinit.
    private final class Owner: Sendable {
        let state = State()

        deinit { state.advance() }
    }

    fileprivate final class State: Sendable {
        // This counter tracks validity only. It publishes no operation results.
        let generation = Atomic<UInt64>(0)

        @discardableResult
        func advance() -> UInt64 {
            generation.wrappingAdd(1, ordering: .relaxed).newValue
        }
    }
}
