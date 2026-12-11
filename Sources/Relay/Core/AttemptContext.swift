//
//  AttemptContext.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Context describing the current attempt in a retry or polling session.
public struct AttemptContext: Equatable, Hashable, Sendable {
    /// Zero-based index of the current attempt.
    public let attemptIndex: Int
    /// Total elapsed time since the session started.
    public let elapsed: Duration

    public init(attemptIndex: Int, elapsed: Duration = .zero) {
        precondition(attemptIndex >= 0, "attemptIndex must be >= 0")
        self.attemptIndex = attemptIndex
        self.elapsed = elapsed
    }
}
