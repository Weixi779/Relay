# Relay 2.0 Roadmap

Swift 负责并发执行。Relay 提供可独立使用、按需组合的异步原语，帮助客户端控制一次操作的重试、超时与竞速，或协调多个调用方对同一份工作或有限资源的访问。

## 设计原则

- 优先使用结构化并发。作用域内尽量继承调用方隔离域，跨任务时明确结果的传递与共享要求。
- 让 `CancellationError` 穿透。正常中间态用值表达，失败与取消用 `throws` 表达。
- 通过函数嵌套组合执行行为。独占资源才需要专门考虑所有权转移和自动归还。
- `Relay` 只依赖 Swift 标准库与 `Synchronization`，`RelayTesting` 另用 `Dispatch` 串行执行 Job。时间相关操作接受泛型 `Clock<Duration>`，默认使用 `ContinuousClock`。
- 保留业务侧的判断和生命周期。缓存容器、网络适配、UI 回调和流程编排不在范围内。2.0 允许调整旧 API。

## 能力与进度

2.0 的执行控制、并发协调与虚拟时间测试均已实现。使用示例见[中文说明](README-zh.md)，从 1.0 升级时请先读[版本变更](CHANGELOG.md)。

| 目录 | 问题 | 进度 |
| --- | --- | --- |
| [Execution](Sources/Relay/Execution) | 一次调用怎样重试、轮询、竞速或超时？ | 已完成 |
| [Coordination](#coordination) | 多个调用重叠时，谁能执行，谁还需要结果？ | 五类原语均已完成 |
| [RelayTesting](Sources/RelayTesting) | 如何跳过真实等待，验证重试时间和并发顺序？ | 已完成 |

## Phase 1：执行与重试

- [x] 建立 Swift 6.2+ 的 Relay 和 RelayTesting 两个产品。
- [x] 用 `Attempt(index:elapsed:)` 描述尝试序号和已用时间。Backoff 通过普通函数组合延迟策略，支持饱和运算、范围限制与可注入随机源的 jitter。
- [x] 用 `withRetry` 统一错误重试与值轮询，保留调用方隔离域。四个重载均支持不可复制的结果。`RetryDecision` 与 `RetryResult` 都能沿用默认退避或单次覆盖。覆盖非 Sendable 结果、异步决策、取消与重试预算。
- [x] 建立 `RelayTesting.TestClock`。2.0 对外通过测试作用域自动推进时间，手动推进仅用于库内测试。

## Phase 2：结构化竞速

- [x] `withTimeout` 在任务组内让操作与计时器竞速，区分外部取消与超时，退出前等待子任务结束。
- [x] 验证超时放在重试内外时，分别限制单次尝试和整个会话。
- [x] `withHedging` 使用 Backoff 错开幂等操作的启动时间，首个成功结果胜出。操作可以接收 `Attempt`，按启动序号选择镜像。

## 重新设计时间测试

### RelayTesting 作用域与虚拟时间

目标是让请求测试跳过真实等待，并能确定地验证重试、超时和取消。[TestScheduler](Sources/RelayTesting/TestScheduler.swift) 提供两个作用域入口，共用 [TestClock](Sources/RelayTesting/TestClock.swift) 和 [TestExecutor](Sources/RelayTesting/Scheduling/TestExecutor.swift)。

#### 谁创建时钟，谁推进时间

生产侧的 `withRetry`、`withTimeout` 和 `withHedging` 继续接受泛型 `Clock<Duration>`，默认使用 `ContinuousClock`。调用方可以替换时钟。

测试侧由 `RelayTesting` 为每个作用域创建独立的时间线和受控执行队列。操作接收同一条时间线上的具体 `TestClock`，再显式传给被测函数。测试无需注册时钟，也不能替换调度器内部的时钟。保留具体的 `Instant` 类型，方便直接断言 `clock.now.offset` 或计算 `start.duration(to: clock.now)`。

| 类型 | 使用者可以做什么 | 创建与控制 |
| --- | --- | --- |
| `TestClock: Clock, Sendable` | 同步读取 `now` 和 `minimumResolution`，通过 `sleep` 等待 | 公开具体类型，无公开初始化方法或推进方法 |
| `TestScheduler: ~Copyable` | 在同步注册闭包内通过 `addTask` 登记顶层操作 | 公开注册句柄，无公开初始化方法，作用域临时提供独占可变访问 |
| 内部驱动器与执行器 | 无公开入口 | 驱动器独占时间推进权，负责执行与清理 |

两个公开入口共用同一套调度规则。单操作入口只限制顶层操作数量，操作内部仍可使用结构化并发。初版不提供手动推进、运行中追加顶层操作或自定义执行器的入口，不使用全局 Runtime Hook 或 TaskLocal 替换默认依赖。

```swift
public func withTestClock<Result: Sendable>(
    _ operation: @Sendable (TestClock) async throws -> Result,
) async throws -> Result

public func withTestScheduler(
    _ body: (inout TestScheduler) -> Void,
) async throws

public struct TestScheduler: ~Copyable {
    public mutating func addTask(
        _ operation: @escaping @Sendable (TestClock) async throws -> Void,
    )
}
```

#### 单个 Retry · 验证退避时间与返回值

以下示例沿用 [RetryTests.swift](Tests/RelayTests/Execution/RetryTests.swift) 的 `SampleError`。第一次退避 1 秒，第二次退避 2 秒。测试无需等待注册通知或逐次推进时间。

```swift
@Test
func exponentialBackoff() async throws {
    let result = try await withTestClock { clock in
        var attempts = 0
        let start = clock.now
        let value = try await withRetry(
            attempts: .max(3),
            backoff: .exponential(initial: .seconds(1), multiplier: 2),
            clock: clock,
        ) {
            attempts += 1
            if attempts < 3 { throw SampleError.transient }
            return attempts
        }
        #expect(start.duration(to: clock.now) == .seconds(3))
        return value
    }
    #expect(result == 3)
}
```

#### 两个并发 Retry · 验证注册和执行顺序

此例另需导入 `Synchronization`。两个请求共享从零开始的时间线。注册闭包内断言还没有请求启动，作用域返回后再检查每次尝试发生的时刻。

```swift
@Test
func retriesRunInVirtualTime() async throws {
    struct Event: Equatable, Sendable {
        let request: String
        let time: Duration
    }

    let events = Mutex<[Event]>([])

    @Sendable
    func run(
        _ request: String,
        failures: Int,
        backoff: Backoff,
        clock: TestClock,
    ) async throws {
        var attempts = 0
        let result = try await withRetry(
            attempts: .max(failures + 1),
            backoff: backoff,
            clock: clock,
        ) {
            attempts += 1
            let event = Event(request: request, time: clock.now.offset)
            events.withLock { $0.append(event) }
            if attempts <= failures { throw SampleError.transient }
            return attempts
        }
        #expect(result == failures + 1)
    }

    try await withTestScheduler { scheduler in
        scheduler.addTask { clock in
            try await run(
                "A",
                failures: 2,
                backoff: .exponential(initial: .seconds(1), multiplier: 2),
                clock: clock,
            )
        }
        scheduler.addTask { clock in
            try await run("B", failures: 1, backoff: .constant(.seconds(3)), clock: clock)
        }
        #expect(events.withLock { $0.isEmpty })
    }

    let actual = events.withLock { $0 }
    #expect(actual == [
        Event(request: "A", time: .zero),
        Event(request: "B", time: .zero),
        Event(request: "A", time: .seconds(1)),
        Event(request: "B", time: .seconds(3)),
        Event(request: "A", time: .seconds(3)),
    ])
}
```

- `withTestScheduler` 的同步闭包只登记顶层操作。闭包返回后按登记顺序启动，先处理当前时刻的受控工作，再跳到最近的截止时间。任务恢复后可以登记新的等待。直到全部操作结束，调用方才继续断言。
- 同一截止时间按等待登记顺序唤醒，并按序运行本例中就绪的重试。B 在第 0 秒就登记了第 3 秒的等待，A 在第 1 秒才登记，所以第 3 秒先 B 后 A。这个顺序只约束测试驱动器，不是生产 Retry 的保证。
- 只对显式注册且留在受控环境中的工作提供推进保证。跨到 `MainActor`、自定义执行器、外部 I/O 或自行创建的非结构化任务时，队列暂时为空不能证明业务完成。
- 操作抛错或父任务取消时，取消其余受控任务，继续驱动清理所需的 Job，保留原退出原因。正常返回时若仍有已登记的等待，时钟取消这些等待并抛出 `UnfinishedSleepsError(count:)`。不承诺强制终止忽略取消的工作。

### 推进与验证

每个作用域使用一条串行队列。`DispatchGroup` 跟踪已提交且尚未执行完的 Job。归零通知执行时再次检查计数，每次只取出一个最早到期的等待，锁外唤醒，再等待队列清空。这样先恢复的任务有机会取消同刻的其他等待。没有定时器时停止监听，下一次登记时再启动。

- [x] [调度测试](Tests/RelayTests/RelayTesting/TestSchedulerTests.swift) 覆盖两个 Retry、嵌套子任务、同刻顺序、Timeout 边界与 Hedging 取消。
- [x] 保留库内手动推进能力，模拟 Retry 第 1 秒到期、第 3 秒才恢复时耗尽 2 秒预算。
- [x] 验证跨 `MainActor` 后恢复原隔离域。作用域关闭后，时钟仍可读取最终时刻，新的等待抛出 `CancellationError`。
- [x] 验证提前抛错及父任务取消时等待子任务清理。

## Coordination

多个独立的 `Task` 可以并发执行，同一个 `Task` 里依次 `await` 就能顺序执行。当调用方共享工作或资源时，**第一个调用还在执行，第二个调用来了怎么办？**

下面五类原语可以独立使用。`KeepLatest` 在操作开始前决定谁能执行，`Latest` 让调用方在提交结果前判断结果是否仍然有效。

### 1. ConcurrencyLimiter · 限制并发数

多个列表共享四个图片下载名额。四张图都在下载时，第五张等待任意一个名额归还。上限设为 1 时，来自不同调用方的操作依次执行。

[实现](Sources/Relay/Coordination/ConcurrencyLimiter.swift) · [测试](Tests/RelayTests/Coordination/ConcurrencyLimiterTests.swift)

等待者出队时，限流器先在锁内预留名额，再在锁外唤醒任务。取消时可以立即转交名额。槽位由等待者在退出取消处理器作用域后通过 `claim` 回收，避免迟到的取消影响复用同一槽位的新请求。节点数组和空闲下标栈会保留峰值容量。

- [x] 限流器是结构体。副本共享名额，重新初始化的限流器彼此独立。
- [x] 操作在调用方的隔离域内执行，支持返回不可复制的值，返回或抛错时自动归还名额。
- [x] 等待者取消时移出队列或转交已预留的名额。运行中的操作收到取消请求后仍占用名额直到退出。
- [x] 按登记顺序预留名额。多个名额同时归还时，任务实际恢复的顺序由调度器决定。

### 2. Coalescer 与 KeyedCoalescer · 合并重复调用

两个视图同时请求同一张图片，只下载一次，双方共享这次执行的成功或失败。合并只发生在调用重叠期间，结果缓存由业务决定。

[实现](Sources/Relay/Coordination/Coalescer.swift) · [测试](Tests/RelayTests/Coordination/CoalescerTests.swift)

- [x] 同一账号通过 `Coalescer` 共享一次凭证刷新。`KeyedCoalescer` 按图片标识合并下载，不同标识可以独立执行。
- [x] 两个合并器均为结构体。副本共享内部状态，重新初始化的合并器彼此独立。
- [x] 取消只撤回当前调用方。即使所有调用方都已离开，新调用仍能加入尚未完成的操作。
- [x] 与 `ConcurrencyLimiter` 组合时先合并、再申请名额。四个视图请求同一张图只占一个名额，另一张图仍能开始下载。

### 3. Droppable 与 KeyedDroppable · 跳过重复调用

评论 A 正在展开回复时，再点 A 就跳过这次点击，点击评论 B 仍可立即加载。第一次加载结束后，可以再次展开 A。

[实现](Sources/Relay/Coordination/Droppable.swift) · [测试](Tests/RelayTests/Coordination/DroppableTests.swift)

- [x] `Droppable` 跟踪单个操作，`KeyedDroppable` 按标识分别防重入。副本共享占用状态，重新初始化的实例彼此独立。
- [x] 重复调用立即返回 `false`。闭包在调用方的隔离域内执行，成功后返回 `true`，错误原样抛出。调用方可以忽略返回值。
- [x] 操作自行决定如何响应取消，直到返回或抛错才解除占用。

### 4. KeepLatest · 只保留最新的等待者

保存草稿 A 时，C 替换仍在等待的 B。即使 B 已经被唤醒，只要还没领取执行权，更新的请求仍可替换它。

[实现](Sources/Relay/Coordination/KeepLatest.swift) · [测试](Tests/RelayTests/Coordination/KeepLatestTests.swift)

- [x] 第一次加锁登记先后顺序。每次登记都推进 generation，迟到的等待者无法覆盖新登记或领取新请求的执行权。
- [x] 被替换的调用返回 `false`。等待期间观察到取消则抛出 `CancellationError`。正在执行的操作返回或抛错后才唤醒等待者。

### 5. Latest · 判断结果是否仍然有效

搜索词变化时同步签发 Ticket。旧请求即使更晚完成，页面也可以根据 `isCurrent` 跳过这次更新。原先设想的 Restartable 中，启动任务、请求取消和提交结果都由调用方负责。

[实现](Sources/Relay/Coordination/Latest.swift) · [测试](Tests/RelayTests/Coordination/LatestTests.swift)

- [x] 副本共享签发者。签发新 Ticket、主动撤销或最后一个句柄释放时，旧 Ticket 失效。
- [x] Ticket 只持有共享计数器，读取时不会延长签发者的生命周期。调用方负责串行化签发、撤销、最终检查和写入。
