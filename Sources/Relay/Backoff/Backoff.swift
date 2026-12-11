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
    private let evaluate: @Sendable (AttemptContext, inout any RandomNumberGenerator) -> Duration

    private init(
        _ evaluate: @escaping @Sendable (AttemptContext, inout any RandomNumberGenerator) -> Duration,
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
        return Backoff { context, _ in
            let scaled = saturatingScale(step, by: Double(context.attemptIndex))
            return saturatingAdd(scaled, offset)
        }
    }

    /// Exponential growth: `initial * multiplier^attempt`.
    public static func exponential(initial: Duration, multiplier: Double = 2.0) -> Backoff {
        preconditionNonNegative(initial, name: "exponential initial")
        preconditionPositiveFinite(multiplier, name: "exponential multiplier")
        return Backoff { context, _ in
            let scale = binaryPower(multiplier, context.attemptIndex)
            return saturatingScale(initial, by: scale)
        }
    }

    /// Custom delay function receiving the full `AttemptContext`.
    public static func custom(
        _ compute: @escaping @Sendable (AttemptContext) -> Duration,
    ) -> Backoff {
        Backoff { context, _ in
            Swift.max(.zero, compute(context))
        }
    }

    /// Raise computed delays to at least `lowerBound`.
    public func min(_ lowerBound: Duration) -> Backoff {
        preconditionNonNegative(lowerBound, name: "min duration")
        let evaluate = self.evaluate
        return Backoff { context, rng in
            Swift.max(evaluate(context, &rng), lowerBound)
        }
    }

    /// Cap computed delays at `upperBound`.
    public func max(_ upperBound: Duration) -> Backoff {
        preconditionNonNegative(upperBound, name: "max duration")
        let evaluate = self.evaluate
        return Backoff { context, rng in
            Swift.min(evaluate(context, &rng), upperBound)
        }
    }

    /// Clamp computed delays into a non-negative closed range.
    public func clamped(to range: ClosedRange<Duration>) -> Backoff {
        preconditionNonNegative(range.lowerBound, name: "clamp lowerBound")
        let evaluate = self.evaluate
        return Backoff { context, rng in
            let delay = evaluate(context, &rng)
            return Swift.min(Swift.max(delay, range.lowerBound), range.upperBound)
        }
    }

    /// Apply a jitter strategy to computed delays.
    public func jitter(_ strategy: Jitter) -> Backoff {
        strategy.validate()
        let evaluate = self.evaluate
        return Backoff { context, rng in
            let delay = evaluate(context, &rng)
            return strategy.apply(to: delay, using: &rng)
        }
    }

    /// Transform computed delays with a custom pure function.
    public func map(
        _ transform: @escaping @Sendable (Duration, AttemptContext) -> Duration,
    ) -> Backoff {
        let evaluate = self.evaluate
        return Backoff { context, rng in
            Swift.max(.zero, transform(evaluate(context, &rng), context))
        }
    }

    /// Compute the non-negative delay for the given attempt context.
    public func duration<Generator: RandomNumberGenerator>(
        for context: AttemptContext,
        using randomNumberGenerator: inout Generator,
    ) -> Duration {
        var boxed: any RandomNumberGenerator = randomNumberGenerator
        let result = evaluate(context, &boxed)
        if let updated = boxed as? Generator {
            randomNumberGenerator = updated
        }
        return Swift.max(.zero, result)
    }

    /// Convenience overload computing the delay for a context using the system RNG.
    public func duration(for context: AttemptContext) -> Duration {
        var randomNumberGenerator = SystemRandomNumberGenerator()
        return duration(for: context, using: &randomNumberGenerator)
    }

    /// Convenience overload computing the delay for a zero-based attempt index.
    public func duration<Generator: RandomNumberGenerator>(
        at attempt: Int,
        using randomNumberGenerator: inout Generator,
    ) -> Duration {
        duration(for: AttemptContext(attemptIndex: attempt), using: &randomNumberGenerator)
    }

    /// Convenience overload computing the delay for a zero-based attempt index using the system RNG.
    public func duration(at attempt: Int) -> Duration {
        var randomNumberGenerator = SystemRandomNumberGenerator()
        return duration(at: attempt, using: &randomNumberGenerator)
    }
}
