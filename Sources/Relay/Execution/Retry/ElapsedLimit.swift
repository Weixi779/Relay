//
//  ElapsedLimit.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Time budget for starting further attempts. Use `withTimeout` to cancel in-flight work.
public enum ElapsedLimit: Equatable, Hashable, Sendable {
    /// Allow at most the given elapsed duration. Must be non-negative.
    case max(Duration)
    /// Do not limit elapsed time.
    case unlimited
}

extension ElapsedLimit {
    func validate() {
        if case .max(let elapsed) = self {
            precondition(elapsed >= .zero, "ElapsedLimit.max must be >= 0")
        }
    }

    func isReached(by elapsed: Duration) -> Bool {
        validate()

        switch self {
        case .max(let limit):
            return elapsed >= limit
        case .unlimited:
            return false
        }
    }

    func allowsSleep(elapsed: Duration, delay: Duration) -> Bool {
        validate()

        switch self {
        case .max(let limit):
            guard elapsed < limit else { return false }
            // Strict `<` ensures waking up still leaves remaining budget before `isReached` (`>= limit`).
            return delay < limit - elapsed
        case .unlimited:
            return true
        }
    }
}
