//
//  Backoff+Jitter.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

public extension Backoff {
    /// Randomization strategy applied to a delay.
    enum Jitter: Equatable, Hashable, Sendable {
        /// No randomization.
        case none
        /// Scales the delay uniformly in `[max(0, 1 - percent), 1 + percent]`.
        case proportional(Double)
        /// AWS-style full jitter: uniformly distributed in `[0, delay]`.
        case full
        /// AWS-style equal jitter: uniformly distributed in `[delay / 2, delay]`.
        case equal
    }
}

extension Backoff.Jitter {
    func validate() {
        if case .proportional(let percent) = self {
            precondition(percent.isFinite && percent >= 0.0, "percent must be finite and non-negative")
        }
    }

    func apply(
        to duration: Duration,
        using randomNumberGenerator: inout any RandomNumberGenerator,
    ) -> Duration {
        switch self {
        case .none:
            return duration
        case .proportional(let percent):
            let low = Swift.max(0.0, 1.0 - percent)
            let high = 1.0 + percent
            let factor = Double.random(in: low...high, using: &randomNumberGenerator)
            return saturatingScale(duration, by: factor)
        case .full:
            let factor = Double.random(in: 0.0...1.0, using: &randomNumberGenerator)
            return saturatingScale(duration, by: factor)
        case .equal:
            let factor = Double.random(in: 0.5...1.0, using: &randomNumberGenerator)
            return saturatingScale(duration, by: factor)
        }
    }
}
