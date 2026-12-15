# Relay 2.0 Roadmap

Relay 为 Swift 客户端提供可独立使用的异步执行原语。业务决定做什么，Relay 负责执行、取消和资源归还。每个组件都应便于单独阅读、测试和采用。

## 设计原则

- 优先使用结构化并发。作用域内尽量继承调用方隔离域，跨任务时明确结果的传递与共享要求。
- 让 `CancellationError` 穿透。正常中间态用值表达，失败与取消用 `throws` 表达。
- 通过函数嵌套组合执行行为。独占资源才需要专门考虑所有权转移和自动归还。
- `Relay` 只依赖 Swift 标准库与 `Synchronization`，`RelayTesting` 另用 `Dispatch` 串行执行 Job。时间相关操作接受泛型 `Clock<Duration>`，默认使用 `ContinuousClock`。
- 保留业务侧的判断和生命周期。缓存容器、网络适配、UI 回调和流程编排不在范围内。2.0 允许调整旧 API。

## 目录与阶段

`Relay` 按能力组织源码，`RelayTesting` 单独提供测试工具。目录按实现进度创建。

| 目录 | 问题 | 阶段 |
| --- | --- | --- |
| Execution | 一次调用怎样重试、竞速或超时？ | 1、2 |
| Coordination | 多个调用方遇到同一份在途工作时，谁执行、谁等待、谁能交付？ | 3 |
| Concurrency | 独立工作如何共享和归还有限资源？ | 4 |

## Phase 1：执行与重试

- [x] 建立 Swift 6.2+ 的 Relay 和 RelayTesting 两个产品。
- [x] 用 `Attempt(index:elapsed:)` 描述尝试序号和已用时间。Backoff 通过普通函数组合延迟策略，支持饱和运算、范围限制与可注入随机源的 jitter。
- [x] 用 `withRetry` 统一错误重试与值轮询，保留调用方隔离域。覆盖非 Sendable 结果、异步决策、取消与重试预算。
- [x] 提供可手动推进时间的 `RelayTesting.TestClock` 初版。

## Phase 2：结构化竞速

- [x] `withTimeout` 在任务组内让操作与计时器竞速，区分外部取消与超时，退出前等待子任务结束。
- [x] 验证超时放在重试内外时，分别限制单次尝试和整个会话。
- [x] `withHedging` 使用 Backoff 错开幂等操作的启动时间，首个成功结果胜出。

## 进入 Phase 3 前：重新设计时间测试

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

## Phase 3：任务协作（Coordination）

从同一个问题出发。A 正在执行，同 key 的 B 到来时，调用方希望发生什么？

| 策略 | B 的行为 | A 的结果 | 客户端场景 |
| --- | --- | --- | --- |
| SingleFlight（合并） | 等待 A 的结果 | 交给仍在等待的调用者 | 多个视图请求同一张图片 |
| Latest Wins（替换） | 取代 A，启动新工作 | 失去后续交付资格 | 切换评论页定位、搜索联想 |
| Gate（拒绝重入，候选） | 不启动，也不等待 A | 仍由 A 的调用者处理 | 同一条评论重复展开回复 |

In-flight 描述工作仍在进行。以上名称描述协作行为，公开类型名和 API 待定。

### 3.1 合并与独立取消

- [ ] 对照 Iris 的图片加载与处理，区分业务决定的工作身份、共享执行和每个调用者的等待生命周期。
- [ ] 同 key 的重叠调用共享首次执行的成功或失败。交付前移除登记，完成后不缓存结果。不同 key 可独立推进。
- [ ] 取消只结束自己的等待。最后一个等待者离开时撤销登记并请求取消底层任务。验证旧执行迟到时无法清除或完成新执行。

### 3.2 Latest Wins 与结果交付

- [ ] 对照评论页切换请求，明确新调用从何时开始取代旧调用。先使旧身份失效，再请求取消。即使旧操作忽略取消，迟到的成功和失败也不能开始交付。
- [ ] 用实验区分操作完成、开始交付和提交状态。若交付已经开始且跨越 await，哪些写入需要调用方再次检查身份？已发生的副作用无法撤销。
- [ ] 区分调用方主动取消与被新请求取代，明确等待者如何结束，并验证调用方隔离域和结果传递要求。

### 3.3 候选与验证

- [ ] 比较同一份在途登记用于拒绝重入和替换旧任务的调用点。确认 Gate 是否值得独立公开，明确占用何时结束。
- [ ] 用 Swift Testing 控制注册、取消、完成和交付的先后顺序，补充并发争用测试。顺序执行留待具体客户端场景出现时再评估。

---

## Phase 4：并发控制与资源所有权（Concurrency）

- [ ] 对照客户端批量上传，区分单批次内限制子任务数量与多个独立调用共享并发额度。按快照保留成功结果、重试失败项由上传流程决定。
- [ ] 设计 ConcurrencyLimiter，明确排队、取消与许可交接的规则。验证取消和授予同时发生时，等待者只恢复一次，额度不会丢失。
- [ ] 实验 Permit: ~Copyable, Sendable、consuming release() 和 deinit 自动归还，并提供 withPermit 作用域入口。验证正常返回、抛错、取消和所有权转移后的归还行为。
