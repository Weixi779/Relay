//
//  AttemptLimit.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Limit for total operation attempts, including the initial attempt.
public enum AttemptLimit: Equatable, Hashable, Sendable {
    /// Allow at most the given number of attempts. Must be greater than zero.
    case max(Int)
    /// Do not limit attempts by count.
    case unlimited
}

extension AttemptLimit {
    func validate() {
        if case .max(let attempts) = self {
            precondition(attempts > 0, "AttemptLimit.max must be > 0")
        }
    }

    func allowsNextAttempt(afterAttemptAt attemptIndex: Int) -> Bool {
        validate()

        switch self {
        case .max(let attempts):
            return attemptIndex + 1 < attempts
        case .unlimited:
            return true
        }
    }
}
