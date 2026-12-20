//
//  BackoffTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/11.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
@testable import Relay

@Suite
struct BackoffTests {
    @Test
    func linearBackoffDefaultOffset() {
        let backoff = Backoff.linear(step: .seconds(1))
        #expect(backoff.duration(at: 0) == .zero)
        #expect(backoff.duration(at: 1) == .seconds(1))
        #expect(backoff.duration(at: 2) == .seconds(2))
    }

    @Test
    func linearBackoffWithOffset() {
        let backoff = Backoff.linear(step: .seconds(1), offset: .seconds(2))
        #expect(backoff.duration(at: 0) == .seconds(2))
        #expect(backoff.duration(at: 1) == .seconds(3))
        #expect(backoff.duration(at: 2) == .seconds(4))
    }

    @Test
    func exponentialBackoffDefaultMultiplier() {
        let backoff = Backoff.exponential(initial: .milliseconds(500))
        #expect(backoff.duration(at: 0) == .milliseconds(500))
        #expect(backoff.duration(at: 1) == .milliseconds(1000))
        #expect(backoff.duration(at: 2) == .milliseconds(2000))
    }

    @Test
    func exponentialBackoffSaturatesOnHugeAttemptWithoutCrashingOrDroppingToZero() {
        let uncapped = Backoff.exponential(initial: .seconds(1), multiplier: 2.0)
        let expectedLimit = Duration.seconds(1_000_000_000_000_000 as Int64)
        for attempt in [63, 100, 1024, 10_000] {
            #expect(uncapped.duration(at: attempt) == expectedLimit)
        }

        let capped = Backoff
            .exponential(initial: .seconds(1), multiplier: 2.0)
            .max(.seconds(30))
        for attempt in [63, 100, 1024, 10_000] {
            #expect(capped.duration(at: attempt) == .seconds(30))
        }
    }

    @Test
    func clampBoundsDelay() {
        let backoff = Backoff
            .exponential(initial: .seconds(1), multiplier: 2)
            .clamped(to: .seconds(2)...(.seconds(5)))

        #expect(backoff.duration(at: 0) == .seconds(2))
        #expect(backoff.duration(at: 1) == .seconds(2))
        #expect(backoff.duration(at: 2) == .seconds(4))
        #expect(backoff.duration(at: 3) == .seconds(5))
    }

    @Test
    func jitterStrategiesRespectBoundsWithInjectedRNG() {
        var proportionalRNG = FixedRandomNumberGenerator([0, UInt64.max])
        let proportional = Backoff.constant(.seconds(10)).jitter(.proportional(0.1))
        let pLow = doubleSeconds(proportional.duration(at: 0, using: &proportionalRNG))
        let pHigh = doubleSeconds(proportional.duration(at: 1, using: &proportionalRNG))
        #expect(pLow >= 9.0 && pLow <= 11.0)
        #expect(pHigh >= 9.0 && pHigh <= 11.0)

        var fullRNG = FixedRandomNumberGenerator([0, UInt64.max])
        let full = Backoff.constant(.seconds(10)).jitter(.full)
        let fLow = doubleSeconds(full.duration(at: 0, using: &fullRNG))
        let fHigh = doubleSeconds(full.duration(at: 1, using: &fullRNG))
        #expect(fLow >= 0.0 && fLow <= 10.0)
        #expect(fHigh >= 0.0 && fHigh <= 10.0)

        var equalRNG = FixedRandomNumberGenerator([0, UInt64.max])
        let equal = Backoff.constant(.seconds(10)).jitter(.equal)
        let eLow = doubleSeconds(equal.duration(at: 0, using: &equalRNG))
        let eHigh = doubleSeconds(equal.duration(at: 1, using: &equalRNG))
        #expect(eLow >= 5.0 && eLow <= 10.0)
        #expect(eHigh >= 5.0 && eHigh <= 10.0)
    }

    @Test
    func chainedJitterUsesTheCallersGeneratorInOrder() {
        let values: [UInt64] = [.max / 3, .max / 5, .max / 7, .max / 11, 0]
        var generator = FixedRandomNumberGenerator(values)
        var reference = generator
        let plan = Backoff.constant(.seconds(8)).jitter(.equal).jitter(.full)

        for index in 0..<2 {
            let first = Double.random(in: 0.5...1, using: &reference)
            let second = Double.random(in: 0...1, using: &reference)
            let expected = saturatingScale(saturatingScale(.seconds(8), by: first), by: second)
            let actual = plan.duration(at: index, using: &generator)
            #expect(actual == expected)
            #expect(generator.index == reference.index)
        }
    }

    @Test
    func customCurveReceivesIndexAndElapsed() {
        let backoff = Backoff.custom { attempt in
            .seconds(1 + attempt.index) + attempt.elapsed
        }

        #expect(backoff.duration(at: 0) == .seconds(1))
        #expect(backoff.duration(at: 2) == .seconds(3))
        #expect(backoff.duration(for: Attempt(index: 2, elapsed: .seconds(5))) == .seconds(8))
    }

    @Test
    func combinatorOrderIsPreserved() {
        var rng = FixedRandomNumberGenerator([UInt64.max])
        let jitterThenCap = Backoff
            .constant(.seconds(10))
            .jitter(.proportional(0.5))
            .max(.seconds(10))

        #expect(jitterThenCap.duration(at: 0, using: &rng) == .seconds(10))

        let mapped = Backoff
            .constant(.seconds(2))
            .map { delay, attempt in delay + .seconds(attempt.index) }
        #expect(mapped.duration(at: 3) == .seconds(5))
    }

    @Test
    func backoffIsSendableAndReusableAcrossChains() {
        let base = Backoff.exponential(initial: .seconds(1))
        let short = base.max(.seconds(3))
        let long = base.max(.seconds(10))

        func requireSendable<T: Sendable>(_: T) {}
        requireSendable(short)
        requireSendable(long)

        #expect(short.duration(at: 3) == .seconds(3))
        #expect(long.duration(at: 3) == .seconds(8))
    }
}

private struct FixedRandomNumberGenerator: RandomNumberGenerator {
    var values: [UInt64]
    var index: Int = 0

    init(_ values: [UInt64]) {
        precondition(!values.isEmpty)
        self.values = values
    }

    mutating func next() -> UInt64 {
        defer { index = (index + 1) % values.count }
        return values[index]
    }
}

private func doubleSeconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
}
