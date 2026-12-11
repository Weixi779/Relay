# Relay 2.0 TODO

## Vision & Mission

- **Vision**：像 `Bedrock` 之于基础数据结构一样，`Relay` 是 Swift 6.2+ 结构化并发下的异步执行控制原语库——小而硬核、零外部依赖、正交可组合，把最容易写错的底层并发细节收进库里。
- **Mission**：只管“异步操作如何可靠、可控地执行”，不管“操作本身做什么业务”。把业务判断留在调用方，把取消传播、隔离继承、零竞态状态机、资源不泄漏封装在库里。

## 设计宪法（防漂移）

1. **结构化并发第一**：`CancellationError` 永远穿透，绝不吞掉、绝不误重试、绝不误报超时；作用域原语默认 `nonisolated(nonsending)` 继承调用方隔离域，跨任务并发时用 `sending` 传递所有权。
2. **用所有权把正确性前移到编译期**：共享协调器用 `Synchronization.Mutex` 明确同步边界；独占资源句柄（如限流令牌 `Permit`）用 `~Copyable` + `deinit` 杜绝泄漏与重复释放。
3. **原语正交、乐高式组合**：每个原语只做一件事，不堆砌巨无霸 Config，用 `withTimeout` + `withRetry` + `ConcurrencyLimiter` 自由嵌套。
4. **分清控制流与数据**：`throws` 只表达失败与取消；正常中间态（如轮询中的 `pending`）是值，不是错误。
5. **零依赖、确定性可测**：仅依赖 Swift 标准库与 `Synchronization`，不依赖 `Foundation`；所有时间原语支持泛型 `Clock`，配套 `RelayTesting.TestClock`。

## 明确不做（Non-Goals）

- 不做向后兼容（1.0 无外部包袱，API 可推翻重来）。
- 不做同步数据结构 / 缓存容器（属于 `Bedrock`）。
- 不绑定网络库或业务错误，不做 `@MainActor` 回调式 UI 防抖器，不做流程编排框架。

---

## Phase 1：Swift 6.2 并发底座与核心 API 重塑

- [x] **重命名与 Swift 6.2 编译配置**：Package / Target 更名为 `Relay` + `RelayTesting`，开启 `NonisolatedNonsendingByDefault` 等 Swift 6.2 特性，平台升级至支持 `Synchronization.Mutex` 的最低版本（iOS 18+ / macOS 15+）。
- [x] **全链路 `Sendable` 与 `Backoff` 重塑**：
  - [x] `Backoff`、`BackoffTransform`、`RetryDecision`、`PollDecision` 支持 `Sendable`，`baseline` 为 `@Sendable`。
  - [x] 修复 `Backoff.exponential` / `linear` / `scaleDuration` 在大 `attempt` 下的 `Int64` 溢出崩溃及回落 `.zero` 问题（纯 Swift 饱和运算，零 `Foundation` 依赖）。
  - [x] 收纯 `Backoff` 职责：`duration(...)` 返回非可选 `Duration`，补齐常用工厂默认参数（`multiplier = 2`、`offset = .zero`），链式修饰使用 `consuming`。
  - [x] 补齐 `ClampTransform`、`JitterTransform` 与负数 `attempt` 校验。
- [x] **实现 `RelayTesting.TestClock`**：基于 `Synchronization.Mutex` + `CheckedContinuation` 的确定性虚拟时钟，支持 `advance(by:)` 与睡眠期无竞态取消。
- [x] **重设计 `withRetry` 与 `withPolling` API**：
  - [x] 使用 `nonisolated(nonsending)` 继承调用方 actor isolation（支持 `@MainActor` / `actor` 内零摩擦调用与非 `Sendable` 返回值）。
  - [x] 参数扁平化，`operation` 尾随闭包置后，决策闭包支持 `async`。
  - [x] 划清语义边界：`withRetry` 面向失败重试，`withPolling` 面向值演进（支持 `.finish(Output)` 提取最终值 + `until` 极简重载 + `PollExhaustedError`）。
  - [x] 取消边界加固（循环入口检查取消，`CancellationError` 绝不进入重试）与泛型 `Clock` 注入。
- [x] **补全 Phase 1 Swift Testing 单测**：覆盖溢出饱和、确定性时序、取消传播、以及 `@MainActor` / 自定义 `actor` 下的非 `Sendable` 隔离继承测试。

---

## Phase 2：结构化竞速与真超时

- [ ] **实现 `withTimeout` 原语**：
  - [ ] 基于 `withThrowingTaskGroup` 实现操作与计时器竞速，胜出后 `group.cancelAll()`。
  - [ ] 严格区分「外部取消（`CancellationError`）」与「超时（`TimeoutError`）」。
  - [ ] 实践 **`sending` 区域隔离（SE-0430）**：支持子任务通过 `sending` 返回非 `Sendable` 对象，权衡 TaskGroup 与 `nonisolated(nonsending)` 的边界。
- [ ] **组合验证 `withTimeout` + `withRetry` / `withPolling`**：通过正交嵌套实现单次 attempt 超时（可重试）与外层总超时（中断 in-flight 操作）。
- [ ] *（可选）* 实现 `withHedging`（对冲请求，结合 `Backoff` 动态派生备份子任务）。

---

## Phase 3：高阶并发协作原语（深水区）

- [ ] **实现 `SingleFlight`（并发请求去重 / 合并）**：
  - [ ] 同 key 并发请求只执行一次底层操作，通过 `Result` 广播给所有等待者。
  - [ ] 攻克取消语义：单个等待者取消仅取消自身；所有等待者均取消时，才取消底层任务。
  - [ ] 掌握 `withTaskCancellationHandler` + `Mutex` + `CheckedContinuation` 的无竞态写法。
- [ ] **实现 `ConcurrencyLimiter`（异步并发限流 / Semaphore）**：
  - [ ] 限制最大并发执行数，排队等待者支持在等待期取消并安全移出队列。
  - [ ] 保证 continuation 严格只 resume 一次（无泄漏、无重复 resume）。
  - [ ] **所有权实践**：设计 `Permit: ~Copyable, Sendable` 令牌，提供 `consuming func release()` + `deinit` 自动归还（RAII，编译期杜绝重复释放与泄漏），同时在其上提供 `withPermit` 作用域 API。
- [ ] **高压并发测试**：使用 Swift Testing 覆盖取消竞态、并发争用与资源释放验证。
