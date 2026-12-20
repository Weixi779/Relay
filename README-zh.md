<p align="center">
  <img src="Docs/Assets/relay.png" width="112" height="112" alt="">
</p>
<h1 align="center">Relay</h1>

[English](README.md) · 简体中文 · [从 1.0 迁移](#从-10-迁移)

为 Swift 异步调用设置重试和超时，协调同时到来的请求，再用虚拟时钟测试同一段代码。

Swift 6.2+ · iOS 18+ · macOS 15+ · tvOS 18+ · watchOS 11+ · 零外部依赖

## 安装

**Xcode** 里添加包依赖 `https://github.com/Weixi779/Relay.git`，起始版本选 2.0.0。应用 target 添加 `Relay`，使用虚拟时间的测试 target 同时添加 `Relay` 和 `RelayTesting`。

**SwiftPM** 用户可以在空目录里把下面的内容保存为 `Package.swift`。已有项目只需要合并包依赖和对应 target 的产品依赖。

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Example",
    platforms: [.iOS(.v18), .macOS(.v15), .tvOS(.v18), .watchOS(.v11)],
    dependencies: [
        .package(url: "https://github.com/Weixi779/Relay.git", from: "2.0.0"),
    ],
    targets: [
        .target(name: "Example", dependencies: [
            .product(name: "Relay", package: "Relay"),
        ]),
        .testTarget(name: "ExampleTests", dependencies: [
            "Example",
            .product(name: "Relay", package: "Relay"),
            .product(name: "RelayTesting", package: "Relay"),
        ]),
    ]
)
```

## 跑通第一个例子

1. 创建 `Sources/Example` 和 `Tests/ExampleTests` 两个目录。
2. 把下面的图片下载示例保存为 `Sources/Example/ImageLoader.swift`。
3. 把[虚拟时钟测试](#测试)保存为 `Tests/ExampleTests/RetryTests.swift`。在 `Package.swift` 所在目录执行 `swift test`。预计通过 3 个测试，其中重试测试走过 10 秒虚拟时间，无需实际等待。

每个使用 Relay 的源码文件都需要 `import Relay`。主库使用 Swift 标准库和 `Synchronization`，`RelayTesting` 额外使用 `Dispatch`，两个产品都无需 Foundation。

## 四个视图请求同一张图

让四个视图共用一个 `ImageLoader`。先按图片 ID 合并，再申请下载名额。四个重叠的请求只下载一次，另外三张图仍可同时下载。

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

同一个 ID 只执行第一个调用方的闭包。取消某个调用方只会结束它的等待，下载仍会继续。下载完成后再调用会重新发起请求。影响结果的参数都应纳入 key。

## 按场景选择

| 遇到的问题 | 使用的原语 |
| --- | --- |
| 操作失败，或轮询的值还没就绪 | [`withRetry`](Sources/Relay/Execution/Retry/Retry.swift) 和 [`Backoff`](Sources/Relay/Execution/Backoff/Backoff.swift) |
| 一次操作需要限时 | [`withTimeout`](Sources/Relay/Execution/Timeout.swift) |
| 主镜像太慢，可以让备用镜像一起竞速 | [`withHedging`](Sources/Relay/Execution/Hedging.swift) |
| 名额已满，后来的请求排队等待 | [`ConcurrencyLimiter`](Sources/Relay/Coordination/ConcurrencyLimiter.swift) |
| 多个请求共享同一次执行的结果 | [`Coalescer` · `KeyedCoalescer`](Sources/Relay/Coordination/Coalescer.swift) |
| 提交期间忽略重复点击 | [`Droppable` · `KeyedDroppable`](Sources/Relay/Coordination/Droppable.swift) |
| 当前保存结束后，只保存最新的待写入草稿 | [`KeepLatest`](Sources/Relay/Coordination/KeepLatest.swift) |
| 只有最新搜索的结果可以更新界面 | [`Latest`](Sources/Relay/Coordination/Latest.swift) |
| 测试中跳过真实等待时间 | [`withTestClock` · `withTestScheduler`](Sources/RelayTesting/TestScheduler.swift) |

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

## Backoff

第一次尝试的 index 为 0。修饰函数按书写顺序执行，下面的上限作用于抖动后的延迟。

```swift
func nextDelay(for attempt: Attempt) -> Duration {
    Backoff.exponential(initial: .milliseconds(200))
        .jitter(.full)
        .max(.seconds(3))
        .duration(for: attempt)
}
```

自定义策略可以读取 `attempt.index` 和 `attempt.elapsed`。用 `duration(at:using:)` 传入固定种子的生成器可复现抖动序列。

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

## 共享执行结果与名额

协调原语都用结构体作为句柄。副本共享状态。不同的下载池、账号或草稿需要独立协调时，各自初始化一个实例。

开头的图片下载示例按登记顺序预留名额。多个名额同时可用时，任务实际恢复的顺序可能不同。取消等待者会释放它的预留名额，运行中的操作则一直持有名额直到返回或抛错。将上限设为 `limit: 1` 即可串行执行。

每个账号可以用一个 `Coalescer` 共享凭证刷新。即使之前的调用方全部退出，新的调用方仍能加入尚未完成的刷新。

```swift
struct Account {
    private let refreshes = Coalescer<String>()

    func token(refresh: @escaping @Sendable () async throws -> String) async throws -> String {
        try await refreshes.run(refresh)
    }
}
```

合并器一旦把结果分配给调用方，随后发生的取消就不会改变它。执行中的闭包如果再次等待同一个组或同一个 key，就会等到自己，造成死锁。

## 跳过重复调用

用 `Droppable` 忽略订单提交期间的重复点击。用 `KeyedDroppable` 按评论 ID 防重入，加载评论 A 的回复时，再点 A 会跳过，点击 B 仍可立即加载。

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

多次点击复用同一个实例，副本也共享占用状态。重复调用立即返回 `false`。获得执行权后，闭包在调用方的隔离域内运行，成功返回 `true`，错误原样抛出。调用方可以忽略布尔值。闭包自行决定如何响应取消，直到返回或抛错才解除占用。

## 只保留最新的等待者

每份草稿共享一个 `KeepLatest`。保存 A 时，B 进入等待。只要 B 还没领取执行权，C 就能替换 B，B 返回 `false`，A 继续执行。先后顺序以进入 `run` 后的登记为准，可能与创建任务的顺序不同。

```swift
struct Draft {
    let saves = KeepLatest()

    func save(_ text: String, write: (String) async throws -> Void) async throws -> Bool {
        try await saves.run { try await write(text) }
    }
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

第一个测试连续两次读取同一张图片。第一次下载完成后，合并器就移除了这个 key，第二次会重新下载。在自己的项目中，请将 `Example` 换成被测模块名。

测试单个操作时，把 `withTestClock` 提供的时钟传给 `withRetry`。测试多个操作时，用 `scheduler.addTask { clock in … }` 逐个登记。每个闭包都通过参数拿到同一条时间线上的时钟。每一层涉及时间的调用都要显式传入这个时钟，包括嵌套的超时操作。

```swift
import Relay
import RelayTesting
import Testing
@testable import Example

@Test func completedDownloadsAreNotCached() async throws {
    let loader = ImageLoader()
    let first = try await loader.load(id: "cover") { _ in [1] }
    let next = try await loader.load(id: "cover") { _ in [2] }
    #expect(first == [1])
    #expect(next == [2])
}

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

@Test func twoRequestsShareOneTimeline() async throws {
    try await withTestScheduler { scheduler in
        scheduler.addTask { clock in
            try await clock.sleep(for: .seconds(2))
            #expect(clock.now.offset == .seconds(2))
        }
        scheduler.addTask { clock in
            try await clock.sleep(for: .seconds(1))
            #expect(clock.now.offset == .seconds(1))
        }
    }
}
```

登记闭包同步执行，全部登记完成后任务才启动。受控队列清空时，调度器唤醒最早到期的等待者。上例中第二个任务先醒来。调度器无法保证 `MainActor`、外部 I/O 或独立任务的执行顺序。

## 从 1.0 迁移

把包地址更新为 `https://github.com/Weixi779/Relay.git`，产品名和 `package:` 参数都改为 `"Relay"`，将 `import Resilience` 改成 `import Relay`。升级前先核对最低系统版本。

| Resilience 1.0 | Relay 2.0 |
| --- | --- |
| `retry(config:operation:decision:)` | 调用 `withRetry` 时直接传入 `attempts` 和 `elapsed`，操作闭包放在最后。 |
| `poll` 和 `PollConfig` | 用 `withRetry` 和 `RetryResult`。要保留原来默认不限次数的轮询行为，显式传入 `attempts: .unlimited`。 |
| `AttemptContext.attemptIndex` | 改为 `Attempt.index`，仍从 0 开始。 |
| `.retry(backoff: plan)` | 用 `.retryWith(plan)` 覆盖本次退避，或用 `.retry` 沿用默认策略。 |
| `BackoffTransform` 返回 `nil` 停止 | 用 `.custom` 或 `.map` 计算延迟，停止条件放进重试决策或预算。 |

次数或时间预算已耗尽时，操作失败后会跳过决策闭包。轮询的值仍未就绪且预算耗尽时，抛出 `RetryExhaustedError`。

[2.0.0](CHANGELOG.md) · [Roadmap](ROADMAP.md) · [Apache License 2.0](LICENSE)
