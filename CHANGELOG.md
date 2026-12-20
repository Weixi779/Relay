# Relay 2.0.0

[English guide](README.md) · [中文指南](README-zh.md) · [Design notes](ROADMAP.md)

Relay 2.0 replaces the Resilience module. Update the SwiftPM URL to `https://github.com/Weixi779/Relay.git` and use `package: "Relay"` in product dependencies.

## Upgrading from 1.0.0

- **Package** — Use Swift 6.2 or later. Replace the `Resilience` product and import with `Relay`. Add `RelayTesting` to tests that need virtual time.
- **Deployment targets** — iOS 16 → 18, macOS 13 → 15, tvOS 16 → 18, watchOS 9 → 11.
- **Retries and polling** — Replace `retry` and `poll` with `withRetry`. Pass `attempts` and `elapsed` directly. The default is three attempts including the first. Old `poll` callers that need unlimited attempts must pass `attempts: .unlimited`.
- **Decisions** — Return `.retry` for the default delay or `.retryWith(plan)` for a single override. Use `RetryResult.done(value)` and `.retry` to poll without throwing a temporary error. A pending value at exhaustion throws `RetryExhaustedError`. An operation failure at exhaustion throws the original error without calling the decision closure.
- **Backoff** — Replace `AttemptContext.attemptIndex` with `Attempt.index`. Replace custom `BackoffTransform` implementations with `.custom` and `.map`. Durations are nonoptional. Use the decision closure or a budget to stop retrying.

## New in Relay

- Wrap each attempt or the entire session in `withTimeout`. For idempotent reads, `withHedging` can stagger requests across replicas and take the first success. Both scopes wait for child tasks to exit, so cancellation is cooperative.
- Limit concurrency with `ConcurrencyLimiter`. Share overlapping results with `Coalescer` or `KeyedCoalescer`. A caller can leave without cancelling the shared work.
- Skip duplicate submissions with `Droppable` or `KeyedDroppable`. Use `KeepLatest` to replace pending work. Use `Latest` to check whether a result still belongs to the current input.
- Pass a clock from `withTestClock` or `withTestScheduler` to exercise delays and cancellation in virtual time. Both products have zero external package dependencies.
