# Relay Agent Guide

## 项目定位

`Relay` 是 Swift 6.2+ 结构化并发与所有权模型的异步执行控制原语库（`Relay` + `RelayTesting`），零外部依赖，不依赖 `Foundation`。完整愿景与阶段规划见 [ROADMAP.md](ROADMAP.md)。

## 代码习惯

- **文件头**：新建 Swift 源码与测试文件统一带署名头：
  ```swift
  //
  //  FileName.swift
  //  Relay
  //
  //  Created by <author> on YYYY/M/D.
  //  Copyright © 2026 Relay. All rights reserved.
  //
  ```
  模块名按所在 target 填写（`Relay` / `RelayTesting` / `RelayTests`），`<author>` 按实际作者填写，已有署名保持不变。
- **格式与静态检查**：严格遵循根目录的 [.swiftformat](.swiftformat) 与 [.swiftlint.yml](.swiftlint.yml)（Swift 6.2 / Language Mode 6，多行参数从首个参数换行并保留尾逗号）。
- **并发与所有权规范**：
  - 作用域控制原语默认使用 `nonisolated(nonsending)` 继承调用方隔离域；跨任务边界传递非 `Sendable` 值时优先使用 `sending` 区域隔离。
  - 独占资源句柄优先使用 `~Copyable` + `deinit` 保证编译期防泄漏与防重复释放；共享状态使用 `Synchronization.Mutex`。
  - `CancellationError` 永远穿透，绝不吞掉、不误重试、不误报超时。
  - 所有时间相关原语支持泛型 `Clock<Duration>` 注入，并发测试优先使用 `RelayTesting.TestClock` 保持确定性。

## 每次改动后的验证流程

```sh
swiftformat .
swiftlint lint --strict
swift test
```
