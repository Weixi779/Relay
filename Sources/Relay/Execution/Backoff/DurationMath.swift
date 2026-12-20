//
//  DurationMath.swift
//  Relay
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Upper bound for backoff durations (~31.7 million years), kept well below `Int64.max`
/// so converting from `Double` seconds and subsequent arithmetic never trap.
let maxSafeBackoffSeconds: Double = 1e15
let maxSafeBackoffDuration: Duration = .seconds(maxSafeBackoffSeconds)

func preconditionNonNegative(_ duration: Duration, name: String) {
    precondition(duration >= .zero, "\(name) must be >= 0")
}

func preconditionPositiveFinite(_ value: Double, name: String) {
    precondition(value.isFinite && value > 0, "\(name) must be > 0 and finite")
}

/// Pure Swift binary exponentiation for non-negative integer exponents.
func binaryPower(_ base: Double, _ exponent: Int) -> Double {
    precondition(exponent >= 0, "exponent must be >= 0")
    var result = 1.0
    var factor = base
    var remaining = exponent

    while remaining > 0 {
        if remaining & 1 == 1 {
            result *= factor
            if !result.isFinite {
                return .infinity
            }
        }
        remaining >>= 1
        if remaining > 0 {
            factor *= factor
            if !factor.isFinite {
                return .infinity
            }
        }
    }

    return result
}

/// Saturating duration scaling clamped to `[.zero, maxSafeBackoffDuration]`.
func saturatingScale(_ duration: Duration, by factor: Double) -> Duration {
    guard duration > .zero else { return .zero }
    guard !factor.isNaN, factor > 0 else { return .zero }
    guard factor.isFinite else { return maxSafeBackoffDuration }

    let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    let scaled = seconds * factor

    guard scaled.isFinite, scaled < maxSafeBackoffSeconds else {
        return maxSafeBackoffDuration
    }
    guard scaled > 0 else {
        return .zero
    }
    return .seconds(scaled)
}

/// Saturating duration addition clamped to `maxSafeBackoffDuration`.
func saturatingAdd(_ lhs: Duration, _ rhs: Duration) -> Duration {
    let clampedLHS = min(max(lhs, .zero), maxSafeBackoffDuration)
    let clampedRHS = min(max(rhs, .zero), maxSafeBackoffDuration)

    if clampedLHS >= maxSafeBackoffDuration - clampedRHS {
        return maxSafeBackoffDuration
    }
    return clampedLHS + clampedRHS
}
