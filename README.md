<p align="center">
  <img src="Docs/Assets/relay.png" width="112" height="112" alt="">
</p>
<h1 align="center">Relay</h1>

English · [简体中文](README-zh.md) · [Upgrading from 1.0](#upgrading-from-10)

Control retries, deadlines and overlapping work in Swift. Combine small functions around an `async` call, then test the same code with a virtual clock.

Swift 6.2+ · iOS 18+ · macOS 15+ · tvOS 18+ · watchOS 11+ · No external dependencies

## Share a download

Four views request the same image. Share one download and leave three permits for other images. Keep a single `ImageLoader` across views so their calls meet in the same group.

```swift
import Relay

struct ImageLoader: Sendable {
    private let images = KeyedCoalescer<String, [UInt8]>()
    private let downloads = ConcurrencyLimiter(limit: 4)

    func load(
        id: String,
        fetch: @escaping @Sendable (String) async throws -> [UInt8]
    ) async throws -> [UInt8] {
        try await images.run(for: id) {
            try await downloads.withPermit {
                try await fetch(id)
            }
        }
    }
}
```

Only the first closure runs for each ID. Cancelling one caller stops its wait. The download keeps running, and once it finishes the next call starts fresh. Include every input that changes the result in the key.

## Choose by behavior

| When… | Use |
| --- | --- |
| An attempt fails or a value is pending | [`withRetry`](Sources/Relay/Execution/Retry/Retry.swift) with [`Backoff`](Sources/Relay/Execution/Backoff/Backoff.swift) |
| An operation has a deadline | [`withTimeout`](Sources/Relay/Execution/Timeout.swift) |
| A slow read can race another replica | [`withHedging`](Sources/Relay/Execution/Hedging.swift) |
| All permits are busy and callers should wait | [`ConcurrencyLimiter`](Sources/Relay/Coordination/ConcurrencyLimiter.swift) |
| Callers want the same in-flight result | [`Coalescer` · `KeyedCoalescer`](Sources/Relay/Coordination/Coalescer.swift) |
| A duplicate tap should be ignored | [`Droppable` · `KeyedDroppable`](Sources/Relay/Coordination/Droppable.swift) |
| Only the newest pending save should run next | [`KeepLatest`](Sources/Relay/Coordination/KeepLatest.swift) |
| Only the latest search may update the UI | [`Latest`](Sources/Relay/Coordination/Latest.swift) |
| A test needs to skip real delays | [`withTestClock` · `withTestScheduler`](Sources/RelayTesting/TestScheduler.swift) |

## Installation

Add the dependency to your SwiftPM manifest. The repository is still named Resilience.

```swift
.package(url: "https://github.com/Weixi779/Resilience.git", from: "2.0.0")
```

Use the first product in the app target and both in tests that use the virtual clock.

```swift
.product(name: "Relay", package: "Resilience"),
.product(name: "RelayTesting", package: "Resilience"),
```

Import `Relay` in the examples below. The library uses the Swift standard library and `Synchronization`. `RelayTesting` also uses `Dispatch`. Neither product requires Foundation.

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

## Backoff

The first attempt has index 0. Modifiers run in order, so the cap applies after jitter here.

```swift
func nextDelay(for attempt: Attempt) -> Duration {
    Backoff.exponential(initial: .milliseconds(200))
        .jitter(.full)
        .max(.seconds(3))
        .duration(for: attempt)
}
```

Custom policies can read `attempt.index` and `attempt.elapsed`. Pass a seeded generator to `duration(at:using:)` to reproduce a jitter sequence.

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

## Sharing work and permits

All coordination handles are structs. Copies share state. Create a new instance for an independent pool, account or draft.

In the image loader above, the limiter reserves permits in registration order. With several free permits, tasks may resume in a different order. Cancelling a waiter releases its reservation. Running work holds its permit until it returns or throws. Set `limit: 1` to run one operation at a time.

For a single account, keep one `Coalescer` for token refreshes. A caller can join an ongoing refresh even after all previous callers have left.

```swift
struct Account {
    private let refreshes = Coalescer<String>()

    func token(refresh: @escaping @Sendable () async throws -> String) async throws -> String {
        try await refreshes.run(refresh)
    }
}
```

Once the coalescer assigns a result to a caller, cancellation cannot replace it. Avoid awaiting a recursive call to the same group or key. It would wait for its own result.

## Skipping overlapping calls

Use `Droppable` to ignore repeated taps while a submission is in progress. Use `KeyedDroppable` to skip repeated taps on the same comment while allowing other comments to load.

```swift
struct Actions {
    let submission = Droppable()
    let expansion = KeyedDroppable<Int>()

    func submit(_ send: () async throws -> Void) async throws -> Bool {
        try await submission.run(send)
    }

    func expand(commentID: Int, load: () async -> Void) async -> Bool {
        await expansion.run(for: commentID, load)
    }
}
```

Keep these handles across taps. Copies share the running state. An overlapping call returns `false` immediately. Otherwise, the operation runs in the caller's isolation domain and returns `true` on success. You can ignore the Boolean. The operation decides how to handle cancellation and keeps its place until it returns or throws. Errors propagate to the caller.

## Keeping the latest pending call

Share a `KeepLatest` per draft. While A is saving, B waits. If C arrives before B claims the slot, B returns `false` and C takes its place. A runs to completion. The order is determined when calls register inside `run`, which can differ from the order in which tasks were created.

```swift
struct Draft {
    let saves = KeepLatest()

    func save(_ text: String, write: (String) async throws -> Void) async throws -> Bool {
        try await saves.run { try await write(text) }
    }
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

## Upgrading from 1.0

The repository URL stays the same. Change the SwiftPM product and `import Resilience` to `Relay`. Check your deployment targets before upgrading.

| Resilience 1.0 | Relay 2.0 |
| --- | --- |
| `retry(config:operation:decision:)` | `withRetry` takes `attempts` and `elapsed` directly. The operation comes last. |
| `poll` with `PollConfig` | Use `withRetry` and `RetryResult`. Pass `attempts: .unlimited` to retain the former polling default. |
| `AttemptContext.attemptIndex` | `Attempt.index` still starts at zero. |
| `.retry(backoff: plan)` | Use `.retryWith(plan)` for one retry or `.retry` for the default. |
| `BackoffTransform` returning `nil` to stop | Use `.custom` or `.map` for delays. Move stopping rules to the retry decision or budget. |

The decision closure now runs only while the attempt and elapsed budgets allow another try. A pending value at exhaustion throws `RetryExhaustedError`.

[2.0.0](CHANGELOG.md) · [Roadmap](ROADMAP.md) · [Apache License 2.0](LICENSE)
