//
//  TestScheduler.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Registers operations synchronously before any of them can start.
public struct TestScheduler: ~Copyable {
    fileprivate var operations: [@Sendable (TestClock) async throws -> Void] = []

    fileprivate init() {}

    /// Adds an operation to the shared virtual clock in registration order.
    public mutating func addTask(
        _ operation: @escaping @Sendable (TestClock) async throws -> Void,
    ) {
        operations.append(operation)
    }
}

/// A test scope returned while work outside its structured task tree was sleeping.
public struct UnfinishedSleepsError: Error, Equatable {
    public let count: Int
}

/// Runs registered operations on one serial executor and waits for all children.
/// The first observed failure cancels the remaining operations.
public func withTestScheduler(
    _ body: (inout TestScheduler) -> Void,
) async throws {
    var scheduler = TestScheduler()
    body(&scheduler)
    let operations = scheduler.operations
    try await withTestClock { clock in
        try await withThrowingTaskGroup(of: Void.self) { group in
            for operation in operations {
                group.addTask {
                    try Task.checkCancellation()
                    try await operation(clock)
                }
            }
            while try await group.next() != nil {}
        }
    }
}

/// Advances one timer when the scoped executor has no outstanding jobs.
/// Only structured work using this executor and the supplied clock is controlled.
/// Actor hops, external I/O and unstructured tasks may introduce other ordering.
public func withTestClock<Result: Sendable>(
    _ operation: @Sendable (TestClock) async throws -> Result,
) async throws -> Result {
    try Task.checkCancellation()
    let executor = TestExecutor()
    let clock = TestClock(executor: executor)
    return try await withTaskExecutorPreference(executor, isolation: nil) {
        let result: Result
        do {
            result = try await operation(clock)
            try Task.checkCancellation()
        } catch {
            clock.close()
            throw error
        }

        let unfinished = clock.close()
        guard unfinished == 0 else { throw UnfinishedSleepsError(count: unfinished) }
        return result
    }
}
