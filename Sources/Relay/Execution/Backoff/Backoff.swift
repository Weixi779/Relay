//
//  Backoff.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Composable, thread-safe delay function answering how long to wait before the next attempt.
///
/// Each modifier returns a new `Backoff` by pure function composition, so evaluation follows
/// the exact order in which combinators are chained.
public struct Backoff: Sendable {
    private typealias Random = (ClosedRange<Double>) -> Double

    private let evaluate: @Sendable (Attempt, Random) -> Duration

    private init(
        _ evaluate: @escaping @Sendable (Attempt, Random) -> Duration,
    ) {
        self.evaluate = evaluate
    }

    /// Zero delay.
    public static var none: Backoff {
        Backoff { _, _ in .zero }
    }

    /// Constant delay on every attempt.
    public static func constant(_ duration: Duration) -> Backoff {
        preconditionNonNegative(duration, name: "constant duration")
        return Backoff { _, _ in duration }
    }

    /// Linear growth: `offset + step * attempt`.
    public static func linear(step: Duration, offset: Duration = .zero) -> Backoff {
        preconditionNonNegative(step, name: "linear step")
        preconditionNonNegative(offset, name: "linear offset")
        return Backoff { attempt, _ in
            let scaled = saturatingScale(step, by: Double(attempt.index))
            return saturatingAdd(scaled, offset)
        }
    }

    /// Exponential growth: `initial * multiplier^attempt`.
    public static func exponential(initial: Duration, multiplier: Double = 2.0) -> Backoff {
        preconditionNonNegative(initial, name: "exponential initial")
        preconditionPositiveFinite(multiplier, name: "exponential multiplier")
        return Backoff { attempt, _ in
            let scale = binaryPower(multiplier, attempt.index)
            return saturatingScale(initial, by: scale)
        }
    }

    /// Custom delay function receiving the full `Attempt`.
    public static func custom(
        _ compute: @escaping @Sendable (Attempt) -> Duration,
    ) -> Backoff {
        Backoff { attempt, _ in
            Swift.max(.zero, compute(attempt))
        }
    }

    /// Raise computed delays to at least `lowerBound`.
    public func min(_ lowerBound: Duration) -> Backoff {
        preconditionNonNegative(lowerBound, name: "min duration")
        let evaluate = self.evaluate
        return Backoff { attempt, random in
            Swift.max(evaluate(attempt, random), lowerBound)
        }
    }

    /// Cap computed delays at `upperBound`.
    public func max(_ upperBound: Duration) -> Backoff {
        preconditionNonNegative(upperBound, name: "max duration")
        let evaluate = self.evaluate
        return Backoff { attempt, random in
            Swift.min(evaluate(attempt, random), upperBound)
        }
    }

    /// Clamp computed delays into a non-negative closed range.
    public func clamped(to range: ClosedRange<Duration>) -> Backoff {
        preconditionNonNegative(range.lowerBound, name: "clamp lowerBound")
        let evaluate = self.evaluate
        return Backoff { attempt, random in
            let delay = evaluate(attempt, random)
            return Swift.min(Swift.max(delay, range.lowerBound), range.upperBound)
        }
    }

    /// Apply a jitter strategy to computed delays.
    public func jitter(_ strategy: Jitter) -> Backoff {
        strategy.validate()
        let evaluate = self.evaluate
        return Backoff { attempt, random in
            let delay = evaluate(attempt, random)
            return strategy.apply(to: delay, using: random)
        }
    }

    /// Transform computed delays with a custom pure function.
    public func map(
        _ transform: @escaping @Sendable (Duration, Attempt) -> Duration,
    ) -> Backoff {
        let evaluate = self.evaluate
        return Backoff { attempt, random in
            Swift.max(.zero, transform(evaluate(attempt, random), attempt))
        }
    }

    /// Compute the non-negative delay for the given attempt.
    public func duration<Generator: RandomNumberGenerator>(
        for attempt: Attempt,
        using randomNumberGenerator: inout Generator,
    ) -> Duration {
        evaluate(attempt) { range in
            Double.random(in: range, using: &randomNumberGenerator)
        }
    }

    /// Convenience overload computing the delay for an attempt using the system RNG.
    public func duration(for attempt: Attempt) -> Duration {
        var randomNumberGenerator = SystemRandomNumberGenerator()
        return duration(for: attempt, using: &randomNumberGenerator)
    }

    /// Convenience overload computing the delay for a zero-based attempt index.
    public func duration<Generator: RandomNumberGenerator>(
        at attempt: Int,
        using randomNumberGenerator: inout Generator,
    ) -> Duration {
        duration(for: Attempt(index: attempt), using: &randomNumberGenerator)
    }

    /// Convenience overload computing the delay for a zero-based attempt index using the system RNG.
    public func duration(at attempt: Int) -> Duration {
        var randomNumberGenerator = SystemRandomNumberGenerator()
        return duration(at: attempt, using: &randomNumberGenerator)
    }
}
