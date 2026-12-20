# Relay

English · [简体中文](README-zh.md)

Relay provides composable Swift primitives for retries, polling, timeouts, and hedging. Coordinate overlapping calls by limiting concurrency, sharing results, skipping duplicates, or keeping only the latest input or result. Relay uses no Foundation or external dependencies.

Swift 6.2+ · iOS 18+ · macOS 15+ · tvOS 18+ · watchOS 11+

## Installation

Add the dependency to your SwiftPM manifest. The repository is still named Resilience.

```swift
.package(url: "https://github.com/Weixi779/Resilience.git", branch: "main")
```

Use the first product in the app target and both in tests that use the virtual clock.

```swift
.product(name: "Relay", package: "Resilience"),
.product(name: "RelayTesting", package: "Resilience"),
```

## Backoff

The first attempt has index 0. Modifiers run in order, so the cap applies after jitter here.

```swift
import Relay

let delay = Backoff.exponential(initial: .milliseconds(200))
    .jitter(.full)
    .max(.seconds(3))

let next = delay.duration(for: Attempt(index: 1, elapsed: .milliseconds(350)))
```

Custom policies can read `attempt.index` and `attempt.elapsed`. Pass a seeded generator to `duration(at:using:)` to reproduce a jitter sequence.

## Retry and timeout

Allow up to three attempts with a two-second timeout per attempt. Only timeouts trigger retries here.

```swift
func load<Value: Sendable>(
    _ fetch: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withRetry(
        attempts: .max(3),
        backoff: .constant(.milliseconds(200)),
        shouldRetry: { error, _ in error is TimeoutError }
    ) {
        try await withTimeout(after: .seconds(2)) {
            try await fetch()
        }
    }
}
```

The default allows three attempts including the first. Ordinary errors are retried by default and cancellation propagates. If either the attempt limit or the elapsed-time limit has been reached when an operation fails, Relay rethrows the error without calling `decision` or `shouldRetry`.

The `elapsed` budget limits subsequent retries. An attempt in progress can succeed after it expires. Wrap `withRetry` in `withTimeout` to time out the entire session.

## Polling

Both retry and polling accept a Boolean `shouldRetry` predicate or a `decision` closure returning `RetryDecision`. For polling, return a `RetryResult` from the operation. This example waits one second while the value is pending, waits two seconds after a timeout, and propagates other errors immediately.

```swift
func poll<Value: ~Copyable>(_ read: () async throws -> Value?) async throws -> Value {
    try await withRetry(
        attempts: .max(5),
        backoff: .constant(.seconds(1)),
        decision: { error, _ in
            error is TimeoutError ? .retry(after: .seconds(2)) : .stop
        }
    ) { () async throws -> RetryResult<Value> in
        guard let value = try await read() else { return .retry }
        return .done(value)
    }
}
```

`RetryDecision` and `RetryResult` share the same backoff rules.

- `.retry` uses the `backoff` passed to `withRetry`, which defaults to no delay.
- `.retryWith(plan)` overrides the backoff for one retry. Use `.retryWith(.none)` to skip this wait. The next `.retry` still uses the default plan.
- `.retry(after: delay)` sets a fixed delay for one retry.

Exhaustion rethrows the operation error or throws `RetryExhaustedError` if the value is still pending. All four overloads support noncopyable results. The operation can run more than once, so each successful invocation must be able to transfer ownership of its result.

## Hedging

Use only for idempotent work. Stagger overlapping attempts and take the first successful result.

```swift
func hedge<Value: Sendable>(
    _ fetch: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withHedging(delay: .constant(.milliseconds(150))) {
        try await fetch()
    }
}
```

Each attempt can use a different mirror. The group assigns a zero-based `attempt.index` and records `attempt.elapsed` since the session began before adding each child. Children may run in a different order.

```swift
func fetchFromMirrors<Value: Sendable>(
    _ mirrors: [String],
    fetch: @escaping @Sendable (String) async throws -> Value
) async throws -> Value {
    precondition(!mirrors.isEmpty)
    return try await withHedging(maxAttempts: mirrors.count) { attempt in
        try await fetch(mirrors[attempt.index])
    }
}
```

`withRetry` inherits caller isolation. `withTimeout` transfers the operation to one child task, preserving the closure's actor isolation and allowing non-`Sendable` captures to move with it. `withHedging` also preserves the closure's actor isolation. Multiple children can invoke the closure concurrently, so it must be `@Sendable`.

`withTimeout` and `withHedging` require `Sendable` results. Both wait for cancelled children to exit. Work that ignores cancellation can delay return.

## Concurrency limits

Copies of the same limiter share the four download permits. Creating a new limiter gives it an independent pool. Each operation runs in its caller's isolation domain.

```swift
let downloads = ConcurrencyLimiter(limit: 4)

nonisolated(nonsending) func download<Value: ~Copyable>(
    _ fetch: () async throws -> Value
) async throws -> Value {
    try await downloads.withPermit(fetch)
}
```

Waiters receive permits in registration order. When several permits become available, tasks can resume in a different order. Cancelling a waiter throws `CancellationError` and passes any reservation on. A running operation holds its permit until it returns or throws, even after cancellation.

## Coalescing requests

Share one `Coalescer` per account to let overlapping calls share a token refresh. Only the first caller's closure runs. Everyone still waiting receives the same value or error. The next call after completion starts a new refresh.

```swift
let refreshes = Coalescer<String>()

// In each request that needs a fresh token
let token = try await refreshes.run {
    try await client.refreshToken()
}
```

Cancelling a caller withdraws it from the wait. The refresh keeps running even if everyone leaves, so a new caller can still join it. Once the result has been assigned to a caller, cancellation cannot replace it.

Use `KeyedCoalescer` to share downloads by image ID. Choose a key that identifies requests that can share the same result. Acquire the permit inside `run` so callers waiting for the same image share one permit.

```swift
let images = KeyedCoalescer<ImageID, Data>()
let downloads = ConcurrencyLimiter(limit: 4)

let data = try await images.run(for: imageID) {
    try await downloads.withPermit {
        try await client.download(url)
    }
}
```

Different keys can run concurrently. Completion removes the key, so a later call starts fresh. Both coalescers are structs. Copies share in-flight work, and each new initialization creates an independent coalescer.

## Skipping overlapping calls

Use `Droppable` to ignore repeated taps while a submission is in progress. Use `KeyedDroppable` to skip repeated taps on the same comment while allowing other comments to load.

```swift
let submission = Droppable()
let expansion = KeyedDroppable<Comment.ID>()

// In the submit handler
let performed = try await submission.run {
    try await submitOrder()
}

// In the comment handler
await expansion.run(for: comment.id) {
    await loadReplies(for: comment)
}
```

Keep these handles across taps. Copies share the running state. An overlapping call returns `false` immediately. Otherwise, the operation runs in the caller's isolation domain and returns `true` on success. You can ignore the Boolean. The operation decides how to handle cancellation and keeps its place until it returns or throws. Errors propagate to the caller.

## Keeping the latest pending call

Share a `KeepLatest` per draft. While A is saving, B waits. If C arrives before B claims the slot, B returns `false` and C takes its place. A runs to completion. The order is determined when calls register inside `run`, which can differ from the order in which tasks were created.

```swift
let saves = KeepLatest()

// In each save request
let saved = try await saves.run {
    try await repository.save(draft)
}
```

The operation runs in the caller's task and isolation domain. Success returns `true`. Cancelling a waiter throws `CancellationError`. A running operation holds the slot until it returns or throws. Awaiting a nested call on the same handle can deadlock.

## Checking whether a result is current

Use `Latest` when searches can overlap. Issue a ticket as input arrives, before creating the task. Check it immediately before updating the UI.

```swift
@MainActor
final class SearchModel {
    private let latest = Latest()
    private(set) var results: [String] = []

    func search(_ query: String, fetch: @escaping @Sendable (String) async -> [String]) {
        let ticket = latest.issue()
        Task { [weak self] in
            let matches = await fetch(query)
            guard ticket.isCurrent else { return }
            self?.results = matches
        }
    }

    func clear() {
        latest.invalidate()
        results = []
    }
}
```

Copies share the same issuer. Issuing a new ticket, calling `invalidate()`, or releasing the last handle invalidates earlier tickets. Tasks keep running. `isCurrent` is a snapshot, so keep issuance, invalidation, and the final check and write on the same actor. Avoid suspension or reentrant callbacks between the check and the write.

## Testing

Relay defaults to `ContinuousClock`. Pass the clock from `withTestClock` to the request to test ten seconds of backoff without waiting ten real seconds.

```swift
import Relay
import RelayTesting
import Testing

@Test func retryWithoutRealDelay() async throws {
    let value = try await withTestClock { clock in
        var ready = false
        let result = try await withRetry(
            backoff: .constant(.seconds(10)),
            clock: clock,
        ) { () async throws -> RetryResult<Int> in
            if ready { return .done(42) }
            ready = true
            return .retry
        }
        #expect(clock.now.offset == .seconds(10))
        return result
    }
    #expect(value == 42)
}
```

For requests sharing a clock, register operations synchronously with `scheduler.addTask` inside `withTestScheduler`. Each time the controlled queue drains, the scheduler wakes the earliest sleeper. It cannot guarantee the order of work on `MainActor`, external I/O, or independent tasks.

[Roadmap](ROADMAP.md) · [Apache License 2.0](LICENSE)
