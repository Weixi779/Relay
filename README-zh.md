# Relay

[English](README.md) · 简体中文

Relay 为 Swift 提供可组合的重试、轮询、超时和对冲原语。多个调用重叠时，可以限制并发数、共享结果、跳过重复调用，或只保留最新的待执行请求或结果。Relay 无需 Foundation 或外部依赖。

Swift 6.2+ · iOS 18+ · macOS 15+ · tvOS 18+ · watchOS 11+

## 安装

在 SwiftPM 依赖中添加仓库。仓库名仍为 Resilience。

```swift
.package(url: "https://github.com/Weixi779/Resilience.git", branch: "main")
```

应用 target 使用第一项，使用虚拟时钟的测试 target 添加两项。

```swift
.product(name: "Relay", package: "Resilience"),
.product(name: "RelayTesting", package: "Resilience"),
```

## Backoff

第一次尝试的 index 为 0。修饰函数按书写顺序执行，下面的上限作用于抖动后的延迟。

```swift
import Relay

let delay = Backoff.exponential(initial: .milliseconds(200))
    .jitter(.full)
    .max(.seconds(3))

let next = delay.duration(for: Attempt(index: 1, elapsed: .milliseconds(350)))
```

自定义策略可以读取 `attempt.index` 和 `attempt.elapsed`。用 `duration(at:using:)` 传入固定种子的生成器可复现抖动序列。

## 重试与超时

最多尝试三次，每次限时两秒。这里仅在超时时重试。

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

默认最多执行三次，含首次尝试。普通错误默认重试，取消会穿透。操作失败时，如果尝试次数或时间预算已耗尽，Relay 直接抛出本次错误，跳过 `decision` 或 `shouldRetry`。

`elapsed` 限制后续重试，已开始的尝试即使超过预算也能成功。要限制整个会话，将 `withTimeout` 放在 `withRetry` 外层。

## 轮询

普通重试和轮询都可以用 `shouldRetry` 判断是否重试，或用 `decision` 返回 `RetryDecision`。轮询用 `RetryResult` 表达读取进度。下面的例子在值尚未就绪时等待 1 秒，读取超时时等待 2 秒，其他错误直接抛出。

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

`RetryDecision` 和 `RetryResult` 共用同一套退避规则。

- `.retry` 使用传给 `withRetry` 的 `backoff`，默认立即重试。
- `.retryWith(plan)` 只覆盖本次退避。`.retryWith(.none)` 跳过本次等待，后续 `.retry` 仍使用默认策略。
- `.retry(after: delay)` 为本次重试指定固定延迟。

耗尽预算时，失败路径抛出原错误，仍在等待值的路径抛出 `RetryExhaustedError`。四个重载都能返回不可复制的值。操作可能执行多次，每次成功时都需要能交出结果的所有权。

## 对冲

仅用于可重复执行的幂等操作。错开多次尝试，取第一个成功结果。

```swift
func hedge<Value: Sendable>(
    _ fetch: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withHedging(delay: .constant(.milliseconds(150))) {
        try await fetch()
    }
}
```

不同尝试可以访问不同的镜像。任务组在添加子任务前分配从 0 开始的 `attempt.index`，并用 `attempt.elapsed` 记录此时距会话开始的时间。子任务实际执行的顺序可能不同。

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

`withRetry` 继承调用方隔离域。`withTimeout` 将操作交给一个子任务，保留闭包的 actor 隔离域，允许转移非 `Sendable` 的捕获值。`withHedging` 也保留闭包的 actor 隔离域。同一闭包可能被多个子任务并发调用，因此需要 `@Sendable`。

`withTimeout` 和 `withHedging` 都要求结果符合 `Sendable`。两者返回前都等待取消的子任务退出，操作不配合取消时可能延迟返回。

## 限制并发数

同一个限流器的副本共享四个下载名额。重新初始化的限流器有自己独立的名额。每次下载都在调用方的隔离域内执行。

```swift
let downloads = ConcurrencyLimiter(limit: 4)

nonisolated(nonsending) func download<Value: ~Copyable>(
    _ fetch: () async throws -> Value
) async throws -> Value {
    try await downloads.withPermit(fetch)
}
```

等待者按登记顺序获得名额。多个名额同时归还时，任务实际恢复的顺序可能不同。等待期间取消会抛出 `CancellationError`，已预留的名额会转交给下一位等待者。正在运行的操作即使收到取消请求，也会持有名额直到返回或抛错。

## 合并请求

每个账号共享一个 `Coalescer`。刷新凭证期间，只有第一个调用方的闭包会执行，仍在等待的调用方共享同一个结果或错误。完成后再次调用会发起新的刷新。

```swift
let refreshes = Coalescer<String>()

// 每个需要新凭证的请求都从这里获取
let token = try await refreshes.run {
    try await client.refreshToken()
}
```

取消只让当前调用方退出等待。即使所有人都已退出，刷新仍会继续，后来的调用方仍能加入。结果一旦分配给调用方，随后发生的取消就不会改变它。

下载图片时，用 `KeyedCoalescer` 按图片标识合并请求。由业务决定哪些请求可以共享结果，给它们相同的 key。在 `run` 内申请名额，同一张图片的所有请求只占一个下载名额。

```swift
let images = KeyedCoalescer<ImageID, Data>()
let downloads = ConcurrencyLimiter(limit: 4)

let data = try await images.run(for: imageID) {
    try await downloads.withPermit {
        try await client.download(url)
    }
}
```

不同 key 可以并发执行。操作完成时移除对应的 key，下次调用会重新执行。两个合并器都是结构体，复制后仍共享进行中的工作，重新初始化才会得到独立的合并器。

## 跳过重复调用

用 `Droppable` 忽略订单提交期间的重复点击。用 `KeyedDroppable` 按评论 ID 防重入，加载评论 A 的回复时，再点 A 会跳过，点击 B 仍可立即加载。

```swift
let submission = Droppable()
let expansion = KeyedDroppable<Comment.ID>()

// 点击提交时
let performed = try await submission.run {
    try await submitOrder()
}

// 点击展开评论时
await expansion.run(for: comment.id) {
    await loadReplies(for: comment)
}
```

多次点击复用同一个实例，副本也共享占用状态。重复调用立即返回 `false`。获得执行权后，闭包在调用方的隔离域内运行，成功返回 `true`，错误原样抛出。调用方可以忽略布尔值。闭包自行决定如何响应取消，直到返回或抛错才解除占用。

## 只保留最新的等待者

每份草稿共享一个 `KeepLatest`。保存 A 时，B 进入等待。只要 B 还没领取执行权，C 就能替换 B，B 返回 `false`，A 继续执行。先后顺序以进入 `run` 后的登记为准，可能与创建任务的顺序不同。

```swift
let saves = KeepLatest()

// 每次请求保存时
let saved = try await saves.run {
    try await repository.save(draft)
}
```

操作在调用方的任务和隔离域内执行，成功返回 `true`。等待期间取消会抛出 `CancellationError`。已开始的操作直到返回或抛错才交出执行权。在操作内等待同一个实例的嵌套调用可能死锁。

## 判断结果是否仍然有效

多个搜索可以同时进行时，用 `Latest` 判断当前页面是否还需要这次结果。收到输入就签发 Ticket，再创建任务，更新页面前检查 Ticket。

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

副本共享签发者。签发新 Ticket、调用 `invalidate()` 或释放最后一个句柄都会让旧 Ticket 失效，已启动的任务仍可继续执行。`isCurrent` 只反映检查当下的状态。将签发、撤销、最终检查和写入放在同一个 Actor 上，检查与写入之间避免挂起或同步回调重入。

## 测试

生产环境默认使用 `ContinuousClock`。测试里用 `withTestClock` 创建独立的虚拟时钟，显式传给请求。下面的重试经过了 10 秒虚拟时间，测试无需实际等待。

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

多个请求共享时间时，用 `withTestScheduler` 同步调用 `scheduler.addTask` 登记操作。受控队列清空后，每次只唤醒一个最早到期的等待。跨到 `MainActor`、外部 I/O 或独立任务后，调度器无法保证这些工作的执行顺序。

[Roadmap](ROADMAP.md) · [Apache License 2.0](LICENSE)
