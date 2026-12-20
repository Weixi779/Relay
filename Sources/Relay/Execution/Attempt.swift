//
//  Attempt.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// A snapshot of an attempt’s zero-based index and elapsed session time.
public struct Attempt: Equatable, Hashable, Sendable {
    /// Zero-based index of the current attempt.
    public let index: Int
    /// Total elapsed time since the session started.
    public let elapsed: Duration

    public init(index: Int, elapsed: Duration = .zero) {
        precondition(index >= 0, "index must be >= 0")
        self.index = index
        self.elapsed = elapsed
    }
}
